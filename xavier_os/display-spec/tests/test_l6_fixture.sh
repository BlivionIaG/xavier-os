#!/usr/bin/env bash
# test_l6_fixture.sh - offline fixture test of dt/label_l6.sh (extlinux block) and, when dtc + a DTB are available, dt/build_l6_dtb.sh.
# No board, no root, writes only to a temp dir. Usage: test_l6_fixture.sh [L4.dtb]
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
L=$here/dt/label_l6.sh; B=$here/dt/build_l6_dtb.sh; FX=$here/tests/fixtures/extlinux.l4.conf
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
pass=0; fail=0
ok() { pass=$((pass+1)); echo "PASS $*"; }
no() { fail=$((fail+1)); echo "FAIL $*"; }
chk() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else no "$d"; fi; }

cp "$FX" "$t/e.conf"; chmod 640 "$t/e.conf"
chk "status on the L4 fixture" bash "$L" status --extlinux "$t/e.conf"
bash "$L" add --extlinux "$t/e.conf" --extra-args 'trace_event=cma:cma_alloc_finish' >/dev/null 2>&1
grep -q '^LABEL arch-mainline-L6' "$t/e.conf" && ok "add writes the L6 label" || no "add writes the L6 label"
[ "$(grep -c '^LABEL ' "$t/e.conf")" = "$(( $(grep -c '^LABEL ' "$FX") + 1 ))" ] && ok "exactly one label added" || no "exactly one label added"
[ "$(grep -E '^(DEFAULT|TIMEOUT)' "$FX")" = "$(grep -E '^(DEFAULT|TIMEOUT)' "$t/e.conf")" ] && ok "DEFAULT/TIMEOUT untouched" || no "DEFAULT/TIMEOUT untouched"
awk '/^# BEGIN xavier-arch-mainline-L4/{f=1} f{print} /^# END xavier-arch-mainline-L4/{exit}' "$FX" > "$t/l4.old"
awk '/^# BEGIN xavier-arch-mainline-L4/{f=1} f{print} /^# END xavier-arch-mainline-L4/{exit}' "$t/e.conf" > "$t/l4.new"
cmp -s "$t/l4.old" "$t/l4.new" && ok "L4 block byte for byte" || no "L4 block byte for byte"
l4_app=$(grep -A5 '^LABEL arch-mainline-L4' "$FX" | grep APPEND | sed 's/^ *APPEND //')
l6_app=$(grep -A5 '^LABEL arch-mainline-L6' "$t/e.conf" | grep APPEND | sed 's/^ *APPEND //')
[ "$l6_app" = "$l4_app trace_event=cma:cma_alloc_finish" ] && ok "L6 cmdline = L4 cmdline + extra args" || no "L6 cmdline = L4 cmdline + extra args"
grep -A5 '^LABEL arch-mainline-L6' "$t/e.conf" | grep -q 'FDT /boot/omarchy/mainline-6.18.63-l6/tegra194-p2972-0000.dtb' && ok "L6 uses its own FDT" || no "L6 uses its own FDT"
grep -A5 '^LABEL arch-mainline-L6' "$t/e.conf" | grep -q 'LINUX /boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu' && ok "L6 reuses the L4 Image" || no "L6 reuses the L4 Image"
cp "$t/e.conf" "$t/once.conf"; bash "$L" add --extlinux "$t/e.conf" --extra-args 'trace_event=cma:cma_alloc_finish' >/dev/null 2>&1
cmp -s "$t/once.conf" "$t/e.conf" && ok "add twice = add once" || no "add twice = add once"
[ "$(stat -f %Lp "$t/e.conf" 2>/dev/null || stat -c %a "$t/e.conf")" = 640 ] && ok "file mode kept" || no "file mode kept"
bash "$L" remove --extlinux "$t/e.conf" >/dev/null 2>&1
cmp -s "$FX" "$t/e.conf" && ok "remove restores the original byte for byte" || no "remove restores the original byte for byte"
grep -v 'xavier-arch-mainline-L4' "$FX" > "$t/nol4.conf"
bash "$L" add --extlinux "$t/nol4.conf" >/dev/null 2>&1 && no "add refuses without an L4 block" || ok "add refuses without an L4 block"
ls "$t" | grep -q 'tmp\.\|\.XXXX' && no "no stray temp files" || ok "no stray temp files"

if command -v dtc >/dev/null && command -v fdtput >/dev/null && [ -n "${1:-}" ] && [ -r "${1:-}" ]; then
  if bash "$B" "$1" "$t/l6.dtb" >/dev/null 2>&1; then
    ok "build_l6_dtb.sh builds"
    [ "$(fdtget "$t/l6.dtb" /bus@0/iommu@10000000 status)" = okay ] && ok "ISO SMMU okay" || no "ISO SMMU okay"
    ph=$(fdtget "$t/l6.dtb" /bus@0/iommu@10000000 phandle)
    for n in 15200000 15210000 15220000 15230000; do
      [ "$(fdtget "$t/l6.dtb" /bus@0/host1x@13e00000/display-hub@15200000/display@$n iommus)" = "$ph 9" ] && ok "display@$n iommus" || no "display@$n iommus"
    done
    bash "$B" "$t/l6.dtb" "$t/again.dtb" >/dev/null 2>&1 && no "builder refuses an already patched DTB" || ok "builder refuses an already patched DTB"
  else no "build_l6_dtb.sh builds"; fi
else echo "SKIP DTB builder (needs dtc, fdtput and a DTB argument)"; fi
echo "passed $pass, failed $fail"; [ "$fail" = 0 ]
