#!/usr/bin/env bash
# check_l4_autoload.sh - prove that an arch-mainline-L4 boot brought up the GPU + display stack and the desktop WITHOUT anyone loading modules.
# Purpose: report 25 section 9 / report 24 section 9 open item "GPU_AUTOLOAD=yes boot": after a plain boot of the L4 label (extlinux menu digit 4,
#   /etc/xavier/gpu.conf GPU_AUTOLOAD=yes) this prints one PASS/FAIL/INFO line per fact that shows the stack came up by itself and in the right order:
#   xavier-gpu-load.service ran and succeeded, every module is in /proc/modules, the DRM and GPU nodes exist, the display manager was started only
#   after the loader finished (no race), the Omarchy session is up, nothing failed and nothing dumped core (nvfancontrol is skipped by its
#   ConditionKernelVersion on mainline kernels), the kernel's pwm-fan cooling device exists.
# Usage (ON THE BOARD, after the boot; read-only, root not required but journalctl/dmesg need it to be complete):
#   bash check_l4_autoload.sh [--out FILE]          TSV (id, result, note) on stdout and in FILE; exit status = number of FAIL lines
# Reads only /proc, /sys, systemctl, journalctl, loginctl, dmesg. Never touches /dev/mem, /dev/kmem, /dev/port or any raw MMIO.
# Owner: DesktopFinish (report 25).
set -uo pipefail
export LC_ALL=C
OUT=
while (($#)); do
  case $1 in
    --out) OUT=${2:?--out needs a file}; shift 2 ;;
    -h | --help) sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "check_l4_autoload.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
[[ -z $OUT ]] || : >"$OUT"
FAILS=0
res() { local id=$1 r=$2; shift 2; if [[ -n $OUT ]]; then printf '%s\t%s\t%s\n' "$id" "$r" "$*" | tee -a "$OUT"; else printf '%s\t%s\t%s\n' "$id" "$r" "$*"; fi; [[ $r != FAIL ]] || FAILS=$((FAILS + 1)); }
pass() { res "$1" PASS "${@:2}"; }
fail() { res "$1" FAIL "${@:2}"; }
info() { res "$1" INFO "${@:2}"; }
sp() { systemctl show "$1" -p "$2" --value 2>/dev/null; }          # unit property value
us2s() { awk -v u="${1:-0}" 'BEGIN { printf "%.1f", u / 1000000 }'; }  # microseconds -> seconds

# ---- AL01-AL02: what was booted and configured --------------------------------------------------------------------------------------
kr=$(uname -r); cmd=$(cat /proc/cmdline)
if [[ $kr == *-gpu ]] && [[ $cmd == *modprobe.blacklist=*tegra_drm* ]]; then pass AL01 "kernel $kr, label arch-mainline-L4 (tegra_drm and the GPU stack are held back from udev, the loader owns the order)"
else fail AL01 "not an L4 boot: kernel $kr, cmdline ${cmd:0:160}"; fi
auto=$(sed -n 's/^GPU_AUTOLOAD=//p' /etc/xavier/gpu.conf 2>/dev/null | tail -1 | tr -d '"')
[[ $auto == yes ]] && pass AL02 "/etc/xavier/gpu.conf GPU_AUTOLOAD=yes" || fail AL02 "GPU_AUTOLOAD is '${auto:-unset}' in /etc/xavier/gpu.conf"

# ---- AL03: the loader unit did the work ----------------------------------------------------------------------------------------------
u=xavier-gpu-load.service
st=$(sp $u ActiveState)/$(sp $u SubState); rs=$(sp $u Result)
loader_end=$(sp $u ExecMainExitTimestampMonotonic); loader_start=$(sp $u ExecMainStartTimestampMonotonic)
if [[ $st == active/exited && $rs == success ]]; then pass AL03 "$u $st, Result=$rs, ran $(us2s "$loader_start")..$(us2s "$loader_end") s after kernel start ($(awk -v a="$loader_start" -v b="$loader_end" 'BEGIN{printf "%.1f", (b-a)/1000000}') s long)"
else fail AL03 "$u is $st, Result=$rs (journalctl -b -u $u)"; fi
lvl=$(cat /run/xavier/tegra-drm-level 2>/dev/null || true)
j=$(journalctl -b -u $u --no-pager -o cat 2>/dev/null | grep -E 'GPU stack loaded|tegra-drm up with skip_engines|FAILED' | tr '\n' ';')
[[ $j == *"GPU stack loaded"* && $j == *"tegra-drm up"* && $j != *FAILED* ]] && pass AL04 "loader journal: ${j%;} (tegra-drm level ${lvl:-?})" || fail AL04 "loader journal lacks the success lines: ${j:-empty}"

