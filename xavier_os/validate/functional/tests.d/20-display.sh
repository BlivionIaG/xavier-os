# shellcheck shell=bash
# 20-display.sh - DSP group (tier 2, mainline-l4): the HDMI output end to end: connector, EDID, mode list, modeset to each mode class, DPMS, screenshot.
# How a mode is changed: Hyprland owns DRM master, so modetest cannot; the Lua config API is the supported route: `hyprctl eval 'hl.monitor{...}'`
# (hyprctl keyword monitor is gone in the 0.57 Lua config). Restore = `hyprctl reload`, which re-reads the managed monitors.lua (1080p60 on the
# LG TV). DPMS: hl.dsp.dpms. A screenshot is `grim -` piped to ImageMagick for pixel statistics: a black/blank frame has ~1 colour and sd 0.
# Every wrapper takes a LABEL first (ignored; it makes fixture keys unique per phase). Cleanups: dsp_restore + dsp_wake are deferred by every test
# that changes the display, and `xavier-validate --tier functional --cleanup` runs cln_DSP.

_dsp_out() { bl display.output || printf 'HDMI-A-1'; }
_hy() { as_user hyprctl "$@" 2>&1; }

dsp_wake() { _hy eval 'hl.dispatch(hl.dsp.dpms({action="on"}))'; }
dsp_dpms_off() { _hy eval 'hl.dispatch(hl.dsp.dpms({action="off"}))'; }
dsp_apply() { _hy eval "hl.monitor({output=\"$2\", mode=\"$1\", position=\"auto\", scale=1})"; }
dsp_restore() { _hy reload; }
# "WxH@R dpms=0|1" of output $2
dsp_state() { _hy monitors -j | jq -r --arg o "$2" '.[] | select(.name == $o) | "\(.width)x\(.height)@\(.refreshRate) dpms=\(if .dpmsStatus then 1 else 0 end)"'; }
# every advertised mode of output $2, one "WxH@<refresh>Hz" per line
dsp_modes() { _hy monitors -j | jq -r --arg o "$2" '.[] | select(.name == $o) | .availableModes[]'; }
# screenshot statistics ("geometry=.. colors=.. mean=.. sd=.."); the PNG stays in $XV_WORK/shot-LABEL.png for the caller to keep on failure
dsp_shot() {
  local f=$XV_WORK/shot-$1.png
  XV_TIMEOUT=${XV_SHOT_TIMEOUT:-90} as_user grim - >"$f" 2>"$f.err" || { echo "grim failed: $(head -c 160 "$f.err")"; return 1; }
  img_stats "$f"
}
dsp_cpu() { cpu_busy_pct "$2"; }
# CmaFree in MiB (the pool every display buffer comes from); LABEL only names the phase for fixture answers; read after `sync; drop_caches 1` (clean page cache in the pool counts as used, report 31)
dsp_cma() { sync; echo 1 >/proc/sys/vm/drop_caches 2>/dev/null || true; awk '/^CmaFree:/ { printf "%d\n", $2 / 1024 }' /proc/meminfo; }
# EDID blocks checksum summary of the connector: "blocks=N sums=ok|bad"
dsp_edid() {
  local f=$1 n i s=ok b
  [[ -r $f ]] || { echo "no edid"; return 1; }
  n=$(($(wc -c <"$f") / 128))
  for ((i = 0; i < n; i++)); do
    b=$(dd if="$f" bs=128 skip=$i count=1 2>/dev/null | od -An -v -tu1 | awk '{ for (k = 1; k <= NF; k++) t += $k } END { print t % 256 }')
    [[ $b == 0 ]] || s=bad
  done
  echo "blocks=$n sums=$s"
}

cln_DSP() { dsp_wake x >/dev/null 2>&1; dsp_restore x >/dev/null 2>&1; }

