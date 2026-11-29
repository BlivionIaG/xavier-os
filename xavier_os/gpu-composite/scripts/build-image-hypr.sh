#!/bin/sh
# Builds xavier-gpucomposite-builder:hypr = the aarch64 builder + the Hyprland 0.57.2 build dependencies (Arch Linux ARM `extra`, the same
# repo the board's Hyprland came from). Runs on the build host (production Docker host): nice 19, 2 CPUs, no other container is touched.
#   sh build-image-hypr.sh            (from ~/xavier-build/GpuComposite)
set -eu
cd "$HOME/xavier-build/GpuComposite"
docker rm -f gpuc-img-hypr >/dev/null 2>&1 || true
nice -n 19 docker run --name gpuc-img-hypr --platform linux/arm64 --security-opt label=disable --cpus 2 xavier-gpucomposite-builder:latest bash -c "
  set -e
  pacman -Sy --noconfirm --needed cairo aquamarine glib2 glslang hyprcursor hyprgraphics hyprland-guiutils hyprlang hyprutils hyprwire lcms2 \
      libcanberra libdrm libei libglvnd libinput libx11 libxcb libxcomposite libxcursor libxfixes libxkbcommon libxrender lua mesa muparser \
      pango pixman re2 sdbus-cpp tomlplusplus util-linux-libs wayland wayland-protocols xcb-proto xcb-util xcb-util-errors xcb-util-image \
      xcb-util-keysyms xcb-util-renderutil xcb-util-wm xorg-xwayland glaze hyprland-protocols hyprwayland-scanner meson xorgproto 2>&1 | tail -20
  pacman -Q hyprland aquamarine hyprutils hyprlang hyprcursor hyprgraphics 2>&1 || true
"
docker commit gpuc-img-hypr xavier-gpucomposite-builder:hypr
docker rm gpuc-img-hypr
