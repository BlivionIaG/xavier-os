#!/bin/sh
# N0 on the build host: everything that can be verified without a Jetson.
#   - abi-check (x86 native + aarch64 under qemu-user)
#   - nvgpu-smoke against the mock for the three kernel dialects (aarch64, qemu-user)
#   - vk-enum (aarch64) against the patched libvulkan_nouveau.so with the mock, through the real Vulkan loader
# Everything runs in the xavier-nvk-builder container (--cpus 2 --memory 4g, nice 19) with the
# project bind-mounted read-only; results go to $B/test-out/.
#
# Usage: B=$HOME/xavier-build/nvknvgpu TESTDIR=<repo>/xavier_os/gpu-open/nvk-nvgpu/test ./run-mock-tests.sh
set -eu
B="${B:-$HOME/xavier-build/nvknvgpu}"
TESTDIR="${TESTDIR:-$B/scratch/test}"
INST="${INST:-$B/work/install-nvgpu}"
BASE="${BASE:-$B/work/install-baseline}"
TB="${TB:-$B/work/build-nvgpu/src/nouveau/vulkan}"   # has test_nvkmd_nvgpu
OUT="$B/test-out"
mkdir -p "$OUT"
cp "$B/mesa-nvgpu/src/nouveau/vulkan/nvkmd/nvgpu/nvkmd_nvgpu_abi.h" "$OUT/"

exec nice -n 19 docker run --rm --cpus 2 --memory 4g \
  -v "$TESTDIR:/t:ro,z" -v "$INST:/inst:ro,z" -v "$BASE:/base:ro,z" -v "$TB:/tb:ro,z" -v "$OUT:/out:z" -w /out \
  xavier-nvk-builder:trixie sh -ec '
export DEBIAN_FRONTEND=noninteractive
CC=aarch64-linux-gnu-gcc
QEMU="qemu-aarch64-static -L /"
LDP=/usr/lib/aarch64-linux-gnu
MOCK=/out/nvgpu-mock-aarch64.so

echo "### build test programs"
gcc -Wall -I/out -o abi-check-x86 /t/abi-check.c
$CC -Wall -Wextra -static -I/out -o abi-check-aarch64 /t/abi-check.c
$CC -O2 -Wall -Wextra -I/out -o nvgpu-smoke-aarch64 /t/nvgpu-smoke.c
$CC -O2 -Wall -I/out -shared -fPIC -o nvgpu-mock-aarch64.so /t/mock/nvgpu-mock.c -ldl -lpthread
$CC -O2 -Wall -o vk-enum-aarch64 /t/vk-enum.c -lvulkan

echo "### abi-check"
./abi-check-x86
qemu-aarch64-static ./abi-check-aarch64

for d in r35 r36 r39; do
  echo "### nvgpu-smoke vs mock dialect $d (3 rounds, leak check)"
  NVGPU_MOCK_DIALECT=$d NVGPU_MOCK_REPORT=1 NVGPU_MOCK_VERBOSE= \
    $QEMU -E LD_PRELOAD=$MOCK -E LD_LIBRARY_PATH=$LDP ./nvgpu-smoke-aarch64 -n 3 2>&1 | tee smoke-$d.log | grep -v "^PASS" || true
  grep -c "^PASS" smoke-$d.log | sed "s/^/PASS lines: /"
  grep -q "RESULT PASS" smoke-$d.log
done

echo "### test_nvkmd_nvgpu (the backend itself, through the nvkmd API) vs mock"
for d in r35 r36 r39; do
  echo "--- dialect $d"
  NVGPU_MOCK_DIALECT=$d NVGPU_MOCK_REPORT=1 \
    $QEMU -E LD_PRELOAD=$MOCK -E LD_LIBRARY_PATH=$LDP /tb/test_nvkmd_nvgpu 2>&1 | tee unit-$d.log | grep -v "^PASS" || true
  grep -q "RESULT PASS" unit-$d.log
  grep -q "at exit: 0 live GPU mappings, 0 live nvmap handles, 0 reservations" unit-$d.log
  grep -c "^PASS" unit-$d.log | sed "s/^/PASS lines: /"
done
echo "### Vulkan ICD through the loader (apt: arm64 loader is already in the image as libvulkan-dev:arm64)"
cat > /out/nouveau_icd_mock.json <<EOF
{ "file_format_version": "1.0.0", "ICD": { "library_path": "/inst/usr/lib/libvulkan_nouveau.so", "api_version": "1.4.0" } }
EOF
run_vk() {  # name, mock dialect, extra env...
  name=$1; shift
  echo "--- $name"
  env VK_ICD_FILENAMES=/out/nouveau_icd_mock.json LD_LIBRARY_PATH=$LDP "$@" \
    $QEMU -E LD_PRELOAD=$MOCK -E LD_LIBRARY_PATH=/inst/usr/lib:$LDP ./vk-enum-aarch64 2>&1 | tee vk-$name.log || true
}
run_vk r35-broken-allowed  NVGPU_MOCK_DIALECT=r35 NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1 NVGPU_MOCK_REPORT=1
run_vk r36-broken-allowed  NVGPU_MOCK_DIALECT=r36 NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1
run_vk r35-default         NVGPU_MOCK_DIALECT=r35
run_vk no-nvgpu-node       NVGPU_MOCK_DEVICES=none NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1
run_vk wrong-chip          NVGPU_MOCK_CHIP=1 NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1
run_vk alloc-space-halving NVGPU_MOCK_FAIL_ALLOC_SPACE_GB=8 NVGPU_MOCK_VERBOSE=1 NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1

echo "### baseline (unmodified Mesa main, -Dnvk-nvgpu off) in the same container: what the DRM path does without a GPU"
cat > /out/nouveau_icd_base.json <<EOF
{ "file_format_version": "1.0.0", "ICD": { "library_path": "/base/usr/lib/libvulkan_nouveau.so", "api_version": "1.4.0" } }
EOF
echo "--- baseline"
env VK_ICD_FILENAMES=/out/nouveau_icd_base.json NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1 \
  $QEMU -E LD_LIBRARY_PATH=/base/usr/lib:$LDP ./vk-enum-aarch64 2>&1 | tee vk-baseline.log || true
'
