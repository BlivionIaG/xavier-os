#!/bin/bash
# PHASE 3 board runner: GL clients on the GV11B in the GPU-composited session (G3, report 33 §13). NOT RUN IN PHASE 1: it starts only after
# Main's "BOARD GO" (a soak runs in the GPU session until then). Runs ON the board (ssh xavier). Every experiment goes through
# m_begin/m_end (scripts/metrics.sh): CmaFree after sync+drop_caches, temps, filtered kernel log, CPU%, GPU load, grim screenshot.
#
#   phase3.sh preflight                       read-only: GPU session up? staged files? CmaFree guard
#   phase3.sh g3-stage                        write the per-variant EGL external-platform JSON dirs under ~/.local/share/xavier-gpu
#   phase3.sh c0 <variant> [secs]             C0: wl_egl_client (EGL_PLATFORM_WAYLAND, linux-dmabuf present) in the LIVE GPU session;
#                                             variant = shipped | arch | wl2 | none (see session/env.sh gpuc_env_client)
#   phase3.sh c1 [gl|es]                      C1: Xwayland (glamor) as a client of the GPU session on NVIDIA EGL/GBM + what X11 clients get
#   phase3.sh c2 [url]                        C2: Chromium with ANGLE-GLES on NVIDIA EGL (ozone wayland), chrome://gpu screenshot + OCR + gpu-process fds
#   phase3.sh k0410 on|off                    C3 step 1: swap the OOT tegra-drm.ko for the 0410 build (runtime only, no reboot, no file in
#                                             /lib/modules is replaced); STOPS SDDM and restarts it (trap). off = modprobe the stock module back
#   phase3.sh c3                              C3 step 2: after `k0410 on`: DRM_CAP_SYNCOBJ_TIMELINE, wp_linux_drm_syncobj_manager_v1, c0 re-run
#
# Gates and the decision tree: report 33 §13.4. The software session stays the packaged default; nothing here changes a default.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
GPUC=${GPUC:-$HOME/gpuc}
# shellcheck source=../session/env.sh
. "$here/../session/env.sh"
# shellcheck source=metrics.sh
. "$here/metrics.sh"
G3=$GPUC_G3
die() { echo "FAIL: $*" >&2; exit 1; }

hypr_env() {
  export XDG_RUNTIME_DIR=/run/user/$(id -u)
  local sig; sig=$(ls -t "$XDG_RUNTIME_DIR/hypr" 2>/dev/null | head -1)
  [[ -n $sig ]] || die "no Hyprland instance"
  export HYPRLAND_INSTANCE_SIGNATURE=$sig
  export WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-wayland-1}
  HPID=$(pgrep -u "$(id -u)" -x Hyprland | head -1) || die "Hyprland is not running"
}
need_gpu_session() {
  hypr_env
  tr '\0' '\n' < "/proc/$HPID/environ" | grep -q '^XAVIER_GPU_SESSION=1$' || die "Hyprland $HPID is not the GPU session (no XAVIER_GPU_SESSION=1): phase2.sh g2-select on + restart sddm"
  [[ $(ls -l "/proc/$HPID/fd" | grep -c nvgpu) -gt 0 ]] || die "Hyprland $HPID has no nvgpu fds: not rendering on the GPU"
}
guard() { gpuc_cma_ok || die "CmaFree $(gpuc_cma_free_mib) MiB below $GPUC_CMA_MIN_MIB MiB (after drop_caches): no display experiment"; }
sdd_alive() { pgrep -u "$(id -u)" -x Hyprland >/dev/null; }

# the white-line-free centre points of the three bars of wl_egl_client, from the window geometry in `hyprctl clients`
client_geometry() { # class -> "x y w h"
  hyprctl clients | awk -v c="$1" 'BEGIN{RS=""} $0 ~ "class: " c { for (i=1;i<=NF;i++) {} match($0,/at: [0-9-]+,[0-9-]+/); a=substr($0,RSTART+4,RLENGTH-4); match($0,/size: [0-9]+,[0-9]+/); s=substr($0,RSTART+6,RLENGTH-6); split(a,p,","); split(s,z,","); print p[1], p[2], z[1], z[2]; exit }'
}
px() { magick "$1" -format '%[fx:int(255*p{'"$2,$3"'}.r+0.5)],%[fx:int(255*p{'"$2,$3"'}.g+0.5)],%[fx:int(255*p{'"$2,$3"'}.b+0.5)]' info: 2>/dev/null; }

