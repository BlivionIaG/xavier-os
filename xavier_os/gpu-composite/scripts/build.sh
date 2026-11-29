#!/bin/sh
# Host-side wrapper, runs on the build host from ~/xavier-build/GpuComposite (the only directory it touches).
# Production Docker host rules: nice 19, at most 2 CPUs, one throw-away container, no other container is touched.
#   sh gpu-composite/scripts/build.sh          # source build: out/aquamarine-xavier-gpu, out/probes, unit tests
#   sh gpu-composite/scripts/build.sh pkg      # makepkg of pkgbuilds/aquamarine-xavier-gpu -> out/pkg/*.pkg.tar.zst (NOT installed anywhere)
#   sh gpu-composite/scripts/build.sh g3       # G3 test clients (wl_egl_client) + the open-source EGL platform packages -> out/g3
#   sh gpu-composite/scripts/build.sh hypr     # Hyprland 0.57.2 + patches/hyprland (modifier-sort fix), binary only -> out/hypr/Hyprland (hours under qemu)
#   sh gpu-composite/scripts/build.sh eglplat  # egl-gbm 1.1.4 + egl-wayland 1.1.24 with patches/egl-platform -> out/eglplat/ (needs the :hypr image: meson)
set -eu
cd "$HOME/xavier-build/GpuComposite"
df -h . | tail -1
IMG=xavier-gpucomposite-builder:latest
case "${1:-build}" in
  build) script=container-build.sh ;;
  pkg) script=container-makepkg.sh ;;
  g3) script=container-g3.sh ;;
  hypr) script=container-hypr.sh; IMG=xavier-gpucomposite-builder:hypr ;;
  eglplat) script=container-eglplat.sh; IMG=xavier-gpucomposite-builder:hypr ;;
  *) echo "usage: build.sh [build|pkg|g3|hypr|eglplat]" >&2; exit 2 ;;
esac
# QEMU_STACK_SIZE: under qemu-user the default guest stack makes GCC 16 cc1plus segfault on aquamarine's DRM.cpp (pristine v0.16.0 too,
# every -O level); a 1 GiB guest stack fixes it (measured 2026-11-13).
exec nice -n 19 docker run --rm --platform linux/arm64 --security-opt label=disable --cpus 2 \
  --user "$(id -u):$(id -g)" -e HOME=/tmp -e W=/w -e QEMU_STACK_SIZE=1073741824 -v "$PWD:/w:Z" \
  "$IMG" bash "/w/gpu-composite/scripts/$script"
