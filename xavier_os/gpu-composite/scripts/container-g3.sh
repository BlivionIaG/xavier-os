#!/bin/bash
# Runs INSIDE xavier-gpucomposite-builder (aarch64 under qemu; started by build.sh g3): compiles the G3 test clients and
# downloads the open-source NVIDIA EGL external-platform packages from the Arch Linux ARM `extra` repo (MIT, not NVIDIA binaries
# blobs: egl-wayland, egl-wayland2, egl-x11, egl-gbm are source builds) into a private staging tree. Nothing is installed.
set -eu
W=${W:-/w}
GC=$W/gpu-composite
OUT=$W/out/g3
mkdir -p "$OUT/bin" "$OUT/pkgs" "$OUT/egl-platform"
export HOME=${HOME:-/tmp}

echo "== xdg-shell glue for the Wayland clients"
P=/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml
wayland-scanner client-header "$P" "$OUT/xdg-shell-client-protocol.h"
wayland-scanner private-code "$P" "$OUT/xdg-shell-protocol.c"

echo "== wl_egl_client"
gcc -O2 -g -Wall -Wextra -Wno-unused-parameter -I"$OUT" -o "$OUT/bin/wl_egl_client" "$GC/tests/wl_egl_client.c" "$OUT/xdg-shell-protocol.c" \
    -lwayland-client -lwayland-egl -lEGL -lGLESv2
echo "== drm_caps"
gcc -O2 -g -Wall -Wextra -I/usr/include/libdrm -o "$OUT/bin/drm_caps" "$GC/tests/drm_caps.c" -ldrm
echo "== libgpuc-modlimit.so (LD_PRELOAD shim for Hyprland, report 33 §14)"
gcc -O2 -fPIC -shared -Wall -Wextra -o "$OUT/bin/libgpuc-modlimit.so" "$GC/session/modlimit-shim.c" -ldl
ls -l "$OUT/bin"

echo "== Arch Linux ARM packages (egl-wayland egl-wayland2 egl-x11 egl-gbm)"
pacman -Sy >/dev/null 2>&1 || true   # no-op as non-root (the image's sync dbs are used)
cd "$OUT/pkgs"
pacman -Sp --noconfirm egl-wayland egl-wayland2 egl-x11 egl-gbm | while read -r url; do
  f=$(basename "$url" | tr ':' '_')
  [ -s "$f" ] || curl -fsSL -o "$f" "$url"
done
cd "$OUT/pkgs"
ls -l *.pkg.tar.*
for p in egl-wayland egl-wayland2 egl-x11 egl-gbm; do
  f=$(ls "$p"-[0-9]*.pkg.tar.* 2>/dev/null | head -1) || true
  [ -n "${f:-}" ] || { echo "no file for $p" >&2; continue; }
  rm -rf "$OUT/egl-platform/$p"; mkdir -p "$OUT/egl-platform/$p"
  tar -xf "$f" -C "$OUT/egl-platform/$p"
  echo "--- $p ($f)"; sha256sum "$f"
  find "$OUT/egl-platform/$p" -type f \( -name '*.so*' -o -name '*.json' \) | sed "s|$OUT/egl-platform/||"
done
echo "G3 BUILD DONE"