cmd_preflight() {
  echo "kernel: $(uname -r)"; echo "CmaFree: $(gpuc_cma_free_mib) MiB (guard $GPUC_CMA_MIN_MIB, read after drop_caches; Cached $(gpuc_cached_mib) MiB)"
  gpuc_cma_ok || echo "WARNING: CmaFree below the guard"
  if hypr_env 2>/dev/null; then
    echo "Hyprland pid $HPID"; echo "  GPU session: $(tr '\0' '\n' < "/proc/$HPID/environ" | grep -cE '^XAVIER_GPU_SESSION=1$') nvgpu fds: $(ls -l "/proc/$HPID/fd" | grep -c nvgpu)"
  else echo "no Hyprland running"; fi
  for f in "$G3/bin/wl_egl_client" "$GPUC_R/nvidia/libnvidia-egl-wayland.so.1" "$G3/egl-platform/egl-wayland/usr/lib/libnvidia-egl-wayland.so.1.1.24" "$G3/egl-platform/egl-wayland2/usr/lib/libnvidia-egl-wayland2.so.1.0.2" "$G3/kmod/tegra-drm.ko"; do
    [[ -e $f ]] && echo "ok      $f" || echo "MISSING $f"
  done
  for t in Xwayland chromium glxinfo es2_info xeyes xterm xdpyinfo tesseract magick grim; do printf '%-10s %s\n' "$t" "$(command -v $t || echo -)"; done
  echo "tegra-drm loaded: $(lsmod | awk '$1=="tegra_drm"{print $1, $2, "used by", $3}')"
}

cmd_g3_stage() {
  mkdir -p "$GPUC_PLATFORM_ROOT"/{shipped,arch,wl2,none,patched,gbm,gbm-patched,x11}
  mk() { # variant json-name library
    [[ -e $3 ]] || { echo "skip $1: $3 missing"; return 0; }
    printf '{\n    "file_format_version" : "1.0.0",\n    "ICD" : {\n        "library_path" : "%s"\n    }\n}\n' "$3" > "$GPUC_PLATFORM_ROOT/$1/$2"
    echo "wrote $GPUC_PLATFORM_ROOT/$1/$2 -> $3"
  }
  mk shipped 10_nvidia_wayland.json "$GPUC_R/nvidia/libnvidia-egl-wayland.so.1.1.11"
  mk arch 10_nvidia_wayland.json "$G3/egl-platform/egl-wayland/usr/lib/libnvidia-egl-wayland.so.1.1.24"
  mk wl2 09_nvidia_wayland2.json "$G3/egl-platform/egl-wayland2/usr/lib/libnvidia-egl-wayland2.so.1.0.2"
  # patched = egl-wayland 1.1.24 built from source with patches/egl-platform/0002 (build.sh eglplat); gbm = shipped egl-wayland + patched egl-gbm
  # (0001: accepts the GBM backend name "tegra"; EGL_PLATFORM_GBM_KHR is what Xwayland's glamor asks for); gbm-patched = both patched
  mk patched 10_nvidia_wayland.json "$G3/eglplat/libnvidia-egl-wayland.so.1.1.24"
  mk gbm 10_nvidia_wayland.json "$GPUC_R/nvidia/libnvidia-egl-wayland.so.1.1.11"
  mk gbm 15_nvidia_gbm.json "$G3/eglplat/libnvidia-egl-gbm.so.1.1.3"
  mk gbm-patched 10_nvidia_wayland.json "$G3/eglplat/libnvidia-egl-wayland.so.1.1.24"
  mk gbm-patched 15_nvidia_gbm.json "$G3/eglplat/libnvidia-egl-gbm.so.1.1.3"
  mk x11 20_nvidia_xcb.json "$(ls "$G3"/egl-platform/egl-x11/usr/lib/libnvidia-egl-xcb.so.1.* 2>/dev/null | head -1)"
  mk x11 21_nvidia_xlib.json "$(ls "$G3"/egl-platform/egl-x11/usr/lib/libnvidia-egl-xlib.so.1.* 2>/dev/null | head -1)"
  echo "variants: $(ls "$GPUC_PLATFORM_ROOT" | tr '\n' ' ')"
}