# the mode "WxH@R" as asked vs the monitor state line "WxH@<refresh> dpms=D": same size, refresh within 0.5 Hz
_dsp_mode_is() { # WANT STATE
  local want=$1 st=$2 wh r wr
  wh=${st%%@*}; r=${st#*@}; r=${r%% *}; wr=${want#*@}
  [[ $wh == "${want%%@*}" ]] && awk -v a="$r" -v b="$wr" 'BEGIN { d = a - b; exit !(d < 0.5 && d > -0.5) }'
}

# modes of the output as "WxH@R" (refresh rounded to the nearest integer), one per line
_dsp_mode_set() { printf '%s\n' "$1" | awk -F'[@H]' 'NF >= 2 { printf "%s@%d\n", $1, $2 + 0.5 }' | sort -u; }

# DSP-01: connector connected, EDID blocks valid, the mode list holds every mode class the suite switches to
ft_DSP_01() {
  local out o n want m mods='' miss='' conn ed
  need_root || return 0
  have_session || return 0
  out=$(_dsp_out)
  conn=$(compgen -G "$R/sys/class/drm/card*-$out" | head -n1)
  if [[ -n $conn && $(rv "${conn#"$R"}/status") == connected ]]; then ok "$out connected (${conn##*/})"; else bad "$out is not connected (${conn:-no such connector})"; return 0; fi
  xrun ed dsp_edid "$conn/edid"
  if [[ $ed == *"sums=ok"* ]]; then ok "EDID ${ed%% name*} checksums valid"; else bad "EDID invalid: $ed"; fi
  info "EDID $ed"
  xrun o dsp_modes list "$out"
  n=$(grep -c . <<<"$o" || true)
  want=$(bl display.min_modes) || want=40
  ((n >= want)) && ok "$n advertised modes (>= $want)" || bad "only $n advertised modes (< $want): EDID read failed or the display changed"
  mods=$(_dsp_mode_set "$o")
  for m in $(bl display.modeset_classes); do word_in "$m" "$(tr '\n' ' ' <<<"$mods")" || miss+="$m "; done
  [[ -z $miss ]] && ok "every test mode class is advertised ($(bl display.modeset_classes))" || bad "mode classes not advertised by this display: $miss"
}

# DSP-02: the managed default mode is active and the output is awake
ft_DSP_02() {
  local out st want
  need_root || return 0
  have_session || return 0
  out=$(_dsp_out)
  want=$(bl omarchy.monitor_mode) || want=1920x1080@60
  xrun _ dsp_wake wake
  xrun st dsp_state now "$out"
  [[ -n $st ]] || { bad "Hyprland reports no monitor $out"; return 0; }
  _dsp_mode_is "$want" "$st" && ok "$out runs the managed default $want ($st)" || bad "$out runs '$st', managed default is $want"
  [[ $st == *"dpms=1"* ]] && ok "output awake (dpms on)" || bad "output asleep after wake: $st"
}

# DSP-11: the CMA pool has room for the display's swapchains (the TV falls back to 1152x864 when it does not)
ft_DSP_11() {
  local free total min
  need_root || return 0
  min=$(bl display.cma_min_mib) || min=128
  xrun free dsp_cma now
  total=$(awk '/^CmaTotal:/ { printf "%d\n", $2 / 1024 }' "$R/proc/meminfo" 2>/dev/null)
  [[ $free =~ ^[0-9]+$ ]] || { bad "cannot read CmaFree: '$free'"; return 0; }
  info "CmaFree $free MiB of ${total:-?} MiB"
  ((free >= min)) && ok "CmaFree $free MiB (>= $min MiB needed for 3 swapchain buffers at 4K)" \
    || bad "CMA exhausted: CmaFree $free MiB of ${total:-?} < $min MiB: every display allocation fails (dmesg 'drm drm: failed to allocate buffer'), the TV falls back to a small mode and 'hyprctl reload' does not recover"
}

# _dsp_modeset MODE: apply MODE, verify it took, screenshot at that mode, measure the CPU, restore and verify the default again
_dsp_modeset() {
  local mode=$1 out st shot geo colors sd cpu want_geo mincol minsd back def o cmin cleak c0 c1 c2 leak
  need_root || return 0
  have_session || return 0
  out=$(_dsp_out)
  def=$(bl omarchy.monitor_mode) || def=1920x1080@60
  cmin=$(bl display.cma_min_mib) || cmin=128
  cleak=$(bl display.cma_leak_max_mib) || cleak=64
  xrun o dsp_modes list "$out"
  word_in "$mode" "$(_dsp_mode_set "$o" | tr '\n' ' ')" || { na "mode $mode is not advertised by this display"; return 0; }
  xrun c0 dsp_cma "before-$mode"
  [[ $c0 =~ ^[0-9]+$ ]] || { bad "cannot read CmaFree: '$c0'"; return 0; }
  if ((c0 < cmin)); then bad "CMA exhausted before the modeset: CmaFree $c0 MiB < $cmin MiB: $mode not attempted (see DSP-11)"; return 0; fi
  defer dsp_wake cleanup
  defer dsp_restore cleanup
  xrun _ dsp_wake wake
  xrun _ dsp_apply "$mode" "$out"
  nap "$(bl display.mode_settle_s || echo 5)"
  xrun c1 dsp_cma "after-$mode"
  info "CmaFree $c0 -> $c1 MiB with $mode active"
  xrun st dsp_state "apply-$mode" "$out"
  _dsp_mode_is "$mode" "$st" && ok "atomic modeset to $mode took effect ($st)" || bad "asked for $mode, Hyprland reports '${st:-nothing}'"
  if [[ $c1 =~ ^[0-9]+$ ]] && ((c1 < cmin)); then
    xrun _ dsp_restore restore
    bad "CMA fell below $cmin MiB with $mode active (CmaFree $c0 -> $c1 MiB): stopped, default mode restored"
    return 0
  fi
  want_geo=${mode%%@*}
  mincol=$(bl display.shot_min_colors) || mincol=5000
  minsd=$(bl display.shot_min_sd) || minsd=0.03
  XV_SHOT_TIMEOUT=100 xrun shot dsp_shot "$mode"
  geo=$(stat_field "$shot" geometry); colors=$(stat_field "$shot" colors); sd=$(stat_field "$shot" sd)
  if [[ $geo == "$want_geo" ]] && ge "${colors:-0}" "$mincol" && ge "${sd:-0}" "$minsd"; then ok "screenshot at $mode: $geo, $colors colours, sd $sd"
  else bad "screenshot at $mode not a rendered frame: ${shot:0:160} (want $want_geo, >= $mincol colours, sd >= $minsd)"; cp "$XV_WORK/shot-$mode.png" "$(art "dsp-fail-$mode.png")" 2>/dev/null || true; fi
  nap 3
  xrun cpu dsp_cpu "$mode" 5
  info "cpu busy at $mode: $cpu% of 8 cores (5 s after a 3 s settle)"
  xrun _ dsp_restore restore
  nap 4
  xrun back dsp_state restore "$out"
  _dsp_mode_is "$def" "$back" && ok "restored the managed default $def ($back)" || bad "restore failed: '$back' instead of $def (run xavier-validate --tier functional --cleanup)"
  xrun c2 dsp_cma "restored-$mode"
  if [[ $c2 =~ ^[0-9]+$ ]]; then
    leak=$((c0 - c2))
    ((leak <= cleak)) && ok "no CMA leak: CmaFree $c0 -> $c2 MiB after the cycle (<= $cleak MiB lost)" \
      || bad "CMA leak: CmaFree $c0 -> $c2 MiB after the cycle ($leak MiB lost, > $cleak): the pool is not returned after a modeset"
  fi
}

ft_DSP_03() { _dsp_modeset "$(bl omarchy.monitor_mode || echo 1920x1080@60)"; }
ft_DSP_04() { _dsp_modeset 3840x2160@30; }
ft_DSP_05() { _dsp_modeset 3840x2160@60; }
ft_DSP_06() { _dsp_modeset 1280x720@60; }

# DSP-07: DPMS off then on: the output reports asleep, wakes, and shows a rendered frame again
ft_DSP_07() {
  local out st shot colors sd mincol minsd
  need_root || return 0
  have_session || return 0
  out=$(_dsp_out)
  defer dsp_wake cleanup
  xrun _ dsp_wake wake
  xrun _ dsp_dpms_off off
  nap 2
  xrun st dsp_state dpms-off "$out"
  [[ $st == *"dpms=0"* ]] && ok "dpms off: output asleep" || bad "dpms off did not take: $st"
  xrun _ dsp_wake on
  nap 3
  xrun st dsp_state dpms-on "$out"
  [[ $st == *"dpms=1"* ]] && ok "dpms on: output awake again" || bad "dpms on did not take: $st"
  mincol=$(bl display.shot_min_colors) || mincol=5000
  minsd=$(bl display.shot_min_sd) || minsd=0.03
  xrun shot dsp_shot after-dpms
  colors=$(stat_field "$shot" colors); sd=$(stat_field "$shot" sd)
  ge "${colors:-0}" "$mincol" && ge "${sd:-0}" "$minsd" && ok "frame after the DPMS cycle: $colors colours, sd $sd" || bad "no rendered frame after the DPMS cycle: ${shot:0:160}"
}

# DSP-08: a screenshot of the default mode has the right geometry and real content (wallpaper, bar or lock screen)
ft_DSP_08() {
  local out st shot geo colors sd mincol minsd want
  need_root || return 0
  have_session || return 0
  out=$(_dsp_out)
  xrun _ dsp_wake wake
  nap 2
  xrun st dsp_state now "$out"
  want=${st%%@*}
  mincol=$(bl display.shot_min_colors) || mincol=5000
  minsd=$(bl display.shot_min_sd) || minsd=0.03
  xrun shot dsp_shot default
  geo=$(stat_field "$shot" geometry); colors=$(stat_field "$shot" colors); sd=$(stat_field "$shot" sd)
  if [[ $geo == "$want" ]] && ge "${colors:-0}" "$mincol" && ge "${sd:-0}" "$minsd"; then ok "grim screenshot $geo: $colors colours, mean $(stat_field "$shot" mean), sd $sd"
  else bad "screenshot is not a rendered frame: ${shot:0:160} (want $want, >= $mincol colours, sd >= $minsd)"; cp "$XV_WORK/shot-default.png" "$(art dsp-fail-default.png)" 2>/dev/null || true; fi
}

# DSP-09: the idle desktop at the default mode does not burn the CPU (software rendering: the cost of each pixel matters)
ft_DSP_09() {
  local cpu max
  need_root || return 0
  have_session || return 0
  max=$(bl display.idle_cpu_max_pct) || max=25
  xrun _ dsp_wake wake
  nap 6
  xrun cpu dsp_cpu idle 8
  [[ $cpu =~ ^[0-9]+$ ]] || { bad "cannot measure the CPU: '$cpu'"; return 0; }
  ((cpu <= max)) && ok "idle desktop CPU $cpu% of all cores (<= $max%)" || bad "idle desktop CPU $cpu% > $max% (something keeps rendering or polling)"
}

# DSP-10: after every modeset above the display is back at the managed default and awake (restore verification; run last)
ft_DSP_10() {
  local out st want
  need_root || return 0
  have_session || return 0
  out=$(_dsp_out)
  want=$(bl omarchy.monitor_mode) || want=1920x1080@60
  xrun st dsp_state final "$out"
  _dsp_mode_is "$want" "$st" && [[ $st == *"dpms=1"* ]] && ok "display state restored: $st" || bad "display left at '$st' (want $want, awake): xavier-validate --tier functional --cleanup"
}
