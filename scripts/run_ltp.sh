#!/bin/bash
# Run Linux Test Project suites on an SD card image, booted on the QEMU
# allwinner-d1 machine as verify_d1.sh boots it, and copy the results back.
#
# LTP is cross-compiled on the host (an emulated single C906 would take days
# to build it), linked statically so it does not depend on the guest's glibc,
# and cached as build/ltp/ltp-<version>-riscv64.tar.gz next to this script.
# The image itself is not modified: the guest writes to a throwaway qcow2
# overlay, whose CIDATA partition gets a fresh cloud-init NoCloud seed with
# a sudo user and a one-off SSH key (the built image has no login user). LTP
# is copied in over SSH and run with kirk in the background, so a dropped
# SSH connection does not abort the run. Its output goes to a sparse 10G
# ext4 disk image on the guest's USB host port, deleted once the results are
# copied back, kept (and mountable on the host) if that fails.
#
# usage: run_ltp.sh [-i IMAGE] [-o DIR] [-s N/TOTAL] SUITE...
#        run_ltp.sh -b
#        run_ltp.sh -h|--help
set -uo pipefail

usage() { echo "usage: $0 [-i IMAGE] [-o DIR] [-s N/TOTAL] SUITE...  (or -b, -h)" >&2; exit 2; }

help() {
    cat <<EOF
usage: $0 [-i IMAGE] [-o DIR] [-s N/TOTAL] SUITE...
       $0 -b
       $0 -h|--help

Boot IMAGE on the QEMU allwinner-d1 machine, run the given LTP suites (runtest
files, e.g. syscalls, math, fs, mm) with kirk and copy the results to DIR.

options:
  -i IMAGE  raw SD card image (default: output-debian-d1/debian-13-d1.img)
  -o DIR    results directory on the host (default: ltp-results/<suites>-<time>)
  -s N/TOTAL
            run only shard N (1..TOTAL) of each suite: every TOTAL-th test,
            starting with the N-th
  -b        only build (or reuse) the LTP package, do not boot
  -h        show this help and exit

environment:
  LTP_VERSION    LTP release to build (default 20260930)
  LTP_PACKAGE    prebuilt tarball of /opt/ltp for riscv64, used instead of
                 building one
  CROSS_COMPILE  cross toolchain prefix (default riscv64-linux-gnu-)
  SUITE_TIMEOUT  kirk timeout per suite (default 24h)
  EXEC_TIMEOUT   kirk timeout per test (default 1h)
  BOOT_TIMEOUT   seconds to wait for SSH after starting QEMU (default 3600)
  MEMORY         guest RAM in MiB (default 1024, as on the Nezha)
  QEMU           qemu-system-riscv64 with the allwinner-d1 machine
  SSH_PORT       host port forwarded to the guest's SSH (default: a free one)

DIR receives results.json (kirk's JSON report), kirk.log (its console output),
kirk/ (its per-session logs), exit_code (kirk's) and serial.log (the guest
console). DIR/ltp-disk.img, the guest's results disk (ext4, label
ltp-results), is left there if the results could not be copied out of the
guest. Exits 0 if no test failed or broke, 1 if some did, 2 if the run
itself could not be completed.
EOF
    exit 0
}
for arg; do
    case $arg in -h|--help) help ;; esac
done

IMAGE=output-debian-d1/debian-13-d1.img
RESULTS=
SHARD=
BUILD_ONLY=0
while getopts i:o:s:bh opt; do
    case $opt in
    i) IMAGE=$OPTARG ;;
    o) RESULTS=$OPTARG ;;
    s) SHARD=$OPTARG ;;
    b) BUILD_ONLY=1 ;;
    h) help ;;
    *) usage ;;
    esac
