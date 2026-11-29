#!/bin/bash
# PHASE 2 board runner for the GPU-composited Hyprland ladder (report 33). NOT RUN IN PHASE 1: it starts only after Main's "BOARD GO".
# Runs ON the board (ssh xavier). Nothing is installed system-wide except by `g2-install`, which is its own explicit step.
#
#   phase2.sh preflight                      facts + guards, read-only
#   phase2.sh g0-probes                      G0a: egl_probe, dmabuf_probe, copy_bench (desktop keeps running, no DRM master needed)
#   phase2.sh g0-kms cpu|gpu|direct [secs]   G0b: kms_present on the real HDMI output. STOPS SDDM, restarts it on exit (trap)
#   phase2.sh g1-aq auto|cpu|gpu [frames]    G1: aq_gpu_test on libaquamarine (patched). STOPS SDDM, restarts it on exit
#   phase2.sh g2-install                     G2 step 1: pacman -U aquamarine-xavier-gpu (/opt/xavier-gpu only) + the extra SDDM session entry
#   phase2.sh g2-select on|off               G2 step 2: one-shot autologin into the GPU session / back (files under /etc/sddm.conf.d only)
#   phase2.sh g2-collect <label>             G2 step 3: inside the running GPU session: 60 s of metrics + grim screenshot + copy stats
#   phase2.sh rollback                       kill switch + remove the entry + the autologin override; software session is the default again
#
# Layout: $GPUC (default ~/gpuc) holds probes/ (compiled on the build host), pkg/ (the package), the repo's session/ and scripts/ dirs are next to it.
# Every experiment goes through m_begin/m_end (scripts/metrics.sh): CmaFree before/after, temps, clean kernel log, CPU%, GPU load.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GPUC=${GPUC:-$HOME/gpuc}
# shellcheck source=../session/env.sh
. "$here/../session/env.sh"
# shellcheck source=metrics.sh
. "$here/metrics.sh"

card_node() { readlink -f "$GPUC_DRM_DEVICE"; }

die() { echo "FAIL: $*" >&2; exit 1; }

# the compositor must never be left stopped: every command that stops SDDM restarts it on exit, success or not
SDDM_STOPPED=0
restore_desktop() { ((SDDM_STOPPED)) && { echo "restarting sddm"; sudo systemctl start sddm; SDDM_STOPPED=0; } || true; }
# after sddm is back: wait until the autologin session's Hyprland answers hyprctl (about 35-60 s), then prove the real output with a grim
# screenshot; a restored desktop has > 10000 colours (a black frame has 1)
wait_desktop() {
  local label=$1 i rt=/run/user/$(id -u) sig
  export XDG_RUNTIME_DIR=$rt
  for i in $(seq 1 90); do
    sig=$(ls -t "$rt"/hypr 2>/dev/null | head -1)
    if [[ -n $sig ]] && HYPRLAND_INSTANCE_SIGNATURE=$sig hyprctl monitors >/dev/null 2>&1; then export HYPRLAND_INSTANCE_SIGNATURE=$sig; break; fi
    sleep 2
  done
  for i in $(seq 1 20); do
    sleep 4
    M_COLOURS=0
    m_screenshot "$label" >/dev/null 2>&1 || continue
    [[ ${M_COLOURS:-0} =~ ^[0-9]+$ ]] && ((M_COLOURS > 10000)) && break
  done
  m_screenshot "$label" || echo "FAIL: no screenshot of the restored desktop"
  [[ ${M_COLOURS:-0} =~ ^[0-9]+$ ]] && ((M_COLOURS > 10000)) && echo "desktop restored: $M_COLOURS colours" || echo "WARNING: restored desktop screenshot has ${M_COLOURS:-?} colours"
}
stop_desktop() {
  gpuc_cma_ok || die "CmaFree $(gpuc_cma_free_mib) MiB below $GPUC_CMA_MIN_MIB MiB: no display experiment"
  trap restore_desktop EXIT INT TERM
  sudo systemctl stop sddm
  SDDM_STOPPED=1
  sleep 2
}

envargs() { # VAR=value words for `sudo env`, from the probe flavour (sudo drops LD_LIBRARY_PATH otherwise)
  ( gpuc_env_probe; env | grep -E '^(LD_LIBRARY_PATH|__EGL_VENDOR_LIBRARY_DIRS|__EGL_EXTERNAL_PLATFORM_CONFIG_DIRS|GBM_BACKENDS_PATH)=' )
}

