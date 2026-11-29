#!/usr/bin/env bash
# retry_counter_read.sh - print the UEFI rootfs retry count of slot A through the UNMODIFIED nvbootctrl ("Option R")
#
# Why: report 26 section 6.2. The count lives in the PMC scratch word SR_RF (0x0C39041C), not in a UEFI variable.
#      `nvbootctrl -t rootfs dump-slots-info` prints it, but only when the locked variable RootfsRedundancyLevel is 1
#      (ours is 0), and under efi=noruntime it cannot read any variable at all. This script gives nvbootctrl a private,
#      synthetic view of the six variables it asks for, in a private mount namespace: the real efivarfs is never touched
#      and nothing outside the namespace changes. nvbootctrl then does what it always does: ONE aligned 32-bit load at
#      0x0C39041C (verified by a qemu-user strace of the same binary against a fake file, test_retry_counter_fixture.sh).
# What it NEVER does: no `verify`, no write of any kind, and it contains no physical-memory access of its own: the only
#      hardware access is nvbootctrl's own single word load. It runs nvbootctrl exactly ONCE per invocation.
# Usage:   sudo retry_counter_read.sh [--label TEXT] [--log FILE]
#   prints:  RETRY_COUNT_A=<0-3>  (the current slot's count after the last UEFI start; 3 right after a `verify`,
#            because the register is then invalid and nvbootctrl prints RootfsRetryCountMax instead; after a real UEFI
#            start the count is at most Max-1 = 2, so 3 means "invalid register = verified/reset")
#            plus the verbatim nvbootctrl output, and appends one RC|time|label|kernel|count line to --log.
#   exit 0 = printed a count; 1 = nvbootctrl failed or printed something unexpected (nothing is retried); 2 = usage/guard.
# Test hooks (fixtures only): RC_NVBOOTCTRL (command, default `nvbootctrl`), RC_EFIVARS (default /sys/firmware/efi/efivars).
# Owner: RetryCounter.
set -uo pipefail

ARGS=("$@")
LABEL="" LOG=""
while (($#)); do
  case $1 in
    --label) LABEL=${2:?}; shift 2 ;;
    --log) LOG=${2:?}; shift 2 ;;
    -h | --help) sed -n '2,22p' "$0"; exit 0 ;;
    *) echo "retry_counter_read.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done

if ((EUID != 0)); then
  exec sudo -n env "PATH=$PATH" RC_NVBOOTCTRL="${RC_NVBOOTCTRL:-}" RC_EFIVARS="${RC_EFIVARS:-}" bash "$0" "${ARGS[@]}"
fi
EFIVARS=${RC_EFIVARS:-/sys/firmware/efi/efivars}
NVB=${RC_NVBOOTCTRL:-nvbootctrl}
command -v unshare >/dev/null || { echo "retry_counter_read.sh: unshare missing" >&2; exit 2; }
[[ -n $LOG && $LOG == /dev/* ]] && { echo "retry_counter_read.sh: refusing a log under /dev" >&2; exit 2; }

G=781e084c-a330-417c-b678-38e696380cb9
D=$(mktemp -d /run/rc-synth.XXXXXX) || exit 2
trap 'rm -rf "$D"' EXIT
# every variable is 8 bytes: attributes 06 00 00 00 (BS+RT) + 4 data bytes. Values are neutral: A/B "on" only for this view,
# current slot A, both statuses normal, Max 3. Nothing here is read from or written to the real variable store.
mk() { printf '\x06\x00\x00\x00' >"$D/$1-$G"; printf "\\x0$2\\x00\\x00\\x00" >>"$D/$1-$G"; }
mk RootfsRedundancyLevel 1; mk BootChainOsCurrent 0; mk BootChainFwCurrent 0
mk RootfsStatusSlotA 0; mk RootfsStatusSlotB 0; mk RootfsRetryCountMax 3

# runs inside the private namespace: make the synthetic directory the only thing nvbootctrl can see, check it, run it once
inner() {
  if [[ -d $EFIVARS ]]; then
    mount --bind "$D" "$EFIVARS" || exit 2
  else
    # no efivars directory (some noruntime configurations): shadow the parent with a tmpfs and create it there
    P=$(dirname "$EFIVARS")
    [[ -d $P ]] || { echo "retry_counter_read.sh: $P does not exist, no way to present variables" >&2; exit 2; }
    mount -t tmpfs tmpfs "$P" || exit 2
    mkdir -p "$EFIVARS" && mount --bind "$D" "$EFIVARS" || exit 2
  fi
  n=$(find "$EFIVARS" -maxdepth 1 -type f | wc -l)
  [[ $n -eq 6 ]] || { echo "retry_counter_read.sh: synthetic view has $n files, expected 6" >&2; exit 2; }
  find "$EFIVARS" -maxdepth 1 -type f -printf '%s\n' | grep -qvx 8 && { echo "retry_counter_read.sh: a synthetic file is not 8 bytes" >&2; exit 2; }
  exec timeout 20 $NVB -t rootfs dump-slots-info
}
export D EFIVARS NVB G
OUT=$(unshare -m --propagation private bash -c "$(declare -f inner); inner" 2>&1)
RC=$?
KERNEL=$(uname -r)
cnt=$(printf '%s\n' "$OUT" | sed -n 's/^slot: 0,[[:space:]]*retry_count: \([0-3]\),.*/\1/p')
printf '%s\n' "$OUT"
if ((RC != 0)) || [[ -z $cnt ]]; then
  echo "retry_counter_read.sh: nvbootctrl exit $RC and no 'slot: 0, retry_count: N' line; nothing retried" >&2
  [[ -n $LOG ]] && printf 'RC|%s|%s|kernel=%s|count=ERROR|exit=%s\n' "$(date -u +%FT%TZ)" "$LABEL" "$KERNEL" "$RC" >>"$LOG"
  exit 1
fi
echo "RETRY_COUNT_A=$cnt"
[[ -n $LOG ]] && printf 'RC|%s|%s|kernel=%s|count=%s\n' "$(date -u +%FT%TZ)" "$LABEL" "$KERNEL" "$cnt" >>"$LOG"
exit 0
