#!/usr/bin/env bash
# disp2x.sh - the DISP-2x display max-spec tests (report docs/research/omarchy-port/28-display-max-spec.md), standalone, run ON THE BOARD (L4).
#   disp2x.sh [--list] [--only ID[,ID]] [--with-modesets] [--egl DIR]
# Default = read-only: no modeset, no GPU allocation beyond tools/dumb_alloc.py (guarded), no writes. Every check prints PASS/FAIL/WARN/SKIP + one evidence
# line; exit 1 when a blocker FAILs, 0 otherwise. The catalogue rows (same columns as validate/functional/catalogue.tsv) are in ../catalogue-disp2x.tsv.
# BOARD RULES: never run the --with-modesets tests while another agent uses the display; the guard (CmaFree >= DSP_CMA_MIN_MIB, default 128) aborts them.
# Expected on today's L4 (6.18.63-xavier1-gpu, measured, report 28): 20 FAIL, 21 WARN (594 MHz ch1 errors), 22 FAIL when the CMA pool is exhausted,
# 23 PASS, 24 FAIL (no CEC driver), 25 WARN, 26 FAIL, 27 PASS (needs ~/dsp-egl), 28 FAIL, 29 FAIL, 30 SKIP. Each patch/config in ../patches flips its row.
set -uo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
ONLY=""; MODESETS=0; EGL=${DSP_EGL_DIR:-$HOME/dsp-egl}; LIST=0
while [ $# -gt 0 ]; do case "$1" in
  --only) ONLY=$2; shift 2 ;; --with-modesets) MODESETS=1; shift ;; --egl) EGL=$2; shift 2 ;; --list) LIST=1; shift ;; *) echo "unknown option $1" >&2; exit 2 ;; esac; done
CMA_MIN=${DSP_CMA_MIN_MIB:-128}
rc=0; nfail=0
res() { # id status text
  printf '%-8s %-5s %s\n' "$1" "$2" "$3"; [ "$2" = FAIL ] && nfail=$((nfail+1)); return 0; }
want() { [ -z "$ONLY" ] || case ",$ONLY," in *",$1,"*) return 0 ;; *) return 1 ;; esac; }
# CmaFree counts clean page cache in the pool as used (report 31): read it after `sync; drop_caches 1` (root directly, else sudo -n)
cmafree() { sync; if [ "$(id -u)" = 0 ]; then echo 1 >/proc/sys/vm/drop_caches 2>/dev/null; else echo 1 | sudo -n tee /proc/sys/vm/drop_caches >/dev/null 2>&1; fi; awk '/^CmaFree:/{print int($2/1024)}' /proc/meminfo; }
card() { for c in /sys/class/drm/card*-HDMI-A-*; do [ -e "$c" ] && { basename "$c" | sed 's/-HDMI.*//'; return; }; done; }
C=$(card); C=${C:-card1}
MT="modetest -M tegra"

if [ "$LIST" = 1 ]; then grep -v '^#' "$here/catalogue-disp2x.tsv" | awk -F'\t' '{printf "%s\t%s\t%s\n",$1,$4,$6}'; exit 0; fi

t20() { want DISP-20 || return; command -v modetest >/dev/null || { res DISP-20 SKIP "modetest missing"; return; }
  local bad; bad=$($MT -c 2>/dev/null | awk '/^ +#[0-9]+ /{ if ($12+0 > 600000) n++ } END{print n+0}')
  local ex; ex=$($MT -c 2>/dev/null | awk '/^ +#[0-9]+ /{ if ($12+0 > 600000) print $2"@"$3"("$12"kHz)" }' | head -3 | tr '\n' ' ')
  [ "$bad" = 0 ] && res DISP-20 PASS "no advertised HDMI mode above 600 MHz TMDS" || res DISP-20 FAIL "$bad advertised modes need > 600 MHz (e.g. $ex): sor.c mode_valid returns MODE_OK (patch 0401)"; }

t21() { want DISP-21 || return
  [ "$MODESETS" = 1 ] || { res DISP-21 SKIP "mutating (4K60 modeset + SCDC counters): needs --with-modesets"; return; }
  local out; out=$(DSP_CMA_MIN_MIB=$CMA_MIN OUT=/tmp/disp21.log "$here/tools/mode_probe.sh" 3840x2160@60 2>&1); local r=$?
  hyprctl reload >/dev/null 2>&1
  [ $r = 3 ] && { res DISP-21 SKIP "CmaFree guard: $(echo "$out" | tail -1)"; return; }
  local ced; ced=$(echo "$out" | grep -o 'ced0=[0-9]* ced1=[0-9]* ced2=[0-9]*' | tail -1)
  if echo "$out" | grep -q '3840x2160@60'; then
    case "$ced" in "ced0=0 ced1=0 ced2=0") res DISP-21 PASS "4K60 applied, SCDC scrambling on, no character errors ($ced)" ;;
      *) res DISP-21 WARN "4K60 applied but SCDC character errors: $ced (measured 2026-11-12: ch1 ~67/s)" ;; esac
  else res DISP-21 FAIL "4K60 did not apply: $(echo "$out" | grep hyprctl: | tail -1)"; fi; }

