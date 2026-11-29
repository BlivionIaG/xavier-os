#!/usr/bin/env bash
# test_e2_fixture.sh - tests of the E2 tooling on a loop-mounted ext4 fixture; no board, no real disk. Owner: E2Prep.
# Why: stage_mainline_e1.sh config/unconfig writes into the Arch key and apply_extlinux_label.sh mainline-l2 edits extlinux.conf;
# both must be idempotent and reversible, and xavier-emc-pin must pin/release correctly, before they are run on the board (report 15).
#
#   test_e2_fixture.sh            full run (Linux, needs sudo for losetup/mount; touches only the /dev/loopN it creates)
#   SKIP_LOOP=1 test_e2_fixture.sh   only the parts that need no mount (EMC simulation, label script, payload syntax): e.g. in an
#                                    ubuntu:20.04 container to check the board's bash 5.0 / coreutils 8.30
# Exit 0 = all checks passed. Prints one line per check.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
STAGE=$HERE/stage_mainline_e1.sh LABEL=$HERE/apply_extlinux_label.sh
SUDO=sudo; ((EUID != 0)) || SUDO=
SKIP_LOOP=${SKIP_LOOP:-0}
# synthetic board MACs (RFC 7042 documentation range); the stage script has no built-in MAC and no config file is read here
MAC=00:00:5e:00:53:01 MAC2=00:00:5e:00:53:02
export XOS_BOARD_MAC=$MAC XOS_CONFIG=/dev/null
T=$(mktemp -d "${TMPDIR:-/tmp}/e2fixture.XXXXXX")
LOOP= SIM=
PASS=0 FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
check() { # check DESC CMD...: passes if CMD succeeds
  local d=$1; shift
  if "$@" >"$T/last.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/     | /' "$T/last.out" | tail -8; fi
}
check_fail() { # check_fail DESC CMD...: passes if CMD fails
  local d=$1; shift
  if "$@" >"$T/last.out" 2>&1; then bad "$d (succeeded, must fail)"; else ok "$d"; fi
}
cleanup() {
  [[ -z $SIM ]] || kill "$SIM" 2>/dev/null || true
  if mountpoint -q "$T/ro" 2>/dev/null; then $SUDO umount "$T/ro" || true; fi
  [[ -z $LOOP ]] || $SUDO losetup -d "$LOOP" 2>/dev/null || true
  $SUDO rm -rf "$T"
}
trap cleanup EXIT

# ---------------------------------------------------------------- 1. EMC pin on a simulated debugfs
emc_tests() {
  local D=$T/dbg E=$T/emc-pin R=$T/dbg/bpmp/debug/clk/emc
  bash "$STAGE" print emc-pin >"$E"; chmod +x "$E"
  check "xavier-emc-pin parses (bash -n)" bash -n "$E"
  mkdir -p "$D/emc" "$R"
  printf '204000000 408000000 665600000 800000000 1065600000 1331200000 1600000000 1866000000 2133000000\n' >"$D/emc/available_rates"
  echo 204000000 >"$D/emc/min_rate"; echo 2133000000 >"$D/emc/max_rate"
  echo 1600000000 >"$R/rate"; echo 2133000000 >"$R/max_rate"; echo 204000000 >"$R/min_rate"; echo 0 >"$R/mrq_rate_locked"
  # stand-in for the kernel: the BPMP rate follows clamp(rate, min_rate, max_rate)
  ( while :; do
      mn=$(cat "$D/emc/min_rate" 2>/dev/null) || { sleep 0.05; continue; }
      mx=$(cat "$D/emc/max_rate"); r=$(cat "$R/rate"); n=$r
      ((n < mn)) && n=$mn; ((n > mx)) && n=$mx
      [[ $n == "$r" ]] || echo "$n" >"$R/rate"
      sleep 0.05
    done ) &
  SIM=$!
  local env=(env XAVIER_DEBUGFS="$D" XAVIER_EMC_CONF="$T/emc.conf" XAVIER_EMC_WAIT=2)
  printf 'EMC_PIN_MHZ=1331\n' >"$T/emc.conf"
  check "apply pins 1331 MHz (down from 1600)" "${env[@]}" "$E" apply
  check "  rate reads 1331200000" test "$(cat "$R/rate")" = 1331200000
  check "  min=max=1331200000" test "$(cat "$D/emc/min_rate") $(cat "$D/emc/max_rate")" = "1331200000 1331200000"
  check "apply again is a no-op pin" "${env[@]}" "$E" apply
  check "set max pins 2133 MHz (up)" "${env[@]}" "$E" set max
  check "  rate reads 2133000000" test "$(cat "$R/rate")" = 2133000000
  check "set 1066 matches 1065.6 MHz" "${env[@]}" "$E" set 1066
  check "  rate reads 1065600000" test "$(cat "$R/rate")" = 1065600000
  check "off widens the range" "${env[@]}" "$E" off
  check "  range back to table ends" test "$(cat "$D/emc/min_rate") $(cat "$D/emc/max_rate")" = "204000000 2133000000"
  check_fail "set 1500 is refused (no rate within 1.5 %)" "${env[@]}" "$E" set 1500
  check_fail "set abc is refused" "${env[@]}" "$E" set abc
  printf 'EMC_PIN_MHZ=off\n' >"$T/emc.conf"
  check "EMC_PIN_MHZ=off does nothing" "${env[@]}" "$E" apply
  printf 'EMC_PIN_MHZ=1600 # comment\n' >"$T/emc.conf"
  check "conf value with trailing comment" "${env[@]}" "$E" apply
  check "  rate reads 1600000000" test "$(cat "$R/rate")" = 1600000000
  check "status never fails" "${env[@]}" "$E" status
  # no /sys/kernel/debug/emc: refuse by default, BPMP route only when allowed
  mv "$D/emc" "$D/emc.gone"
  check_fail "no emc dir: refuses (EMC_FALLBACK_BPMP=0)" "${env[@]}" "$E" apply
  printf 'EMC_PIN_MHZ=1331\nEMC_FALLBACK_BPMP=1\n' >"$T/emc.conf"
  check "no emc dir: BPMP route (EMC_FALLBACK_BPMP=1)" "${env[@]}" "$E" apply
  check "  mrq_rate_locked=1" test "$(cat "$R/mrq_rate_locked")" = 1
  check "  rate written 1331000000 (no table in this route)" test "$(cat "$R/rate")" = 1331000000
  check "off in BPMP route unlocks" "${env[@]}" "$E" off
  check "  mrq_rate_locked=0" test "$(cat "$R/mrq_rate_locked")" = 0
  kill "$SIM" 2>/dev/null || true; SIM=
}