# ---- AL05-AL06: modules and nodes ----------------------------------------------------------------------------------------------------
miss=
for m in host1x host1x_fence host1x_nvhost nvmap nvgpu tegra_wmark tegra_drm; do grep -q "^$m " /proc/modules || miss+="$m "; done
[[ -z $miss ]] && pass AL05 "host1x host1x_fence host1x_nvhost nvmap nvgpu tegra_wmark tegra_drm are loaded ($(wc -l </proc/modules) modules)" || fail AL05 "not loaded: $miss"
miss=
# the tegra card is card0 with the TV off and card1 with the TV on at power-up (UEFI's GOP framebuffer becomes simpledrm card0 first, measured 2026-11-12)
for n in /dev/dri/renderD128 /dev/nvhost-ctrl /dev/nvmap /dev/host1x-fence /dev/nvgpu/igpu0/ctrl; do [[ -c $n ]] || miss+="$n "; done
dcard=$(ls /dev/dri/card* 2>/dev/null | head -1); [[ -c $dcard ]] || miss+="/dev/dri/card* "
[[ -z $miss ]] && pass AL06 "DRM (${dcard##*/}, renderD128) and GPU nodes (nvhost-ctrl, nvmap, host1x-fence, nvgpu/igpu0/ctrl) exist" || fail AL06 "missing nodes: $miss"

# ---- AL07: no race between the loader and the display manager -----------------------------------------------------------------------
sd_start=$(sp sddm.service ActiveEnterTimestampMonotonic); sd_n=$(sp sddm.service NRestarts); sd_state=$(sp sddm.service ActiveState)
drm_t=$(dmesg 2>/dev/null | awk '/Initialized tegra .* for drm on minor [0-9]/ { match($0, /[0-9]+\.[0-9]+/); print substr($0, RSTART, RLENGTH); exit }')
if [[ -n $sd_start && $sd_start != 0 && -n $loader_end && $loader_end != 0 ]]; then
  if awk -v s="$sd_start" -v e="$loader_end" 'BEGIN{exit !(s >= e)}'; then
    pass AL07 "sddm.service started at $(us2s "$sd_start") s, after the loader finished ($(us2s "$loader_end") s); DRM device initialised at ${drm_t:-?} s; sddm NRestarts=$sd_n"
  else fail AL07 "sddm.service started at $(us2s "$sd_start") s BEFORE the loader finished at $(us2s "$loader_end") s (ordering race)"; fi
else fail AL07 "no sddm/loader timestamps (sddm $sd_state): $sd_start / $loader_end"; fi
[[ $sd_n == 0 && $sd_state == active ]] && pass AL08 "sddm active, never restarted" || fail AL08 "sddm $sd_state, NRestarts=$sd_n"

# ---- AL09: the session ---------------------------------------------------------------------------------------------------------------
hp=$(pgrep -x Hyprland | head -1)
if [[ -n $hp ]]; then
  hs=$(ps -o lstart= -p "$hp" | tr -s ' ')
  pass AL09 "Hyprland pid $hp (started $hs, up $(ps -o etimes= -p "$hp" | tr -d ' ') s; the machine has been up since $(uptime -s))"
else fail AL09 "no Hyprland process"; fi
card=$(ls -d /sys/class/drm/card*-HDMI-A-1 2>/dev/null | head -1)
if [[ -n $card ]]; then
  edid=$(wc -c <"$card/edid" 2>/dev/null || echo 0)
  info AL10 "HDMI-A-1 status=$(cat "$card/status") enabled=$(cat "$card/enabled") edid=${edid} bytes modes=$(wc -l <"$card/modes") first=$(head -1 "$card/modes")"
else fail AL10 "no card*-HDMI-A-1 connector"; fi

# ---- AL11-AL13: failures, core dumps, the fan ------------------------------------------------------------------------------------------
failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
[[ -z $failed ]] && pass AL11 "no failed system units" || { [[ $failed == "nvpmodel.service " ]] && info AL11 "only the known nvpmodel.service failed (no nvpmodel support on mainline kernels)" || fail AL11 "failed units: $failed"; }
cds=$(coredumpctl list --no-pager --since "$(uptime -s)" 2>/dev/null | awk 'NR>1 && $0 !~ /^-/ {print $(NF-1)}' | sed 's#.*/##' | sort | uniq -c | tr '\n' ' ')
[[ -z $cds ]] && pass AL12 "no core dumps since boot" || fail AL12 "core dumps since boot: $cds"
fa=$(systemctl is-active nvfancontrol.service 2>/dev/null); cond=$(sp nvfancontrol.service ConditionResult)
cool=; for c in /sys/class/thermal/cooling_device*; do [[ $(cat "$c/type" 2>/dev/null) == pwm-fan ]] && cool="$(basename "$c") state $(cat "$c/cur_state")/$(cat "$c/max_state")"; done
if [[ $fa != failed && -n $cool ]]; then pass AL13 "nvfancontrol.service $fa (ConditionResult=$cond; skipped on *xavier* kernels), kernel pwm-fan cooling device $cool"
else fail AL13 "nvfancontrol.service $fa (ConditionResult=$cond), pwm-fan cooling device '${cool:-absent}'"; fi

# ---- AL14: the kernel log --------------------------------------------------------------------------------------------------------------
bad=$(dmesg 2>/dev/null | grep -ciE 'oops|BUG:|Call trace|kernel panic|Unable to handle|segfault at|nvgpu.*(error|fail)|tegra-drm.*(error|fail)' || true)
[[ ${bad:-0} == 0 ]] && pass AL14 "dmesg: no oops/BUG/call trace/nvgpu or tegra-drm error lines" || fail AL14 "dmesg has $bad suspicious line(s): dmesg | grep -iE 'oops|BUG:|Call trace|error'"
info AL15 "taint $(cat /proc/sys/kernel/tainted) (4096 = out-of-tree signed modules)"

echo "check_l4_autoload.sh: $FAILS FAIL" >&2
exit "$FAILS"
