#!/usr/bin/env bash
# l4_cycle.sh - ONE guarded warm reboot of the board into a chosen entry, then the full check of that boot (ADR 0013 gates G1-G4)
#
# Run from the workstation (not on the board); needs ssh to the board and to the build host (serial capture already started with
# `e1_serial.sh start NAME` for the phase: this script never starts/stops the reader).
# What it does, in this order:
#   1. GUARD (the "never more than one unverified start" rule, by construction): reads the retry counter on the board now with
#      retry_counter_read.sh; anything but 3 (= the last boot's verify took effect) -> refuses, no reboot, exit 4.
#   2. arms the one-shot menu key on the build host (--digit D; empty = press nothing, the DEFAULT label boots) and the serial 'login:' wait,
#   3. `systemctl reboot` (a warm reset = exactly one UEFI start), waits for the new boot_id on ssh (limit --ssh-limit, default 600 s;
#      on timeout it saves the serial tail and exits 3: STOP, report, ask for a cold power cycle - never retry blindly),
#   4. runs check_l4_boot.sh on the board (kernel, verifier, counter == 3 after verify, units, dmesg, optional desktop/CUDA) and
#      stores TSV, journal, autoload TSV and the filtered serial lines under --evidence.
# Usage: l4_cycle.sh --tag TAG --expect-kernel GLOB --evidence DIR [--digit D] [--manual-verify [--expect-pre N]]
#          [--desktop] [--cuda] [--autoload] [--ssh-limit S]
# Exit: 0 all checks passed; 1 a check failed (the board is up; stop the sequence and report); 3 no ssh in time; 4 guard refused.
# Prereqs on the board: ~/rc/{retry_counter_read.sh,check_l4_boot.sh,check_l4_autoload.sh} (deployed by the caller).
# Owner: RetryCounter.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$HERE/../../ship/lib/xos-env.sh"
BDIR=$(xos_cfg XOS_BUILDER_DIR || echo xavier-build)
SERIAL="bash ~/$BDIR/e1_serial.sh"
TAG="" EXPECT="" EVID="" DIGIT="" MAN="" PRE="" FLAGS="" LIMIT=600 GSTDIN=0 NOCHK=0
while (($#)); do
  case $1 in
    --tag) TAG=${2:?}; shift 2 ;;
    --expect-kernel) EXPECT=${2:?}; shift 2 ;;
    --evidence) EVID=${2:?}; shift 2 ;;
    --digit) DIGIT=${2-}; shift 2 ;;
    --manual-verify) MAN="--manual-verify"; shift ;;
    --expect-pre) PRE="--expect-pre ${2:?}"; shift 2 ;;
    --desktop) FLAGS+=" --desktop"; shift ;;
    --cuda) FLAGS+=" --cuda"; shift ;;
    --autoload) FLAGS+=" --autoload ~/rc/check_l4_autoload.sh"; shift ;;
    --ssh-limit) LIMIT=${2:?}; shift 2 ;;
    --guard-stdin) GSTDIN=1; shift ;;
    --no-check) NOCHK=1; shift ;;
    -h | --help) sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "l4_cycle.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
[[ -n $TAG && -n $EXPECT && -n $EVID ]] || { echo "l4_cycle.sh: --tag, --expect-kernel and --evidence are required" >&2; exit 2; }
[[ -z $DIGIT || $DIGIT =~ ^[0-9]$ ]] || { echo "l4_cycle.sh: --digit must be one digit or empty" >&2; exit 2; }
mkdir -p "$EVID"
if [[ -z ${BOARD_SSH:-} ]]; then
  BOARD_HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST BOARD XOS_BOARD_HOST) || exit 2
  BOARD="ssh -o BatchMode=yes -o ConnectTimeout=4 $BOARD_HOST"
else BOARD=$BOARD_SSH; fi
# The serial console reader is a second machine that logs the board's UART (see e1_serial.sh). A stranger needs their own serial setup:
# XOS_SERIAL_SSH = the ssh command prefix that reaches it. It is optional for every script that does not need the serial console.
SERIAL_SSH=$(xos_need_cfg "the ssh command prefix of the machine that reads the board's serial console; you need your own serial setup for this script" XOS_SERIAL_SSH) || exit 2
board() { $BOARD "$@"; }

# 1. guard
if ((GSTDIN)); then   # the running boot has no ~/rc (e.g. the USB key's rootfs): feed the reader over stdin
  g=$(board "sudo bash -s -- --label '$TAG-guard'" 2>&1 <"$HERE/retry_counter_read.sh"); grc=$?
else
  g=$(board "sudo bash ~/rc/retry_counter_read.sh --label '$TAG-guard' --log ~/rc/rc.log" 2>&1 </dev/null); grc=$?
fi
cnt=$(sed -n 's/^RETRY_COUNT_A=//p' <<<"$g")
if ((grc != 0)) || [[ $cnt != 3 ]]; then
  echo "l4_cycle[$TAG]: GUARD REFUSES: counter is '${cnt:-unreadable}' (rc $grc), not 3: the last start has no proven verify. NOT rebooting." >&2
  printf '%s\n' "$g" >"$EVID/$TAG.guard-refused.txt"; exit 4
