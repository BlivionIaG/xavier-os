#!/usr/bin/env bash
# run_hyprland_manual.sh - start or stop the Omarchy Hyprland session by hand, from ssh, on tty1 (before SDDM autologin is trusted).
# Purpose: start the same session SDDM would start (uwsm -> Hyprland, the omarchy session of omarchy-desktop) as a transient systemd unit
#   with a logind seat0 session on a VT (PAMName=login), so it works over ssh and ssh keeps working whatever the compositor does.
# Why: report 18 step 3 ("start Hyprland manually first"); the unit is transient, so a reboot always returns to a headless login prompt.
# Usage: sudo bash run_hyprland_manual.sh start|stop|status [--user NAME] [--vt 1] [--plain] [--wait SECONDS] [--dry-run]
#   --user NAME  the session owner (default: $TARGET_USER, else XOS_USER from the environment or ~/.config/xavier-os/config; required)
#   start     needs the mainline kernel (tegra-drm: /dev/dri/by-path/platform-13e00000.host1x-card); refuses when sddm.service is active
#   --plain   run `start-hyprland` directly instead of `uwsm start ...` (fallback when uwsm itself is the problem)
#   stop      stops the unit (uwsm and Hyprland exit; the VT returns to the console)
# Owner: OmarchyInstall.
set -euo pipefail
export LC_ALL=C
PROG=run_hyprland_manual.sh
UNIT=xavier-hyprland-manual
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
VT=1
PLAIN=0
WAIT=60
DRY=0
CMD=${1:-}
[[ $CMD == start || $CMD == stop || $CMD == status ]] || { sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 2; }
shift
while (($#)); do
  case $1 in
    --user) TARGET_USER=${2:?}; shift 2 ;;
    --vt) VT=${2:?}; shift 2 ;;
    --plain) PLAIN=1; shift ;;
    --wait) WAIT=${2:?}; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) echo "$PROG: unknown option $1" >&2; exit 2 ;;
  esac
done
[[ -n $TARGET_USER ]] || TARGET_USER=$(xos_need_cfg "the account that owns the session; or pass --user NAME" XOS_USER) || exit 2
say() { printf '%s %s: %s\n' "$(date -u +%FT%TZ)" "$PROG" "$*"; }
die() { say "ERROR: $*" >&2; exit 1; }
act() { if ((DRY)); then say "DRY-RUN: $*"; else "$@"; fi; }
((EUID == 0)) || die "run as root (sudo)"
uid=$(id -u "$TARGET_USER")

case $CMD in
  status)
    systemctl status "$UNIT.service" --no-pager 2>&1 | head -15 || true
    ls -1dt "/run/user/$uid"/hypr/*/ 2>/dev/null | head -2 || true
    ;;
  stop)
    act systemctl stop "$UNIT.service"
    say "stopped $UNIT.service"
    ;;
  start)
    [[ -e /dev/dri/by-path/platform-13e00000.host1x-card ]] || die "no tegra-drm card (kernel $(uname -r)): boot the mainline L2 entry (menu digit 3)"
    if systemctl is-active --quiet sddm.service; then die "sddm.service is active: it owns seat0; stop it first or use its session"; fi
    if systemctl is-active --quiet "$UNIT.service"; then die "$UNIT.service is already running (use stop)"; fi
    command -v uwsm >/dev/null || die "uwsm is not installed (omarchy-desktop)"
    if ((PLAIN)); then exec_cmd=(/usr/bin/start-hyprland); else exec_cmd=(/usr/bin/uwsm start -g -1 -e -D Hyprland hyprland.desktop); fi
    say "starting ${exec_cmd[*]} for $TARGET_USER on tty$VT (kernel $(uname -r))"
    # A getty on the same VT is hung up by (and then hangs up) the session that takes the tty: stop it for the duration, like SDDM's
    # Conflicts=getty@tty1.service; ExecStopPost brings it back when the session unit ends, however it ends.
    act systemctl stop "getty@tty$VT.service"
    if ! act systemd-run --unit="$UNIT" --description="Omarchy Hyprland session started by hand (report 18)" --collect \
      -p User="$TARGET_USER" -p PAMName=login -p TTYPath="/dev/tty$VT" -p StandardInput=tty-force \
      -p TTYReset=yes -p TTYVHangup=yes -p TTYVTDisallocate=yes -p UtmpIdentifier="tty$VT" -p UtmpMode=user \
      -p ExecStopPost="+/usr/bin/systemctl --no-block start getty@tty$VT.service" \
      -p StandardOutput=journal -p StandardError=journal "${exec_cmd[@]}"; then
      systemctl start "getty@tty$VT.service" || true
      die "systemd-run failed"
    fi
    ((DRY)) && exit 0
    for ((i = 0; i < WAIT; i++)); do
      if pgrep -u "$uid" -x Hyprland >/dev/null && [[ -S /run/user/$uid/wayland-1 ]]; then
        say "Hyprland is up after ${i}s: pid $(pgrep -u "$uid" -x Hyprland | head -n 1), $(ls -1d "/run/user/$uid"/hypr/*/ 2>/dev/null | head -n 1)"
        exit 0
      fi
      systemctl is-active --quiet "$UNIT.service" || { journalctl -u "$UNIT.service" --no-pager -n 30 >&2; die "$UNIT.service ended before Hyprland came up"; }
      sleep 1
    done
    journalctl -u "$UNIT.service" --no-pager -n 40 >&2
    die "Hyprland did not appear within ${WAIT}s (the unit is still running; use stop)"
    ;;
esac
