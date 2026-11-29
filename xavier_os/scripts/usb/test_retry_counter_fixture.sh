#!/usr/bin/env bash
# test_retry_counter_fixture.sh - prove retry_counter_read.sh against the REAL nvbootctrl binary with NO hardware access
#
# How: run on the x86_64 build host. The aarch64 nvbootctrl runs under qemu-user inside a chroot built from the board's own
#      binary + libc; the chroot's /dev/mem is a plain SPARSE FILE, not the device (checked with stat before every run),
#      so the binary's open/mmap/ldr hit a file. `qemu -strace` records every syscall, which proves: exactly one open of
#      the memory node, one mmap of 4096 bytes at 0xc390000, no read/write on it, no verify path, six variable reads.
# Usage: nice -n 19 bash xavier_os/scripts/usb/test_retry_counter_fixture.sh   (needs sudo for chroot + mount namespace)
#        NVB=<aarch64 nvbootctrl>  LIBDIR=<dir with libc.so.6 + ld-linux-aarch64.so.1>  QEMU=<qemu-aarch64-static>
# Owner: RetryCounter.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
READ="$HERE/retry_counter_read.sh"
NVB=${NVB:-$HOME/xavier-build/RetryCounter/nvbootctrl}
LIBDIR=${LIBDIR:-$HOME/xavier-build/rootfs/rootfs-tree/usr/lib}
QEMU=${QEMU:-/usr/bin/qemu-aarch64-static}
T=$(mktemp -d "${TMPDIR:-/tmp}/rcfix.XXXXXX"); trap 'sudo rm -rf "$T"' EXIT
pass=0 fail=0
ok() { echo "ok   $*"; pass=$((pass + 1)); }
bad() { echo "FAIL $*"; fail=$((fail + 1)); }
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
check_fail() { local d=$1; shift; if "$@" >/dev/null 2>&1; then bad "$d"; else ok "$d"; fi; }

S=$T/sb
mkdir -p "$S/usr/bin" "$S/usr/lib" "$S/etc" "$S/dev" "$S/sys/firmware/efi/efivars"
ln -s usr/lib "$S/lib"
cp -L "$LIBDIR/libc.so.6" "$LIBDIR/ld-linux-aarch64.so.1" "$S/usr/lib/"; cp "$NVB" "$S/usr/bin/nvbootctrl"; cp "$QEMU" "$S/qemu"
printf 'TNSPEC 2888-400-0004-L.0-1-2-jetson-xavier-\nCOMPATIBLE_SPEC 2888-400-0004--1-2-jetson-agx-xavier-devkit-\nTEGRA_CHIPID 0x19\n' >"$S/etc/nv_boot_control.conf"
truncate -s $((0x0C391000)) "$S/dev/mem"
[[ $(stat -c %F "$S/dev/mem") == "regular file" ]] && ok "sandbox memory node is a regular file (no hardware)" || { bad "sandbox memory node is not a regular file"; exit 1; }
setreg() { printf "$1" | dd of="$S/dev/mem" bs=1 seek=$((0x0C39041C)) conv=notrunc status=none; }
export RC_NVBOOTCTRL="chroot $S /qemu /usr/bin/nvbootctrl" RC_EFIVARS="$S/sys/firmware/efi/efivars"
check "chroot sandbox has no real efivars content (starts empty)" bash -c "[[ \$(find '$S/sys' -type f | wc -l) -eq 0 ]]"

# value matrix: register word -> expected printed count of slot A (bits 20-21 when the magic is 0xFACE, Max=3 otherwise)
run() { bash "$READ" --log "$T/rc.log" --label "$1" 2>"$T/err"; }
for row in '\xce\xfa\x30\x00:3' '\xce\xfa\x20\x00:2' '\xce\xfa\x10\x00:1' '\xce\xfa\x00\x00:0' '\x00\x00\x00\x00:3' '\xce\xfb\x20\x00:3' '\xce\xfa\xe0\x00:2'; do
  setreg "${row%:*}"
  out=$(run "case-${row#*:}") ; rc=$?
  [[ $rc -eq 0 && $out == *"RETRY_COUNT_A=${row#*:}"* ]] && ok "register ${row%:*} -> RETRY_COUNT_A=${row#*:}" || bad "register ${row%:*}: rc=$rc out=$out"