cmd_preflight() {
  echo "kernel: $(uname -r)"
  [[ $(uname -r) == *xavier*gpu* ]] || die "not a *-xavier*-gpu kernel: the OOT GPU stack is not loaded"
  echo "CmaFree: $(gpuc_cma_free_mib) MiB (guard $GPUC_CMA_MIN_MIB)"; gpuc_cma_ok || die "CmaFree below the guard"
  if pgrep -f 'validate/soak/soak.sh' >/dev/null; then die "the 12 h soak is still running: wait for it (or Main's explicit go)"; fi
  echo "DRM device link: $GPUC_DRM_DEVICE -> $(card_node)"; ls -l /dev/dri/ /dev/dri/by-path/
  echo "DRM driver: $(cat /sys/class/drm/$(basename "$(card_node)")/device/driver/module/version 2>/dev/null || true) $(basename "$(readlink -f "/sys/class/drm/$(basename "$(card_node)")/device/driver")")"
  echo "sddm: $(systemctl is-active sddm) (default session unchanged by anything in this script until g2-install/g2-select)"
  echo "wayland-sessions:"; ls /usr/share/wayland-sessions/
  echo "sddm conf:"; ls /etc/sddm.conf.d/ 2>/dev/null || true
  gpuc_nv_present || echo "NOTE: private NVIDIA tree missing: rsync ~/dsp-egl (scripts/fetch-r36-gl.sh) then session/setup-private-dirs.sh"
  for b in egl_probe dmabuf_probe copy_bench kms_present aq_gpu_test; do [[ -x $GPUC/probes/$b ]] && echo "ok   $GPUC/probes/$b" || echo "MISS $GPUC/probes/$b"; done
  command -v grim >/dev/null && echo "ok   grim" || echo "MISS grim"
  df -h "$HOME" | tail -1
  m_begin preflight; m_end preflight
}

cmd_g0_probes() {
  gpuc_cma_ok || die "CmaFree below the guard"
  bash "$here/../session/setup-private-dirs.sh"
  gpuc_env_probe
  local card render; card=$(card_node); render=${GPUC_RENDER_NODE:-/dev/dri/renderD128}
  m_begin g0a-egl-probe
  "$GPUC/probes/egl_probe" --render "$render" --card "$card" | tee "$GPUC_OUT/egl_probe.txt"
  m_end g0a-egl-probe
  m_begin g0a-dmabuf-probe
  "$GPUC/probes/dmabuf_probe" --render "$render" --card "$card" --size 640x360 --kms-import | tee "$GPUC_OUT/dmabuf_probe.txt"
  m_end g0a-dmabuf-probe
  local sz
  for sz in 1920x1080 3840x2160; do
    m_begin "g0a-copy-bench-$sz"
    "$GPUC/probes/copy_bench" --render "$render" --card "$card" --size "$sz" --frames 120 --damage-pct 5 | tee "$GPUC_OUT/copy_bench-$sz.txt"
    m_end "g0a-copy-bench-$sz"
  done
  echo "G0a done: $GPUC_OUT  ([FAIL] lines in egl_probe.txt/dmabuf_probe.txt decide the design, see report 33 section 6)"
}

