#!/bin/sh
# Builds xavier-gpucomposite-builder: the existing aarch64 ALARM builder + the aquamarine/probe build dependencies.
# Runs on the build host (production Docker host): nice 19, 2 CPUs, no other container is touched.
#   sh build-image.sh            (from ~/xavier-build/GpuComposite)
set -eu
cd "$HOME/xavier-build/GpuComposite"
docker rm -f gpuc-img >/dev/null 2>&1 || true
nice -n 19 docker run --name gpuc-img --platform linux/arm64 --security-opt label=disable --cpus 2 xavier-alarm-builder:latest bash -c "
  set -e
  pacman -Syu --noconfirm --needed cmake ninja ccache pkgconf hyprutils hyprwayland-scanner libdisplay-info libinput seatd libdrm mesa libglvnd \
      wayland wayland-protocols pixman hwdata systemd-libs xorgproto patch diffutils 2>&1 | tail -30
  pacman -Q hyprutils hyprwayland-scanner libdisplay-info libinput libdrm mesa libglvnd wayland wayland-protocols pixman hwdata seatd cmake ninja gcc
"
docker commit gpuc-img xavier-gpucomposite-builder:latest
docker rm gpuc-img
