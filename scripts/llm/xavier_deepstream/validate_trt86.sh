#!/usr/bin/env bash
# Purpose: test TensorRT 8.6.2 (JetPack 6.0 / r36.3, DeepStream 7.0 baseline) + CUDA 12.2 GPU inference on Xavier's running R36 driver.
# Why: Gate DS-1 before deploying DeepStream 7.0: verify whether libnvinfer8 8.6.2.3 creates a builder config and infers on sm_72 (unlike TRT 10.x).
# Usage: XAVIER_HOST=xavier bash validate_trt86.sh --accept-nvidia-eula
#   TRT86_DLA=1 TRT86_DLA_CORE=N adds the DLA case (requires DLA driver + DT nodes active).
# Owner: Xavier OS. Disposable /var/tmp staging only; NVIDIA files are removed on exit; no system installs and no boot changes.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"

usage() {
  echo "Usage: XAVIER_HOST=xavier $0 --accept-nvidia-eula" >&2
  echo 'Requires acceptance of NVIDIA TensorRT SLA and CUDA 12.2 EULA for a private board test:' >&2
  echo '  https://docs.nvidia.com/deeplearning/tensorrt/sla/index.html' >&2
  echo '  https://docs.nvidia.com/cuda/archive/12.2.2/eula/index.html' >&2
}

if [[ ${1:-} == -h || ${1:-} == --help ]]; then
  usage
  exit 2
fi
if [[ $# != 1 || $1 != --accept-nvidia-eula ]]; then
  usage
  exit 2
fi

DLA=${TRT86_DLA:-0}
DLA_CORE=${TRT86_DLA_CORE:-0}
DLA_IRQ_WRAP=${TRT86_DLA_IRQ_WRAP:-0}
[[ $DLA =~ ^[01]$ && $DLA_CORE =~ ^[0-9]+$ && $DLA_IRQ_WRAP =~ ^[01]$ ]] || {
  echo 'TRT86_DLA and TRT86_DLA_IRQ_WRAP must be 0 or 1, and TRT86_DLA_CORE a non-negative integer' >&2
  exit 2
}

HOST=$(xos_need_cfg 'the board SSH host' XAVIER_HOST XOS_BOARD_HOST)
work=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" 'umask 077; mktemp -d /var/tmp/xavier-trt86.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-trt86\.[[:alnum:]]{8}$ ]] || exit 2
trap 'ssh -o BatchMode=yes "$HOST" rm -rf -- "$work"' EXIT

if [[ $DLA_IRQ_WRAP == 1 ]]; then
  scp -q -o BatchMode=yes "$HERE/trt86_gpu_probe.cpp" "$HERE/../xavier_dla/dla_irq_placement.py" "$HOST:$work/"
else
  scp -q -o BatchMode=yes "$HERE/trt86_gpu_probe.cpp" "$HOST:$work/"
fi
ssh -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$HOST" \
  env "TRT86_DLA=$DLA" "TRT86_DLA_CORE=$DLA_CORE" "TRT86_DLA_IRQ_WRAP=$DLA_IRQ_WRAP" bash -s -- "$work" <<'REMOTE'
set -euo pipefail
umask 077
cd "$1"
[[ $(</run/xavier/userland) == r36 ]]
[[ $(uname -m) == aarch64 ]]
[[ -d /usr/local/cuda-12.2/targets/aarch64-linux ]] || {
  echo 'FAIL: /usr/local/cuda-12.2 is required on the board for this probe' >&2
  exit 2
}

base=https://repo.download.nvidia.com/jetson/common
mkdir root
cat >pins <<'PINS'
eea369672f2398a9973fdbed34d8d003b3c8aebca12b764bd10c8ae9242f8544 pool/main/t/tensorrt/libnvinfer8_8.6.2.3-1+cuda12.2_arm64.deb
a765d72fe444c2a28fffd139731151b8b794792606d081bbb042aee22cc9876c pool/main/t/tensorrt/libnvinfer-dev_8.6.2.3-1+cuda12.2_arm64.deb
033392f7454439f3f01044753ceb21c835a6a153cbce13325bd1c9582e730d1f pool/main/t/tensorrt/libnvinfer-headers-dev_8.6.2.3-1+cuda12.2_arm64.deb
e6cbd1c40552340bc5a1e80707d30af67d368d071c7111f0556b411ad8d73593 pool/main/c/cudnn/libcudnn8_8.9.4.25-1+cuda12.2_arm64.deb
852ed23e2f6d3b6ea2c7044c18f00a08d3a31ad053a5bd5836b9b08a31351a51 pool/main/n/nvidia-l4t-dla-compiler/nvidia-l4t-dla-compiler_36.3.0-20240506102626_arm64.deb
PINS
awk 'NF != 2 || length($1) != 64 || $1 !~ /^[0-9a-f]+$/ || $2 !~ /^pool\// {exit 1}' pins

while read -r sha url; do
  file=${url##*/}
  curl --fail --silent --show-error --location --connect-timeout 15 --max-time 180 --output "$file" "$base/$url"
  printf '%s  %s\n' "$sha" "$file" | sha256sum -c -
  member=$(ar t "$file" | grep -E '^data\.tar\.(xz|gz|zst)$')
  ar p "$file" "$member" | bsdtar -xf - -C root --no-same-owner --no-same-permissions
  rm -- "$file"
done <pins

cuda=/usr/local/cuda-12.2/targets/aarch64-linux
trt=$PWD/root/usr/lib/aarch64-linux-gnu
dla_staged=$trt/nvidia
nvdir=/usr/lib/aarch64-linux-gnu/nvidia
export LD_LIBRARY_PATH=$trt:$dla_staged:$cuda/lib:$nvdir
unset LD_PRELOAD LD_AUDIT

for path in "$trt/libnvinfer.so.8" "$trt/libnvinfer_builder_resource.so.8.6.2" "$trt/libcudnn.so.8" "$dla_staged/libnvdla_compiler.so"; do
  [[ -e $path ]] || { echo "missing pinned library: $path" >&2; exit 2; }
  printf 'Pinned %s: %s\n' "$(basename "$path")" "$(realpath "$path")"
done

sha256sum trt86_gpu_probe.cpp
g++-12 -std=c++17 -O2 -Wno-deprecated-declarations \
  -I"$cuda/include" -Iroot/usr/include/aarch64-linux-gnu \
  trt86_gpu_probe.cpp "$trt/libnvinfer.so.8" "$cuda/lib/libcudart.so.12" \
  -Wl,-rpath-link,"$cuda/lib" -Wl,-rpath-link,"$trt" -Wl,-rpath-link,"$dla_staged" -Wl,-rpath-link,"$nvdir" \
  -o trt86_gpu_probe
ldd ./trt86_gpu_probe | tee resolved
if grep -Fq "not found" resolved; then exit 2; fi
awk -v staged="$PWD/root/" '$1 ~ /^lib(nvinfer|nvdla_compiler)/ {n++; if (index($3, staged) != 1) bad++} END {exit !(n >= 2 && !bad)}' resolved
if [[ ${TRT86_DLA_IRQ_WRAP:-0} == 1 ]]; then
  python3 ./dla_irq_placement.py --idle-seconds 2 -- timeout --kill-after=10 180 ./trt86_gpu_probe
else
  timeout --kill-after=10 180 ./trt86_gpu_probe
fi
REMOTE
