#!/usr/bin/env bash
set -euo pipefail

# Standalone live verification suite for volta-forever on Jetson AGX Xavier
# (aarch64, GV11B sm_72, Tegra R36 driver 12060, CUDA 12.6.85).
# Checks: vf doctor, PTX tanh.approx.f32 lowering (Smoke 1), sm_75 cubin
# translation & execution (Smoke 2), CUDA 13 -> CUDA 12.6 forwarders +
# VF_STATS + NVML capability spoofing (Smoke 3), and libnvJitLink.so.13.

if [ -n "${VF_DIST:-}" ]; then
    DIST=$VF_DIST
elif [ -x /opt/volta-forever/bin/vf ]; then
    DIST=/opt/volta-forever
elif [ -x ./dist/bin/vf ]; then
    DIST=$(cd ./dist && pwd)
else
    echo "error: set VF_DIST or install to /opt/volta-forever" >&2
    exit 2
fi

VF_BIN="$DIST/bin/vf"
PTXAS=${PTXAS:-/usr/local/cuda-12.6/bin/ptxas}
CUDA_INC=${CUDA_INC:-/usr/local/cuda-12.6/include}

[ -x "$VF_BIN" ] || { echo "error: $VF_BIN not executable" >&2; exit 2; }
[ -x "$PTXAS" ] || { echo "error: $PTXAS not found" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/vf-xavier-smoke.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

echo "=== [0/4] vf doctor ($DIST) ==="
"$VF_BIN" doctor

echo "=== [1/4] Smoke 1: PTX .version 8.7 / .target sm_75 tanh.approx.f32 ==="
VF_LOG_LEVEL=2 "$VF_BIN" run python3 - <<'PYEOF'
import ctypes, math

ptx = b""".version 8.7
.target sm_75
.address_size 64
.visible .entry k_tanh(.param .u64 out_ptr, .param .u64 in_ptr, .param .u32 n) {
    .reg .pred %p<2>;
    .reg .b32 %r<3>;
    .reg .b64 %rd<5>;
    .reg .f32 %f<3>;
    ld.param.u64 %rd1, [out_ptr];
    ld.param.u64 %rd2, [in_ptr];
    ld.param.u32 %r1, [n];
    mov.u32 %r2, %tid.x;
    setp.ge.u32 %p1, %r2, %r1;
    @%p1 bra DONE;
    mul.wide.u32 %rd3, %r2, 4;
    add.u64 %rd4, %rd2, %rd3;
    ld.global.f32 %f1, [%rd4];
    tanh.approx.f32 %f2, %f1;
    add.u64 %rd4, %rd1, %rd3;
    st.global.f32 [%rd4], %f2;
DONE:
    ret;
}
"""

lib = ctypes.CDLL("libcuda.so.1")
assert lib.cuInit(0) == 0
dev = ctypes.c_int(0)
assert lib.cuDeviceGet(ctypes.byref(dev), 0) == 0
ctx = ctypes.c_void_p()
assert lib.cuCtxCreate_v2(ctypes.byref(ctx), 0, dev) == 0
mod = ctypes.c_void_p()
assert lib.cuModuleLoadData(ctypes.byref(mod), ptx) == 0
fn = ctypes.c_void_p()
assert lib.cuModuleGetFunction(ctypes.byref(fn), mod, b"k_tanh") == 0
n = 16
xs = [-3.0 + 0.4 * i for i in range(n)]
inp = (ctypes.c_float * n)(*xs)
out = (ctypes.c_float * n)()
di, do = ctypes.c_uint64(), ctypes.c_uint64()
assert lib.cuMemAlloc_v2(ctypes.byref(di), n * 4) == 0
assert lib.cuMemAlloc_v2(ctypes.byref(do), n * 4) == 0
assert lib.cuMemcpyHtoD_v2(di, inp, n * 4) == 0
cn = ctypes.c_uint32(n)
params = (ctypes.c_void_p * 3)(ctypes.addressof(do), ctypes.addressof(di), ctypes.addressof(cn))
assert lib.cuLaunchKernel(fn, 1, 1, 1, n, 1, 1, 0, None, params, None) == 0
assert lib.cuCtxSynchronize() == 0
assert lib.cuMemcpyDtoH_v2(out, do, n * 4) == 0
max_err = max(abs(out[i] - math.tanh(xs[i])) for i in range(n))
print(f"SMOKE 1 PASS: tanh.approx.f32 max_err={max_err:.6e}")
assert max_err < 1e-3
lib.cuMemFree_v2(di)
lib.cuMemFree_v2(do)
lib.cuModuleUnload(mod)
PYEOF

echo "=== [2/4] Smoke 2: sm_75 cubin translation (offline vf translate + online cuModuleLoadData) ==="
cat > "$TMP/k75.ptx" <<'PTXEOF'
.version 8.5
.target sm_75
.address_size 64
.visible .entry vec_fma(.param .u64 out_ptr, .param .u64 a_ptr, .param .u64 b_ptr, .param .u32 n) {
    .reg .pred %p<2>;
    .reg .b32 %r<4>;
    .reg .b64 %rd<6>;
    .reg .f32 %f<4>;
    ld.param.u64 %rd1, [out_ptr];
    ld.param.u64 %rd2, [a_ptr];
    ld.param.u64 %rd3, [b_ptr];
    ld.param.u32 %r1, [n];
    mov.u32 %r2, %tid.x;
    setp.ge.u32 %p1, %r2, %r1;
    @%p1 bra DONE;
    mul.wide.u32 %rd4, %r2, 4;
    add.u64 %rd5, %rd2, %rd4;
    ld.global.f32 %f1, [%rd5];
    add.u64 %rd5, %rd3, %rd4;
    ld.global.f32 %f2, [%rd5];
    fma.rn.f32 %f3, %f1, %f2, 1.5;
    add.u64 %rd5, %rd1, %rd4;
    st.global.f32 [%rd5], %f3;
DONE:
    ret;
}
PTXEOF
"$PTXAS" -arch=sm_75 "$TMP/k75.ptx" -o "$TMP/k75.cubin"
"$VF_BIN" translate "$TMP/k75.cubin" "$TMP/k72.cubin"
VF_LOG_LEVEL=2 "$VF_BIN" run python3 - "$TMP/k75.cubin" "$TMP/k72.cubin" <<'PYEOF'
import ctypes, sys

cub75, cub72 = sys.argv[1], sys.argv[2]
ef = int.from_bytes(open(cub72, "rb").read()[0x30:0x34], "little")
assert (ef & 0xff) == 72, f"expected e_flags low byte 72, got {ef:#x}"
print(f"offline vf translate e_flags={ef:#x} (sm_72)")

lib = ctypes.CDLL("libcuda.so.1")
assert lib.cuInit(0) == 0
dev = ctypes.c_int(0)
assert lib.cuDeviceGet(ctypes.byref(dev), 0) == 0
ctx = ctypes.c_void_p()
assert lib.cuCtxCreate_v2(ctypes.byref(ctx), 0, dev) == 0
data = open(cub75, "rb").read()
mod = ctypes.c_void_p()
assert lib.cuModuleLoadData(ctypes.byref(mod), data) == 0
fn = ctypes.c_void_p()
assert lib.cuModuleGetFunction(ctypes.byref(fn), mod, b"vec_fma") == 0
n = 16
a = (ctypes.c_float * n)(*[float(i) for i in range(n)])
b = (ctypes.c_float * n)(*[float(i + 2) for i in range(n)])
out = (ctypes.c_float * n)()
da, db, do = ctypes.c_uint64(), ctypes.c_uint64(), ctypes.c_uint64()
for p in (da, db, do):
    assert lib.cuMemAlloc_v2(ctypes.byref(p), n * 4) == 0
assert lib.cuMemcpyHtoD_v2(da, a, n * 4) == 0
assert lib.cuMemcpyHtoD_v2(db, b, n * 4) == 0
cn = ctypes.c_uint32(n)
params = (ctypes.c_void_p * 4)(ctypes.addressof(do), ctypes.addressof(da), ctypes.addressof(db), ctypes.addressof(cn))
assert lib.cuLaunchKernel(fn, 1, 1, 1, n, 1, 1, 0, None, params, None) == 0
assert lib.cuCtxSynchronize() == 0
assert lib.cuMemcpyDtoH_v2(out, do, n * 4) == 0
errs = sum(1 for i in range(n) if abs(out[i] - (i * (i + 2) + 1.5)) > 1e-6)
print(f"SMOKE 2 PASS: errs={errs}, out[5]={out[5]}")
assert errs == 0
lib.cuMemFree_v2(da)
lib.cuMemFree_v2(db)
lib.cuMemFree_v2(do)
lib.cuModuleUnload(mod)
PYEOF

echo "=== [3/4] Smoke 3: CUDA 13 forwarders (libcudart.so.13 + libcublas.so.13), VF_STATS, NVML ==="
cat > "$TMP/smoke3.c" <<'CEOF'
#include <stdio.h>
#include <math.h>
#include <cuda_runtime.h>
#include <cublas_v2.h>

int main(void) {
    struct cudaDeviceProp prop;
    if (cudaGetDeviceProperties(&prop, 0) != cudaSuccess) return 1;
    printf("device: %s cc=%d.%d\n", prop.name, prop.major, prop.minor);

    float hA[4] = {1, 3, 2, 4};
    float hB[4] = {5, 7, 6, 8};
    float hC[4] = {0, 0, 0, 0};
    float *dA = NULL, *dB = NULL, *dC = NULL;
    if (cudaMalloc((void**)&dA, 16) != cudaSuccess) return 2;
    if (cudaMalloc((void**)&dB, 16) != cudaSuccess) return 3;
    if (cudaMalloc((void**)&dC, 16) != cudaSuccess) return 4;
    if (cudaMemcpy(dA, hA, 16, cudaMemcpyHostToDevice) != cudaSuccess) return 5;
    if (cudaMemcpy(dB, hB, 16, cudaMemcpyHostToDevice) != cudaSuccess) return 6;

    cublasHandle_t h;
    if (cublasCreate_v2(&h) != CUBLAS_STATUS_SUCCESS) return 7;
    float alpha = 1.0f, beta = 0.0f;
    if (cublasSgemm_v2(h, CUBLAS_OP_N, CUBLAS_OP_N, 2, 2, 2, &alpha, dA, 2, dB, 2, &beta, dC, 2) != CUBLAS_STATUS_SUCCESS) return 8;
    if (cudaDeviceSynchronize() != cudaSuccess) return 9;
    if (cudaMemcpy(hC, dC, 16, cudaMemcpyDeviceToHost) != cudaSuccess) return 10;
    cublasDestroy_v2(h);
    cudaFree(dA);
    cudaFree(dB);
    cudaFree(dC);

    printf("C = [%g, %g; %g, %g]\n", hC[0], hC[2], hC[1], hC[3]);
    if (fabsf(hC[0]-19)>1e-4 || fabsf(hC[2]-22)>1e-4 || fabsf(hC[1]-43)>1e-4 || fabsf(hC[3]-50)>1e-4) return 11;
    printf("SMOKE 3 PASS: libcudart.so.13 + libcublas.so.13 SGEMM exact\n");
    return 0;
}
CEOF
gcc -O2 -I"$CUDA_INC" "$TMP/smoke3.c" -L"$DIST/forward" -l:libcudart.so.13 -l:libcublas.so.13 -lm -o "$TMP/smoke3"
VF_STATS=1 "$VF_BIN" run "$TMP/smoke3"

if [ -f /usr/local/lib/libnvidia-ml.so.1 ]; then
    VF_CAPABILITY=8.0 "$VF_BIN" run python3 - <<'PYEOF'
import ctypes
nvml = ctypes.CDLL("/usr/local/lib/libnvidia-ml.so.1")
assert nvml.nvmlInit_v2() == 0
dev = ctypes.c_void_p()
assert nvml.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(dev)) == 0
maj, min_ = ctypes.c_int(), ctypes.c_int()
assert nvml.nvmlDeviceGetCudaComputeCapability(dev, ctypes.byref(maj), ctypes.byref(min_)) == 0
print(f"NVML under vf (VF_CAPABILITY=8.0): cc={maj.value}.{min_.value}")
assert (maj.value, min_.value) == (8, 0)
PYEOF
fi

