#!/usr/bin/env bash
# capture_desktop_evidence.sh - non-visual evidence that the Omarchy/Hyprland session on the TV is alive (nobody has to look at it).
# Purpose: one read-mostly snapshot of a running Hyprland session on the Xavier: kernel, DRM connector state, hyprctl
#   version/monitors/layers/clients/devices, a grim screenshot with pixel statistics (a black or empty frame shows up as sd=0 / 1 colour),
#   load, memory, temperatures, EMC rate, input devices, session/journal excerpts, wayvnc status. Safe on any kernel: sections that need
#   a session or a mainline-only interface say so and continue.
# Why: report 18 (evidence for "Hyprland is running on the TV"); screenshots stay on the board in --out, copy them off for the report.
# Usage: sudo bash capture_desktop_evidence.sh [--user NAME] [--out /var/tmp/xavier-omarchy-evidence] [--tag NAME] [--cpu-sample SECONDS]
#   --user NAME  the session owner (default: $TARGET_USER, else XOS_USER from the environment or ~/.config/xavier-os/config; required)
# Output: a text report on stdout, the screenshot as <out>/<tag>-<UTC>.png, the report as <out>/<tag>-<UTC>.txt.
# Changes nothing except the files in --out (screenshot, report) and the transient grim process. No nvpmodel, clocks, services.
# Owner: OmarchyInstall.
set -uo pipefail
export LC_ALL=C
PROG=capture_desktop_evidence.sh
# The user's values: the environment and, in a checkout, ~/.config/xavier-os/config. Copied to the board ALONE there is no lib: only the environment and --user are read.
_xe=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../ship/lib/xos-env.sh
if [[ -r $_xe ]]; then
  # shellcheck source=../../ship/lib/xos-env.sh
  . "$_xe"
else
  xos_cfg() { local v=${1:-}; v=${!v:-}; [[ -n $v ]] && printf '%s' "$v"; }
  xos_need_cfg() { local v; v=$(xos_cfg "$2") && { printf '%s' "$v"; return 0; }; printf '%s: set %s in the environment (%s)\n' "${0##*/}" "$2" "$1" >&2; return 2; }
fi
TARGET_USER=${TARGET_USER:-}
OUT=/var/tmp/xavier-omarchy-evidence
TAG=desktop
CPU_SAMPLE=5
while (($#)); do
  case $1 in
    --user) TARGET_USER=${2:?}; shift 2 ;;
    --out) OUT=${2:?}; shift 2 ;;
    --tag) TAG=${2:?}; shift 2 ;;
    --cpu-sample) CPU_SAMPLE=${2:?}; shift 2 ;;
    -h | --help) sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "$PROG: unknown option $1" >&2; exit 2 ;;
  esac
done
[[ -n $TARGET_USER ]] || TARGET_USER=$(xos_need_cfg "the account that owns the session; or pass --user NAME" XOS_USER) || exit 2
((EUID == 0)) || { echo "$PROG: run as root (sudo)" >&2; exit 1; }
uid=$(id -u "$TARGET_USER") || exit 1
ts=$(date -u +%Y%m%dT%H%M%SZ)
mkdir -p "$OUT"; chown "$TARGET_USER" "$OUT" 2>/dev/null || true
REPORT=$OUT/$TAG-$ts.txt
exec > >(tee "$REPORT") 2>&1

sec() { printf '\n##### %s\n' "$*"; }
run() { printf '$ %s\n' "$*"; "$@" 2>&1 | head -n "${LINES_MAX:-60}"; return 0; }
asuser() { # run a command as the session user with the session's runtime dir and Hyprland instance
  runuser -u "$TARGET_USER" -- env XDG_RUNTIME_DIR="/run/user/$uid" HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)" \
    ${WAYLAND_DISPLAY:+WAYLAND_DISPLAY=$WAYLAND_DISPLAY} ${HYPRLAND_INSTANCE_SIGNATURE:+HYPRLAND_INSTANCE_SIGNATURE=$HYPRLAND_INSTANCE_SIGNATURE} "$@"
}

sec "identity"
echo "date: $(date -u +%FT%TZ)"; echo "kernel: $(uname -r)"; echo "uptime: $(uptime)"; echo "cmdline: $(cat /proc/cmdline)"
echo "nproc: $(nproc)  online: $(cat /sys/devices/system/cpu/online)"

sec "drm / display"
for c in /sys/class/drm/card*-*; do
  [[ -e $c/status ]] || continue
  printf '%s status=%s enabled=%s\n' "${c##*/}" "$(cat "$c/status")" "$(cat "$c/enabled" 2>/dev/null)"
done
ls -l /dev/dri /dev/dri/by-path 2>&1 | head -20

sec "login sessions"
run loginctl list-sessions --no-legend
for s in $(loginctl list-sessions --no-legend 2>/dev/null | awk '{print $1}'); do
  loginctl show-session "$s" -p Id -p User -p Type -p Class -p State -p Seat -p VTNr -p TTY -p Active -p Remote 2>&1 | paste -sd' '
done

