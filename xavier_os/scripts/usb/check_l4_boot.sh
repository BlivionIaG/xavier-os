#!/usr/bin/env bash
# check_l4_boot.sh - ON THE BOARD, after one boot: did it come up right AND is the UEFI retry counter back at its reset value?
#
# Why: ADR 0013 gates G1/G3/G4 / report 26 section 7. Every boot of the evidence runs ends with this one script, and the driver
#      (l4_cycle.sh) refuses to issue the NEXT reboot unless this one printed RC_POST=3 (the register is invalid after a verify,
#      so nvbootctrl shows Max = 3): that is the "never more than one unverified start" guarantee by construction.
# Usage: sudo bash check_l4_boot.sh --expect-kernel GLOB [--label TEXT] [--out FILE] [--reader PATH] [--autoload PATH]
#          [--manual-verify [--expect-pre N]] [--desktop] [--cuda] [--no-wait-verifier]
#   --manual-verify  the verifier unit is gated off for this kernel (drop-in): read the counter BEFORE (expect --expect-pre, default 2),
#                    run `nvbootctrl verify` ONCE by hand, read AFTER. Without it the unit must have run by itself (the normal case).
#   --desktop        also require Hyprland running and a grim screenshot of the RENDERED desktop (wallpaper + bar: >= 10000 colours, sd >= 0.05;
#                    retried every 5 s for up to 120 s: an early frame with only notification layers has ~2800 colours and does not count)
#   --cuda           also run the cached cuda_sanity binary (DEVICE sm=7.2, VECADD PASS, SGEMM PASS)
# Output: TSV lines `ID<TAB>PASS|FAIL|INFO<TAB>note` on stdout (and --out), `RC_PRE=` / `RC_POST=` lines, final `SUMMARY fails=N`.
#         Exit status = number of FAIL lines. Changes nothing (writes only --out and a screenshot under /var/tmp) except the one
#         `nvbootctrl verify` of --manual-verify. Never touches /dev/mem, /dev/kmem, /dev/port itself: the counter is read by
#         retry_counter_read.sh (nvbootctrl's own single word access) and verify is nvbootctrl's.
# Owner: RetryCounter.
set -uo pipefail
export LC_ALL=C
HERE=$(cd "$(dirname "$0")" && pwd)
EXPECT="" LABEL="" OUT="" READER="$HERE/retry_counter_read.sh" AUTOLOAD="" MANUAL=0 PRE=2 DESKTOP=0 CUDA=0 WAITV=1
while (($#)); do
  case $1 in
    --expect-kernel) EXPECT=${2:?}; shift 2 ;;
    --label) LABEL=${2:?}; shift 2 ;;
    --out) OUT=${2:?}; shift 2 ;;
    --reader) READER=${2:?}; shift 2 ;;
    --autoload) AUTOLOAD=${2:?}; shift 2 ;;
    --manual-verify) MANUAL=1; shift ;;
    --expect-pre) PRE=${2:?}; shift 2 ;;
    --desktop) DESKTOP=1; shift ;;
    --cuda) CUDA=1; shift ;;
    --no-wait-verifier) WAITV=0; shift ;;
    -h | --help) sed -n '2,19p' "$0"; exit 0 ;;
    *) echo "check_l4_boot.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
[[ -n $EXPECT ]] || { echo "check_l4_boot.sh: --expect-kernel GLOB is required" >&2; exit 2; }
((EUID == 0)) || exec sudo -n bash "$0" "$@"
[[ -z $OUT ]] || : >"$OUT"
FAILS=0
res() { local id=$1 r=$2; shift 2; if [[ -n $OUT ]]; then printf '%s\t%s\t%s\n' "$id" "$r" "$*" | tee -a "$OUT"; else printf '%s\t%s\t%s\n' "$id" "$r" "$*"; fi; [[ $r != FAIL ]] || FAILS=$((FAILS + 1)); }
pass() { res "$1" PASS "${@:2}"; }
fail() { res "$1" FAIL "${@:2}"; }
info() { res "$1" INFO "${@:2}"; }
emit() { if [[ -n $OUT ]]; then echo "$*" | tee -a "$OUT"; else echo "$*"; fi; }
sp() { systemctl show "$1" -p "$2" --value 2>/dev/null; }
read_count() { local o; o=$(bash "$READER" --label "${LABEL:-check}" 2>&1) || { echo "ERR"; return 1; }; sed -n 's/^RETRY_COUNT_A=//p' <<<"$o"; }