cmd_c0() {
  local variant=${1:?shipped|arch|wl2|none} secs=${2:-20} label cp rc=0 g x y w h t gsum=0 gmax=0 gn=0 l
  label=c0-$variant
  need_gpu_session; guard
  [[ -x $G3/bin/wl_egl_client ]] || die "$G3/bin/wl_egl_client missing (build.sh g3 on the build host, rsync out/g3 to $G3)"
  [[ -d $GPUC_PKG_PLATFORM_ROOT/$variant || -d $GPUC_PLATFORM_ROOT/$variant ]] || die "no EGL platform dir for '$variant' (packaged: $GPUC_PKG_PLATFORM_ROOT, hand-staged: run g3-stage)"
  m_begin "$label"
  ls "$HOME/.cache/hyprland" 2>/dev/null | sort > "$GPUC_OUT/$label.crashreports.before"
  (
    gpuc_env_client "$variant"
    export EGL_LOG_LEVEL=debug
    exec timeout $((secs + 40)) "$G3/bin/wl_egl_client" -n $((secs * 60)) -v
  ) > "$GPUC_OUT/$label.client.txt" 2>&1 &
  cp=$!
  sleep 5
  # let the client run: sample the GPU load and look for the window
  t=$((SECONDS + secs - 5))
  while ((SECONDS < t)) && kill -0 "$cp" 2>/dev/null; do
    l=$(m_gpu_load); [[ $l =~ ^[0-9]+$ ]] && { gsum=$((gsum + l)); gn=$((gn + 1)); ((l > gmax)) && gmax=$l; }
    sleep 0.2
  done
  read -r x y w h < <(client_geometry xavier-gl-client || true) || true
  if [[ -n ${w:-} ]]; then
    echo "client window: at $x,$y size ${w}x$h"
    grim -g "$x,$y ${w}x$h" "$GPUC_OUT/$label.client.png" 2>/dev/null || true
    if [[ -s $GPUC_OUT/$label.client.png ]]; then
      echo "bar centres at 1/4 height, away from the moving white line (want 255,0,0 / 0,255,0 / 0,0,255): $(px "$GPUC_OUT/$label.client.png" $((w / 6)) $((h / 4))) / $(px "$GPUC_OUT/$label.client.png" $((w / 2)) $((h / 4))) / $(px "$GPUC_OUT/$label.client.png" $((5 * w / 6)) $((h / 4)))"
    fi
  else echo "no xavier-gl-client window in hyprctl clients"; fi
  wait "$cp" || rc=$?
  echo "client exit status $rc"
  echo "GPU load while the client ran: avg $((gn ? gsum / gn : 0))/1000 max $gmax/1000 ($gn samples)"
  sdd_alive && echo "Hyprland still running: $(pgrep -u "$(id -u)" -x Hyprland | head -1) (was $HPID)" || echo "FAIL: Hyprland is gone"
  ls "$HOME/.cache/hyprland" 2>/dev/null | sort | comm -13 "$GPUC_OUT/$label.crashreports.before" - | sed 's/^/NEW crash report: /'
  grep -E '^\[(PASS|FAIL|INFO)\]' "$GPUC_OUT/$label.client.txt" || true
  grep -avE '^\[(PASS|FAIL|INFO)\]' "$GPUC_OUT/$label.client.txt" | head -30 | sed 's/^/client stderr: /'
  m_end "$label"
}

cmd_c1() {
  local mode=${1:-gl} log disp=:9
  need_gpu_session; guard
  command -v Xwayland >/dev/null || die "Xwayland missing"
  log=$GPUC_OUT/c1-xwayland-$mode.log
  m_begin "c1-xwayland-$mode"
  ( gpuc_env_client "${C1_VARIANT:-gbm}"; exec timeout 150 Xwayland $disp -rootless -noreset -verbose 7 -glamor "$mode" ) > "$log" 2>&1 &
  local xp=$! T=$G3/tools/usr/bin
  sleep 6
  grep -aiE 'glamor|EGL|GBM|dri3|modifier|dmabuf|syncobj|failed' "$log" | head -20 || true
  if [[ -S /tmp/.X11-unix/X9 ]]; then
    echo "Xwayland $disp is up"
    for c in "glxinfo -B" "es2_info" "eglinfo"; do
      [[ -x $T/${c%% *} ]] || continue
      echo "--- $c on $disp, NVIDIA client env:"; (gpuc_env_client "${C1_CLIENT_VARIANT:-none}"; DISPLAY=$disp timeout 20 $T/$c 2>&1 | grep -iE 'renderer|vendor|error|direct rendering|failed|X11 platform' | head -8) || true
    done
    for c in es2gears_x11 glxgears xeyes; do
      [[ -x $T/$c ]] || continue
      ( gpuc_env_client "${C1_CLIENT_VARIANT:-none}"; DISPLAY=$disp timeout 10 $T/$c >/dev/null 2>&1 ) & sleep 5
      echo "--- $c: gpu load $(m_gpu_load), Xwayland cpu $(ps -o %cpu= -C Xwayland | tr '\n' ' ')"; m_screenshot "c1-xwayland-$mode-$c" || true
      pkill -x "$c" 2>/dev/null || true; sleep 1
    done
  else echo "FAIL: Xwayland did not come up, see $log"; fi
  kill "$xp" 2>/dev/null || true; wait "$xp" 2>/dev/null || true
  m_end "c1-xwayland-$mode"
}

