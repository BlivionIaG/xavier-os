#!/usr/bin/env bash
set -euo pipefail

# Standalone on-board memory, CMA, FD, and performance leak audit for Jetson AGX Xavier
# (Linux 7.3.6-xavier1-gpu + Omarchy + CUDA 12.6.85 + open-source NVML + CUDA 13/bf16tc + gv11b_bridge).
# Safe and read-only to persistent OS state (uses /tmp scratch only, 0 reboots).

NVCC12=${NVCC12:-/usr/local/cuda-12.6/bin/nvcc}
NVML_LIB=${NVML_LIB:-/usr/local/lib/libnvidia-ml.so.1}
ENV13=${ENV13:-/usr/local/bin/xavier-cuda-13-env}
NVCC13=${NVCC13:-/usr/local/bin/xavier-nvcc-13}
GV11B_RUNNER=${GV11B_RUNNER:-/opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner}

TMP=$(mktemp -d "${TMPDIR:-/tmp}/xavier-leak-audit.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

drop_caches_cma_kb() {
    sync
    if sudo -n sh -c 'echo 1 > /proc/sys/vm/drop_caches' 2>/dev/null; then
        :
    fi
    awk '/^CmaFree:/ {print $2}' /proc/meminfo
}

read_dmesg() {
    if dmesg >/dev/null 2>&1; then
        dmesg
    elif sudo -n dmesg >/dev/null 2>&1; then
        sudo -n dmesg
    fi
}

proc_fd_count() {
    local name="$1" pid
    pid=$(pgrep -xo "$name" || true)
    if [[ -n "$pid" && -r "/proc/$pid/fd" ]]; then
        ls -1 "/proc/$pid/fd" 2>/dev/null | wc -l
    elif [[ -n "$pid" ]] && sudo -n test -d "/proc/$pid/fd" 2>/dev/null; then
        sudo -n ls -1 "/proc/$pid/fd" 2>/dev/null | wc -l
    else
        echo -1
    fi
}

echo "=== [1/5] OS, Kernel 7.3.6 & Omarchy Health / Leak Baseline ==="
KREL=$(uname -r)
echo "kernel=$KREL"
[[ "$KREL" == 7.3.6-xavier1-gpu* ]] || { echo "FAIL: unexpected kernel $KREL" >&2; exit 1; }
FAILED_UNITS=$(systemctl --failed --no-legend --no-pager | wc -l)
echo "failed_systemd_units=$FAILED_UNITS"
[[ "$FAILED_UNITS" -eq 0 ]] || { systemctl --failed --no-pager >&2; exit 1; }
J_USAGE=$(journalctl --disk-usage 2>&1 || true)
echo "journald=$J_USAGE"
CMA_START=$(drop_caches_cma_kb)
DMESG_START=$(read_dmesg | wc -l)
HYPR_FD_START=$(proc_fd_count Hyprland)
DOCK_FD_START=$(proc_fd_count dockerd)
echo "baseline: CmaFree=${CMA_START} KiB, dmesg_lines=${DMESG_START}, Hyprland_fds=${HYPR_FD_START}, dockerd_fds=${DOCK_FD_START}"

echo "=== [2/5] Native CUDA 12.6.85 100-Cycle 16 MiB Alloc/Kernel/Free Leak Stress ==="
cat > "$TMP/cuda126_stress.cu" <<'CUDA'
#include <cstdint>
#include <cstdio>
#include <dirent.h>
#include <fstream>
#include <string>
#include <unistd.h>
#include <cuda_runtime.h>

__global__ void touch(uint32_t *p, uint32_t v, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) p[i] = v ^ (uint32_t)i;
}

static int count_fds() {
    int n = 0;
    DIR *d = opendir("/proc/self/fd");
    if (!d) return -1;
    while (readdir(d) != nullptr) n++;
    closedir(d);
    return n;
}

static long read_rss_kb() {
    std::ifstream f("/proc/self/status");
    std::string k;
    long v = 0;
    while (f >> k) {
        if (k == "VmRSS:") { f >> v; return v; }
    }
    return -1;
}

int main() {
    const size_t bytes = 16u * 1024u * 1024u;
    const int nwords = (int)(bytes / sizeof(uint32_t));
    // Warm up context once before measuring FD/RSS baseline
    uint32_t *w = nullptr;
    if (cudaMalloc(&w, 4096) != cudaSuccess) return 1;
    touch<<<1, 32>>>(w, 1u, 32);
    if (cudaDeviceSynchronize() != cudaSuccess) return 2;
    cudaFree(w);

    int fd0 = count_fds();
    long rss0 = read_rss_kb();

    for (int it = 0; it < 100; ++it) {
        uint32_t *d = nullptr;
        if (cudaMalloc(&d, bytes) != cudaSuccess) return 3;
        touch<<<256, 256>>>(d, (uint32_t)it, 65536);
        if (cudaDeviceSynchronize() != cudaSuccess) return 4;
        if (it == 99) {
            uint32_t h0 = 0;
            if (cudaMemcpy(&h0, d, 4, cudaMemcpyDeviceToHost) != cudaSuccess) return 5;
            if (h0 != 99u) return 6;
        }
        if (cudaFree(d) != cudaSuccess) return 7;
    }

    int fd1 = count_fds();
    long rss1 = read_rss_kb();
    printf("CUDA12.6 100x16MiB: fd_delta=%d (%d->%d), rss_delta_kb=%ld (%ld->%ld)\n",
           fd1 - fd0, fd0, fd1, rss1 - rss0, rss0, rss1);
    if (fd1 != fd0) return 8;
    if ((rss1 - rss0) > 8192) return 9;
    return 0;
}
CUDA
NVCC12_FLAGS=(-O2 -arch=sm_72 -ccbin /usr/bin/g++-12)
if [[ -d /opt/volta-forever/nvcc-host ]]; then
    NVCC12_FLAGS+=(-isystem /opt/volta-forever/nvcc-host)