kr=$(uname -r)
# shellcheck disable=SC2053
[[ $kr == $EXPECT ]] && pass K01 "kernel $kr matches $EXPECT, boot_id $(cat /proc/sys/kernel/random/boot_id), up $(cut -d' ' -f1 /proc/uptime) s" || fail K01 "kernel $kr does not match $EXPECT"
info K02 "label=${LABEL:-} cmdline=$(tr -s ' ' </proc/cmdline | cut -c1-260)"

# ---- the verifier and the counter ------------------------------------------------------------------------------------------------
u=nv-update-verifier.service
if ((MANUAL)); then
  st=$(sp $u ActiveState); cond=$(sp $u ConditionResult)
  [[ $st != active ]] && pass V01 "$u did not run by itself on this kernel (ActiveState=$st ConditionResult=$cond): the drop-in gate works" || fail V01 "$u is active although it should be gated off here"
  pre=$(read_count); emit "RC_PRE=$pre"
  [[ $pre == "$PRE" ]] && pass R01 "counter BEFORE verify = $pre (expected $PRE: Max 3 minus this start)" || fail R01 "counter BEFORE verify = ${pre:-?}, expected $PRE: the counter model is wrong, stop"
  vo=$(timeout 30 nvbootctrl verify 2>&1); vrc=$?
  [[ $vrc -eq 0 ]] && pass V02 "nvbootctrl verify rc 0 ($(tr '\n' ' ' <<<"$vo"| cut -c1-120))" || fail V02 "nvbootctrl verify rc $vrc: $vo"
else
  if ((WAITV)); then for _ in $(seq 1 75); do [[ $(sp $u ActiveState) == active || $(sp $u ActiveState) == failed ]] && break; sleep 2; done; fi
  st=$(sp $u ActiveState); rs=$(sp $u Result); xs=$(sp $u ExecMainStatus)
  [[ $st == active && $rs == success && $xs == 0 ]] && pass V01 "$u ran by itself: ActiveState=$st Result=$rs ExecMainStatus=$xs, entered $(sp $u ActiveEnterTimestamp)" || fail V01 "$u ActiveState=$st Result=$rs ExecMainStatus=$xs"
fi
post=$(read_count); emit "RC_POST=$post"
[[ $post == 3 ]] && pass R02 "counter AFTER verify = 3 (register invalid -> Max): the verify took effect" || fail R02 "counter AFTER verify = ${post:-?} (expected 3): the verify did NOT reset the counter, stop"

# ---- system state ----------------------------------------------------------------------------------------------------------------
sys=$(systemctl is-system-running 2>/dev/null || true); failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
if [[ -z $failed ]]; then pass S01 "no failed units (is-system-running: $sys)"
elif [[ $failed == "nvpmodel.service " ]]; then info S01 "only the known nvpmodel.service failed on a mainline kernel (is-system-running: $sys)"
else fail S01 "failed units: $failed"; fi
jerr=$(journalctl -b -p err --no-pager -o cat 2>/dev/null | sed 's/[0-9a-f]\{8,\}/N/g; s/[0-9]\+/N/g' | sort | uniq -c | sort -rn)
nj=$(grep -c . <<<"$jerr" || true)
info J01 "journal -p err this boot: $nj distinct lines (kept in the evidence file)"
[[ -n $OUT ]] && printf '%s\n' "$jerr" >"${OUT%.tsv}.journal-err.txt"
bad=$(dmesg 2>/dev/null | grep -ciE 'oops|BUG:|Call trace|kernel panic|Unable to handle|EXT4-fs (error|warning)|I/O error|nvme[0-9n]*: (I/O .*timeout|controller is down)' || true)
[[ ${bad:-0} == 0 ]] && pass D01 "dmesg: no oops/BUG/call trace/EXT4 error/NVMe timeout" || fail D01 "dmesg has $bad suspicious line(s)"