cmd_c2() {
  # Measured 2026-11-13: without --disable-gpu-sandbox the GPU process logs "Can't initialize nvrm channel" + eglCreateSync 0x3003 (the sandbox
  # blocks NVIDIA's nvhost/nvmap channel setup); Vulkan is probed and fails harmlessly (--disable-features=Vulkan silences it).
  local url=${1:-about:blank} dir cpid gp port=9222 g0 g1 gs=0 gn=0 l
  need_gpu_session; guard
  command -v chromium >/dev/null || die "chromium missing"
  command -v node >/dev/null || die "node missing (tests/cdp_gpu_info.mjs needs node >= 22)"
  dir=$(mktemp -d /tmp/gpuc-cr.XXXXXX)
  m_begin "c2-chromium"
  (
    gpuc_env_client "${C2_VARIANT:-shipped}"
    exec timeout 120 chromium --user-data-dir="$dir" --no-first-run --ozone-platform=wayland --use-gl=angle --use-angle=gles-egl \
      --ignore-gpu-blocklist --enable-gpu-rasterization --enable-zero-copy --disable-gpu-sandbox --disable-features=Vulkan \
      --remote-debugging-port=$port --enable-logging=stderr --v=0 ${CHROMIUM_EXTRA:-} "$url"
  ) > "$GPUC_OUT/c2-chromium.log" 2>&1 &
  cpid=$!
  sleep 20
  node "${GPUC_TESTS:-$HOME/gpuc/repo/tests}/cdp_gpu_info.mjs" $port 2>&1 | tee "$GPUC_OUT/c2-chromium-cdp.txt" | cut -c1-240 | head -30
  m_screenshot "c2-chromium"
  for gp in $(pgrep -f "user-data-dir=$dir" | while read -r p; do grep -qa -- '--type=gpu-process' "/proc/$p/cmdline" 2>/dev/null && echo "$p"; done); do
    echo "gpu-process $gp: nvgpu fds $(ls -l "/proc/$gp/fd" 2>/dev/null | grep -c nvgpu), libEGL_nvidia mapped: $(grep -c libEGL_nvidia "/proc/$gp/maps")"
  done
  pkill -f "user-data-dir=$dir" 2>/dev/null || true; wait "$cpid" 2>/dev/null || true
  grep -aiE 'nvrm|eglCreateSync|gbm|dmabuf|error' "$GPUC_OUT/c2-chromium.log" | sort | uniq -c | sort -rn | head -10 | cut -c1-200 || true
  rm -rf "$dir"
  m_end "c2-chromium"
}

