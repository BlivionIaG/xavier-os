#!/bin/bash
# Runs INSIDE xavier-gpucomposite-builder:hypr (started by build.sh hypr): Hyprland 0.57.2 + patches/hyprland/*.patch, only the
# `Hyprland` binary, staged for /opt/xavier-gpu/bin/Hyprland. Compiled with the stock install prefix (/usr) so it finds the same
# assets/config paths as the stock package; nothing is installed.
set -eu
W=${W:-/w}
export HOME=${HOME:-/tmp}
V=0.57.2
SRC=$W/srcdest/source-v$V.tar.gz
mkdir -p "$W/srcdest" "$W/out/hypr"
[ -s "$SRC" ] || curl -fsSL -o "$SRC" "https://github.com/hyprwm/Hyprland/releases/download/v$V/source-v$V.tar.gz"
echo "5 sha256 $(sha256sum "$SRC")"
echo "34dbec0738ab88c8228caf89385662688ab1601ea58fbe5c60a6b6ab383db46d  expected (Arch PKGBUILD)"
B=$W/out/hypr/build-tree
rm -rf "$B"; mkdir -p "$B"; tar -xzf "$SRC" -C "$B"
cd "$B/hyprland-source"
for p in "$W"/gpu-composite/patches/hyprland/*.patch; do echo "applying $(basename "$p")"; patch -p1 --no-backup-if-mismatch < "$p"; done
sed -i -e '/find_package.glaze/s/7...<8 //' CMakeLists.txt
export CCACHE_DIR=$W/ccache
cmake -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr -DCMAKE_SKIP_RPATH=ON -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
time cmake --build build --target Hyprland -j2
install -Dm755 build/Hyprland "$W/out/hypr/Hyprland"
sha256sum "$W/out/hypr/Hyprland" | tee "$W/out/hypr/SHA256SUMS"
ldd "$W/out/hypr/Hyprland" | grep -E "not found" || echo "ldd: all libraries resolve in the builder"
echo "HYPR BUILD DONE"
