#!/bin/bash
# Runs INSIDE xavier-gpucomposite-builder:hypr (aarch64 under qemu; started by `build.sh eglplat`): builds the two NVIDIA-authored but
# MIT-licensed EGL external-platform libraries from their upstream source with our patches (patches/egl-platform), into out/eglplat/.
# Nothing is installed anywhere; the libraries are plain shared objects that the board's private vendor JSON dirs point at.
#   egl-gbm 1.1.4     + 0001: accept GBM backend name "tegra" (NVIDIA's R36 GBM backend), so EGL_PLATFORM_GBM_KHR works for Xwayland glamor
#   egl-wayland 1.1.24 + 0002: explicit sync opt-in (the R36.5.2 driver hangs in the stream consumer once wp_linux_drm_syncobj is used, C3.1)
#                      + 0003: tolerate the missing /dev/dri/card0 (NVIDIA's EGL names card0, tegra-drm is card1) by using the render node
set -eu
W=${W:-/w}
GC=$W/gpu-composite
O=$W/out/eglplat
export HOME=${HOME:-/tmp}
mkdir -p "$O/src" "$O/prefix" "$O/pkgs"
cd "$O/pkgs"

echo "== eglexternalplatform (header-only dependency, Arch Linux ARM package, unpacked into a private prefix)"
url=$(pacman -Sp --noconfirm eglexternalplatform | head -1)
f=$(basename "$url" | tr ':' '_')
[ -s "$f" ] || curl -fsSL -o "$f" "$url"
sha256sum "$f"
tar -xf "$f" -C "$O/prefix"
export PKG_CONFIG_PATH="$O/prefix/usr/share/pkgconfig:$O/prefix/usr/lib/pkgconfig:${PKG_CONFIG_PATH:-}"
export CPATH="$O/prefix/usr/include/EGL:$O/prefix/usr/include${CPATH:+:$CPATH}"
pkg-config --modversion eglexternalplatform

build() { # name tag patch...
  name=$1 tag=$2; shift 2
  echo "== $name $tag"
  cd "$O/src"
  [ -s "$name-$tag.tar.gz" ] || curl -fsSL -o "$name-$tag.tar.gz" "https://github.com/NVIDIA/$name/archive/refs/tags/$tag.tar.gz"
  sha256sum "$name-$tag.tar.gz"
  rm -rf "$name-$tag"; tar -xf "$name-$tag.tar.gz"
  cd "$name-$tag"
  for p in "$@"; do patch -p1 < "$GC/patches/egl-platform/$p"; done
  nice -n 19 meson setup build --prefix=/usr --buildtype=release
  nice -n 19 ninja -C build -j2
  rm -rf "$O/$name"; DESTDIR="$O/$name" ninja -C build install
  find "$O/$name" -type f | sed "s|$O/||"
}
build egl-gbm 1.1.4 0001-egl-gbm-accept-the-tegra-gbm-backend.patch
build egl-wayland 1.1.24 0002-egl-wayland-explicit-sync-opt-in.patch 0003-egl-wayland-tolerate-missing-drm-card-node.patch
( cd "$O" && find egl-gbm egl-wayland -type f -name '*.so*' | xargs sha256sum > SHA256SUMS && cat SHA256SUMS )
echo "EGLPLAT BUILD DONE"
