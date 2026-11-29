#!/usr/bin/env bash
# Purpose: test CUDA driver injection into a pinned, independently built Ubuntu ARM64 image.
# Why: a probe assembled from host libraries cannot establish that ordinary base images work.
# Usage: XAVIER_HOST=xavier bash validate_ubuntu_gpu.sh --confirm-system-daemon [--require-cdi]
# Owner: Xavier OS. Capture before/after board snapshots. Never reloads or restarts Docker.
set -euo pipefail
[[ $# -ge 1 && $1 == --confirm-system-daemon && $# -le 2 && ${2-} =~ ^(--require-cdi)?$ ]] ||
  { echo "usage: $0 --confirm-system-daemon [--require-cdi]" >&2; exit 2; }
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$here/../../../xavier_os/ship/lib/xos-env.sh"
host=$(xos_need_cfg 'the board SSH host' XAVIER_HOST XOS_BOARD_HOST)
work=$(ssh -o BatchMode=yes "$host" 'umask 077; mktemp -d /var/tmp/xavier-ubuntu-gpu.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-ubuntu-gpu\.[[:alnum:]]{8}$ ]] || exit 2
trap 'ssh -o BatchMode=yes "$host" rm -rf -- "$work"' EXIT
scp -q "$here/../guard_pytorch_build.sh" "$host:$work/"
ssh -o BatchMode=yes "$host" bash -s -- "$work" ${2:+"$2"} <<'REMOTE'
set -euo pipefail
cd "$1"
require_cdi=${2-}
# The bind root must be traversable by container root with CAP_DAC_OVERRIDE dropped.
mkdir -m 755 payload
cat >kernel.cu <<'CU'
extern "C" __global__ void affine(unsigned *out, unsigned bias) {
    unsigned i = threadIdx.x + blockIdx.x * blockDim.x;
    out[i] = 3 * i + bias;
}
CU
cat >driver.c <<'C'
#include <cuda.h>
#include <stdio.h>
#include <string.h>
#define CK(call) do { CUresult r = (call); if (r != CUDA_SUCCESS) { fprintf(stderr, "%s: %d\n", #call, r); return 1; } } while (0)
int main(void) {
    CUdevice d; CUcontext c; CUmodule m; CUfunction f; CUdeviceptr p;
    int driver, count, major, minor; unsigned bias = 717, out[1024];
    CK(cuInit(0)); CK(cuDriverGetVersion(&driver)); CK(cuDeviceGetCount(&count));
    CK(cuDeviceGet(&d, 0)); CK(cuDeviceGetAttribute(&major, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR, d));
    CK(cuDeviceGetAttribute(&minor, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR, d));
    if (driver != 12060 || count != 1 || major != 7 || minor != 2) return 2;
    CK(cuCtxCreate(&c, 0, d)); CK(cuModuleLoad(&m, "/probe/kernel.cubin"));
    CK(cuModuleGetFunction(&f, m, "affine")); CK(cuMemAlloc(&p, sizeof out));
    void *args[] = {&p, &bias};
    CK(cuLaunchKernel(f, 8, 1, 1, 128, 1, 1, 0, 0, args, 0)); CK(cuCtxSynchronize());
    CK(cuMemcpyDtoH(out, p, sizeof out));
    for (unsigned i = 0; i < 1024; ++i) if (out[i] != 3*i + bias) return 3;
    FILE *maps = fopen("/proc/self/maps", "r"); char line[4096]; int injected = 0;
    if (!maps) return 4;
    while (fgets(line, sizeof line, maps)) {
        if (strstr(line, "/usr/lib/aarch64-linux-gnu/nvidia/libcuda.so")) { injected = 1; break; }
    }
    fclose(maps); if (!injected) return 5;
    CK(cuMemFree(p)); CK(cuModuleUnload(m)); CK(cuCtxDestroy(c));
    printf("PASS: driver=%d sm_%d%d, injected libcuda, 1024 GPU outputs exact\n", driver, major, minor);
    return 0;
}
C
cat >run.sh <<'RUN'
set -euo pipefail
[[ -z $(sudo -n docker ps -aq) ]] || { echo 'Docker containers exist; refusing test' >&2; exit 2; }
[[ $(sudo -n docker info --format '{{.DefaultRuntime}}') == runc ]]
[[ $(cat /run/xavier/userland) == r36 ]]
if [[ ${1-} == --require-cdi ]]; then
    sudo -n docker info --format '{{json .}}' |
        jq -e '([.DiscoveredDevices[]? | select(.Source == "cdi") | .ID] | sort) == ["nvidia.com/gpu=0","nvidia.com/gpu=all"]' >/dev/null ||
        { echo 'CDI aliases all and 0 are not available on system Docker; refusing test' >&2; exit 2; }
fi
xavier-cuda-12.6-env nvcc -arch=sm_72 --cubin kernel.cu -o payload/kernel.cubin
gcc-12 -Wall -Wextra -Werror -O2 -I/usr/local/cuda-12.6/include driver.c \
    -L/usr/local/cuda-12.6/lib64/stubs -lcuda -o payload/driver
chmod 644 payload/kernel.cubin
chmod 755 payload/driver
sha256sum kernel.cu driver.c payload/kernel.cubin payload/driver
image=ubuntu@sha256:2926e8e6ef0b816e19849e33ccc728c72b921a428286e6595d52fa92c5716626
label=com.xavier.ubuntu-gpu-probe
name=${PWD##*/}
owned_image=''
cleanup() {
    local id
    id=$(sudo -n docker container inspect -f "{{index .Config.Labels \"$label\"}}" "$name" 2>/dev/null) || id=''
    if [[ $id == "$name" ]]; then sudo -n docker container rm -f -- "$name" || return; fi
    if [[ -n $owned_image && $(sudo -n docker image inspect -f '{{.Id}}' "$image") == "$owned_image" ]]; then
        sudo -n docker image rm -- "$image"
    fi
}
trap 'exit 143' TERM
trap 'exit 130' INT
trap cleanup EXIT
if ! sudo -n docker image inspect "$image" >/dev/null 2>&1; then
    before=$(sudo -n docker image ls -q --no-trunc)
    sudo -n timeout 120 docker image pull --platform linux/arm64 "$image"
    id=$(sudo -n docker image inspect -f '{{.Id}}' "$image")
    if ! grep -Fxq "$id" <<< "$before"; then owned_image=$id; fi
fi
sudo -n docker image inspect -f '{{.Id}} {{.Os}}/{{.Architecture}}' "$image"
args=(--rm --pull never --name "$name" --label "$label=$name" --network none --read-only --cap-drop ALL
      --security-opt no-new-privileges --pids-limit 32 --memory 512m --cpus 2
      --mount "type=bind,source=$PWD/payload,target=/probe,readonly")
command=(/bin/sh -ec 'grep -F "Ubuntu 22.04" /etc/os-release; test ! -e /usr/local/cuda-12.6; exec /probe/driver')
modes=(nvidia nvidia-gpus)
if [[ ${1-} == --require-cdi ]]; then modes+=(cdi-all cdi-device0); fi
for mode in "${modes[@]}"; do
    case $mode in
        nvidia) opts=(--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all) ;;
        nvidia-gpus) opts=(--runtime nvidia --gpus all) ;;
        cdi-all) opts=(--gpus all) ;;
        cdi-device0) opts=(--gpus device=0) ;;
    esac
    echo "=== $mode ==="
    sudo -n timeout 60 docker run "${args[@]}" "${opts[@]}" -e LD_LIBRARY_PATH=/usr/lib/aarch64-linux-gnu/nvidia "$image" "${command[@]}"
done
echo '=== negative control: runc without driver injection ==='
if sudo -n timeout 60 docker run "${args[@]}" --runtime runc "$image" "${command[@]}" >negative.log 2>&1; then cat negative.log; exit 1; fi
cat negative.log
grep -qF 'libcuda.so.1: cannot open shared object file' negative.log
if [[ ${1-} == --require-cdi ]]; then
    echo '=== negative control: request nonexistent CDI device ==='
    rc=0
    sudo -n timeout 60 docker run "${args[@]}" --gpus device=99 "$image" "${command[@]}" >invalid.log 2>&1 || rc=$?
    cat invalid.log
    [[ $rc == 125 ]] && grep -Eq 'unresolvable CDI devices.*nvidia\.com/gpu=99|invoking the NVIDIA Container Runtime Hook directly' invalid.log
fi
RUN
flock -xn /var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock bash guard_pytorch_build.sh -- bash run.sh ${require_cdi:+"$require_cdi"}
REMOTE