done
shift $((OPTIND - 1))
SUITES=("$@")
[ $BUILD_ONLY = 1 ] || [ ${#SUITES[@]} -gt 0 ] || usage
for suite in "${SUITES[@]}"; do
    [[ $suite =~ ^[A-Za-z0-9_.+-]+$ ]] || { echo "bad suite name: $suite" >&2; exit 2; }
done

if [ -n "$SHARD" ]; then
    [[ $SHARD =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] &&
        [ "${BASH_REMATCH[1]}" -le "${BASH_REMATCH[2]}" ] ||
        { echo "bad shard: $SHARD (want N/TOTAL, 1 <= N <= TOTAL)" >&2; exit 2; }
    SHARD_N=${BASH_REMATCH[1]}
    SHARD_TOTAL=${BASH_REMATCH[2]}
fi

# Paths given relative to the caller's directory
IMAGE=$(realpath -m -- "$IMAGE")
if [ -z "$RESULTS" ]; then
    RESULTS=ltp-results/$(IFS=+; echo "${SUITES[*]}")-$(date +%Y%m%d-%H%M%S)
fi
RESULTS=$(realpath -m -- "$RESULTS")
[ -n "${LTP_PACKAGE:-}" ] && LTP_PACKAGE=$(realpath -e -- "$LTP_PACKAGE")

cd "$(dirname "$0")"
LTP_VERSION=${LTP_VERSION:-20260930}
CROSS_COMPILE=${CROSS_COMPILE:-riscv64-linux-gnu-}
SUITE_TIMEOUT=${SUITE_TIMEOUT:-24h}
EXEC_TIMEOUT=${EXEC_TIMEOUT:-1h}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-3600}
MEMORY=${MEMORY:-1024}
QEMU=${QEMU:-/opt/qemu/bin/qemu-system-riscv64}

WORK=$(pwd)/build/ltp-run
LOG=$WORK/serial.log
OVERLAY=$WORK/overlay.qcow2
KEY=$WORK/id_ed25519
GUEST_DIR=/var/tmp/ltp     # results directory in the guest, on DISK
DISK_SIZE=10G

# kirk time ("30s", "4m", "5h", "2d" or seconds) in seconds
seconds() {
    [[ $1 =~ ^([0-9]+)([smhd]?)$ ]] || { echo "bad time: $1" >&2; exit 2; }
    case ${BASH_REMATCH[2]} in
        ''|s) echo "${BASH_REMATCH[1]}" ;;
        m) echo $((BASH_REMATCH[1] * 60)) ;;
        h) echo $((BASH_REMATCH[1] * 3600)) ;;
        d) echo $((BASH_REMATCH[1] * 86400)) ;;
    esac
}
SUITE_SECONDS=$(seconds "$SUITE_TIMEOUT") || exit 2
seconds "$EXEC_TIMEOUT" >/dev/null || exit 2

# --- LTP package: /opt/ltp, statically cross-compiled
build_ltp() {
    local dl=build/dl src=build/ltp/src stage=build/ltp/stage
    local tarball=ltp-full-$LTP_VERSION.tar.xz
    local url=https://github.com/linux-test-project/ltp/releases/download/$LTP_VERSION/$tarball
    command -v "${CROSS_COMPILE}gcc" >/dev/null ||
        { echo "no ${CROSS_COMPILE}gcc; install a riscv64 cross toolchain or set LTP_PACKAGE" >&2; return 1; }
    mkdir -p "$dl" build/ltp
    curl -sSfL -o "$dl/$tarball.sha256" "$url.sha256" || return 1
    if ! (cd "$dl" && sha256sum -c --quiet "$tarball.sha256" 2>/dev/null); then
        echo "Downloading $tarball"
        curl -sSfL -o "$dl/$tarball" "$url" &&
            (cd "$dl" && sha256sum -c --quiet "$tarball.sha256") || return 1
    fi
    echo "Cross-compiling LTP $LTP_VERSION (log: build/ltp/build.log)"
    rm -rf "$src" "$stage"
    mkdir -p "$src"
    tar -xJf "$dl/$tarball" -C "$src" --strip-components=1 || return 1
    (
        cd "$src" &&
        ./configure --host="${CROSS_COMPILE%-}" --prefix=/opt/ltp \
            CC="${CROSS_COMPILE}gcc" AR="${CROSS_COMPILE}ar" \
            STRIP="${CROSS_COMPILE}strip" RANLIB="${CROSS_COMPILE}ranlib" \
            LDFLAGS=-static &&
        make -j"$(nproc)" &&
        make install DESTDIR="$(realpath -m ../stage)"
    ) > build/ltp/build.log 2>&1 ||
        { echo "LTP build failed; last lines of build/ltp/build.log:" >&2
          tail -n 20 build/ltp/build.log >&2; return 1; }
    tar -czf "$LTP_PACKAGE.part" -C "$stage" opt/ltp &&
        mv "$LTP_PACKAGE.part" "$LTP_PACKAGE" &&
        rm -rf "$src" "$stage"
}

if [ -z "${LTP_PACKAGE:-}" ]; then
    LTP_PACKAGE=$(pwd)/build/ltp/ltp-$LTP_VERSION-riscv64.tar.gz
    [ -f "$LTP_PACKAGE" ] || build_ltp || exit 2
fi
echo "LTP package: $LTP_PACKAGE"
[ $BUILD_ONLY = 1 ] && exit 0

# Fail before the long boot if a suite does not exist
runtests=$(tar -tzf "$LTP_PACKAGE" | sed -n 's|^\(\./\)\?opt/ltp/runtest/||p')
for suite in "${SUITES[@]}"; do
    grep -qxF "$suite" <<<"$runtests" ||
        { echo "no LTP suite '$suite' (runtest/$suite) in $LTP_PACKAGE" >&2; exit 2; }
done