cmd_g0_kms() {
  local mode=${1:?cpu|gpu|direct} secs=${2:-10}
  gpuc_env_probe
  local card render; card=$(card_node); render=${GPUC_RENDER_NODE:-/dev/dri/renderD128}
  local crc=; crc=$(ls /sys/kernel/debug/dri/*/crc 2>/dev/null | head -1 || true)
  m_begin "g0b-kms-$mode"
  stop_desktop
  # run as root (DRM master on an idle display), NVIDIA's env passed through `env`
  mapfile -t EA < <(envargs)
  sudo env "${EA[@]}" "$GPUC/probes/kms_present" --card "$card" --render "$render" --copy "$mode" --seconds "$secs" | tee "$GPUC_OUT/kms_present-$mode.txt"
  echo "--- static pattern + display CRC (cpu/gpu vs direct must agree if the controller scans out the same pixels)"
  sudo env "${EA[@]}" "$GPUC/probes/kms_present" --card "$card" --render "$render" --copy "$mode" --seconds 3 --static ${crc:+--crc-file "$crc"} | tee "$GPUC_OUT/kms_present-$mode-static.txt"
  restore_desktop
  wait_desktop "g0b-kms-$mode-restored"
  m_end "g0b-kms-$mode"
}

cmd_g1_aq() {
  local mode=${1:-auto} frames=${2:-600}
  [[ -x $GPUC/probes/aq_gpu_test ]] || die "aq_gpu_test not built"
  [[ -f $GPUC_PREFIX/lib/libaquamarine.so.15 ]] || die "$GPUC_PREFIX/lib/libaquamarine.so.15 missing: g1 uses the patched library; install the package first (g2-install step 1) or point GPUC_PREFIX at an unpacked copy"
  m_begin "g1-aq-$mode"
  stop_desktop
  mapfile -t EA < <(envargs)
  # the loader reads LD_LIBRARY_PATH once: the patched library first, then NVIDIA's private dirs. AQ_SCOPE_* is the session flavour,
  # the probes use the plain variables; aq_gpu_test is its own process so both are harmless.
  local X=(); [[ -n ${AQ_TRACE:-} ]] && X+=(AQ_TRACE=1); [[ -n ${AQ_GBM_RENDER_NODE_OFF:-} ]] || X+=(AQ_GBM_RENDER_NODE=1)
  sudo env "${EA[@]}" "LD_LIBRARY_PATH=$GPUC_PREFIX/lib:$(printf '%s\n' "${EA[@]}" | sed -n 's/^LD_LIBRARY_PATH=//p')" \
    "AQ_DRM_DEVICES=$GPUC_DRM_DEVICE" "AQ_SCANOUT_COPY=$mode" AQ_COPY_STATS=1 "${X[@]}" \
    timeout 120 seatd-launch -- "$GPUC/probes/aq_gpu_test" --frames "$frames" 2>&1 | tee "$GPUC_OUT/aq_gpu_test-$mode.txt" || true
  restore_desktop
  wait_desktop "g1-aq-$mode-restored"
  m_end "g1-aq-$mode"
}

cmd_g2_install() {
  gpuc_cma_ok || die "CmaFree below the guard"
  local pkg; pkg=$(ls "$GPUC"/pkg/aquamarine-xavier-gpu-*.pkg.tar.* | tail -1)
  echo "stock aquamarine for rollback: $(pacman -Q aquamarine) (untouched)"
  echo "installing $pkg (files: /opt/xavier-gpu/lib/libaquamarine.so.15* only; the stock aquamarine in /usr/lib is untouched)"
  sudo pacman -U --noconfirm "$pkg"
  bash "$here/../session/setup-private-dirs.sh"
  sudo bash "$here/../session/install-session.sh" --apply
  echo "next: g2-select on  (rollback at any time: phase2.sh rollback)"
}

cmd_g2_select() {
  case ${1:?on|off} in
    on)
      gpuc_cma_ok || die "CmaFree below the guard"
      local user; user=$(id -un)
      sudo install -d /etc/sddm.conf.d
      printf '[Autologin]\nUser=%s\nSession=omarchy-gpu\n' "$user" | sudo tee /etc/sddm.conf.d/99-xavier-gpu-once.conf >/dev/null
      echo "SDDM now autologins $user into omarchy-gpu. Apply with: sudo systemctl restart sddm  (kills the current session, ~35 s to the desktop)"
      ;;
    off)
      sudo rm -fv /etc/sddm.conf.d/99-xavier-gpu-once.conf
      echo "next SDDM start uses the stock session; apply with: sudo systemctl restart sddm"
      ;;
  esac
}

cmd_g2_collect() {
  local label=${1:?label}
  [[ -n ${XAVIER_GPU_SESSION:-} || -n $(pgrep -a Hyprland | head -1 || true) ]] || die "no Hyprland running"
  export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
  local sig; sig=$(ls -t "$XDG_RUNTIME_DIR"/hypr 2>/dev/null | head -1)
  export HYPRLAND_INSTANCE_SIGNATURE=${HYPRLAND_INSTANCE_SIGNATURE:-$sig}
  m_begin "g2-$label"
  hyprctl monitors | tee "$GPUC_OUT/g2-$label.monitors.txt"
  hyprctl systeminfo 2>/dev/null | tee "$GPUC_OUT/g2-$label.systeminfo.txt" | head -20 || true
  grep -a -E 'AQ|aquamarine|scanout copy|EGL|GL_RENDERER|renderer|OpenGL|GBM|drm:' "$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.log" 2>/dev/null | head -80 | tee "$GPUC_OUT/g2-$label.hyprland-log-head.txt" || true
  sleep 60   # steady state: nothing moves, then a burst of animation (workspace switch) for the copy stats
  hyprctl dispatch workspace 2 >/dev/null 2>&1 || true; sleep 1; hyprctl dispatch workspace 1 >/dev/null 2>&1 || true; sleep 2
  m_screenshot "g2-$label"
  grep -a 'scanout copy stats' "$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.log" 2>/dev/null | tail -5 | tee "$GPUC_OUT/g2-$label.copy-stats.txt" || true
  m_end "g2-$label"
}

cmd_rollback() {
  mkdir -p "$HOME/.local/state/xavier-gpu" && touch "$HOME/.local/state/xavier-gpu/disable"
  sudo rm -fv /etc/sddm.conf.d/99-xavier-gpu-once.conf
  sudo touch /etc/xavier-gpu/disable 2>/dev/null || { sudo mkdir -p /etc/xavier-gpu && sudo touch /etc/xavier-gpu/disable; }
  echo "kill switch set (the GPU session entry now starts the software session). Remove the entry: sudo bash session/install-session.sh --remove"
  echo "to leave the GPU session right now: sudo systemctl restart sddm (stock autologin session)"
}

case ${1:-} in
  preflight) cmd_preflight ;;
  g0-probes) cmd_g0_probes ;;
  g0-kms) shift; cmd_g0_kms "$@" ;;
  g1-aq) shift; cmd_g1_aq "$@" ;;
  g2-install) cmd_g2_install ;;
  g2-select) shift; cmd_g2_select "$@" ;;
  g2-collect) shift; cmd_g2_collect "$@" ;;
  rollback) cmd_rollback ;;
  *) sed -n '2,19p' "$0"; exit 2 ;;
esac