echo "=== [4/4] Smoke 4: libnvJitLink.so.13 -> CUDA 12.6 libnvJitLink.so.12 ==="
"$VF_BIN" run python3 - <<'PYEOF'
import ctypes
jl = ctypes.CDLL("libnvJitLink.so.13")
maj, min_ = ctypes.c_uint(), ctypes.c_uint()
assert jl.nvJitLinkVersion(ctypes.byref(maj), ctypes.byref(min_)) == 0
print(f"nvJitLinkVersion: {maj.value}.{min_.value}")
opts = (ctypes.c_char_p * 1)(b"-arch=sm_80")
h = ctypes.c_void_p()
assert jl.nvJitLinkCreate(ctypes.byref(h), 1, opts) == 0
ptx = b".version 8.7\n.target sm_75\n.address_size 64\n.visible .entry k_noop() { ret; }\n\0"
assert jl.nvJitLinkAddData(h, 2, ptx, len(ptx), b"k_noop.ptx") == 0
assert jl.nvJitLinkComplete(h) == 0
sz = ctypes.c_size_t(0)
assert jl.nvJitLinkGetLinkedCubinSize(h, ctypes.byref(sz)) == 0
print(f"SMOKE 4 PASS: libnvJitLink.so.13 linked cubin size={sz.value} bytes")
assert sz.value > 0
jl.nvJitLinkDestroy(ctypes.byref(h))
PYEOF

echo "ALL XAVIER SM_72 SMOKE GATES PASSED"