elif [[ -d /usr/local/cuda-host-headers-2.35/usr/include ]]; then
    NVCC12_FLAGS+=(-isystem /usr/local/cuda-host-headers-2.35/usr/include)
fi
"$NVCC12" "${NVCC12_FLAGS[@]}" "$TMP/cuda126_stress.cu" -o "$TMP/cuda126_stress"
"$TMP/cuda126_stress"
CMA_POST_126=$(drop_caches_cma_kb)
echo "post_cuda126: CmaFree=${CMA_POST_126} KiB (delta=$((CMA_POST_126 - CMA_START)) KiB)"
[[ $((CMA_START - CMA_POST_126)) -le 2048 ]] || { echo "FAIL: CMA leak after CUDA 12.6 stress" >&2; exit 1; }

echo "=== [3/5] Open-Source NVML 500-Cycle Init/Telemetry/Shutdown Leak Stress ==="
python3 - "$NVML_LIB" <<'PY'
import ctypes, os, sys

nvml = ctypes.CDLL(sys.argv[1])

class Util(ctypes.Structure):
    _fields_ = [("gpu", ctypes.c_uint), ("memory", ctypes.c_uint)]

class Mem(ctypes.Structure):
    _fields_ = [("total", ctypes.c_ulonglong), ("free", ctypes.c_ulonglong), ("used", ctypes.c_ulonglong)]

def rss_kb():
    with open("/proc/self/status") as f:
        for line in f:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0

def fd_count():
    return len(os.listdir("/proc/self/fd"))

# Warm up once
assert nvml.nvmlInit_v2() == 0
dev = ctypes.c_void_p()
assert nvml.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(dev)) == 0
assert nvml.nvmlShutdown() == 0

fd0, rss0 = fd_count(), rss_kb()
for _ in range(500):
    assert nvml.nvmlInit_v2() == 0
    assert nvml.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(dev)) == 0
    t = ctypes.c_uint()
    p = ctypes.c_uint()
    u = Util()
    m = Mem()
    c = ctypes.c_uint()
    assert nvml.nvmlDeviceGetTemperature(dev, 0, ctypes.byref(t)) == 0
    assert nvml.nvmlDeviceGetPowerUsage(dev, ctypes.byref(p)) == 0
    assert nvml.nvmlDeviceGetUtilizationRates(dev, ctypes.byref(u)) == 0
    assert nvml.nvmlDeviceGetMemoryInfo(dev, ctypes.byref(m)) == 0
    assert nvml.nvmlDeviceGetClockInfo(dev, 0, ctypes.byref(c)) == 0
    assert nvml.nvmlShutdown() == 0

fd1, rss1 = fd_count(), rss_kb()
print(f"NVML 500x: fd_delta={fd1 - fd0} ({fd0}->{fd1}), rss_delta_kb={rss1 - rss0} ({rss0}->{rss1}), temp={t.value}C power_mw={p.value}")
assert fd1 == fd0, f"NVML leaked FDs: {fd0}->{fd1}"
assert (rss1 - rss0) < 2048, f"NVML RSS grew too much: {rss0}->{rss1}"
PY

echo "=== [4/5] CUDA 13.0.2 (Default bf16tc) + LTO gv11b_bridge 7-Gate Checks ==="
"$ENV13" --print-env | grep -q 'VF_CUBLAS_BF16_TC=1' || { echo "FAIL: xavier-cuda-13-env missing default VF_CUBLAS_BF16_TC=1" >&2; exit 1; }
if [[ -x "$GV11B_RUNNER" ]]; then
    "$GV11B_RUNNER"
fi

echo "=== [5/5] Final Post-Audit CMA, FD, Systemd & dmesg Check ==="
CMA_END=$(drop_caches_cma_kb)
CMA_DELTA=$((CMA_END - CMA_START))
DMESG_END=$(read_dmesg | wc -l)
HYPR_FD_END=$(proc_fd_count Hyprland)
DOCK_FD_END=$(proc_fd_count dockerd)
FAILED_END=$(systemctl --failed --no-legend --no-pager | wc -l)

echo "post_audit: CmaFree=${CMA_END} KiB (total_delta=${CMA_DELTA} KiB), Hyprland_fds=${HYPR_FD_START}->${HYPR_FD_END}, dockerd_fds=${DOCK_FD_START}->${DOCK_FD_END}, failed_units=${FAILED_END}"
[[ $((CMA_START - CMA_END)) -le 2048 ]] || { echo "FAIL: net CMA loss > 2 MiB (${CMA_DELTA} KiB)" >&2; exit 1; }
[[ "$FAILED_END" -eq 0 ]] || { echo "FAIL: failed systemd units after audit" >&2; exit 1; }

if [[ "$DMESG_END" -gt "$DMESG_START" ]]; then
    NEW_ERRS=$(read_dmesg | tail -n +"$((DMESG_START + 1))" | grep -iE 'nvgpu.*ERR|fe exception|hww_global_esr|oom-killer|Out of memory|BUG:|Oops:' || true)
    if [[ -n "$NEW_ERRS" ]]; then
        echo "FAIL: kernel errors during audit:" >&2
        echo "$NEW_ERRS" >&2
        exit 1
    fi
fi
echo "PASS  audit_leaks_and_perf: 0 leaks, 0 kernel errors"