fi
echo "l4_cycle[$TAG]: guard ok (counter 3 before this reboot); target digit '${DIGIT:-none}', expect kernel $EXPECT"
bid0=$(board 'cat /proc/sys/kernel/random/boot_id' </dev/null 2>/dev/null)
k0=$(board 'uname -r' </dev/null 2>/dev/null)

# 2. arm serial helpers on the build host
$SERIAL_SSH "$SERIAL await 'login: ' $((LIMIT + 60))" </dev/null >"/tmp/l4cycle.await.$$" 2>&1 &
aw=$!
if [[ -n $DIGIT ]]; then $SERIAL_SSH "$SERIAL pick $DIGIT 420" </dev/null >"/tmp/l4cycle.pick.$$" 2>&1 & pk=$!; else pk=""; fi
sleep 1.5
soff=$($SERIAL_SSH "stat -c %s \$(cat ~/$BDIR/serial/current)" </dev/null 2>/dev/null); soff=${soff:-0}
t0=$(date +%s)
board 'sync; sudo systemctl reboot' </dev/null >/dev/null 2>&1 || true
up=0; bid1=""
for _ in $(seq 1 $((LIMIT / 3))); do
  sleep 3
  bid1=$(board 'cat /proc/sys/kernel/random/boot_id' </dev/null 2>/dev/null || true)
  [[ -n $bid1 && $bid1 != "$bid0" ]] && { up=1; break; }
done
t1=$(date +%s)
if ((!up)); then
  echo "l4_cycle[$TAG]: STOP: no ssh from a new boot within ${LIMIT}s after the reboot (from kernel $k0, key '${DIGIT:-none}')." >&2
  $SERIAL_SSH "$SERIAL show 300" </dev/null 2>&1 | grep -a -v -i 'password' >"$EVID/$TAG.serial-timeout.txt"
  echo "l4_cycle[$TAG]: serial tail saved to $EVID/$TAG.serial-timeout.txt; report, and ask for a COLD power cycle (primary/key recover that way)." >&2
  exit 3
fi
ssh_s=$((t1 - t0))
wait "$aw" 2>/dev/null; login_ok=$?
[[ -z $pk ]] || { wait "$pk" 2>/dev/null; true; }
if [[ -n $DIGIT ]]; then pick_res=$($SERIAL_SSH "cat ~/$BDIR/serial/pick.out" </dev/null 2>/dev/null | cut -c1-160); else pick_res="no key pressed (DEFAULT label)"; fi
echo "l4_cycle[$TAG]: new boot on ssh after ${ssh_s}s; serial login line seen: $([[ $login_ok == 0 ]] && echo yes || echo no); pick: ${pick_res:-n/a}"
sleep 5

# 4. check
if ((NOCHK)); then   # boot without ~/rc (USB key rootfs): record the basics only, the caller checks by hand over ssh
  board 'printf "BOOTINFO kernel %s root %s\n" "$(uname -r)" "$(findmnt -no SOURCE /)"; systemctl show nv-update-verifier.service -p ActiveState -p Result -p ExecMainStatus -p ConditionResult | tr "\n" " "; echo; command -v nvbootctrl' </dev/null >"$EVID/$TAG.tsv" 2>"$EVID/$TAG.stderr"; crc=0
else
board "sudo bash ~/rc/check_l4_boot.sh --expect-kernel '$EXPECT' --label '$TAG' --out /tmp/$TAG.tsv --reader ~/rc/retry_counter_read.sh $MAN $PRE $FLAGS" </dev/null >"$EVID/$TAG.tsv" 2>"$EVID/$TAG.stderr"
crc=$?
for f in journal-err.txt autoload.tsv; do board "cat /tmp/$TAG.$f 2>/dev/null" </dev/null >"$EVID/$TAG.$f" 2>/dev/null || true; [[ -s $EVID/$TAG.$f ]] || rm -f "$EVID/$TAG.$f"; done
fi
$SERIAL_SSH "tail -c +$((soff + 1)) \$(cat ~/$BDIR/serial/current)" </dev/null 2>/dev/null | LC_ALL=C tr -d '\r' | LC_ALL=C grep -a -E 'Press 0-|L4TLauncher|Attempting|Linux version|login:|ExtLinux|Booting|Loading|EFI stub|nv-update|Reached target Multi-User' | LC_ALL=C grep -a -v -i password | head -60 >"$EVID/$TAG.serial-key-lines.txt"
echo "RESULT tag=$TAG digit=${DIGIT:-none} kernel=$(grep -a -o 'kernel [^ ]*' "$EVID/$TAG.tsv" | head -1) ssh_s=$ssh_s login_seen=$([[ $login_ok == 0 ]] && echo yes || echo no) check_fails=$crc $(grep -a -E '^RC_(PRE|POST)=' "$EVID/$TAG.tsv" | tr '\n' ' ')" | tee -a "$EVID/cycles.log"
rm -f "/tmp/l4cycle.await.$$" "/tmp/l4cycle.pick.$$"
((crc == 0)) || { grep -a "$(printf '\tFAIL\t')" "$EVID/$TAG.tsv" >&2; exit 1; }
exit 0
