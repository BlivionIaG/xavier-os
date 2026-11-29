# shellcheck shell=bash
# Source me. Environment for the GPU-composited (NVIDIA EGL) Hyprland experiments. Nothing here is installed system-wide.
#
#   GPUC_NV_ROOT   user-owned tree holding the extracted NVIDIA R36.5.2 debs (nvidia-l4t-3d-core + nvidia-l4t-gbm), the
#                  board's ~/dsp-egl from report 28. NVIDIA's userland is not redistributable: it is never in git, setup is
#                  scripts/fetch-r36-gl.sh (recipe only).
#   GPUC_PREFIX    where the aquamarine-xavier-gpu package puts libaquamarine.so.15 (default /opt/xavier-gpu)
#   GPUC_STATE     generated, per-user state (the EGL vendor dir with one JSON that points into GPUC_NV_ROOT)
#
# Two flavours, because a compositor spawns children and the probes do not:
#   gpuc_env_probe     every variable global: for egl_probe/dmabuf_probe/copy_bench/kms_present/aq_gpu_test (own processes)
#   gpuc_env_session   LD_LIBRARY_PATH (the loader reads it once at process start, it cannot be scoped; every library in the
#                      private dirs has an NVIDIA-unique name, so children are unaffected) and the AQ_SCOPE_* variables, which
#                      the patched aquamarine applies with setenv() only while it initialises EGL/GBM and then removes again.
#                      A client therefore sees the stock Mesa EGL/GBM stack and the llvmpipe software GL it has today.

GPUC_NV_ROOT=${GPUC_NV_ROOT:-$HOME/dsp-egl}
GPUC_PREFIX=${GPUC_PREFIX:-/opt/xavier-gpu}
GPUC_STATE=${GPUC_STATE:-$HOME/.local/share/xavier-gpu}
GPUC_R=$GPUC_NV_ROOT/usr/lib/aarch64-linux-gnu
GPUC_VENDOR_DIR=$GPUC_STATE/egl_vendor.d
GPUC_PLATFORM_DIR=$GPUC_NV_ROOT/usr/share/egl/egl_external_platform.d
GPUC_GBM_DIR=$GPUC_R/gbm
# stable by-path link: the tegra-drm minor is card1 while the TV is connected (card0 = simpledrm), card0 otherwise
GPUC_DRM_DEVICE=${GPUC_DRM_DEVICE:-/dev/dri/by-path/platform-13e00000.host1x-card}
GPUC_CMA_MIN_MIB=${GPUC_CMA_MIN_MIB:-256}

GPUC_MEMINFO=${GPUC_MEMINFO:-/proc/meminfo}
GPUC_CACHE_EXCUSE_MIB=${GPUC_CACHE_EXCUSE_MIB:-1024}

# Clean page cache lands in the CMA pool (a 14 GB write took CmaFree 402 -> 12 MiB in 5 s; drop_caches restores it at once, Hyprland
# modesets still worked at 28 MiB), so raw CmaFree says nothing while the cache is large: every reading drops clean caches first.
# GPUC_DROP_OK is 1 when the drop was possible (root or sudo -n), 0 otherwise (GPUC_NO_DROP=1 skips it, for the hardware-free tests).
GPUC_DROP_OK=0
gpuc_drop_caches() {
  GPUC_DROP_OK=0
  [[ -n ${GPUC_NO_DROP:-} ]] && return 0
  sync
  if [[ -w /proc/sys/vm/drop_caches ]]; then
    echo 1 >/proc/sys/vm/drop_caches && GPUC_DROP_OK=1
  elif echo 1 | sudo -n tee /proc/sys/vm/drop_caches >/dev/null 2>&1; then
    GPUC_DROP_OK=1
  fi
  return 0
}
gpuc_cached_mib() { awk '/^Cached:/ { printf "%d", $2 / 1024 }' "$GPUC_MEMINFO"; }
gpuc_cma_free_mib() { gpuc_drop_caches; awk '/^CmaFree:/ { printf "%d", $2 / 1024 }' "$GPUC_MEMINFO"; }

