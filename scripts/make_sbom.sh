#!/bin/bash
# Write an SPDX JSON SBOM of an SD card image with syft.
#
# syft reads directories and container images, not disk images, so the root
# filesystem is extracted first. debugfs does that without root or a loop
# mount; it works on a copy of the partition, so the image is not modified.
# Only the root filesystem is covered, not the boot loader in loader1.
#
# usage: make_sbom.sh IMAGE OUTPUT.spdx.json
#
# environment:
#   SYFT  syft binary (default: syft, from PATH)
set -euo pipefail

[ $# = 2 ] || { echo "usage: $0 IMAGE OUTPUT.spdx.json" >&2; exit 2; }
IMAGE=$(realpath -e -- "$1")
OUT=$(realpath -m -- "$2")
SYFT=${SYFT:-syft}
PATH=$PATH:/usr/sbin:/sbin

for tool in "$SYFT" sfdisk e2fsck debugfs python3; do
    command -v "$tool" >/dev/null || { echo "missing host tool: $tool" >&2; exit 2; }
done

# Scratch space for the partition and the files in it, a few GB
mkdir -p "$(dirname "$0")/build" "$(dirname "$OUT")"
WORK=$(mktemp -d "$(realpath "$(dirname "$0")/build")/sbom.XXXXXX")
# Extracted directories keep their modes, which may lack owner write
trap 'chmod -R u+rwX "$WORK" 2>/dev/null; rm -rf "$WORK" "$OUT.part"' EXIT

# Root partition, by its GPT type (Linux root, riscv64)
read -r START SIZE < <(sfdisk -J "$IMAGE" | python3 -I -c '
import json, sys
for p in json.load(sys.stdin)["partitiontable"]["partitions"]:
    if p["type"].upper() == "72EC70A6-CF74-40E6-BD49-4BDA08E8F224":
        print(p["start"], p["size"])') ||
    { echo "$IMAGE has no riscv64 root partition" >&2; exit 1; }

echo "Extracting the root filesystem of $IMAGE"
dd if="$IMAGE" of="$WORK/root.ext4" iflag=skip_bytes,count_bytes bs=4M \
    skip=$((START * 512)) count=$((SIZE * 512)) conv=sparse status=none
# Replay the journal, which debugfs would ignore; 1: errors corrected
e2fsck -p "$WORK/root.ext4" >"$WORK/e2fsck.log" 2>&1 || [ $? = 1 ] ||
    { cat "$WORK/e2fsck.log" >&2; exit 1; }
mkdir "$WORK/root"
# Not being root, it complains about every chown, and it exits 0 whatever
# happens: show the other messages and check for the package database
debugfs -R "rdump / \"$WORK/root\"" "$WORK/root.ext4" 2>&1 >/dev/null |
    grep -vE '^debugfs [0-9]|while changing ownership' >&2 || true
[ -s "$WORK/root/var/lib/dpkg/status" ] ||
    { echo "no dpkg database extracted from $IMAGE" >&2; exit 1; }
rm "$WORK/root.ext4"

# The image catalogers list what is installed; those syft defaults to for a
# directory look for source trees' lock files. Without --base-path, absolute
# symlinks would lead into the host's filesystem. Kernel modules would each be
# listed as a package, thousands of them, besides the kernel's .deb.
SYFT_CHECK_FOR_APP_UPDATE=false SYFT_LINUX_KERNEL_CATALOG_MODULES=false "$SYFT" scan "dir:$WORK/root" -q \
    --base-path "$WORK/root" --override-default-catalogers image \
    --source-name "$(basename "$IMAGE" .img)" -o "spdx-json=$OUT.part"
mv "$OUT.part" "$OUT"

python3 -I - "$OUT" <<'EOF'
import json, sys
print("SBOM: %s, %d packages" % (sys.argv[1], len(json.load(open(sys.argv[1]))["packages"])))
EOF
