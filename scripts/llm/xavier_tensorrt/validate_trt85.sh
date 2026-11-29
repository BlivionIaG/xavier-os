#!/usr/bin/env bash
# Purpose: test TensorRT 8.5.2 + CUDA 11.4 GPU inference on Xavier's running R36 driver, and with TRT85_DLA=1 a DLA-requested convolution engine.
# Why: distinguish failure of TensorRT 10.4's unsupported SoC from failure of all TensorRT engines on mainline. TensorRT 10.x cannot build any engine
#   on Xavier, so the JetPack 5 baseline is the only TensorRT that can exercise a DLA-requested build on this board.
# Usage: XAVIER_HOST=xavier bash validate_trt85.sh --accept-nvidia-eula
#   TRT85_DLA=1 TRT85_DLA_CORE=N adds the DLA case (FP16, default device DLA, GPU fallback off); placement is never asserted.
# Owner: Xavier OS. Snapshot before/after. NVIDIA files are private and removed; no installs and no boot changes. The DLA case uses the
#   /dev/nvhost-ctrl-nvdla* devices the running kernel exposes; it fails, it does not skip, when the DLA driver is absent.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
if [[ $# != 1 || $1 != --accept-nvidia-eula ]]; then
  echo 'Requires acceptance of NVIDIA JetPack/TensorRT, CUDA and cuDNN terms for a private board test.' >&2
  echo 'https://docs.nvidia.com/deeplearning/tensorrt/sla/index.html' >&2
  echo 'https://docs.nvidia.com/cuda/archive/11.4.4/eula/index.html' >&2
  echo 'Review the licence and copyright notices accompanying the pinned NVIDIA DEBs before use.' >&2
  exit 2
fi
DLA=${TRT85_DLA:-0}
DLA_CORE=${TRT85_DLA_CORE:-0}
[[ $DLA =~ ^[01]$ && $DLA_CORE =~ ^[0-9]+$ ]] || { echo 'TRT85_DLA must be 0 or 1 and TRT85_DLA_CORE a core index' >&2; exit 2; }
HOST=$(xos_need_cfg 'the board SSH host' XAVIER_HOST XOS_BOARD_HOST)
work=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" 'umask 077; mktemp -d /var/tmp/xavier-trt85.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-trt85\.[[:alnum:]]{8}$ ]] || exit 2
trap 'ssh -o BatchMode=yes "$HOST" rm -rf -- "$work"' EXIT
scp -q -o BatchMode=yes "$HERE/trt85_gpu_probe.cpp" "$HERE/../guard_pytorch_build.sh" "$HOST:$work/"
ssh -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$HOST" env "TRT85_DLA=$DLA" "TRT85_DLA_CORE=$DLA_CORE" bash -s -- "$work" <<'REMOTE'
set -euo pipefail
umask 077
cd "$1"
[[ $(</run/xavier/userland) == r36 ]]
[[ $(uname -m) == aarch64 ]]
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]]
exec 9<"$lock"
flock -xn 9
base=https://repo.download.nvidia.com/jetson/common
mkdir root
cat >pins <<'PINS'
55012013528106fca0fb0fd3dbf73a54b8e441567fe7144d1523e5609f036c31 pool/main/t/tensorrt/libnvinfer8_8.5.2-1+cuda11.4_arm64.deb
14ebffd144def765fdb3560c342984a9266761f3dbe7b3f8034f0fae7908360b pool/main/t/tensorrt/libnvinfer-dev_8.5.2-1+cuda11.4_arm64.deb
488274208dc7bc2c0b0c803277926510b5e586ecc2b239a695978158da191ccd pool/main/c/cuda-cudart/cuda-cudart-11-4_11.4.298-1_arm64.deb
fbeb7d4ea372feaeaed88780490981cd239ae3a3fcf63bc83d87a7288902b9ba pool/main/c/cuda-cudart/cuda-cudart-dev-11-4_11.4.298-1_arm64.deb
53de2203b45dc2e47472c9a48e2dd6c5d11b78a9ee94a1d8e5707e11feffe703 pool/main/libc/libcublas/libcublas-11-4_11.6.6.84-1_arm64.deb
4a679b9676d4d1bfd2d7a3572eefc916706219ad006e38a8fd2377067fd635ee pool/main/c/cudnn/libcudnn8_8.6.0.166-1+cuda11.4_arm64.deb
f0e4150e89624d85dc6aaaec09fad97e36d285212f6765b24db9e69b85c2f0b0 pool/main/c/cuda-nvrtc/cuda-nvrtc-11-4_11.4.300-1_arm64.deb
17899cc7c04d3766f768c5a41094d09c393043165efe86732ee09ea4f83479cc pool/main/c/cuda-nvcc/cuda-nvcc-11-4_11.4.315-1_arm64.deb
PINS
awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ || $2 !~ /^pool\// {exit 1}' pins ||
  { echo 'malformed pinned NVIDIA package list' >&2; exit 2; }
while read -r sha url; do
  file=${url##*/}
  curl --fail --silent --show-error --location --connect-timeout 15 --max-time 150 --output "$file" "$base/$url"
  printf '%s  %s\n' "$sha" "$file" | sha256sum -c -
  member=$(ar t "$file" | grep -E '^data\.tar\.(xz|gz|zst)$')
  ar p "$file" "$member" | bsdtar -xf - -C root --no-same-owner --no-same-permissions
  rm -- "$file"
done <pins
cuda=$PWD/root/usr/local/cuda-11.4/targets/aarch64-linux
trt=$PWD/root/usr/lib/aarch64-linux-gnu
nvdir=/usr/lib/aarch64-linux-gnu/nvidia
export LD_LIBRARY_PATH=$trt:$cuda/lib:$nvdir
unset LD_PRELOAD LD_AUDIT
for soname in libnvinfer.so.8 libcudart.so.11.0 libcudnn.so.8 libcublas.so.11 libnvrtc.so.11.2; do
  path=$(find "$trt" "$cuda/lib" -maxdepth 1 -name "$soname" -print -quit)
  [[ -n $path && -f $path ]] || { echo "missing pinned library: $soname" >&2; exit 2; }
  printf 'Pinned %s: %s\n' "$soname" "$(realpath "$path")"
done
bash guard_pytorch_build.sh -- bash -euo pipefail -c '
  sha256sum trt85_gpu_probe.cpp
  g++-12 -std=c++17 -O2 -Wno-deprecated-declarations -I"$1/include" -Iroot/usr/include/aarch64-linux-gnu \
    trt85_gpu_probe.cpp "$2/libnvinfer.so.8" "$1/lib/libcudart.so.11.0" \
    -Wl,-rpath-link,"$1/lib" -Wl,-rpath-link,"$2" -o trt85_gpu_probe
  ldd ./trt85_gpu_probe | tee resolved
  if grep -Fq "not found" resolved; then exit 2; fi
  awk -v staged="$PWD/root/" '\''$1 ~ /^lib(nvinfer|cudart|cublas|cudnn|nvrtc)/ {n++; if (index($3, staged) != 1) bad++} END {exit !(n >= 2 && !bad)}'\'' resolved
  timeout --kill-after=10 160 ./trt85_gpu_probe
' bash "$cuda" "$trt"
REMOTE