# --- C3: kernel patch 0410 as a runtime module swap (no reboot, no file in /lib/modules touched) ---
SDDM_STOPPED=0
restore_desktop() { ((SDDM_STOPPED)) && { echo "restarting sddm"; sudo systemctl start sddm; SDDM_STOPPED=0; } || true; }
# What holds tegra_drm (measured 2026-11-13, refcnt 3 with no /dev/dri user): fbcon on tegradrmfb (1) and 2 refs from the dpaux i2c adapters /
# the sor outputs that use them (`of_find_i2c_adapter_by_node` takes the adapter's owner = tegra_drm). Release in this order: fbcon, the host1x
# `drm` device, ALL sor devices, then the dpaux devices (dpaux first: `i2c_del_adapter` blocks in D state until the sor has let go of the adapter;
# it completes by itself once the sor is unbound). Each unbind has a 15 s kill timeout. Afterwards refcnt is 0 and rmmod works.
fbcon_unbind() { local v; for v in /sys/class/vtconsole/vtcon*; do grep -q 'frame buffer' "$v/name" && echo 0 | sudo tee "$v/bind" >/dev/null && echo "fbcon unbound ($v)"; done; return 0; }
fbcon_rebind() { local v; for v in /sys/class/vtconsole/vtcon*; do grep -q 'frame buffer' "$v/name" && echo 1 | sudo tee "$v/bind" >/dev/null && echo "fbcon rebound ($v)"; done; return 0; }
tegra_drm_quiesce() {
  local d
  fbcon_unbind
  echo drm | sudo timeout -s KILL 15 tee /sys/bus/host1x/drivers/drm/unbind >/dev/null || true
  for d in /sys/bus/platform/drivers/tegra-sor/*.sor; do
    [[ -e $d ]] && { echo "unbind sor ${d##*/}"; basename "$d" | sudo timeout -s KILL 15 tee /sys/bus/platform/drivers/tegra-sor/unbind >/dev/null || true; }
  done
  for d in /sys/bus/platform/drivers/tegra-dpaux/*.dpaux; do
    [[ -e $d ]] && { echo "unbind dpaux ${d##*/}"; basename "$d" | sudo timeout -s KILL 15 tee /sys/bus/platform/drivers/tegra-dpaux/unbind >/dev/null || true; }
  done
  echo "tegra_drm refcnt after quiesce: $(cat /sys/module/tegra_drm/refcnt)"
}
cmd_k0410() {
  local ko=$G3/kmod/tegra-drm.ko
  case ${1:?on|off} in
    on)
      [[ -f $ko ]] || die "$ko missing (build-0410.sh on the build host, copy out/k0410/tegra-drm.ko)"
      guard
      m_begin k0410-on
      trap restore_desktop EXIT INT TERM
      sudo systemctl stop sddm; SDDM_STOPPED=1; sleep 3
      lsmod | grep -E '^tegra_drm|^host1x' || true
      tegra_drm_quiesce
      if sudo rmmod tegra_drm; then
        sudo insmod "$ko" && echo "inserted $ko" || { echo "insmod failed: putting the stock module back"; sudo modprobe tegra-drm; }
      else echo "rmmod tegra_drm failed (in use): nothing changed; the DRM device stays unbound until reload"; sudo modprobe tegra-drm || true; fi
      fbcon_rebind
      echo "tegra_drm now: $(modinfo -F filename tegra_drm 2>/dev/null) loaded: $(lsmod | awk '$1=="tegra_drm"{print $2, "used by", $3}')"
      sleep 2
      journalctl -k --since "-1min" --no-pager | grep -iE 'tegra|drm|host1x|nvgpu|BUG|WARN' | tail -15 || true
      restore_desktop; trap - EXIT INT TERM
      m_end k0410-on
      ;;
    off)
      m_begin k0410-off
      trap restore_desktop EXIT INT TERM
      sudo systemctl stop sddm; SDDM_STOPPED=1; sleep 3
      tegra_drm_quiesce
      sudo rmmod tegra_drm && sudo modprobe tegra-drm && echo "stock tegra-drm loaded: $(modinfo -F filename tegra_drm)"
      fbcon_rebind
      restore_desktop; trap - EXIT INT TERM
      m_end k0410-off
      ;;
  esac
}

cmd_c3() {
  need_gpu_session
  m_begin c3-explicit-sync
  echo "tegra_drm: $(lsmod | awk '$1=="tegra_drm"{print $1, $2}') srcversion $(cat /sys/module/tegra_drm/srcversion 2>/dev/null)"
  [[ -x $G3/bin/drm_caps ]] && "$G3/bin/drm_caps" | tee "$GPUC_OUT/c3-drm_caps.txt" || echo "drm_caps missing in $G3/bin"
  hyprctl systeminfo 2>/dev/null | grep -iE 'explicit|syncobj' | head -5 || true
  m_end c3-explicit-sync
  echo "next: phase3.sh c0 <variant> (its [INFO] compositor globals line shows drm_syncobj=yes/no) and the compare vs the earlier c0 run"
}

case ${1:-} in
  preflight) cmd_preflight ;;
  g3-stage) cmd_g3_stage ;;
  c0) shift; cmd_c0 "$@" ;;
  c1) shift; cmd_c1 "$@" ;;
  c2) shift; cmd_c2 "$@" ;;
  k0410) shift; cmd_k0410 "$@" ;;
  c3) cmd_c3 ;;
  *) sed -n '2,19p' "$0"; exit 2 ;;
esac