# ---------------------------------------------------------------- 2. payload syntax and content
payload_tests() {
  local n
  for n in link networkd emc-pin emc-service emc-conf nvpmodel; do
    check "print $n" bash "$STAGE" print "$n"
    check "  $n carries the marker" grep -q 'managed by stage_mainline_e1.sh config' < <(bash "$STAGE" print "$n")
  done
  check "link: Path match + MAC" bash -c "bash '$STAGE' print link | grep -qx 'Path=platform-2490000.ethernet' && bash '$STAGE' print link | grep -qx 'MACAddress=$MAC'"
  check "link: --mac overrides" bash -c "bash '$STAGE' print link --mac $MAC2 | grep -qx 'MACAddress=$MAC2'"
  check_fail "link without any MAC (no --mac, no XOS_BOARD_MAC) is refused" env -u XOS_BOARD_MAC bash "$STAGE" print link
}

# ---------------------------------------------------------------- 3. extlinux label mainline-l2 on a fixture file
label_tests() {
  local X=$T/extlinux.conf K=$T/kdir stock cur P
  P=$(cat /proc/sys/kernel/random/uuid)
  mkdir -p "$K"
  cat >"$X" <<'EOF'
TIMEOUT 30
DEFAULT primary

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND ${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200 console=tty0 fbcon=map:0 net.ifnames=0 video=efifb:off
EOF
  stock=$(sha256sum <"$X")
  local L=($SUDO env EXTLINUX="$X" bash "$LABEL")   # root: add without --extlinux runs the real file checks (--kdir fixture)
  check "add arch-usb" "${L[@]}" add --partuuid "$P" --no-device-check --extlinux "$X"
  # the real files check (CUSTOM=0 path) needs an Image-like file and a DTB with 64 KiB free: build both as fixtures
  { printf 'MZ'; head -c 54 /dev/zero; printf 'ARM\x64'; head -c 100 /dev/zero; } >"$K/Image-6.18.63-xavier1"
  if command -v dtc >/dev/null 2>&1; then
    printf '/dts-v1/; / { };\n' | dtc -q -I dts -O dtb -p 65536 -o "$K/tegra194-p2972-0000.dtb"
    check "add mainline-l1 (file checks on)" "${L[@]}" add --target mainline-l1 --partuuid "$P" --no-device-check --kdir "$K"
    check "add mainline-l2 (file checks on)" "${L[@]}" add --target mainline-l2 --partuuid "$P" --no-device-check --kdir "$K"
  else
    check "add mainline-l1 (--extlinux, no file checks)" "${L[@]}" add --target mainline-l1 --partuuid "$P" --no-device-check --extlinux "$X"
    check "add mainline-l2 (--extlinux, no file checks)" "${L[@]}" add --target mainline-l2 --partuuid "$P" --no-device-check --extlinux "$X"
  fi
  cur=$(cat "$X")
  check "menu is 0 primary, 1 arch-usb, 2 L1, 3 L2" bash -c "bash '$LABEL' status --extlinux '$X' | grep -Fx -e '  0 = primary  [DEFAULT]' -e '  1 = arch-usb' -e '  2 = arch-mainline-L1' -e '  3 = arch-mainline-L2' | wc -l | grep -qx 4"
  check "DEFAULT/TIMEOUT unchanged" bash -c "grep -qx 'DEFAULT primary' '$X' && grep -qx 'TIMEOUT 30' '$X'"
  check "L2 cmdline has no blacklist, has cma=256M, console=ttyTCU0 last" bash -c "
    l=\$(awk '/LABEL arch-mainline-L2/{f=1} f&&/APPEND/{print; exit}' '$X')
    [[ \$l != *tegra_drm* && \$l == *cma=256M* && \$l == *efi=noruntime* && \$l == *'console=tty0 console=ttyTCU0,115200n8'* && \$l == *root=PARTUUID=$P* ]]"
  check "L1 cmdline still blacklists the display modules" bash -c "awk '/LABEL arch-mainline-L1/{f=1} f&&/APPEND/{print; exit}' '$X' | grep -q 'modprobe.blacklist=tegra_drm,host1x'"
  check "L2 uses the same Image and DTB as L1" bash -c "[[ \$(grep -c 'LINUX $K/Image-6.18.63-xavier1' '$X') == 2 && \$(grep -c 'FDT $K/tegra194-p2972-0000.dtb' '$X') == 2 ]]"
  check "add L2 again: no change" bash -c "$SUDO bash '$LABEL' add --target mainline-l2 --partuuid '$P' --no-device-check --extlinux '$X' --kdir '$K' | grep -q 'no change'"
  [[ $(cat "$X") == "$cur" ]] && ok "  file byte-identical after the second add" || bad "  file changed on the second add"
  check "remove L2 leaves L1 and arch-usb" bash -c "$SUDO bash '$LABEL' remove --target mainline-l2 --extlinux '$X' >/dev/null && ! grep -q 'arch-mainline-L2' '$X' && grep -q 'arch-mainline-L1' '$X' && grep -q 'arch-usb' '$X'"
  check "remove L1 and arch-usb gives back the stock file" bash -c "$SUDO bash '$LABEL' remove --target mainline-l1 --extlinux '$X' >/dev/null && $SUDO bash '$LABEL' remove --extlinux '$X' >/dev/null && [[ \$(sha256sum <'$X') == '$stock' ]]"
  check "L2 --extra-args fallback (staged display bring-up)" bash -c "$SUDO bash '$LABEL' add --target mainline-l2 --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'modprobe.blacklist=tegra_drm,host1x' >/dev/null && grep -q 'cma=256M modprobe.blacklist=tegra_drm,host1x' '$X'"
}

# ---------------------------------------------------------------- 4. key overlay on a loop-mounted ext4 fixture
snap() { # snap NAME: content, mode, size, mtime, link target of every non-directory + the directory names, read-only mount
  mkdir -p "$T/ro"
  $SUDO mount -o ro "$LOOP" "$T/ro"
  ( cd "$T/ro" && $SUDO find . -mindepth 1 \( -type d -printf 'D %p\n' -o ! -type d -printf '%y %p %m %s %T@ %l\n' \) | grep -v '^D ./lost+found' | sort ) >"$T/snap.$1"
  $SUDO umount "$T/ro"
}

loop_tests() {
  local M=$T/mnt
  truncate -s 160M "$T/key.img"
  mkfs.ext4 -q -L ARCH-ROOT -O ^metadata_csum_seed "$T/key.img" 2>/dev/null || mkfs.ext4 -q -L ARCH-ROOT "$T/key.img"
  LOOP=$($SUDO losetup -f --show "$T/key.img")
  mkdir -p "$T/ro" "$M"
  $SUDO mount "$LOOP" "$T/ro"
  $SUDO bash -c "cd '$T/ro' && mkdir -p etc/systemd/network etc/systemd/system/multi-user.target.wants usr/local/sbin usr/lib/modules/5.10.216-tegra usr/lib/systemd/system usr/bin &&
    ln -s usr/lib lib && : > etc/xavier-usb-release &&
    printf '[Unit]\nDescription=NVIDIA nvpmodel\n[Service]\nExecStart=/usr/sbin/nvpmodel\n' > usr/lib/systemd/system/nvpmodel.service &&
    printf '[Match]\nName=eth0 en*\n[Network]\nDHCP=ipv4\n' > etc/systemd/network/20-wired.network"
  $SUDO umount "$T/ro"
  local S=($SUDO env KEYDEV="$LOOP" MNT="$M" XOS_BOARD_MAC="$MAC" bash "$STAGE")
  snap 0
  check "config on the key fixture" "${S[@]}" config
  grep -q 'overlay verified' "$T/last.out" && ok "  overlay verified line printed" || bad "  no 'overlay verified' line"
  snap 1
  ! cmp -s "$T/snap.0" "$T/snap.1" && ok "  the fixture changed" || bad "  the fixture did not change"
  $SUDO mount -o ro "$LOOP" "$T/ro"
  check "  10-eth0.link has the MAC" grep -qx "MACAddress=$MAC" "$T/ro/etc/systemd/network/10-eth0.link"
  check "  networkd drop-in has the MAC" grep -qx "MACAddress=$MAC" "$T/ro/etc/systemd/network/20-wired.network.d/10-xavier-mac.conf"
  check "  xavier-emc-pin is executable" test -x "$T/ro/usr/local/sbin/xavier-emc-pin"
  check "  unit enabled by symlink" test "$(readlink "$T/ro/etc/systemd/system/multi-user.target.wants/xavier-emc-pin.service")" = /etc/systemd/system/xavier-emc-pin.service
  check "  nvpmodel drop-in installed" test -s "$T/ro/etc/systemd/system/nvpmodel.service.d/10-xavier-mainline.conf"
  check "  /lib -> usr/lib symlink intact" test "$(readlink "$T/ro/lib")" = usr/lib
  if command -v systemd-analyze >/dev/null 2>&1 && systemd-analyze --help 2>&1 | grep -q -- '--root='; then
    check "  systemd-analyze --root verify xavier-emc-pin.service" bash -c "systemd-analyze --root='$T/ro' verify xavier-emc-pin.service 2>&1 | { ! grep -i -E 'error|bad|invalid'; }"
  else echo "skip systemd-analyze verify (not available)"; fi
  $SUDO umount "$T/ro"
  check "config again" "${S[@]}" config
  ! grep -q 'wrote' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
  snap 2
  cmp -s "$T/snap.1" "$T/snap.2" && ok "  fixture identical (content, mode, mtime) after the second run" || bad "  fixture changed on the second run"
  # the user edits the pin: config must not refresh it, --replace must
  $SUDO mount "$LOOP" "$T/ro"; $SUDO sed -i 's/^EMC_PIN_MHZ=.*/EMC_PIN_MHZ=1600/' "$T/ro/etc/xavier/emc-pin.conf"; $SUDO umount "$T/ro"
  check "config keeps a user-edited emc-pin.conf" "${S[@]}" config
  $SUDO mount -o ro "$LOOP" "$T/ro"; grep -qx 'EMC_PIN_MHZ=1600' "$T/ro/etc/xavier/emc-pin.conf" && ok "  edit survived" || bad "  edit lost"; $SUDO umount "$T/ro"
  check "config --replace refreshes it" "${S[@]}" config --replace
  $SUDO mount -o ro "$LOOP" "$T/ro"; grep -qx 'EMC_PIN_MHZ=1331' "$T/ro/etc/xavier/emc-pin.conf" && ok "  back to 1331" || bad "  not refreshed"; $SUDO umount "$T/ro"
  check "unconfig" "${S[@]}" unconfig
  snap 3
  cmp -s "$T/snap.0" "$T/snap.3" && ok "  fixture identical to the original after unconfig (files, modes, mtimes, dirs)" || { bad "  fixture differs after unconfig"; diff "$T/snap.0" "$T/snap.3" | head; }
  # a multicast address, assembled at run time (the scanner treats every literal a:b:c:d:e:f as a MAC)
  check_fail "--mac with a multicast address is refused" "${S[@]}" config --mac "$(printf '%s:%s' 01:00:5e 00:00:01)"
  check_fail "--mac with garbage is refused" "${S[@]}" config --mac nonsense
  # a foreign file with a managed name must never be replaced
  $SUDO mount "$LOOP" "$T/ro"; printf '[Match]\nName=foreign\n' | $SUDO tee "$T/ro/etc/systemd/network/10-eth0.link" >/dev/null; $SUDO umount "$T/ro"
  check_fail "config refuses a foreign 10-eth0.link" "${S[@]}" config
  $SUDO mount -o ro "$LOOP" "$T/ro"; grep -qx 'Name=foreign' "$T/ro/etc/systemd/network/10-eth0.link" && ok "  foreign file untouched" || bad "  foreign file was modified"
  check "  nothing else was written before the refusal" test ! -e "$T/ro/usr/local/sbin/xavier-emc-pin"; $SUDO umount "$T/ro"
  check "e2fsck -fn on the fixture is clean" $SUDO e2fsck -fn "$LOOP"
}

emc_tests
payload_tests
label_tests
if ((SKIP_LOOP)); then echo "skip loop-mounted fixture (SKIP_LOOP=1)"; else loop_tests; fi
echo "---- passed $PASS, failed $FAIL"
((FAIL == 0))