# ---- GPU stack (L4) --------------------------------------------------------------------------------------------------------------
if [[ -n $AUTOLOAD && -r $AUTOLOAD ]]; then
  al=$(bash "$AUTOLOAD" 2>/dev/null); alf=$(grep -c $'\tFAIL\t' <<<"$al" || true)
  [[ $alf == 0 ]] && pass G01 "check_l4_autoload.sh: $(grep -c $'\tPASS\t' <<<"$al") PASS, 0 FAIL" || fail G01 "check_l4_autoload.sh: $alf FAIL: $(grep $'\tFAIL\t' <<<"$al" | cut -c1-200 | tr '\n' ';')"
  [[ -n $OUT ]] && printf '%s\n' "$al" >"${OUT%.tsv}.autoload.tsv"
fi

# ---- desktop ---------------------------------------------------------------------------------------------------------------------
# This runs on the board, where the config file is not copied: the desktop login user comes from the environment (XOS_USER, as exported by the caller).
tu=${TARGET_USER:-${XOS_USER:-}}
if ((DESKTOP)) && [[ -z $tu ]]; then fail H00 "set XOS_USER (the desktop login user) in the environment of this script: --desktop cannot guess it"; DESKTOP=0; fi
if ((DESKTOP)); then
  uid=$(id -u "$tu" 2>/dev/null || echo 1000)
  hp=""; for _ in $(seq 1 45); do hp=$(pgrep -x Hyprland | head -1); [[ -n $hp ]] && break; sleep 2; done
  if [[ -z $hp ]]; then fail H01 "no Hyprland process after 90 s"
  else
    pass H01 "Hyprland pid $hp up $(ps -o etimes= -p "$hp" | tr -d ' ') s, owner $(ps -o user= -p "$hp")"
    sig=$(ls -1t "/run/user/$uid/hypr" 2>/dev/null | head -1); wd=$(ls -1t "/run/user/$uid"/wayland-[0-9]* 2>/dev/null | grep -v '\.lock$' | head -1 | xargs -r basename)
    shot=/var/tmp/l4-check-$(date -u +%Y%m%dT%H%M%SZ).png; ok=0
    for _ in $(seq 1 24); do
      sleep 5
      runuser -u "$tu" -- env XDG_RUNTIME_DIR="/run/user/$uid" HOME="$(getent passwd "$tu" | cut -d: -f6)" WAYLAND_DISPLAY="$wd" HYPRLAND_INSTANCE_SIGNATURE="$sig" grim "$shot" >/dev/null 2>&1 || continue
      stats=$(magick identify -format 'geometry=%wx%h colors=%k mean=%[fx:mean] sd=%[fx:standard_deviation]' "$shot" 2>/dev/null) || continue
      colors=$(sed -n 's/.*colors=\([0-9]*\).*/\1/p' <<<"$stats"); sd=$(sed -n 's/.*sd=\([0-9.e-]*\).*/\1/p' <<<"$stats")
      if awk -v c="${colors:-0}" -v s="${sd:-0}" 'BEGIN{exit !(c >= 10000 && s >= 0.05)}'; then ok=1; break; fi
    done
    ((ok)) && pass H02 "grim screenshot $shot: $stats" || fail H02 "grim screenshot empty/black or failed: ${stats:-no stats} ($shot)"
    info H03 "HDMI-A-1 status=$(cat /sys/class/drm/card0-HDMI-A-1/status 2>/dev/null) enabled=$(cat /sys/class/drm/card0-HDMI-A-1/enabled 2>/dev/null) mode=$(head -1 /sys/class/drm/card0-HDMI-A-1/modes 2>/dev/null)"
  fi
fi

# ---- CUDA ------------------------------------------------------------------------------------------------------------------------
if ((CUDA)); then
  exe=$(ls -1t /var/tmp/xavier-validate-cuda_sanity-* 2>/dev/null | grep -v '\.tmp$' | head -1)
  if [[ -z $exe ]]; then fail C01 "no cached cuda_sanity binary under /var/tmp"
  else
    if command -v xavier-cuda-env >/dev/null 2>&1; then cenv=xavier-cuda-env; else cenv=cuda-12.2-env; fi
    co=$(timeout 120 $cenv "$exe" 2>&1); crc=$?
    [[ $crc -eq 0 && $co == *"sm=7.2"* && $co == *"VECADD PASS"* && $co == *"SGEMM PASS"* ]] && pass C01 "CUDA: $(tr '\n' ';' <<<"$co" | cut -c1-200)" || fail C01 "CUDA sanity rc $crc: $(tr '\n' ';' <<<"$co" | cut -c1-200)"
  fi
fi
emit "SUMMARY fails=$FAILS"
exit "$FAILS"