t22() { want DISP-22 || return
  local f; f=$(cmafree)
  if [ "$f" -lt "$CMA_MIN" ]; then res DISP-22 FAIL "CmaFree $f MiB < $CMA_MIN MiB (cma_alloc fails for 33 MB 4K buffers); see report 28 section 7"; return; fi
  local out; out=$(python3 "$here/tools/dumb_alloc.py" "/dev/dri/$C" 2>&1); local r=$?
  [ $r = 0 ] && res DISP-22 PASS "CmaFree $f MiB and 4K dumb buffers create/free without leaking" || res DISP-22 FAIL "$(echo "$out" | tail -2 | tr '\n' ' ')"; }

t23() { want DISP-23 || return
  local g; g=$(sudo cat /sys/kernel/debug/gpio 2>/dev/null | grep -i 'HDMI hotplug detect')
  [ -n "$g" ] || { res DISP-23 SKIP "no HPD gpio line in debugfs (needs root)"; return; }
  local st; st=$(cat /sys/class/drm/$C-HDMI-A-1/status 2>/dev/null); local lvl; lvl=$(echo "$g" | awk '{for(i=1;i<=NF;i++) if($i=="in") print $(i+1)}')
  # DT: GPIO_ACTIVE_LOW, debugfs prints the physical level: lo = sink asserts HPD
  if [ "$lvl" = lo ] && [ "$st" = connected ]; then res DISP-23 PASS "HPD asserted (PM.02 lo, active low) and connector connected (forced: $(grep -c 'forcing HDMI' <(sudo dmesg) ) 'forcing' line(s))"
  elif [ "$lvl" = hi ] && [ "$st" = connected ]; then res DISP-23 WARN "connector connected only because of video=...:e (HPD not asserted: sink off?)"
  else res DISP-23 WARN "HPD level $lvl, status $st"; fi; }

t24() { want DISP-24 || return
  if ls /dev/cec* >/dev/null 2>&1; then res DISP-24 PASS "$(ls /dev/cec* | tr '\n' ' ')"; else res DISP-24 FAIL "no /dev/cec*: CONFIG_CEC_TEGRA=$(zcat /proc/config.gz 2>/dev/null | grep -c '^CONFIG_CEC_TEGRA=[ym]') (config/33-display-spec.config)"; fi; }

t25() { want DISP-25 || return
  local p; p=$($MT -c 2>/dev/null); local miss=""
  for n in "max bpc" "Colorspace" "HDR_OUTPUT_METADATA" "Broadcast RGB" "vrr_capable"; do echo "$p" | grep -q -i "$n" || miss="$miss [$n]"; done
  [ -z "$miss" ] && res DISP-25 PASS "deep colour / colorimetry / HDR / VRR connector properties present" || res DISP-25 WARN "missing HDMI connector properties:$miss (sor.c has no bpc>8, YCbCr or HDR code; report 28 gap table)"; }

t26() { want DISP-26 || return
  local p; p=$($MT -p 2>/dev/null | awk '/^CRTCs:/{f=1} /^Planes:/{f=0} f'); local miss=""
  for n in GAMMA_LUT CTM DEGAMMA_LUT; do echo "$p" | grep -q "$n" || miss="$miss [$n]"; done
  [ -z "$miss" ] && res DISP-26 PASS "CRTC colour pipeline properties present" || res DISP-26 FAIL "CRTC lacks$miss (aquamarine logs \"Couldn't get the gamma_size prop\"; patch 0403 enables the CMU with a fixed sRGB LUT only)"; }

t27() { want DISP-27 || return
  [ -x "$EGL/run.sh" ] && [ -x "$EGL/dsp_egl2" ] || { res DISP-27 SKIP "no GL stack in $EGL (build: see README: R36.5.2 nvidia-l4t-3d-core/gbm extracted, egl/gbm_fbo_probe.c)"; return; }
  [ "$(cmafree)" -ge 32 ] || { res DISP-27 SKIP "CmaFree $(cmafree) MiB < 32: the GBM bo creation would fail (not a GL result)"; return; }
  local out; out=$("$EGL/run.sh" "$EGL/dsp_egl2" 2>&1)
  if echo "$out" | grep -q 'FBO(texture attach) status=0x8cd5 COMPLETE' && echo "$out" | grep -q 'NVIDIA Tegra Xavier'; then res DISP-27 PASS "EGL/GLES 3.2 on GV11B; dmabuf EGLImage -> texture -> FBO COMPLETE (forum 354817 failure absent)"
  else res DISP-27 FAIL "$(echo "$out" | grep -E 'FBO|GL_RENDERER' | head -3 | tr '\n' ' ')"; fi; }

