#!/bin/bash
# Runs INSIDE xavier-gpucomposite-builder (aarch64), with $W = the work dir (bind mounted). Called by build.sh.
#   - applies patches/aquamarine/*.patch to a pristine v0.16.0 tree
#   - builds libaquamarine (Release, ninja -j2) + its test programs, runs the hardware-free unit tests
#   - compiles the G0 probes and the G1 aquamarine test program (compile only, never run: no board contact)
#   - installs into $W/out/aquamarine-xavier-gpu with prefix /opt/xavier-gpu and records soname/NEEDED/sha256
set -eu
W=${W:-/w}
SRC=$W/src/aquamarine
GC=$W/gpu-composite
OUT=$W/out
B=$W/build
export HOME=${HOME:-/tmp}
export CCACHE_DIR=$W/ccache
export PATH=/usr/lib/ccache/bin:$PATH
mkdir -p "$OUT" "$B"

echo "== toolchain"; gcc --version | head -1; cmake --version | head -1; ninja --version
pacman -Q hyprutils libdrm mesa libglvnd wayland hyprwayland-scanner | tr '\n' ' '; echo

echo "== pristine tree + patches"
rm -rf "$B/aquamarine"
mkdir -p "$B/aquamarine"
( cd "$SRC" && tar --exclude=.git -cf - . ) | ( cd "$B/aquamarine" && tar xf - )
cd "$B/aquamarine"
for p in "$GC"/patches/aquamarine/*.patch; do
  echo "patch $(basename "$p")"
  patch -p1 --no-backup-if-mismatch < "$p"
done

echo "== configure + build (ninja -j2)"
cmake -S . -B build -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/opt/xavier-gpu -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
nice -n 19 ninja -C build -j2 -k 0 aquamarine
nice -n 19 ninja -C build -j2 -k 0 tests

echo "== unit tests (no hardware)"
status=0
for t in scanoutCopy output attachments; do
  echo "--- $t"
  ( cd tests && ../build/$t ) || status=1
done
[ "$status" = 0 ] && echo "UNIT TESTS: PASS" || echo "UNIT TESTS: FAIL"

echo "== install"
rm -rf "$OUT/aquamarine-xavier-gpu"
DESTDIR="$OUT/aquamarine-xavier-gpu" cmake --install build
LIB=$(find "$OUT/aquamarine-xavier-gpu" -name 'libaquamarine.so.*' -type f | head -1)
echo "lib: $LIB"
readelf -d "$LIB" | grep -E 'SONAME|NEEDED'
sha256sum "$LIB"
{
  echo "built: $(date -u +%FT%TZ)"
  echo "aquamarine tag: $(cat "$SRC/VERSION" 2>/dev/null)"
  readelf -d "$LIB" | grep -E 'SONAME|NEEDED'
  sha256sum "$LIB"
} > "$OUT/aquamarine-xavier-gpu.info"

echo "== exported AQ_* / scanout-copy symbols present"
nm -DC "$LIB" | grep -ci 'scanoutCopy' || true

echo "== G0 probes (compile only)"
mkdir -p "$OUT/probes"
CFLAGS="-O2 -g -Wall -Wextra -Wno-unused-parameter -Wno-unused-function -Wno-unused-variable -I/usr/include/libdrm"
for p in egl_probe dmabuf_probe copy_bench kms_present; do
  echo "--- $p"
  gcc $CFLAGS -o "$OUT/probes/$p" "$GC/tests/$p.c" -lEGL -lGLESv2 -lgbm -ldrm -lm
done

echo "== G1 aquamarine test program (compile only)"
g++ -std=c++23 -O2 -g -Wall -Wextra -Wno-unused-parameter -I"$OUT/aquamarine-xavier-gpu/opt/xavier-gpu/include" -I/usr/include/libdrm -I/usr/include/pixman-1 \
  $(pkg-config --cflags hyprutils) \
  -o "$OUT/probes/aq_gpu_test" "$GC/tests/aq_gpu_test.cpp" \
  -L"$OUT/aquamarine-xavier-gpu/opt/xavier-gpu/lib" -laquamarine $(pkg-config --libs hyprutils) -lEGL -lGLESv2 -ldrm
ls -la "$OUT/probes"
echo "BUILD DONE"
