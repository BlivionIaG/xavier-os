#!/usr/bin/env bash
# e1_serial.sh - serial capture, extlinux-menu key press and log waits for the Xavier debug console. Runs ON THE BUILD HOST (the machine
# that reads the board UART; needs sudo for $TTY). Owner: E1Boot. Why: every mainline boot step needs exactly one tty reader, a fresh
# log file, and the menu digit sent inside L4TLauncher's 3 s window (report 14, 07 section 4 step 7).
#
#   e1_serial.sh start NAME          stop every `cat /dev/ttyUSB3` reader, open a NEW log ~/$XOS_BUILDER_DIR/serial/NAME-<UTC>.log,
#                                    start one reader (stty 115200 8N1 raw), remember the path in ~/$XOS_BUILDER_DIR/serial/current
#   e1_serial.sh pick DIGIT [SECS]   wait (default 300 s) for a NEW "Press 0-N within" line in the current log, then send DIGIT once.
#                                    One-shot: the next boot (default label) is NOT pressed. Result in ~/$XOS_BUILDER_DIR/serial/pick.out
#   e1_serial.sh await REGEX [SECS]  wait (default 120 s) for REGEX in the log text written after this command started; exit 0/1
#   e1_serial.sh show [N]            last N (default 60) log lines, CRs stripped
#   e1_serial.sh stop                stop the reader(s)
# The serial password (on the build host, ~/$XOS_BUILDER_DIR/usb/serial-password) is never read or printed by this script.
set -euo pipefail

PROG=e1_serial.sh
TTY=${TTY:-${XOS_SERIAL_DEVICE:-/dev/ttyUSB3}}
DIR=${DIR:-$HOME/${XOS_BUILDER_DIR:-xavier-build}/serial}
die() { echo "$PROG: $*" >&2; exit 1; }

current() { [[ -f $DIR/current ]] || die "no $DIR/current: run 'start NAME' first"; cat "$DIR/current"; }

stop_readers() {
  local pid ppid pargs
  while read -r pid; do
    [[ -n $pid ]] || continue
    ppid=$(ps -o ppid= -p "$pid" | tr -d ' ')
    pargs=$(ps -o args= -p "$ppid" 2>/dev/null || true)
    # `sudo nohup sh -c "cat TTY >> LOG"`: take the wrapper shell down first so it cannot be restarted
    if [[ $pargs == "sh -c "*"$TTY"* ]]; then sudo kill "$ppid" 2>/dev/null || true; fi
    sudo kill "$pid" 2>/dev/null || true
  done < <(ps -eo pid=,args= | awk -v t="$TTY" '$2=="cat" && $3==t {print $1}')   # not pgrep -f: over ssh it matches the ssh shell itself
  sleep 0.3
  if ps -eo args= | awk -v t="$TTY" '$1=="cat" && $2==t {f=1} END{exit !f}'; then die "a reader of $TTY is still running"; fi
}

cmd=${1:-}
[[ -n $cmd ]] || { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift
case $cmd in
  start)
    name=${1:?start needs a NAME, e.g. e1-mainline}
    [[ -c $TTY ]] || die "$TTY missing: debug USB cable?"
    mkdir -p "$DIR"
    stop_readers
    log=$DIR/$name-$(date -u +%Y%m%dT%H%M%SZ).log
    : >"$log"
    sudo stty -F "$TTY" 115200 cs8 -parenb -cstopb -crtscts -ixon -ixoff raw -echo
    sudo nohup sh -c "exec cat $TTY >> $log" >/dev/null 2>&1 &
    sleep 0.5
    echo "$log" >"$DIR/current"
    echo "reader started, log $log"
    ;;
  pick)
    digit=${1:?pick needs a DIGIT}; secs=${2:-300}
    [[ $digit =~ ^[0-9]$ ]] || die "DIGIT must be one decimal digit"
    log=$(current)
    off=$(stat -c %s "$log")
    end=$((SECONDS + secs)); t0=$SECONDS
    : >"$DIR/pick.out"
    while ((SECONDS < end)); do
      line=$(tail -c +$((off + 1)) "$log" | tr -d '\r' | grep -a "Press 0-" | tail -1 || true)
      if [[ -n $line ]]; then
        printf '%s' "$digit" | sudo tee "$TTY" >/dev/null
        echo "sent $digit at $(date -u +%T) after $((SECONDS - t0))s: $line" >"$DIR/pick.out"
        exit 0
      fi
      sleep 0.1
    done
    echo "timeout: no new menu line within ${secs}s" >"$DIR/pick.out"
    exit 1
    ;;
  await)
    re=${1:?await needs a REGEX}; secs=${2:-120}
    log=$(current)
    off=$(stat -c %s "$log")
    end=$((SECONDS + secs))
    while ((SECONDS < end)); do
      if tail -c +$((off + 1)) "$log" | tr -d '\r' | grep -a -q -E -- "$re"; then echo "match: $re"; exit 0; fi
      sleep 1
    done
    echo "no match for '$re' within ${secs}s"
    exit 1
    ;;
  show) log=$(current); tr -d '\r' <"$log" | tail -n "${1:-60}" ;;
  stop) stop_readers; echo "readers stopped" ;;
  *) die "unknown command '$cmd' (start|pick|await|show|stop)" ;;
esac