sec "hyprland instance"
sigdir=$(ls -1dt "/run/user/$uid"/hypr/*/ 2>/dev/null | head -n 1)
if [[ -z $sigdir ]]; then
  echo "NO running Hyprland instance under /run/user/$uid/hypr (the session is not up)"
  HYPR=0
else
  HYPR=1
  export HYPRLAND_INSTANCE_SIGNATURE=$(basename "$sigdir")
  export WAYLAND_DISPLAY=$(ls -1t "/run/user/$uid"/wayland-[0-9]* 2>/dev/null | grep -v '\.lock$' | head -n 1 | xargs -r basename)
  echo "HYPRLAND_INSTANCE_SIGNATURE=$HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-?}"
fi
pgrep -a -u "$uid" -x Hyprland | head -3

if ((HYPR)); then
  sec "hyprctl version"; asuser hyprctl version 2>&1 | head -30
  sec "hyprctl monitors"; asuser hyprctl monitors 2>&1 | head -40
  sec "hyprctl monitors -j (name, size, refresh, scale, activelyTearing, directScanoutTo)"
  asuser hyprctl monitors -j 2>&1 | jq -c '.[] | {name, width, height, refreshRate, scale, make, model, activelyTearing, disabled, currentFormat}' 2>&1 | head
  sec "hyprctl layers"; asuser hyprctl layers 2>&1 | head -40
  sec "hyprctl clients"; asuser hyprctl clients 2>&1 | grep -E '^Window|class:|title:|workspace:|size:' | head -40
  sec "hyprctl devices (names)"; asuser hyprctl devices 2>&1 | grep -E 'Mouse|Keyboard|Tablet|	[a-z]' | head -30
  sec "hyprctl rollinglog (last 40, renderer/gpu lines first)"
  asuser hyprctl rollinglog 2>&1 | grep -iE 'renderer|software|llvmpipe|softpipe|swrast|gbm|drm|egl|gpu|cpu' | head -25
  asuser hyprctl rollinglog 2>&1 | tail -n 40
  sec "screenshot (grim) and pixel statistics"
  shot=$OUT/$TAG-$ts.png
  asuser grim "$shot" 2>&1 | head -5
  if [[ -s $shot ]]; then
    chown "$TARGET_USER" "$shot" 2>/dev/null || true
    ls -l "$shot"; sha256sum "$shot"
    if command -v magick >/dev/null; then
      magick identify -format 'geometry=%wx%h depth=%z colors=%k mean=%[fx:mean] sd=%[fx:standard_deviation]\n' "$shot" 2>&1
      magick "$shot" -format 'brightest-row-mean=%[fx:maxima] darkest=%[fx:minima]\n' info: 2>&1
    elif command -v identify >/dev/null; then
      identify -format 'geometry=%wx%h colors=%k mean=%[fx:mean] sd=%[fx:standard_deviation]\n' "$shot" 2>&1
    fi
  else
    echo "NO screenshot produced"
  fi
fi

sec "processes (top 15 by CPU, then the desktop's own)"
ps -eo pid,user,pcpu,pmem,rss,etime,comm --sort=-pcpu | head -16
ps -eo pid,user,pcpu,pmem,rss,etime,args | grep -E 'Hyprland|quickshell|waybar|walker|wayvnc|sddm|uwsm|foot|alacritty|ghostty|mako|swayosd|hypridle|hyprlock|elephant|pipewire|wireplumber' | grep -v grep | cut -c1-200 | head -30

sec "load, cpu, memory, temperatures"
cat /proc/loadavg
echo "cpu usage over ${CPU_SAMPLE}s (all cores):"
read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ </proc/stat; sleep "$CPU_SAMPLE"; read -r _ u2 n2 s2 i2 w2 q2 sq2 st2 _ </proc/stat
busy=$(( (u2-u1)+(n2-n1)+(s2-s1)+(q2-q1)+(sq2-sq1)+(st2-st1) )); idle=$(( (i2-i1)+(w2-w1) ))
echo "  busy=$busy idle=$idle => $(( busy * 100 / (busy + idle + 1) )) % of all cores"
free -m | head -3
for z in /sys/class/thermal/thermal_zone*; do printf '%s %s %s\n' "${z##*/}" "$(cat "$z/type" 2>/dev/null)" "$(cat "$z/temp" 2>/dev/null)"; done | head -12
for f in /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor; do [[ -r $f ]] && echo "$f: $(cat "$f")"; done

sec "EMC (unchanged by the desktop?)"
for f in /sys/kernel/debug/emc/min_rate /sys/kernel/debug/emc/max_rate /sys/kernel/debug/bpmp/debug/clk/emc/rate; do [[ -r $f ]] && echo "$f: $(cat "$f")"; done
systemctl is-active xavier-emc-pin.service 2>&1 | sed 's/^/xavier-emc-pin: /'

sec "input devices (libinput)"
if command -v libinput >/dev/null; then libinput list-devices 2>&1 | grep -E '^(Device|Kernel|Capabilities)' | head -40; else echo "libinput CLI not installed"; fi
grep -E 'Name=|Handlers=' /proc/bus/input/devices | paste - - | cut -c1-160 | head -20

sec "wayvnc / remote desktop"
pgrep -a -u "$uid" wayvnc | head -2
ss -xlp 2>/dev/null | grep -i vnc | head -3
systemctl --user -M "$TARGET_USER"@ is-active omarchy-remote-vnc.service 2>&1 | head -2

sec "journal excerpts (warnings and errors of this boot, user session and compositor)"
journalctl -b -p warning --no-pager -u "xavier-hyprland-manual.service" -u sddm.service 2>&1 | tail -n 25
journalctl -b --no-pager _UID="$uid" -p err 2>&1 | tail -n 25
dmesg -l err,warn 2>/dev/null | tail -n 25

sec "failed units"
systemctl --failed --no-legend --no-pager | head
systemctl --user -M "$TARGET_USER"@ --failed --no-legend --no-pager 2>/dev/null | head
echo
echo "report: $REPORT"