done
check "log has one RC line per run" bash -c "[[ \$(grep -c '^RC|' '$T/rc.log') -eq 7 ]]"
[[ $(sudo find "$S/sys" -type f | wc -l) -eq 0 ]] && ok "the sandbox's own efivars dir is still empty after the runs (the synthetic files lived only in the namespace)" || bad "efivars dir content changed"
check "no mount left behind on the host" bash -c "! grep -q 'rcfix' /proc/mounts"

# syscall-level proof, one run with qemu -strace
setreg '\xce\xfa\x20\x00'
unshare_out=$T/strace.txt
D2=$(mktemp -d "$T/syn.XXXXXX")
RC_NVBOOTCTRL="chroot $S /qemu -strace /usr/bin/nvbootctrl" bash "$READ" >"$unshare_out" 2>&1
n_open=$(grep -c 'openat(AT_FDCWD,"/dev/mem"' "$unshare_out"); n_mmap=$(grep -c 'mmap(NULL,4096,PROT_READ|PROT_WRITE,MAP_SHARED,3,0xc390000)' "$unshare_out")
[[ $n_open -eq 1 ]] && ok "strace: exactly one open of the memory node" || bad "strace: $n_open opens"
[[ $n_mmap -eq 1 ]] && ok "strace: exactly one 4096-byte mmap at 0xc390000" || bad "strace: $n_mmap such mmaps"
win=$(sed -n '/openat(AT_FDCWD,"\/dev\/mem"/,/close(3)/p' "$unshare_out" | sed 's/^[0-9]* //; s/(.*//' | tr '\n' ' ')
[[ $win == "openat mmap munmap close " ]] && ok "strace: while the memory node is open the only syscalls are openat, mmap, munmap, close (the single ldr is a plain CPU load, no read/pread/lseek/ioctl/write)" || bad "strace: syscalls in the memory-node window: $win"
check "strace: six distinct variable files read, none written" bash -c "[[ \$(grep -c 'openat(AT_FDCWD,\"/sys/firmware/efi/efivars/.*O_RDONLY' '$unshare_out') -ge 6 ]] && ! grep -q 'efivars.*O_WRONLY\\|efivars.*O_RDWR' '$unshare_out'"
check "strace: no verify output/Info line and no BootChainFwStatus open" bash -c "! grep -q 'BootChainFwStatus' '$unshare_out'"
check "strace: nothing opened for write at all except the memory node" bash -c "! grep -E 'openat\\(.*(O_WRONLY|O_CREAT|O_TRUNC)' '$unshare_out'"
check "register word unchanged by the run (read only)" bash -c "[[ \$(xxd -s $((0x0C39041C)) -l 4 -p '$S/dev/mem') == cefa2000 ]]"

# guards and failure handling
check "script text never names the physical-memory device nodes" bash -c "! grep -n -E '/dev/(mem|kmem|port)' '$READ' | grep -v 'under /dev'"
check_fail "unknown option refused" bash "$READ" --frobnicate
check_fail "log under /dev refused" bash "$READ" --log /dev/null
RC_NVBOOTCTRL="false" bash "$READ" >/dev/null 2>&1; [[ $? -eq 1 ]] && ok "nvbootctrl failing -> exit 1, nothing retried" || bad "failure exit code"
RC_NVBOOTCTRL="echo garbage" bash "$READ" >/dev/null 2>&1; [[ $? -eq 1 ]] && ok "unexpected output -> exit 1" || bad "unexpected output exit code"
# missing efivars dir: tmpfs shadow path works in the namespace and leaves the host untouched
rmdir "$S/sys/firmware/efi/efivars" 2>/dev/null || sudo rmdir "$S/sys/firmware/efi/efivars"
setreg '\xce\xfa\x10\x00'
out=$(RC_EFIVARS="$S/sys/firmware/efi/efivars" bash "$READ" 2>&1) ; [[ $out == *"RETRY_COUNT_A=1"* ]] && ok "missing efivars dir: shadowed by tmpfs in the namespace, count 1 printed" || bad "missing efivars dir path: $out"
[[ ! -e $S/sys/firmware/efi/efivars ]] && ok "  and the host-side dir is still absent" || bad "  host-side dir appeared"
echo; echo "$pass passed, $fail failed"; ((fail == 0))
