#!/usr/bin/env bash
# test-gpu-cap.sh - fixture test of xavier-gpu-cap (report 24): a plain directory stands in for /sys/class/devfreq/17000000.gpu, a temp dir for /etc.
# No root, no board, no systemd needed (POSIX sh script under test; run it with bash/dash/busybox). Prints PASS/FAIL per check, exit 1 on any FAIL.
#   test-gpu-cap.sh [--dry-run]     (--dry-run: only print what would be tested, run nothing)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
pkg=$(cd "$here/../xavier-userland-select" && pwd)
cap=$pkg/xavier-gpu-cap
[[ ${1:-} != --dry-run ]] || { echo "would test $cap, $pkg/xavier-gpu-cap.service, $pkg/62-xavier-gpu-cap.rules, $pkg/gpu-cap.conf, $pkg/PKGBUILD pins"; exit 0; }

t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
PASS=0 FAIL=0 RC=0
ok() { PASS=$((PASS + 1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
chk() { local name=$1; shift; if "$@"; then ok "$name"; else bad "$name"; fi; }

mkdev() { # fresh fake devfreq node with the OOT nvgpu defaults (E3b snapshots)
  rm -rf "$t/dev"; mkdir -p "$t/dev"
  echo 114750000 >"$t/dev/min_freq"; echo 1377000000 >"$t/dev/max_freq"; echo 1377000000 >"$t/dev/cur_freq"
  echo nvhost_podgov >"$t/dev/governor"
  echo "114750000 216750000 318750000 420750000 522750000 624750000 675750000 828750000 905250000 1032750000 1198500000 1236750000 1338750000 1377000000" >"$t/dev/available_frequencies"
}
# run the script under test; exit status in $RC (never aborts the test), stderr in $t/err, stdout in $t/out
run() { RC=0; XAVIER_ETC=$t/etc XAVIER_DEVFREQ=$t/dev XAVIER_UNAME_R=${KREL:-6.18.63-xavier1-gpu} sh "$cap" "$@" >"$t/out" 2>"$t/err" || RC=$?; }
min() { cat "$t/dev/min_freq"; }
max() { cat "$t/dev/max_freq"; }
state() { echo "$RC:$(max):$(min)"; }
mkdir -p "$t/etc/xavier"
cp "$pkg/userland.conf" "$t/etc/xavier/userland.conf"
conf_default() { cp "$pkg/gpu-cap.conf" "$t/etc/xavier/gpu-cap.conf"; }
conf_default

echo "== 1. defaults on a *-gpu kernel"
mkdev
chk "packaged gpu-cap.conf = MODE_15W_DESKTOP (min 318750000, max 675750000)" grep -qE '^GPU_MIN_HZ=318750000$' "$pkg/gpu-cap.conf"
chk "packaged max is a step of the OOT available_frequencies" grep -qw 675750000 "$t/dev/available_frequencies"
run apply
chk "apply exits 0, max 675750000, min 318750000" test "$(state)" = 0:675750000:318750000
chk "apply logs the transition" grep -q "max_freq 1377000000 -> 675750000" "$t/err"
run status
chk "status exits 0 when capped" test $RC -eq 0
chk "status says in effect" grep -q "cap *: in effect" "$t/out"

echo "== 2. idempotent"
run apply
chk "second apply exits 0 and keeps the values" test "$(state)" = 0:675750000:318750000
chk "second apply says already capped" grep -q "already capped" "$t/err"

echo "== 3. status when not capped"
mkdev
run status
chk "status exits 1 and says NOT in effect" bash -c "[ $RC -eq 1 ] && grep -q 'NOT in effect' '$t/out'"
chk "status changed nothing" test "$(max):$(min)" = 1377000000:114750000

echo "== 4. dry-run changes nothing"
run apply --dry-run
chk "dry-run exits 0, range untouched" test "$(state)" = 0:1377000000:114750000
chk "dry-run printed the plan" grep -q -- "-> 675750000" "$t/err"

echo "== 5. other kernels are untouched"
KREL=5.10.216-tegra run apply
chk "stock kernel: exit 0, range unchanged" test "$(state)" = 0:1377000000:114750000
chk "stock kernel: says nothing to do" grep -q "nothing to do" "$t/err"
KREL=6.18.63-xavier1 run apply
chk "display kernel (-xavier1, L1/L2): range unchanged" test "$(state)" = 0:1377000000:114750000

echo "== 6. GPU_CAP=no"
printf 'GPU_CAP=no\n' >"$t/etc/xavier/gpu-cap.conf"
run apply
chk "GPU_CAP=no: exit 0, range unchanged" test "$(state)" = 0:1377000000:114750000
conf_default

echo "== 7. devfreq node missing (nvgpu not registered yet)"
rm -rf "$t/dev"
run apply
chk "absent node: exit 0 (never fail the boot) and explains" bash -c "[ $RC -eq 0 ] && grep -q 'does not exist yet' '$t/err'"
run status
chk "absent node: status exit 1" test $RC -eq 1
mkdev

echo "== 8. config overrides and sanity"
printf 'GPU_MIN_HZ=216750000\nGPU_MAX_HZ=828750000\n' >"$t/etc/xavier/gpu-cap.conf"
run apply
chk "override applied" test "$(state)" = 0:828750000:216750000
printf 'GPU_MIN_HZ=900000000\nGPU_MAX_HZ=800000000\n' >"$t/etc/xavier/gpu-cap.conf"
mkdev; run apply
chk "min > max refused, nothing written" test "$(state)" = 0:1377000000:114750000
printf 'GPU_MIN_HZ=fast\nGPU_MAX_HZ=670MHz\n' >"$t/etc/xavier/gpu-cap.conf"
run apply
chk "non-numeric refused, nothing written" test "$(state)" = 0:1377000000:114750000
conf_default

echo "== 9. write failure is reported (exit 1)"
if [[ $(id -u) -ne 0 ]]; then
  mkdev; chmod 0444 "$t/dev/max_freq"
  run apply
  chk "unwritable max_freq: exit 1 and message" bash -c "[ $RC -eq 1 ] && grep -q 'cannot write' '$t/err'"
  chmod 0644 "$t/dev/max_freq"
else
  echo "SKIP running as root (file modes do not stop writes)"
fi

echo "== 10. read-back mismatch (the driver does not take the value) is reported"
mkdev; rm -f "$t/dev/max_freq"; ln -s /dev/null "$t/dev/max_freq"
run apply
chk "value not accepted: exit 1 and message" bash -c "[ $RC -eq 1 ] && grep -q 'read back' '$t/err'"

echo "== 11. shipped unit, rule, package"
chk "service runs xavier-gpu-cap apply" grep -qx 'ExecStart=/usr/bin/xavier-gpu-cap apply' "$pkg/xavier-gpu-cap.service"
chk "service is a oneshot restricted to *-gpu kernels" bash -c "grep -qxF 'Type=oneshot' '$pkg/xavier-gpu-cap.service' && grep -qxF 'ConditionKernelVersion=*-gpu' '$pkg/xavier-gpu-cap.service'"
chk "rule fires on the devfreq add of 17000000.gpu" grep -qF 'SUBSYSTEM=="devfreq", KERNEL=="17000000.gpu", ACTION=="add", TAG+="systemd", ENV{SYSTEMD_WANTS}+="xavier-gpu-cap.service"' "$pkg/62-xavier-gpu-cap.rules"
chk "PKGBUILD installs script, unit, rule, conf" bash -c "grep -q 'usr/bin/xavier-gpu-cap' '$pkg/PKGBUILD' && grep -q 'system/xavier-gpu-cap.service' '$pkg/PKGBUILD' && grep -q 'rules.d/62-xavier-gpu-cap.rules' '$pkg/PKGBUILD' && grep -q 'etc/xavier/gpu-cap.conf' '$pkg/PKGBUILD'"
sum() { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; }
pins=1; for f in xavier-gpu-cap xavier-gpu-cap.service 62-xavier-gpu-cap.rules gpu-cap.conf xavier-userland-select.install; do
  h=$(sum "$pkg/$f" | cut -d' ' -f1); grep -q "$h" "$pkg/PKGBUILD" || { echo "pin missing/stale for $f" >&2; pins=0; }
done
chk "PKGBUILD sha256 pins match the five new/changed sources" test $pins -eq 1

echo "== $PASS pass, $FAIL fail"
[[ $FAIL -eq 0 ]]
