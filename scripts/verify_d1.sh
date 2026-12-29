#!/bin/bash
# Boot an SD card image on the QEMU allwinner-d1 machine exactly as the board
# would boot it: SD card only, no -kernel/-dtb, so everything (boot loader,
# DTB, kernel) must come from the image. The emulated boot ROM runs the
# image's U-Boot SPL, which initialises DRAM and loads OpenSBI and U-Boot.
# The image itself is not modified; the guest writes to a throwaway qcow2
# overlay.
#
# usage: verify_d1.sh [IMAGE]
#   EXPECT_KERNEL  kernel release that must boot (default: taken from the
#                  linux-image-<release>_*.deb in the current directory)
#   EXPECT_MODEL   DT model the kernel must report (default Allwinner D1 Nezha)
#   TIMEOUT        seconds to wait for the login prompt and SSH (default 3600)
#   MEMORY         guest RAM in MiB (default 1024, as on the Nezha)
set -uo pipefail

# Default the expected kernel release from the kernel package in the directory
# the script is run from (package name is linux-image-<release>)
if [ -z "${EXPECT_KERNEL:-}" ]; then
    debs=()
    for deb in linux-image-*_*.deb; do
        [ -f "$deb" ] && [[ "$deb" != linux-image-*-dbg_* ]] && debs+=("$deb")
    done
    case ${#debs[@]} in
        0) echo "no linux-image-*.deb in $PWD; set EXPECT_KERNEL" >&2; exit 2 ;;
        1) ;;
        *) echo "several kernel packages in $PWD (${debs[*]}); set EXPECT_KERNEL" >&2; exit 2 ;;
    esac
    EXPECT_KERNEL=${debs[0]%%_*}
    EXPECT_KERNEL=${EXPECT_KERNEL#linux-image-}
fi

cd "$(dirname "$0")"
IMAGE=${1:-output-debian-d1/debian-13-d1.img}
EXPECT_MODEL=${EXPECT_MODEL:-Allwinner D1 Nezha}
TIMEOUT=${TIMEOUT:-3600}
MEMORY=${MEMORY:-1024}
QEMU=${QEMU:-/work/devicetree_extraction/qemu/build/qemu-system-riscv64}

WORK=$(pwd)
LOG=$WORK/serial.log
OVERLAY=$WORK/overlay.qcow2
SSH_PORT=${SSH_PORT:-$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')}

[ -f "$IMAGE" ] || { echo "no such image: $IMAGE" >&2; exit 2; }
mkdir -p "$WORK"
rm -f "$LOG" "$OVERLAY"
FMT=$(qemu-img info --output=json "$IMAGE" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["format"])')
qemu-img create -q -f qcow2 -b "$(realpath "$IMAGE")" -F "$FMT" "$OVERLAY"

# Size of the kernel DTB on the ESP; U-Boot prints it when loading the file
DTB_SIZE=
if [ "$FMT" = raw ]; then
    ESP=$(sfdisk -J "$IMAGE" | python3 -I -c '
import json, sys
for p in json.load(sys.stdin)["partitiontable"]["partitions"]:
    if p["type"] == "C12A7328-F81F-11D2-BA4B-00A0C93EC93B": print(p["start"])')
    DTB_SIZE=$(mtype -i "$IMAGE@@$((ESP * 512))" ::/dtb/allwinner/sun20i-d1-nezha.dtb 2>/dev/null | wc -c)
    [ "$DTB_SIZE" -gt 0 ] || DTB_SIZE=
fi

"$QEMU" -M allwinner-d1 -m "$MEMORY" \
    -display none -monitor none -serial "file:$LOG" \
    -drive "if=sd,format=qcow2,file=$OVERLAY" \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
    -net nic,netdev=net0 &
QEMU_PID=$!
trap 'kill $QEMU_PID 2>/dev/null; wait $QEMU_PID 2>/dev/null' EXIT

echo "Booting $IMAGE (serial log: $LOG, ssh: 127.0.0.1:$SSH_PORT)"

# getty can print the login prompt while cloud-init is still writing to the
# console, so the prompt need not end its line
LOGIN='(^|[^[:space:]]+ )login: '

# Fatal patterns end the wait early
FATAL='Kernel panic|Unable to mount root|ALERT! .* does not exist|Illegal instruction|EFI LOAD FAILED|SCRIPT FAILED|Synchronous Exception'

deadline=$((SECONDS + TIMEOUT))
result=timeout
while [ $SECONDS -lt $deadline ]; do
    if ! kill -0 $QEMU_PID 2>/dev/null; then result=qemu-exited; break; fi
    if grep -aqE "$FATAL" "$LOG" 2>/dev/null; then result=fatal; break; fi
    if grep -aqE "$LOGIN" "$LOG" 2>/dev/null; then result=login; break; fi
    sleep 5
done

check() {  # description, extended regex that must appear in the log
    if grep -aqE "$2" "$LOG"; then
        printf '  PASS  %s\n' "$1"
    else
        printf '  FAIL  %s\n' "$1"; failed=1
    fi
}

failed=0
echo "Boot result: $result after ${SECONDS}s"
check "Boot ROM ran the U-Boot SPL"             'U-Boot SPL 20[0-9]{2}'
check "SPL started OpenSBI"                     'OpenSBI v[0-9]'
check "U-Boot started"                          'U-Boot 20[0-9]{2}'
if [ -n "$DTB_SIZE" ]; then
    check "U-Boot loaded the ESP DTB ($DTB_SIZE bytes)" "^$DTB_SIZE bytes read"
else
    printf '  SKIP  no /dtb/allwinner/sun20i-d1-nezha.dtb on the ESP\n'
fi
KREL=$(printf '%s' "$EXPECT_KERNEL" | sed 's/[.+]/\\&/g')
check "GRUB loaded kernel $EXPECT_KERNEL"       "Loading Linux $KREL "
check "Kernel $EXPECT_KERNEL booted"            "Linux version $KREL "
check "Kernel DT model is '$EXPECT_MODEL'"      "Machine model: $EXPECT_MODEL"
check "Root filesystem mounted"                 'EXT4-fs \(mmcblk0p1\): mounted'
check "Reached login prompt"                    "$LOGIN"

if [ "$result" = login ]; then
    # sshd starts only after cloud-init has generated the host keys, which can
    # be well after the login prompt; keep probing until the deadline.
    # Read just the banner line: sshd then waits for the client with the
    # connection open, so reading a fixed size would block, and GNU head
    # loses the short banner when timeout kills it.
    banner=
    while [ $SECONDS -lt $deadline ] && kill -0 $QEMU_PID 2>/dev/null; do
        banner=$(timeout 60 bash -c "exec 3<>/dev/tcp/127.0.0.1/$SSH_PORT; IFS= read -r line <&3; printf '%s' \"\$line\"" 2>/dev/null | tr -d '\r')
        [[ "$banner" == SSH-2.0-* ]] && break
        sleep 5
    done
    if [[ "$banner" == SSH-2.0-* ]]; then
        printf '  PASS  SSH reachable over the emulated EMAC (%s)\n' "$banner"
    else
        printf '  FAIL  SSH not reachable over the emulated EMAC (gave up after %ss, last reply: "%s")\n' "$SECONDS" "$banner"; failed=1
    fi
fi

if [ "$result" != login ] || [ $failed -ne 0 ]; then
    echo "--- last 40 lines of $LOG"
    tail -n 40 "$LOG" | tr -d '\r'
    echo "VERIFY FAILED"
    exit 1
fi
echo "VERIFY PASSED"
