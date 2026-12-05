#!/bin/bash
# Build the Packer base image: Debian 13 (trixie) on an Allwinner D1 SD card
# layout.
#
# Debian publishes no D1 boot loader, and its cloud image keeps the ESP at
# sector 2048, right over the D1 boot loader locations. So the image is
# rebuilt with a new GPT (Debian's partitions are copied verbatim, keeping
# their PARTUUIDs, which fstab and GRUB use):
#
#   sector    256  loader1  U-Boot SPL + FIT (OpenSBI, U-Boot, DTB); the BROM
#                           loads the SPL from here, on the real board and on
#                           the QEMU allwinner-d1 machine
#   sector  43008  ESP      Debian's, verbatim
#   sector 303104  CIDATA   cloud-init NoCloud seed for the Packer build
#   sector 311296  root     Debian's, verbatim; last, so it can grow
#
# loader1 is the -b BOOTLOADER binary, written verbatim: an eGON SPL
# followed by the FIT, as in U-Boot's u-boot-sunxi-with-spl.bin. Its DTB
# needs the D1 CLINT node: without it OpenSBI finds no timer/IPI device and
# Linux crashes in riscv_timer_interrupt on the first tick. The kernel gets
# its own DTB from the ESP (installed by the Packer build).
#
# usage: prepare-base.sh -b BOOTLOADER.bin [OUTPUT.img]
set -euo pipefail

usage() { echo "usage: $0 -b BOOTLOADER.bin [OUTPUT.img]" >&2; exit 2; }
BOOTLOADER=
while getopts b: opt; do
    case $opt in
    b) BOOTLOADER=$(realpath -e -- "$OPTARG") ;;
    *) usage ;;
    esac
done
shift $((OPTIND - 1))
[ -n "$BOOTLOADER" ] && [ $# -le 1 ] || usage
OUT=${1:+$(realpath -m -- "$1")}

cd "$(dirname "$0")"
OUT=${OUT:-build/debian-13-d1-base.img}
DEBIAN_URL=https://cloud.debian.org/images/cloud/trixie/latest
DEBIAN_IMG=debian-13-generic-riscv64.raw
DL=build/dl
TMP=build/tmp

mkdir -p "$(dirname "$OUT")" "$DL" "$TMP"

# --- Debian image, verified against the published SHA512SUMS
curl -sSfL -o "$DL/SHA512SUMS" "$DEBIAN_URL/SHA512SUMS"
if ! (cd "$DL" && grep " $DEBIAN_IMG\$" SHA512SUMS | sha512sum -c --quiet 2>/dev/null); then
    echo "Downloading $DEBIAN_IMG"
    curl -sSfL -o "$DL/$DEBIAN_IMG" "$DEBIAN_URL/$DEBIAN_IMG"
    (cd "$DL" && grep " $DEBIAN_IMG\$" SHA512SUMS | sha512sum -c --quiet)
fi
SRC="$DL/$DEBIAN_IMG"

# Debian partition (by number): start size uuid type
src_part() {
    sfdisk -J "$SRC" | python3 -I -c '
import json, sys
for p in json.load(sys.stdin)["partitiontable"]["partitions"]:
    if p["node"].endswith(sys.argv[1]):
        print(p["start"], p["size"], p["uuid"], p["type"])' "$1"
}
read -r ROOT_START ROOT_SIZE ROOT_UUID ROOT_TYPE < <(src_part "$DEBIAN_IMG"1)
read -r ESP_START ESP_SIZE ESP_UUID ESP_TYPE < <(src_part "$DEBIAN_IMG"15)
LABEL_ID=$(sfdisk -J "$SRC" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["partitiontable"]["id"])')

# --- U-Boot SPL + FIT (loader1, sector 256)
python3 -I - "$BOOTLOADER" <<'EOF'
import sys
with open(sys.argv[1], "rb") as f:
    assert f.read(12)[4:] == b"eGON.BT0", "%s: no eGON SPL header" % sys.argv[1]
EOF
cp "$BOOTLOADER" "$TMP/loader1.bin"

# --- cloud-init seed (CIDATA)
cat > "$TMP/meta-data" <<EOF
instance-id: packer-d1
EOF
cat > "$TMP/user-data" <<'EOF'
#cloud-config
ssh_pwauth: true
users:
  - name: packer
    plain_text_passwd: packer
    lock_passwd: false
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
EOF
rm -f "$TMP/cidata.img"
mkfs.fat -C -n CIDATA "$TMP/cidata.img" 4096 >/dev/null
mcopy -i "$TMP/cidata.img" "$TMP/meta-data" "$TMP/user-data" files/user-data.sample ::

# --- New SD card image
LOADER1=256 LOADER1_SIZE=42752
ESP=43008
CIDATA=$((ESP + ESP_SIZE))
ROOT=$((CIDATA + 8192))
TOTAL=$((ROOT + ROOT_SIZE + 2048))   # room for the backup GPT
[ "$(stat -c %s "$TMP/loader1.bin")" -le $((LOADER1_SIZE * 512)) ] ||
    { echo "boot loader larger than loader1 ($((LOADER1_SIZE * 512)) bytes)" >&2; exit 1; }

echo "Building $OUT"
rm -f "$OUT.part"
truncate -s $((TOTAL * 512)) "$OUT.part"
sfdisk -q "$OUT.part" <<EOF
label: gpt
label-id: $LABEL_ID
first-lba: 34
unit: sectors

$OUT.part1 : start=$ROOT, size=$ROOT_SIZE, type=$ROOT_TYPE, uuid=$ROOT_UUID
$OUT.part12 : start=$CIDATA, size=8192, type=0FC63DAF-8483-4772-8E79-3D69D8477DE4, name="CIDATA"
$OUT.part13 : start=$LOADER1, size=$LOADER1_SIZE, type=B161E8AB-7D4B-4DB4-821C-4120A0554A35, name="loader1", attrs="RequiredPartition"
$OUT.part15 : start=$ESP, size=$ESP_SIZE, type=$ESP_TYPE, uuid=$ESP_UUID, name="ESP"
EOF

# Copy partition contents and boot loaders into place, keeping zeros sparse
python3 -I - "$OUT.part" "$SRC" "$TMP" \
    "$ESP_START" "$ESP" "$ESP_SIZE" "$ROOT_START" "$ROOT" "$ROOT_SIZE" \
    "$CIDATA" "$LOADER1" <<'EOF'
import sys
out_path, src, tmp = sys.argv[1:4]
(esp_start, esp, esp_size, root_start, root, root_size,
 cidata, loader1) = map(int, sys.argv[4:])
out = open(out_path, "r+b")

def put(path, src_sector, dst_sector, sectors=None):
    f = open(path, "rb")
    f.seek(src_sector * 512)
    out.seek(dst_sector * 512)
    left = sectors * 512 if sectors is not None else 1 << 62
    while left > 0:
        b = f.read(min(left, 8 << 20))
        if not b:
            break
        if b.count(0) == len(b):
            out.seek(len(b), 1)
        else:
            out.write(b)
        left -= len(b)

put(src, esp_start, esp, esp_size)
put(src, root_start, root, root_size)
put(tmp + "/cidata.img", 0, cidata)
put(tmp + "/loader1.bin", 0, loader1)
EOF
mv "$OUT.part" "$OUT"

sha256sum "$OUT" | sed 's| .*|  '"$(basename "$OUT")"'|' > "$OUT.sha256"
echo "Base image ready: $OUT"
