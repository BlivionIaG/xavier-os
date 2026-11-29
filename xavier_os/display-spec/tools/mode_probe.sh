#!/bin/bash
# DisplaySpec: reversible per-mode measurement on the running L4 session (run as <USER> on the board).
# Applies a mode to HDMI-A-1 through Hyprland (hyprctl eval hl.monitor), samples, then the caller restores 1080p60.
export XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1
export HYPRLAND_INSTANCE_SIGNATURE=$(ls -t /run/user/1000/hypr | head -1)
OUT=${OUT:-/tmp/dsp_modetest.log}
# SAFE CmaFree GUARD (report 28 section 7): every modeset allocates its swapchain from the CMA pool (1080p = 8.3 MB per buffer, 4K = 33.4 MB) and a
# failed allocation drops the TV to 1152x864. Refuse to touch the display unless CmaFree is at least DSP_CMA_MIN_MIB (default 128) now, and each
# probe stops the loop when CmaFree falls below 64 MiB. FORCE=1 overrides the start guard (never on a shared board).
cma_free_mib() { awk '/^CmaFree:/{print int($2/1024)}' /proc/meminfo; }
if [ "$(cma_free_mib)" -lt "${DSP_CMA_MIN_MIB:-128}" ] && [ "${FORCE:-0}" != 1 ]; then
  echo "mode_probe: CmaFree $(cma_free_mib) MiB < ${DSP_CMA_MIN_MIB:-128} MiB: refusing to modeset (a failed GEM allocation leaves the TV at 1152x864)" >&2; exit 3
fi
: > "$OUT"
say() { echo "$@" | tee -a "$OUT"; }
cpu() { # 4 s busy% of all cores
  read -r _ a1 b1 c1 d1 e1 f1 g1 h1 _ < /proc/stat; sleep 4; read -r _ a2 b2 c2 d2 e2 f2 g2 h2 _ < /proc/stat
  local t1=$((a1+b1+c1+d1+e1+f1+g1)) t2=$((a2+b2+c2+d2+e2+f2+g2)) i1=$((d1+e1)) i2=$((d2+e2))
  echo $(( 100*((t2-t1)-(i2-i1))/(t2-t1) ))
}
clk() { sudo grep -E "^ +(nvdisplay_p0|nvdisplay_disp|nvdisplayhub|pll_d3|pll_d2|pll_d |pll_dp|sor2_ref|sor2_out|sor2_pad_clkout|hda2hdmicodec) " /sys/kernel/debug/clk/clk_summary | awk '{printf "%s=%s ", $1, $5}'; echo; }
scdc() { for r in 0x20 0x21 0x40; do printf "%s=%s " $r "$(sudo i2cget -y 5 0x54 $r b 2>&1)"; done; sudo i2cget -y 5 0x54 0x50 b >/dev/null 2>&1; sleep 3; local b; b=($(sudo i2ctransfer -y 5 w1@0x54 0x50 r6@0x54 2>&1)); for c in 0 1 2; do printf "ced%d=%d " $c $(( (( ${b[c*2+1]} & 0x7f)<<8) | ${b[c*2]} )); done; echo "(errors in ~3 s; bit15 valid=$(( (${b[1]}>>7)&1 ))$(( (${b[3]}>>7)&1 ))$(( (${b[5]}>>7)&1 )))"; }
apply() { hyprctl eval "hl.monitor({ output = \"HDMI-A-1\", mode = \"$1\", position = \"0x0\", scale = 1 })" >/dev/null 2>&1; }
probe() {
  local m=$1 n0 s
  n0=$(sudo dmesg | wc -l)
  say "=== mode $m ($(date -u +%H:%M:%S)) load=$(cut -d' ' -f1-3 /proc/loadavg)"
  apply "$m"; sleep 6
  say "hyprctl: $(hyprctl monitors | grep -E '^\s+[0-9]+x[0-9]+@' | head -1 | xargs)  fmt=$(hyprctl monitors | grep currentFormat | xargs)  disabled=$(hyprctl monitors | grep -E '^\s+disabled' | xargs)"
  say "sysfs: status=$(cat /sys/class/drm/card1-HDMI-A-1/status) enabled=$(cat /sys/class/drm/card1-HDMI-A-1/enabled) dpms=$(cat /sys/class/drm/card1-HDMI-A-1/dpms)"
  say "clk(Hz): $(clk)"
  say "scdc(sink, ddc i2c-5@0x54): $(scdc)"
  say "cpu busy% (4 s): $(cpu)"
  grim /tmp/dsp_shot.png 2>/dev/null && say "grim: $(identify -format '%wx%h %b' /tmp/dsp_shot.png 2>/dev/null)"
  s=$(sudo dmesg | tail -n +$((n0+1)) | grep -v -E 'docker|veth|br-|bridge' )
  say "dmesg new lines: $(echo -n "$s" | grep -c .)"
  [ -n "$s" ] && echo "$s" | cut -c1-200 | tee -a "$OUT"
}
# need(mode) = 5 buffers of the target size (fbdev buffer + 3 swapchain + the old swapchain while it is replaced) + 32 MiB: 1080p 71 MiB, 1440p 102, 4K 190, 4096x2160 200
need_mib() { local w=${1%%x*} r=${1#*x}; local h=${r%%@*}; echo $(( (5 * w * ((h + 15) / 16 * 16) * 4) / 1048576 + 32 )); }
for m in "$@"; do
  need=$(need_mib "$m")
  if [ "$(cma_free_mib)" -lt "$need" ]; then say "STOP: CmaFree $(cma_free_mib) MiB < $need MiB needed for $m; restoring the managed default (hyprctl reload) and leaving"; hyprctl reload >/dev/null 2>&1; exit 3; fi
  say "CmaFree before: $(cma_free_mib) MiB (need >= $need)"; probe "$m"; say "CmaFree after: $(cma_free_mib) MiB"
done
# the caller restores the managed default: hyprctl reload