# 0 = safe to run a display experiment (ADR 0013: CmaFree >= 256 MiB after dropping the clean page cache). Without the ability to drop
# it (no sudo -n in the session), a low CmaFree is excused when the cache itself is >= 1 GiB (it is the cache, not a leak).
gpuc_cma_ok() {
  local f c
  gpuc_drop_caches
  f=$(awk '/^CmaFree:/ { printf "%d", $2 / 1024 }' "$GPUC_MEMINFO")
  c=$(gpuc_cached_mib)
  [[ -n $f ]] || return 1
  ((f >= GPUC_CMA_MIN_MIB)) && return 0
  if ((GPUC_DROP_OK == 0)) && [[ -n $c ]] && ((c >= GPUC_CACHE_EXCUSE_MIB)); then
    echo "gpuc: CmaFree ${f} MiB but Cached ${c} MiB and no drop_caches right: treating as page cache, not a leak" >&2
    return 0
  fi
  return 1
}

gpuc_nv_present() {
  [[ -f $GPUC_R/tegra-egl/libEGL_nvidia.so.0 && -f $GPUC_R/gbm/tegra_gbm.so && -f $GPUC_VENDOR_DIR/10_nvidia.json ]]
}

gpuc_env_probe() {
  export LD_LIBRARY_PATH="$GPUC_R/nvidia:$GPUC_R/tegra-egl${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export __EGL_VENDOR_LIBRARY_DIRS="$GPUC_VENDOR_DIR"
  export __EGL_EXTERNAL_PLATFORM_CONFIG_DIRS="$GPUC_PLATFORM_DIR"
  export GBM_BACKENDS_PATH="$GPUC_GBM_DIR"
}

gpuc_env_session() {
  export LD_LIBRARY_PATH="$GPUC_PREFIX/lib:$GPUC_R/nvidia:$GPUC_R/tegra-egl${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export AQ_SCOPE_EGL_VENDOR_DIRS="$GPUC_VENDOR_DIR"
  export AQ_SCOPE_EGL_PLATFORM_DIRS="$GPUC_PLATFORM_DIR"
  export AQ_SCOPE_GBM_BACKENDS_PATH="$GPUC_GBM_DIR"
  # G0.1 measured: NVIDIA's EGL device names /dev/dri/card0 for the tegra-drm device that is card1 (renderD128), so Hyprland's own
  # eglDeviceFromDRMFD() finds no match and takes its GBM-platform fallback (gbm_create_device on the render node), which needs the NVIDIA
  # GBM backend in ITS process: this one variable cannot be scoped (children inherit it; only Mesa gbm_create_device callers see it).
  export GBM_BACKENDS_PATH="$GPUC_GBM_DIR"
  export AQ_GBM_RENDER_NODE=1
  # G2 measured: Hyprland 0.57.2 initDRMFormats() sorts the EGL modifiers with a comparator that is true for every pair (not a strict
  # weak ordering); with NVIDIA's 24 renderable + LINEAR + INVALID modifiers libstdc++'s unguarded insertion sort runs off the array and the
  # compositor SEGVs at start (core: memchr on string data from std::sort). <= 16 modifiers sort safely: HYPRLAND_EGL_NO_MODIFIERS=1
  # advertises {LINEAR, INVALID} only (clients and the output swapchain then use implicit modifiers); AQ_GBM_QUERY_MODIFIER (patch 0002)
  # makes aquamarine read back the modifier NVIDIA's GBM really picked (0x3000000004fe014) so AddFB2WithModifiers gets it.
  # G3 (report 33 §14): with {LINEAR, INVALID} egl-wayland gives clients a LINEAR dma-buf that Hyprland samples as GL_TEXTURE_2D, which NVIDIA marks
  # external-only: the client window is black. Opt-in switch `touch $GPUC_STATE/modlimit` (or GPUC_MODLIMIT_FORCE=1): an LD_PRELOAD shim cuts the
  # driver's modifier list to <= 15 entries (block-linear kind 0xfe) so the sort is safe and clients get renderable modifiers, and
  # HYPRLAND_EGL_NO_MODIFIERS is dropped. The proper fix is the Hyprland sort patch (patches/hyprland/0001).
  GPUC_MODLIMIT_SO=${GPUC_MODLIMIT_SO:-$GPUC_PREFIX/lib/libgpuc-modlimit.so}
  if [[ -r $GPUC_MODLIMIT_SO && ( -e $GPUC_STATE/modlimit || -n ${GPUC_MODLIMIT_FORCE:-} ) ]]; then
    export LD_PRELOAD="$GPUC_MODLIMIT_SO${LD_PRELOAD:+:$LD_PRELOAD}"
    export GPUC_MODLIMIT=${GPUC_MODLIMIT:-15}
    unset HYPRLAND_EGL_NO_MODIFIERS
  else
    export HYPRLAND_EGL_NO_MODIFIERS=1
  fi
  # G3 C1: opt-in (`touch $GPUC_STATE/xwayland-glamor`): Hyprland's own Xwayland (started through PATH) runs glamor on NVIDIA's EGL via session/Xwayland-gpu
  if [[ -x $GPUC_PREFIX/bin/Xwayland && -e $GPUC_STATE/xwayland-glamor ]]; then
    export PATH="$GPUC_PREFIX/bin:$PATH"
  fi
  export AQ_GBM_QUERY_MODIFIER=1
  export AQ_DRM_DEVICES="$GPUC_DRM_DEVICE"
  # G0.3/G0.4 measured: the plane takes NVIDIA's kind-0xfe GBM bo directly (60 fps at 3840x2160, 0 missed vblanks); the CPU copy costs 14-30 ms/frame
  export AQ_SCANOUT_COPY="${AQ_SCANOUT_COPY:-off}"
  export XAVIER_GPU_SESSION=1
}