t28() { want DISP-28 || return
  local o; o=$(python3 "$here/tools/drm_caps.py" 2>/dev/null | head -40)
  echo "$o" | grep -q '00000004fe01' && res DISP-28 PASS "planes advertise NVIDIA kind 0xfe block-linear modifiers (GBM's default 0x3000000004fe014)" || res DISP-28 FAIL "plane modifiers are LINEAR + kind 0 only; NVIDIA GBM allocates kind 0xfe (patch 0402)"; }

t29() { want DISP-29 || return
  local g; g=$(ls -d /sys/devices/platform/bus@0/13e00000.host1x/15200000.display/iommu_group 2>/dev/null)
  local f; f=$(sudo dmesg 2>/dev/null | grep -c -i -E 'arm-smmu.*(context fault|Unhandled)')
  if [ -n "$g" ] && [ "$f" = 0 ]; then res DISP-29 PASS "display@15200000 is in an IOMMU group ($(readlink "$g" | sed 's|.*/||')), no SMMU faults"
  elif [ -n "$g" ]; then res DISP-29 WARN "display is behind the ISO SMMU but $f SMMU fault line(s) in dmesg"
  else res DISP-29 FAIL "display@15200000 has no iommu_group: scanout buffers are contiguous CMA (patch 0404 / L6 DTB)"; fi; }

t30() { want DISP-30 || return; res DISP-30 SKIP "manual: plug a DP or USB-C DP-alt sink into a USB-C port; expect $C-DP-1/DP-2 connected + EDID; needs hardware (none attached in report 28)"; }

# DISP-32: CMA leak guard (report 28 section 11): N modeset round trips 1080p60 -> 720p60 -> 1080p60 through Hyprland; every leg makes aquamarine allocate a NEW swapchain
# (8.0 MiB x3 at 1080p, 3.5 MiB x3 at 720p). With the OOT cached-pin leak (patch 0405) each round trip burns ~35 MiB for good; fixed = drift ~0.
t32() { want DISP-32 || return
  [ "$MODESETS" = 1 ] || { res DISP-32 SKIP "mutating (modesets): needs --with-modesets"; return; }
  local n=${DSP_LEAK_TRIPS:-3} start end i; start=$(cmafree)
  [ "$start" -ge $((CMA_MIN + 40 * n)) ] || { res DISP-32 SKIP "CmaFree $start MiB < $((CMA_MIN + 40 * n)) MiB (guard: a leaking kernel would take 40 MiB per trip)"; return; }
  export XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 HYPRLAND_INSTANCE_SIGNATURE; HYPRLAND_INSTANCE_SIGNATURE=$(ls -t /run/user/1000/hypr 2>/dev/null | head -1)
  mon() { hyprctl eval "hl.monitor({ output = \"HDMI-A-1\", mode = \"$1\", position = \"0x0\", scale = 1 })" >/dev/null 2>&1; sleep 5; }
  for i in $(seq 1 "$n"); do
    [ "$(cmafree)" -ge $((CMA_MIN)) ] || { hyprctl reload >/dev/null 2>&1; res DISP-32 FAIL "stopped in trip $i: CmaFree $(cmafree) MiB < $CMA_MIN (started at $start): LEAK"; return; }
    mon 1280x720@60; mon 1920x1080@60
  done
  hyprctl reload >/dev/null 2>&1; sleep 4; end=$(cmafree)
  [ $((start - end)) -le 16 ] && res DISP-32 PASS "$n round trips, CmaFree $start -> $end MiB (drift $((end - start)) MiB <= 16)" \
    || res DISP-32 FAIL "$n round trips, CmaFree $start -> $end MiB: $((start - end)) MiB lost for good (cached DC pin mapping keeps the GEM object alive; patch 0405)"; }

t33() { want DISP-33 || return; res DISP-33 SKIP "manual/needs DRM master: stop sddm, run tests/cma_leak_repro gem|fb|scanout (README section 'leak reproducer'); PASS = drift <= 16 MiB in all three"; }

for t in t20 t21 t22 t23 t24 t25 t26 t27 t28 t29 t30 t32 t33; do $t; done
[ "$nfail" = 0 ] || rc=1
echo "disp2x: $nfail FAIL"; exit $rc
