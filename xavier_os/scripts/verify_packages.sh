#!/usr/bin/env bash
# Off-board verification of the local repo inside a throw-away ALARM aarch64 container (qemu-user):
#   1. pacman -S the whole stack from the repo (file conflicts, dependency closure, scriptlets)
#   2. pacman -Qkk on our packages (every packaged file/symlink present, sizes/mtimes)
#   3. every L4T/CUDA shared object resolves all NEEDED libs (ldd), reported if not
#   4. nvcc 12.2 compiles + links a sm_72 kernel with the packaged toolchain (cannot run: no GPU here).
#      Host compiler: gcc12 when present in the repo, else the system gcc with -allow-unsupported-compiler
#      (that exercises the glibc>=2.41 math_functions.h fix).
# usage: XB=~/xavier-build/rootfs verify_packages.sh
set -euo pipefail
XB=${XB:-$HOME/xavier-build/rootfs}
BUILDER=${BUILDER:-xavier-alarm-builder}
nice -n 19 docker run --rm --platform linux/arm64 --security-opt label=disable --cpus "${CPUS:-3}" --memory "${MEM:-8g}" \
  -v "$XB/repo:/repo:ro" "$BUILDER:latest" bash -euo pipefail -c '
sed -i "s/^#DisableSandboxFilesystem/DisableSandboxFilesystem/;s/^#DisableSandboxSyscalls/DisableSandboxSyscalls/" /etc/pacman.conf
printf "\n[xavier-os]\nSigLevel = Optional TrustAll\nServer = file:///repo\n" >> /etc/pacman.conf
pacman -Sy --noconfirm >/dev/null
echo "== repo contents"; pacman -Sl xavier-os
echo "== install"
# same as build_rootfs.sh: ALARM firmware packages own the files l4t-firmware ships (declared conflict)
drop=$(pacman -Qq | grep -E "^linux-firmware" || true); [[ -z $drop ]] || pacman -Rdd --noconfirm $drop >/dev/null
if pacman -Si gcc12 >/dev/null 2>&1; then
  pacman -S --noconfirm --needed l4t-jetson-cuda-runtime cuda-toolkit-12-2 gcc12 2>&1 | tail -30
else
  echo "gcc12 not in repo yet: installing the toolkit pieces and cuda-nvcc-12-2 with -dd"
  pacman -S --noconfirm --needed l4t-jetson-cuda-runtime cuda-runtime-12-2 cuda-cublas-12-2 cuda-math-libs-12-2 cuda-dev-12-2 \
    cuda-cublas-dev-12-2 cuda-math-libs-dev-12-2 cuda-tools-12-2 2>&1 | tail -30
  pacman -Sdd --noconfirm cuda-nvcc-12-2 2>&1 | tail -5
fi
echo "== pacman -Qkk (ours)"
pacman -Qqs "^(l4t-|cuda-|gcc12)" | xargs pacman -Qkk 2>&1 | grep -v " 0 altered files" | grep -E "warning|error" | head -20 || true
echo "== ldconfig / ld.so.conf.d"
ldconfig; ldconfig -p | grep -E "libcuda\.so|libnvrm_gpu|libcudart\.so\.12|libcublas\.so\.12|libdrm\.so\.2$" || true
echo "== unresolved NEEDED"
for f in /usr/lib/aarch64-linux-gnu/tegra/*.so* /usr/local/cuda-12.2/targets/aarch64-linux/lib/*.so* /usr/local/cuda-12.2/bin/nvcc /usr/local/cuda-12.2/nvvm/bin/cicc /usr/sbin/nvbootctrl /usr/bin/tegrastats /usr/sbin/nvpmodel; do
  [[ -L $f || ! -f $f ]] && continue
  ldd "$f" 2>&1 | grep -E "not found" | sed "s|^|$f: |" || true
done | sort -u | head -60
echo "== nvcc"
. /etc/profile.d/cuda-12.2.sh; [ -r /etc/profile.d/cuda-12.2-nvcc.sh ] && . /etc/profile.d/cuda-12.2-nvcc.sh
nvcc --version | tail -2
cat > /tmp/t.cu <<EOF
#include <cmath>
#include <cstdio>
#include <cuda_runtime.h>
__global__ void k(float* x, int n) { int i = blockIdx.x * blockDim.x + threadIdx.x; if (i < n) x[i] = rsqrtf((float)i + 1.f) + sinpif(x[i]) + cospif(x[i]); }
int main() { float* d; cudaMalloc(&d, 4096); k<<<4, 256>>>(d, 1024); printf("rt=%d\n", (int)cudaDeviceSynchronize()); return 0; }
EOF
ccbin=${NVCC_CCBIN:-}
if [[ -x /usr/bin/g++-12 ]]; then extra=""; else ccbin=/usr/bin/g++; extra="-allow-unsupported-compiler"; fi
nvcc -arch=sm_72 -ccbin "$ccbin" $extra -O2 /tmp/t.cu -o /tmp/t && echo "NVCC COMPILE+LINK OK (ccbin=$ccbin)"
file /tmp/t | cut -c1-120
'
