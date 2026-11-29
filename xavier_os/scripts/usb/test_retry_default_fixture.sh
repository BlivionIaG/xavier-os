#!/usr/bin/env bash
# test_retry_default_fixture.sh - tests of set_default_label.sh (on a loop-mounted ext4 fixture) and retry_probe.sh (on stubs); no board, no real disk.
# Why: ADR 0013 / report 26. The DEFAULT switch must change exactly one line, undo byte for byte, refuse every unsafe precondition, and the probe
# must stay read-only and never name the physical-memory device nodes, before either runs on the board. New file: the E2/E3/E4 fixture tests are untouched.
#
#   test_retry_default_fixture.sh              full run (Linux; sudo for losetup/mount; touches only the /dev/loopN it creates)
#   SKIP_LOOP=1 test_retry_default_fixture.sh  the same checks on a plain directory (no mount; ext4 behaviour not exercised)
#   env: STORE_BIN=FILE  a 128 KiB variable-store image for the probe test (default docs/research/state-snapshots/uefi_variables-mmcblk0p39-pre-fix-20261110.bin
#                        found relative to the repo, else the probe store tests are skipped)
# Exit 0 = all checks passed. Prints one line per check.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SET=$HERE/set_default_label.sh PROBE=$HERE/retry_probe.sh APPLY=$HERE/apply_extlinux_label.sh
REPO=$(cd "$HERE/../../.." && pwd)
SUDO=sudo; ((EUID != 0)) || SUDO=
SKIP_LOOP=${SKIP_LOOP:-0}
STORE_BIN=${STORE_BIN:-$REPO/docs/research/state-snapshots/uefi_variables-mmcblk0p39-pre-fix-20261110.bin}
T=$(mktemp -d "${TMPDIR:-/tmp}/rdfixture.XXXXXX")
LOOP=
PASS=0 FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
check() { local d=$1; shift; if "$@" >"$T/last.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/     | /' "$T/last.out" | tail -12; fi; }
check_fail() { local d=$1; shift; if "$@" >"$T/last.out" 2>&1; then bad "$d (succeeded, must fail)"; else ok "$d"; fi; }
cleanup() {
  if mountpoint -q "$T/mnt" 2>/dev/null; then $SUDO umount "$T/mnt" || true; fi
  [[ -z $LOOP ]] || $SUDO losetup -d "$LOOP" 2>/dev/null || true
  $SUDO rm -rf "$T"
}
trap cleanup EXIT

# ---------------------------------------------------------------- fixture
mkdir -p "$T/mnt"
if ((SKIP_LOOP)); then
  MNT=$T/mnt
else
  truncate -s 64M "$T/app.img"
  mkfs.ext4 -q -L NVME-APP-TEST -O ^metadata_csum_seed "$T/app.img" 2>/dev/null || mkfs.ext4 -q -L NVME-APP-TEST "$T/app.img"
  LOOP=$($SUDO losetup -f --show "$T/app.img")
  $SUDO mount "$LOOP" "$T/mnt"
  MNT=$T/mnt
fi
X=$MNT/boot/extlinux/extlinux.conf
KD=$MNT/boot/omarchy/mainline-6.18.63-gpu
$SUDO mkdir -p "$MNT/boot/extlinux" "$KD"
# stock-shaped extlinux.conf (the board's, report 14 section 7), real files behind every path
$SUDO bash -c "printf 'stock-image' >'$MNT/boot/Image'; printf 'stock-initrd' >'$MNT/boot/initrd'; printf 'mainline-image' >'$KD/Image-6.18.63-xavier1-gpu'; printf 'dtb' >'$KD/tegra194-p2972-0000.dtb'"
PU=$(cat /proc/sys/kernel/random/uuid)   # synthetic key PARTUUID
$SUDO tee "$X" >/dev/null <<EOF
TIMEOUT 30
DEFAULT primary

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND \${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off

# BEGIN xavier-arch-usb (managed by apply_extlinux_label.sh; undo with: apply_extlinux_label.sh remove)
LABEL arch-usb
      MENU LABEL Arch Linux ARM (USB key, stock kernel)
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND \${cbootargs} root=PARTUUID=$PU rw rootwait rootfstype=ext4 console=ttyTCU0,115200n8 console=tty0 net.ifnames=0
# END xavier-arch-usb
EOF
$SUDO bash "$APPLY" add --target mainline-l4 --partuuid "$PU" --extlinux "$X" >/dev/null
ORIG=$T/orig.conf
$SUDO cat "$X" >"$ORIG"
L4=arch-mainline-L4
S() { $SUDO bash "$SET" "$@" --extlinux "$X"; }            # S ARGS...: run against the fixture
cur() { $SUDO cat "$X"; }
backups() { $SUDO bash -c "ls '$X'.xavier-prev-* 2>/dev/null | wc -l"; }
sha() { $SUDO sha256sum "$1" | cut -d' ' -f1; }

# ---------------------------------------------------------------- 1. set_default_label.sh
check "bash -n set_default_label.sh / retry_probe.sh / this test" bash -c "bash -n '$SET' && bash -n '$PROBE' && bash -n '$0'"
check_fail "no argument: usage, exit 2" bash "$SET"
usage_out=$(bash "$SET" 2>&1 || true)
[[ $usage_out == *'set LABEL'* ]] && ok "  usage names the set command" || bad "  usage lacks the set command"
check_fail "unknown command refused" bash "$SET" frobnicate
check_fail "set without a label refused" bash "$SET" set --extlinux "$X"
check "status: DEFAULT primary, digits, files ok" bash -c "bash '$SET' status --extlinux '$X' | tee '$T/status.out' >/dev/null && grep -q '^DEFAULT:   primary' '$T/status.out' && grep -q '  0 = primary  \[DEFAULT\]  files ok' '$T/status.out' && grep -q '  2 = $L4  files ok' '$T/status.out'"

check_fail "set L4 WITHOUT the flag: refused" S set "$L4"
grep -q 'needs --i-understand-recovery-needs-serial' "$T/last.out" && ok "  the reason names the flag" || bad "  refusal does not name the flag"
[[ $(cur | cmp - "$ORIG" && echo same) == same ]] && ok "  file untouched after the refusal" || bad "  file changed by a refused run"
check_fail "set unknown label refused" S set no-such-label --i-understand-recovery-needs-serial

check "set L4 --dry-run: passes the guards, shows only the DEFAULT line" bash -c "bash '$SET' set $L4 --extlinux '$X' --i-understand-recovery-needs-serial --dry-run | tee '$T/dry.out' | grep -q '^+DEFAULT $L4' && grep -q '^-DEFAULT primary' '$T/dry.out' && [[ \$(grep -c '^[-+][^-+]' '$T/dry.out') -eq 2 ]]"
n0=$(backups)   # apply_extlinux_label.sh made one backup while building the fixture
[[ $(cur | cmp - "$ORIG" && echo same) == same && $(backups) -eq $n0 ]] && ok "  dry run wrote nothing (no change, no new backup)" || bad "  dry run touched the file or made a backup"
check_fail "dry run without the flag is refused too (same checks as a real run)" S set "$L4" --dry-run

check "set L4 (with flag)" S set "$L4" --i-understand-recovery-needs-serial
check "  DEFAULT is now $L4, everything else byte for byte" bash -c "diff <(sudo cat '$X') '$ORIG' | grep -c '^[<>]' | grep -qx 2 && sudo grep -qx 'DEFAULT $L4' '$X' && diff <(sudo grep -v '^DEFAULT ' '$X') <(grep -v '^DEFAULT ' '$ORIG')"
check "  backups: .xavier-orig (first state seen, before the L4 block) and one NEW .xavier-prev-<ts>; state file kept" bash -c "sudo test -e '$X.xavier-orig' && ! sudo grep -q 'arch-mainline-L4' '$X.xavier-orig' && [[ \$(sudo ls '$X'.xavier-prev-* | wc -l) -eq $((n0 + 1)) ]] && sudo grep -qx 'DEFAULT primary' '$X.xavier-default-orig'"
check "  status shows the digit, [DEFAULT] and the serial note" bash -c "bash '$SET' status --extlinux '$X' | tee '$T/s2.out' >/dev/null && grep -q '  2 = $L4  \[DEFAULT\]' '$T/s2.out' && grep -q 'NOTE: DEFAULT is not' '$T/s2.out' && grep -q 'saved DEFAULT line (restore target): DEFAULT primary' '$T/s2.out'"
n1=$(backups)
check "set L4 again: idempotent, 'no change'" S set "$L4" --i-understand-recovery-needs-serial
grep -q 'no change' "$T/last.out" && [[ $(backups) -eq $n1 ]] && ok "  no new backup" || bad "  repeat run changed something"
check "set L4 again WITHOUT the flag is still a no-op (already the DEFAULT)" S set "$L4"

check "restore: byte-identical to the original" bash -c "sudo bash '$SET' restore --extlinux '$X' >/dev/null && sudo cmp '$X' '$ORIG'"
[[ ! -e $X.xavier-default-orig ]] && ok "  state file removed" || bad "  state file left behind"
check_fail "restore with nothing to restore refused" S restore
check "  the restore itself made a backup too" bash -c "[[ \$(sudo ls '$X'.xavier-prev-* | wc -l) -ge $((n0 + 2)) ]]"

# going back with `set primary` (the safe direction) needs no flag and also ends byte-identical
S set "$L4" --i-understand-recovery-needs-serial >/dev/null
check "set primary WITHOUT the flag (safe direction)" S set primary
check "  byte-identical to the original again, state file gone" bash -c "sudo cmp '$X' '$ORIG' && ! sudo test -e '$X.xavier-default-orig'"

# apply_extlinux_label.sh next to a moved DEFAULT: it never touches DEFAULT, restore still works
S set "$L4" --i-understand-recovery-needs-serial >/dev/null
check "apply_extlinux_label.sh add L2 while DEFAULT=L4 leaves DEFAULT alone" bash -c "sudo bash '$APPLY' add --target mainline-l2 --partuuid $PU --extlinux '$X' >/dev/null && sudo grep -qx 'DEFAULT $L4' '$X' && sudo grep -q '^LABEL arch-mainline-L2' '$X'"
check "restore afterwards puts DEFAULT back and keeps the L2 block" bash -c "sudo bash '$SET' restore --extlinux '$X' >/dev/null && sudo grep -qx 'DEFAULT primary' '$X' && sudo grep -q '^LABEL arch-mainline-L2' '$X'"
$SUDO bash "$APPLY" remove --target mainline-l2 --extlinux "$X" >/dev/null
[[ $(cur | cmp - "$ORIG" && echo same) == same ]] && ok "  after removing the L2 block the file equals the original" || bad "  file differs from the original after remove"

# ---- guards (each on a modified COPY under the mount; the real fixture file stays as it is) ----
$SUDO mkdir -p "$MNT/alt/boot/extlinux" "$MNT/alt/boot/omarchy/mainline-6.18.63-gpu"
alt() { # alt NAME: fresh copy of the fixture tree under alt/, extlinux path in $A, root in $AR
  AR=$MNT/alt; A=$AR/boot/extlinux/extlinux.conf
  $SUDO cp -f "$ORIG" "$A"; $SUDO rm -f "$A".xavier-*
  $SUDO bash -c "printf 'stock-image' >'$AR/boot/Image'; printf 'stock-initrd' >'$AR/boot/initrd'; printf 'm' >'$AR/boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu'; printf 'd' >'$AR/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb'"
}
SA() { $SUDO bash "$SET" "$@" --extlinux "$A" --root "$AR"; }
FLAG=--i-understand-recovery-needs-serial

alt; $SUDO rm "$AR/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb"
check_fail "target FDT file missing: refused" SA set "$L4" $FLAG
grep -q 'tegra194-p2972-0000.dtb missing or empty' "$T/last.out" && ok "  names the missing file" || bad "  does not name the missing file"
alt; $SUDO bash -c ": >'$AR/boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu'"
check_fail "target Image empty: refused" SA set "$L4" $FLAG
alt; $SUDO rm "$AR/boot/initrd"
check_fail "rescue label's initrd missing: refused (the way back would be gone)" SA set "$L4" $FLAG
grep -q 'refuse: rescue:' "$T/last.out" && ok "  says it is the rescue label" || bad "  does not mention the rescue label"
alt; $SUDO sed -i 's/^TIMEOUT 30/TIMEOUT 0/' "$A"
check_fail "TIMEOUT 0 (no menu, no key could pick the rescue): refused" SA set "$L4" $FLAG
alt; $SUDO sed -i '/^TIMEOUT/d' "$A"
check_fail "no TIMEOUT line: refused" SA set "$L4" $FLAG
alt; $SUDO bash -c "echo 'DEFAULT arch-usb' >>'$A'"
check_fail "two DEFAULT lines: refused" SA set "$L4" $FLAG
alt; $SUDO bash -c "printf 'LABEL x\r\n' >>'$A'"
check_fail "CRLF in the file: refused" SA set "$L4" $FLAG
alt
for i in 5 6 7 8 9 10 11; do $SUDO bash -c "printf '\nLABEL pad$i\n      LINUX /boot/Image\n' >>'$A'"; done
$SUDO bash -c "printf '\nLABEL late\n      LINUX /boot/Image\n' >>'$A'"
check_fail "target is the 11th label (L4TLauncher reads 10): refused" SA set late $FLAG
alt
check_fail "extlinux file outside <root>/boot/extlinux without --root: refused" $SUDO bash "$SET" status --extlinux "$AR/x.conf"
alt; $SUDO bash -c "printf 'LABEL empty\n      MENU LABEL e\n' >>'$A'"
check_fail "a label without LINUX line cannot become DEFAULT" SA set empty $FLAG

# ---- formatting edge cases: restore must be byte-identical whatever the original spacing was ----
alt; $SUDO sed -i 's/^DEFAULT primary/DEFAULT   primary/' "$A"; $SUDO cp "$A" "$T/edge1"
SA set "$L4" $FLAG >/dev/null; SA restore >/dev/null
check "wide spacing 'DEFAULT   primary': set + restore byte-identical" bash -c "sudo cmp '$A' '$T/edge1'"
alt; $SUDO sed -i 's/^DEFAULT primary/DEFAULT\tprimary/; 1s/^/\n/' "$A"; $SUDO cp "$A" "$T/edge2"
SA set "$L4" $FLAG >/dev/null
check "tab-separated DEFAULT keeps its tab after set" bash -c "sudo grep -qP '^DEFAULT\t$L4\$' '$A'"
SA restore >/dev/null
check "  restore byte-identical (leading blank line, tab)" bash -c "sudo cmp '$A' '$T/edge2'"
alt; $SUDO bash -c "sed -i '/^DEFAULT/d' '$A'; printf 'DEFAULT primary' >>'$A'"   # DEFAULT is the LAST line, no final newline
$SUDO cp "$A" "$T/edge3"
SA set "$L4" $FLAG >/dev/null
check "DEFAULT as the last line without final newline: set keeps it unterminated" bash -c "[[ \$(sudo tail -c1 '$A' | od -An -tx1 | tr -d ' \n') != 0a ]] && sudo tail -n1 '$A' | grep -qx 'DEFAULT $L4'"
SA restore >/dev/null
check "  restore byte-identical" bash -c "sudo cmp '$A' '$T/edge3'"
alt; $SUDO sed -i 's/^DEFAULT primary/DEFAULT primary   # note/' "$A"; $SUDO cp "$A" "$T/edge4"
SA set "$L4" $FLAG >/dev/null; SA restore >/dev/null
check "trailing comment on the DEFAULT line survives set + restore" bash -c "sudo cmp '$A' '$T/edge4'"
alt; SA set "$L4" $FLAG >/dev/null; SA set arch-usb $FLAG >/dev/null; SA restore >/dev/null
check "two switches (L4 then arch-usb), one restore: back to the ORIGINAL default" bash -c "sudo cmp '$A' '$ORIG'"

# ---- ext4 integrity ----
if ((!SKIP_LOOP)); then
  $SUDO umount "$T/mnt"
  check "fixture filesystem clean after all runs (e2fsck -fn)" $SUDO e2fsck -fn "$LOOP"
  $SUDO mount "$LOOP" "$T/mnt"
fi

# ---------------------------------------------------------------- 2. retry_probe.sh on stubs
S2=$T/stub; E=$T/efivars; LOG=$T/probe.log
mkdir -p "$S2" "$E"
cat >"$S2/nvbootctrl" <<'EOS'
#!/bin/sh
echo "stub nvbootctrl $*"
case "$*" in "-t rootfs dump-slots-info") echo "RootFS A/B is not enabled." ;; "dump-slots-info") echo "slot: 0, status: normal"; echo "slot: 1, status: normal" ;; "get-current-slot") echo 0 ;; esac
EOS
printf '#!/bin/sh\ncase "$1" in is-system-running) echo running ;; is-enabled) echo masked ;; is-active) echo inactive ;; show) echo Result=success; echo ExecMainStatus=0 ;; esac\n' >"$S2/systemctl"
printf '#!/bin/sh\necho "2026-11-12T19:00:00+0000 stub nvbootctrl[1]: Info: variable BootChainFwStatus is not found."\n' >"$S2/journalctl"
printf '#!/bin/sh\necho "[    0.0] EFI runtime services will be disabled."; echo "[    1.0] unrelated line"\n' >"$S2/dmesg"
printf '#!/bin/sh\necho stubhost\n' >"$S2/hostname"
chmod +x "$S2"/*
GUID=781e084c-a330-417c-b678-38e696380cb9
printf '\x07\x00\x00\x00\x00\x00\x00\x00' >"$E/RootfsStatusSlotA-$GUID"
printf '\x07\x00\x00\x00\xff\x00\x00\x00' >"$E/RootfsStatusSlotB-$GUID"
printf '\x07\x00\x00\x00\x03\x00\x00\x00' >"$E/RootfsRetryCountMax-$GUID"
printf '\x07\x00\x00\x00\x00\x00\x00\x00' >"$E/RootfsRedundancyLevel-$GUID"
EXT=$T/probe-extlinux.conf; cp "$ORIG" "$EXT"
P() { $SUDO env "PATH=$S2:$PATH" "RETRY_PROBE_EFIVARS=$E" bash "$PROBE" "$@"; }
check "probe: no argument prints usage (exit 2)" bash -c "! bash '$PROBE' >/dev/null 2>&1"
check_fail "probe refuses a LOGFILE under /dev" P /dev/null.log --extlinux "$EXT"
check_fail "probe refuses unknown options" P "$LOG" --frobnicate
check "probe never names the physical-memory device nodes (script text)" bash -c "! grep -n -E '/dev/(mem|kmem|port)' '$PROBE'"
check "probe writes only to the log and its temp dir (every dd of= targets \$T)" bash -c "! grep -n 'of=' '$PROBE' | grep -v 'of=\"\\\$T/'"
if [[ -f $STORE_BIN ]]; then
  cp "$STORE_BIN" "$T/store.img"; before=$(sha "$T/store.img")
  VS=$REPO/scripts/hacks/uefi_vars_dump.py
  check "probe run 1 (label pre-L4) succeeds" P "$LOG" --label pre-L4 --note "fixture" --store-dev "$T/store.img" --store-save "$T/saved.bin" --vars-script "$VS" --extlinux "$EXT"
  check "  efivars decoded: slot A value=0x00000000, slot B 0x000000ff, max 3, redundancy 0" bash -c "grep -q 'RootfsStatusSlotA: attr=0x00000007 data=\[00 00 00 00\] value=0x00000000' '$LOG' && grep -q 'RootfsStatusSlotB: .*value=0x000000ff' '$LOG' && grep -q 'RootfsRetryCountMax: .*value=0x00000003' '$LOG' && grep -q 'RootfsRedundancyLevel: .*value=0x00000000' '$LOG'"
  check "  says RootfsRetryCountA does not exist" grep -q 'no RootfsRetryCountA/B variable' "$LOG"
  check "  nvbootctrl outputs and rc captured" bash -c "grep -q 'stub nvbootctrl dump-slots-info' '$LOG' && grep -q 'RootFS A/B is not enabled' '$LOG' && grep -q 'rc=0' '$LOG'"
  check "  store sha256 equals the first 128 KiB of the image" bash -c "grep -q \"sha256 \$(head -c 131072 '$STORE_BIN' | sha256sum | cut -d' ' -f1)\" '$LOG' && cmp -n 131072 '$T/saved.bin' '$STORE_BIN'"
  check "  variable listing: RootfsStatusSlotA ff000000 and MTC from the dump (offline file)" bash -c "grep -q 'RootfsStatusSlotA \[4\] ff000000' '$LOG' && grep -q ' MTC \[4\] 1d000000' '$LOG'"
  check "  verifier unit state, dmesg filter (EFI line kept, unrelated dropped), extlinux summary" bash -c "grep -q 'nv-update-verifier.service: enabled=masked active=inactive' '$LOG' && grep -q 'EFI runtime services will be disabled' '$LOG' && ! grep -q 'unrelated line' '$LOG' && grep -q '  0 = primary' '$LOG' && grep -q '  DEFAULT primary' '$LOG'"
  check "  one LEDGER line with label, store_MTC and slot statuses" bash -c "[[ \$(grep -c '^LEDGER|' '$LOG') -eq 1 ]] && grep -q '^LEDGER|.*|pre-L4|kernel=.*|store_MTC=1d000000|RootfsStatusSlotA=ff000000|RootfsStatusSlotB=00000000|' '$LOG'"
  check "  the store image was not modified" bash -c "[[ '$before' == \$(sha256sum '$T/store.img' | cut -d' ' -f1) ]]"
  check "probe run 2 appends (log keeps run 1), 2 LEDGER lines" bash -c "sudo env PATH='$S2:$PATH' RETRY_PROBE_EFIVARS='$E' bash '$PROBE' '$LOG' --label post-L4 --store-dev '$T/store.img' --vars-script '$VS' --extlinux '$EXT' >/dev/null && [[ \$(grep -c '^LEDGER|' '$LOG') -eq 2 ]] && grep -q '|pre-L4|' '$LOG' && grep -q '|post-L4|' '$LOG'"
else
  ok "probe store tests skipped (no $STORE_BIN)"
fi
check "probe without a store device: says absent, still exit 0" bash -c "sudo env PATH='$S2:$PATH' RETRY_PROBE_EFIVARS='$E' bash '$PROBE' '$T/p2.log' --store-dev '$T/nonexistent' --extlinux '$EXT' >/dev/null && grep -q 'absent' '$T/p2.log'"
rm -rf "$E"
check "probe with no efivars directory (noruntime-like): says so, exit 0" bash -c "sudo env PATH='$S2:$PATH' RETRY_PROBE_EFIVARS='$E' bash '$PROBE' '$T/p3.log' --store-dev '$T/nonexistent' --extlinux '$EXT' >/dev/null && grep -q 'no efivars directory' '$T/p3.log'"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
((FAIL == 0))