# --- Overlay with a fresh NoCloud seed on its CIDATA partition
[ -f "$IMAGE" ] || { echo "no such image: $IMAGE" >&2; exit 2; }
FMT=$(qemu-img info --output=json "$IMAGE" | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["format"])')
[ "$FMT" = raw ] || { echo "$IMAGE: $FMT image, need raw (to find CIDATA)" >&2; exit 2; }
read -r CIDATA_START CIDATA_SIZE < <(sfdisk -J "$IMAGE" | python3 -I -c '
import json, sys
for p in json.load(sys.stdin)["partitiontable"]["partitions"]:
    if p.get("name") == "CIDATA": print(p["start"], p["size"])')
[ -n "${CIDATA_SIZE:-}" ] || { echo "$IMAGE has no CIDATA partition" >&2; exit 2; }

rm -rf "$WORK"
mkdir -p "$WORK" "$RESULTS"

# This shard's part of each runtest file, replacing the full one in the guest.
# Round-robin, as neighbouring tests (variants of one syscall) take similar time
if [ -n "$SHARD" ]; then
    mkdir "$WORK/runtest"
    for suite in "${SUITES[@]}"; do
        tar -xzOf "$LTP_PACKAGE" --wildcards "*opt/ltp/runtest/$suite" |
            awk -v n="$SHARD_N" -v total="$SHARD_TOTAL" \
                '!/^[[:space:]]*(#|$)/ && i++ % total == n - 1' > "$WORK/runtest/$suite" ||
            { echo "cannot shard suite $suite" >&2; exit 2; }
        [ -s "$WORK/runtest/$suite" ] ||
            { echo "shard $SHARD of suite $suite has no tests" >&2; exit 2; }
        echo "Shard $SHARD of $suite: $(wc -l < "$WORK/runtest/$suite") tests"
    done
fi

ssh-keygen -q -t ed25519 -N '' -C ltp-run -f "$KEY"
cat > "$WORK/meta-data" <<EOF
instance-id: ltp-$(date +%s)
EOF
cat > "$WORK/user-data" <<EOF
#cloud-config
users:
  - name: ltp
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$KEY.pub")
EOF
mkfs.fat -C -n CIDATA "$WORK/cidata.img" $((CIDATA_SIZE / 2)) >/dev/null &&
    mcopy -i "$WORK/cidata.img" "$WORK/meta-data" "$WORK/user-data" :: || exit 2

qemu-img create -q -f qcow2 -b "$IMAGE" -F raw "$OVERLAY" &&
    qemu-io -f qcow2 -c "write -q -s $WORK/cidata.img $((CIDATA_START * 512)) $((CIDATA_SIZE * 512))" \
        "$OVERLAY" || exit 2

# --- Boot
# Results disk, outside WORK, so a kept disk survives the next run
DISK=$RESULTS/ltp-disk.img
rm -f "$DISK"
truncate -s "$DISK_SIZE" "$DISK" && mkfs.ext4 -q -F -L ltp-results "$DISK" || exit 2
KEEP_DISK=0

SSH_PORT=${SSH_PORT:-$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')}
"$QEMU" -M allwinner-d1 -m "$MEMORY" \
    -display none -monitor none -serial "file:$LOG" \
    -drive "if=sd,format=qcow2,file=$OVERLAY" \
    -drive "if=none,id=ltpdisk,format=raw,file=$DISK" \
    -device usb-storage,bus=usb-bus.2,drive=ltpdisk \
    -netdev "user,id=net0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" \
    -net nic,netdev=net0 &
QEMU_PID=$!
trap 'kill $QEMU_PID 2>/dev/null; wait $QEMU_PID 2>/dev/null; cp -f "$LOG" "$RESULTS/" 2>/dev/null
      if [ $KEEP_DISK = 1 ]; then echo "Guest results disk kept: $DISK" >&2; else rm -f "$DISK"; fi' EXIT

echo "Booting $IMAGE (serial log: $LOG, ssh: 127.0.0.1:$SSH_PORT)"

SSH_OPTS=(-i "$KEY" -p "$SSH_PORT" -o BatchMode=yes -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=60
          -o ServerAliveInterval=30 -o ServerAliveCountMax=10)
guest() { ssh "${SSH_OPTS[@]}" ltp@127.0.0.1 "$@"; }

die() {  # message; shows the end of the guest console
    echo "$1" >&2
    echo "--- last 40 lines of $LOG" >&2
    tail -n 40 "$LOG" | tr -d '\r' >&2
    echo "LTP RUN FAILED" >&2
    exit 2
}

# Fatal patterns end the wait early
FATAL='Kernel panic|Unable to mount root|ALERT! .* does not exist|EFI LOAD FAILED|SCRIPT FAILED|Synchronous Exception'

# Up once cloud-init has created the user: the login prompt comes earlier
deadline=$((SECONDS + BOOT_TIMEOUT))
until guest true 2>/dev/null; do
    kill -0 $QEMU_PID 2>/dev/null || die "QEMU exited during boot"
    grep -aqE "$FATAL" "$LOG" 2>/dev/null && die "Boot failed"
    [ $SECONDS -lt $deadline ] || die "No SSH login after ${BOOT_TIMEOUT}s"
    sleep 10
done
echo "Guest up after ${SECONDS}s: $(guest uname -a)"


# USB (EHCI1) behind a PHY driver module, so it may show up after SSH does
echo "Mounting the results disk on $GUEST_DIR"
guest "for i in \$(seq 60); do [ -e /dev/disk/by-label/ltp-results ] && break; sleep 2; done
       sudo mkdir -p $GUEST_DIR && sudo mount LABEL=ltp-results $GUEST_DIR" ||
    die "Mounting the results disk failed"

# --- Install and run LTP
echo "Copying LTP into the guest"
guest "sudo tar -xzf - -C /$GUEST_DIR" < "$LTP_PACKAGE" || die "Copying LTP failed"
guest "sudo ln -s /$GUEST_DIR/opt/ltp /opt/ltp"
if [ -n "$SHARD" ]; then
    for suite in "${SUITES[@]}"; do
        guest "sudo tee /opt/ltp/runtest/$suite >/dev/null" < "$WORK/runtest/$suite" ||
            die "Copying the $suite shard failed"
    done
fi

# Workaround for clock_settime03 test hangs. It seems timesyncd interrupts test's behaviour leading to a timeout.
guest "timedatectl timesync-status; sudo journalctl -u systemd-timesyncd --no-pager | tail -20"

# kirk needs python3 (the cloud image has it, for cloud-init). Detached, so
# it survives the SSH session; exit_code marks the end of the run.
echo "Running LTP suites: ${SUITES[*]}${SHARD:+, shard $SHARD} (per suite ${SUITE_TIMEOUT}, per test ${EXEC_TIMEOUT})"
guest "sudo mkdir -p $GUEST_DIR/kirk &&
       sudo setsid sh -c 'cd /opt/ltp && LTPROOT=/opt/ltp ./kirk --no-colors \
           --tmp-dir $GUEST_DIR/kirk --json-report $GUEST_DIR/results.json \
           --suite-timeout $SUITE_TIMEOUT --exec-timeout $EXEC_TIMEOUT \
           --run-suite ${SUITES[*]} > $GUEST_DIR/kirk.log 2>&1;
           echo \$? > $GUEST_DIR/exit_code' \
       > /dev/null 2>&1 < /dev/null &" || die "Starting kirk failed"
KEEP_DISK=1

# The suite timeouts bound the run; allow an hour for kirk's own overhead
deadline=$((SECONDS + ${#SUITES[@]} * SUITE_SECONDS + 3600))
result=timeout
while [ $SECONDS -lt $deadline ]; do
    if ! kill -0 $QEMU_PID 2>/dev/null; then result=qemu-exited; break; fi
    if grep -aqE 'Kernel panic' "$LOG" 2>/dev/null; then result=kernel-panic; break; fi
    if guest "test -f $GUEST_DIR/exit_code" 2>/dev/null; then result=done; break; fi
    sleep 60
done
echo "LTP run result: $result after ${SECONDS}s"

# --- Results (partial ones too, if the guest is still reachable); the disk
# goes once they are out, else stays for mounting on the host
if [ "$result" != qemu-exited ] && [ "$result" != kernel-panic ]; then
    if guest "sudo tar -czf - -C $GUEST_DIR --exclude=./lost+found --exclude=./opt ." | tar -xzf - -C "$RESULTS"; then
        KEEP_DISK=0
    else
        echo "Copying results from the guest failed" >&2
    fi
fi
cp -f "$LOG" "$RESULTS/"
echo "Results in $RESULTS"

[ "$result" = done ] && [ -f "$RESULTS/results.json" ] ||
    die "LTP run did not complete ($result)"

python3 -I - "$RESULTS/results.json" <<'EOF'
import json, sys
report = json.load(open(sys.argv[1]))
stats = report["stats"]
env = report.get("environment", {})
print("Kernel %s on %s" % (env.get("kernel", "?"), env.get("arch", "?")))
print("Tests: %d   passed %d  failed %d  broken %d  skipped %d  warnings %d" % (
    len(report["results"]), stats["passed"], stats["failed"], stats["broken"],
    stats["skipped"], stats["warnings"]))
bad = [r for r in report["results"] if r["status"] in ("fail", "brok")]
for r in bad:
    print("  %-4s  %s" % (r["status"].upper(), r["test_fqn"]))
sys.exit(1 if bad else 0)
EOF