# ---- G3 (GL clients on the GPU), report 33 §13 ----
# gpuc_env_client <variant>: the environment for ONE client process, never exported by the session: NVIDIA's EGL is the only vendor
# libglvnd sees, and <variant> selects which EGL *external platform* library answers EGL_PLATFORM_WAYLAND:
#   shipped  libnvidia-egl-wayland.so.1.1.11 from nvidia-l4t-wayland 36.5.2 (private tree, NVIDIA-owned)
#   arch     egl-wayland 1.1.24, open source, from the Arch Linux ARM package (g3/egl-platform/egl-wayland)
#   wl2      egl-wayland2 1.0.2 (g3/egl-platform/egl-wayland2): needs the eglPlatform*NVX driver interface (R36.5.2: absent, expected to fail)
#   none     no external platform at all (the client must then use the GBM/device platforms itself)
# The per-variant JSON directories are written by `phase3.sh g3-stage` (absolute library paths, nothing system-wide).
GPUC_G3=${GPUC_G3:-$HOME/gpuc/g3}
GPUC_PLATFORM_ROOT=$GPUC_STATE/egl_platform.d
# Packaged variants (egl-wayland-xavier / egl-gbm-xavier; absolute library paths, never glvnd's system directory):
#   wayland       patched egl-wayland 1.1.24 only (EGL_PLATFORM_WAYLAND: wl_egl_client, Chromium)
#   wayland+gbm   patched egl-wayland + patched egl-gbm (EGL_PLATFORM_GBM_KHR too: Xwayland glamor)
# A packaged directory wins over a same-named one in $GPUC_STATE, which keeps the hand-staged research variants of phase3.sh g3-stage.
GPUC_PKG_PLATFORM_ROOT=${GPUC_PKG_PLATFORM_ROOT:-/usr/share/xavier-gpu/egl_platform.d}
gpuc_env_client() {
  local v=${1:?variant}
  export LD_LIBRARY_PATH="$GPUC_R/nvidia:$GPUC_R/tegra-egl${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export __EGL_VENDOR_LIBRARY_DIRS="$GPUC_VENDOR_DIR"
  if [[ -d $GPUC_PKG_PLATFORM_ROOT/$v ]]; then
    export __EGL_EXTERNAL_PLATFORM_CONFIG_DIRS="$GPUC_PKG_PLATFORM_ROOT/$v"
  else
    export __EGL_EXTERNAL_PLATFORM_CONFIG_DIRS="$GPUC_PLATFORM_ROOT/$v"
  fi
  export GBM_BACKENDS_PATH="$GPUC_GBM_DIR"
  unset MESA_LOADER_DRIVER_OVERRIDE
}
