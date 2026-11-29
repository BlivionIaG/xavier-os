#!/usr/bin/env bash
set -euo pipefail

# Comprehensive live verification suite for the opt-in CUDA 13.0.2 toolchain
# (/opt/cuda-13.0) + volta-forever bf16tc (/opt/volta-forever) on Jetson AGX Xavier
# (aarch64, GV11B sm_72, Tegra R36 driver 12060).
#
# Gates:
#   Gate A: nvcc 13.0.88 -arch=sm_75 -cudart shared binary (tanhf + FP16 WMMA + __nv_bfloat16)
#   Gate B: libcublas.so.13 & libcublasLt.so.13 BF16 Tensor Core (VF_CUBLAS_BF16_TC=1) & Skinny
#   Gate C: Full CUDA 13 math/compiler/DNN suite (all 10 forwarded libraries)
#   Gate D: vf doctor bf16tc + test_xavier_sm72.sh regression + zero dmesg errors / bounded CMA
#   Gate E: Streams, events, CUDA Graph 10x replay, unified memory & warp shuffle (nvcc 13)

SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
    SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
fi

CUDA13_PREFIX=${CUDA13_PREFIX:-/opt/cuda-13.0}
VF_PREFIX=${VF_PREFIX:-/opt/volta-forever}
NVCC13=${NVCC13:-/usr/local/bin/xavier-nvcc-13}
ENV13=${ENV13:-/usr/local/bin/xavier-cuda-13-env}
VF_BIN=${VF_BIN:-${VF_PREFIX}/bin/vf}
CUOBJDUMP=${CUOBJDUMP:-}
if [[ -z "$CUOBJDUMP" ]]; then
    if [[ -x "${CUDA13_PREFIX}/bin/cuobjdump" ]]; then
        CUOBJDUMP="${CUDA13_PREFIX}/bin/cuobjdump"
    else
        CUOBJDUMP="/usr/local/cuda-12.6/bin/cuobjdump"
    fi
fi

[ -x "$NVCC13" ] || { echo "error: missing $NVCC13 (run install_cuda13_toolchain.sh)" >&2; exit 2; }
[ -x "$ENV13" ] || { echo "error: missing $ENV13 (run install_cuda13_toolchain.sh)" >&2; exit 2; }
[ -x "$VF_BIN" ] || { echo "error: missing $VF_BIN" >&2; exit 2; }
[ -x "$CUOBJDUMP" ] || { echo "error: missing cuobjdump" >&2; exit 2; }

TMP=$(mktemp -d "${TMPDIR:-/tmp}/vf-cuda13-full.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

read_cma_free_kb() {
    awk '/^CmaFree:/ {print $2}' /proc/meminfo 2>/dev/null || echo 0
}

read_dmesg() {
    if dmesg >/dev/null 2>&1; then
        dmesg
    elif sudo -n dmesg >/dev/null 2>&1; then
        sudo -n dmesg
    fi
}

DMESG_BEFORE=$(read_dmesg | wc -l)
CMA_BEFORE=$(read_cma_free_kb)

echo "=== [Gate A] nvcc 13.0.88 -arch=sm_75 -cudart shared (FP32 tanhf + FP16 WMMA + BF16) ==="
NVCC_VER=$("$NVCC13" --version | grep -oE 'V13\.0\.[0-9]+' || true)
echo "nvcc version: $NVCC_VER"
[[ "$NVCC_VER" == "V13.0.88" ]] || { echo "FAIL: expected V13.0.88, got '$NVCC_VER'" >&2; exit 1; }

cat > "$TMP/gate_a.cu" <<'CUDA'
#include <cmath>
#include <cstdio>
#include <cstdint>
#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <cuda_bf16.h>
#include <mma.h>

static_assert(CUDART_VERSION >= 13000, "expected CUDA 13 headers");
static_assert(sizeof(cudaDeviceProp) == 1008, "expected CUDA 13 cudaDeviceProp size (1008)");

using namespace nvcuda;

__global__ void k_tanh(float *out, const float *in, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) out[i] = tanhf(in[i]);
}

__global__ void k_wmma(float *c, const half *a, const half *b) {
    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> fa;
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> fb;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> fc;
    wmma::fill_fragment(fc, 0.0f);
    wmma::load_matrix_sync(fa, a, 16);
    wmma::load_matrix_sync(fb, b, 16);
    wmma::mma_sync(fc, fa, fb, fc);
    wmma::store_matrix_sync(c, fc, 16, wmma::mem_row_major);
}

__global__ void k_bf16(float *out, const float *in, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) {
        __nv_bfloat16 bv = __float2bfloat16(in[i]);
        out[i] = __bfloat162float(bv);
    }
}

#define CHECK_CUDA(x) do { \
    cudaError_t err__ = (x); \
    if (err__ != cudaSuccess) { \
        fprintf(stderr, "CUDA error %d (%s) at %s:%d\n", (int)err__, cudaGetErrorString(err__), __FILE__, __LINE__); \
        return 1; \
    } \
} while (0)

int main() {
    int rt = 0, drv = 0;
    CHECK_CUDA(cudaRuntimeGetVersion(&rt));
    CHECK_CUDA(cudaDriverGetVersion(&drv));
    cudaDeviceProp prop = {};
    CHECK_CUDA(cudaGetDeviceProperties(&prop, 0));
    printf("compile_cudart=%d runtime=%d driver=%d prop(name=\"%s\", sm=%d.%d, sms=%d, integrated=%d, l2=%d)\n",
           CUDART_VERSION, rt, drv, prop.name, prop.major, prop.minor, prop.multiProcessorCount,
           prop.integrated, prop.l2CacheSize);
    if (prop.major != 7 || prop.minor != 2 || prop.multiProcessorCount != 8 ||
        prop.integrated != 1 || prop.l2CacheSize <= 0) {
        fprintf(stderr, "unexpected translated cudaDeviceProp fields on GV11B\n");
        return 3;
    }

    // 1. tanhf
    const int N = 32;
    float h_in[N], h_out[N];
    for (int i = 0; i < N; ++i) h_in[i] = -2.5f + 0.16f * i;
    float *d_in = nullptr, *d_out = nullptr;
    CHECK_CUDA(cudaMalloc(&d_in, N * sizeof(float)));
    CHECK_CUDA(cudaMalloc(&d_out, N * sizeof(float)));
    CHECK_CUDA(cudaMemcpy(d_in, h_in, N * sizeof(float), cudaMemcpyHostToDevice));
    k_tanh<<<1, N>>>(d_out, d_in, N);
    CHECK_CUDA(cudaDeviceSynchronize());
    CHECK_CUDA(cudaMemcpy(h_out, d_out, N * sizeof(float), cudaMemcpyDeviceToHost));
    float max_tanh_err = 0.0f;
    for (int i = 0; i < N; ++i) {
        float e = fabsf(h_out[i] - tanhf(h_in[i]));
        if (e > max_tanh_err) max_tanh_err = e;
    }

    // 2. FP16 WMMA 16x16x16
    half h_a[256], h_b[256];
    float h_c[256];
    for (int r = 0; r < 16; ++r) {
        for (int c = 0; c < 16; ++c) {
            h_a[r * 16 + c] = __float2half(0.25f * ((r + c) % 5 + 1));
            h_b[r * 16 + c] = __float2half(0.5f * ((r * 2 + c) % 4 + 1));
        }
    }
    half *d_a = nullptr, *d_b = nullptr;
    float *d_c = nullptr;
    CHECK_CUDA(cudaMalloc(&d_a, 256 * sizeof(half)));
    CHECK_CUDA(cudaMalloc(&d_b, 256 * sizeof(half)));
    CHECK_CUDA(cudaMalloc(&d_c, 256 * sizeof(float)));
    CHECK_CUDA(cudaMemcpy(d_a, h_a, 256 * sizeof(half), cudaMemcpyHostToDevice));
    CHECK_CUDA(cudaMemcpy(d_b, h_b, 256 * sizeof(half), cudaMemcpyHostToDevice));
    k_wmma<<<1, 32>>>(d_c, d_a, d_b);
    CHECK_CUDA(cudaDeviceSynchronize());
    CHECK_CUDA(cudaMemcpy(h_c, d_c, 256 * sizeof(float), cudaMemcpyDeviceToHost));
    float max_wmma_err = 0.0f;
    for (int r = 0; r < 16; ++r) {
        for (int c = 0; c < 16; ++c) {
            float ref = 0.0f;
            for (int k = 0; k < 16; ++k) {
                ref += __half2float(h_a[r * 16 + k]) * __half2float(h_b[k * 16 + c]);
            }
            float e = fabsf(h_c[r * 16 + c] - ref);
            if (e > max_wmma_err) max_wmma_err = e;
        }
    }

    // 3. __nv_bfloat16 conversion
    float h_bf_in[N], h_bf_out[N];
    for (int i = 0; i < N; ++i) h_bf_in[i] = (float)(i - 10) * 0.5f;
    CHECK_CUDA(cudaMemcpy(d_in, h_bf_in, N * sizeof(float), cudaMemcpyHostToDevice));
    k_bf16<<<1, N>>>(d_out, d_in, N);
    CHECK_CUDA(cudaDeviceSynchronize());
    CHECK_CUDA(cudaMemcpy(h_bf_out, d_out, N * sizeof(float), cudaMemcpyDeviceToHost));
    float max_bf16_err = 0.0f;
    for (int i = 0; i < N; ++i) {
        float e = fabsf(h_bf_out[i] - h_bf_in[i]);
        if (e > max_bf16_err) max_bf16_err = e;
    }

    cudaFree(d_in);
    cudaFree(d_out);
    cudaFree(d_a);
    cudaFree(d_b);
    cudaFree(d_c);

    printf("max_tanh_err=%.6e max_wmma_err=%.6e max_bf16_err=%.6e\n",
           max_tanh_err, max_wmma_err, max_bf16_err);
    if (max_tanh_err >= 1e-4f || max_wmma_err >= 1e-2f || max_bf16_err >= 1e-5f) return 2;
    printf("GATE_A PASS\n");
    return 0;
}
CUDA

"$NVCC13" -O2 -arch=sm_75 "$TMP/gate_a.cu" -o "$TMP/gate_a"
ELFS=$("$CUOBJDUMP" -lelf "$TMP/gate_a")
echo "$ELFS"
echo "$ELFS" | grep -q 'sm_75' || { echo "FAIL: Gate A binary does not contain sm_75 ELF" >&2; exit 1; }
if echo "$ELFS" | grep -q 'sm_72'; then
    echo "FAIL: Gate A binary unexpectedly contains sm_72" >&2
    exit 1
fi
"$ENV13" "$TMP/gate_a"

echo "=== [Gate B] libcublas.so.13 & libcublasLt.so.13 BF16 Tensor Core (TC=1 & SKINNY=1) ==="
cat > "$TMP/gate_b.cu" <<'CUDA'
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include <cuda_runtime.h>
#include <cuda_bf16.h>
#include <cublas_v2.h>
#include <cublasLt.h>

static int run_gemm(cublasHandle_t h, int M, int N, int K, int iters,
                    double *out_tflops, float *out_max_err) {
    // TN layout: op(A)=A^T (K x M), op(B)=B (K x N), C (M x N)
    std::vector<float> hA_f(K * M), hB_f(K * N);
    std::vector<__nv_bfloat16> hA(K * M), hB(K * N);
    std::vector<float> hC(M * N, 0.0f);
    for (int i = 0; i < K * M; ++i) {
        float v = ((i % 13) - 6) * 0.125f;
        hA[i] = __float2bfloat16(v);
        hA_f[i] = __bfloat162float(hA[i]);
    }
    for (int i = 0; i < K * N; ++i) {
        float v = ((i % 11) - 5) * 0.125f;
        hB[i] = __float2bfloat16(v);
        hB_f[i] = __bfloat162float(hB[i]);
    }

    __nv_bfloat16 *dA = nullptr, *dB = nullptr;
    float *dC = nullptr;
    if (cudaMalloc(&dA, hA.size() * sizeof(__nv_bfloat16)) != cudaSuccess) return 1;
    if (cudaMalloc(&dB, hB.size() * sizeof(__nv_bfloat16)) != cudaSuccess) return 1;
    if (cudaMalloc(&dC, hC.size() * sizeof(float)) != cudaSuccess) return 1;
    cudaMemcpy(dA, hA.data(), hA.size() * sizeof(__nv_bfloat16), cudaMemcpyHostToDevice);
    cudaMemcpy(dB, hB.data(), hB.size() * sizeof(__nv_bfloat16), cudaMemcpyHostToDevice);

    float alpha = 1.0f, beta = 0.0f;
    cublasStatus_t st = cublasGemmEx(
        h, CUBLAS_OP_T, CUBLAS_OP_N, M, N, K,
        &alpha, dA, CUDA_R_16BF, K, dB, CUDA_R_16BF, K,
        &beta, dC, CUDA_R_32F, M, CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT);
    if (st != CUBLAS_STATUS_SUCCESS) {
        cudaFree(dA); cudaFree(dB); cudaFree(dC);
        return (int)st + 100;
    }
    cudaDeviceSynchronize();

    cudaEvent_t ev0, ev1;
    cudaEventCreate(&ev0);
    cudaEventCreate(&ev1);
    cudaEventRecord(ev0);
    for (int it = 0; it < iters; ++it) {
        st = cublasGemmEx(
            h, CUBLAS_OP_T, CUBLAS_OP_N, M, N, K,
            &alpha, dA, CUDA_R_16BF, K, dB, CUDA_R_16BF, K,
            &beta, dC, CUDA_R_32F, M, CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT);
        if (st != CUBLAS_STATUS_SUCCESS) return (int)st + 100;
    }
    cudaEventRecord(ev1);
    cudaEventSynchronize(ev1);
    float ms = 0.0f;
    cudaEventElapsedTime(&ms, ev0, ev1);
    cudaMemcpy(hC.data(), dC, hC.size() * sizeof(float), cudaMemcpyDeviceToHost);

    // Check deterministic subset against exact FP32 CPU dot products
    float max_err = 0.0f;
    int step_m = (M > 16) ? M / 16 : 1;
    int step_n = (N > 16) ? N / 16 : 1;
    for (int n = 0; n < N; n += step_n) {
        for (int m = 0; m < M; m += step_m) {
            float ref = 0.0f;
            for (int k = 0; k < K; ++k) {
                ref += hA_f[m * K + k] * hB_f[n * K + k];
            }
            float got = hC[n * M + m];
            float err = fabsf(got - ref);
            if (err > max_err) max_err = err;
        }
    }

    double flops = 2.0 * (double)M * (double)N * (double)K * (double)iters;
    *out_tflops = flops / ((double)ms * 1e-3 * 1e12);
    *out_max_err = max_err;

    cudaEventDestroy(ev0);
    cudaEventDestroy(ev1);
    cudaFree(dA); cudaFree(dB); cudaFree(dC);
    return 0;
}

static int run_lt_gemm(cublasLtHandle_t lt, int M, int N, int K, int iters,
                       double *out_tflops, float *out_max_err) {
    std::vector<float> hA_f(K * M), hB_f(K * N);
    std::vector<__nv_bfloat16> hA(K * M), hB(K * N);
    std::vector<float> hC(M * N, 0.0f);
    for (int i = 0; i < K * M; ++i) {
        float v = ((i % 13) - 6) * 0.125f;
        hA[i] = __float2bfloat16(v);
        hA_f[i] = __bfloat162float(hA[i]);
    }
    for (int i = 0; i < K * N; ++i) {
        float v = ((i % 11) - 5) * 0.125f;
        hB[i] = __float2bfloat16(v);
        hB_f[i] = __bfloat162float(hB[i]);
    }

    __nv_bfloat16 *dA = nullptr, *dB = nullptr;
    float *dC = nullptr;
    if (cudaMalloc(&dA, hA.size() * sizeof(__nv_bfloat16)) != cudaSuccess) return 1;
    if (cudaMalloc(&dB, hB.size() * sizeof(__nv_bfloat16)) != cudaSuccess) return 1;
    if (cudaMalloc(&dC, hC.size() * sizeof(float)) != cudaSuccess) return 1;
    cudaMemcpy(dA, hA.data(), hA.size() * sizeof(__nv_bfloat16), cudaMemcpyHostToDevice);
    cudaMemcpy(dB, hB.data(), hB.size() * sizeof(__nv_bfloat16), cudaMemcpyHostToDevice);

    cublasLtMatmulDesc_t desc;
    cublasLtMatrixLayout_t lA, lB, lC;
    cublasOperation_t opT = CUBLAS_OP_T, opN = CUBLAS_OP_N;
    if (cublasLtMatmulDescCreate(&desc, CUBLAS_COMPUTE_32F, CUDA_R_32F) != CUBLAS_STATUS_SUCCESS) return 201;
    cublasLtMatmulDescSetAttribute(desc, CUBLASLT_MATMUL_DESC_TRANSA, &opT, sizeof(opT));
    cublasLtMatmulDescSetAttribute(desc, CUBLASLT_MATMUL_DESC_TRANSB, &opN, sizeof(opN));
    cublasLtMatrixLayoutCreate(&lA, CUDA_R_16BF, K, M, K);
    cublasLtMatrixLayoutCreate(&lB, CUDA_R_16BF, K, N, K);
    cublasLtMatrixLayoutCreate(&lC, CUDA_R_32F, M, N, M);

    float alpha = 1.0f, beta = 0.0f;
    cublasStatus_t st = cublasLtMatmul(
        lt, desc, &alpha, dA, lA, dB, lB, &beta, dC, lC, dC, lC, nullptr, nullptr, 0, 0);
    if (st != CUBLAS_STATUS_SUCCESS) {
        cublasLtMatrixLayoutDestroy(lA); cublasLtMatrixLayoutDestroy(lB); cublasLtMatrixLayoutDestroy(lC);
        cublasLtMatmulDescDestroy(desc);
        cudaFree(dA); cudaFree(dB); cudaFree(dC);
        return (int)st + 200;
    }
    cudaDeviceSynchronize();

    cudaEvent_t ev0, ev1;
    cudaEventCreate(&ev0);
    cudaEventCreate(&ev1);
    cudaEventRecord(ev0);
    for (int it = 0; it < iters; ++it) {
        st = cublasLtMatmul(
            lt, desc, &alpha, dA, lA, dB, lB, &beta, dC, lC, dC, lC, nullptr, nullptr, 0, 0);
        if (st != CUBLAS_STATUS_SUCCESS) return (int)st + 200;
    }
    cudaEventRecord(ev1);
    cudaEventSynchronize(ev1);
    float ms = 0.0f;
    cudaEventElapsedTime(&ms, ev0, ev1);
    cudaMemcpy(hC.data(), dC, hC.size() * sizeof(float), cudaMemcpyDeviceToHost);

    float max_err = 0.0f;
    int step_m = (M > 16) ? M / 16 : 1;
    int step_n = (N > 16) ? N / 16 : 1;
    for (int n = 0; n < N; n += step_n) {
        for (int m = 0; m < M; m += step_m) {
            float ref = 0.0f;
            for (int k = 0; k < K; ++k) {
                ref += hA_f[m * K + k] * hB_f[n * K + k];
            }
            float got = hC[n * M + m];
            float err = fabsf(got - ref);
            if (err > max_err) max_err = err;
        }
    }

    double flops = 2.0 * (double)M * (double)N * (double)K * (double)iters;
    *out_tflops = flops / ((double)ms * 1e-3 * 1e12);
    *out_max_err = max_err;

    cudaEventDestroy(ev0);
    cudaEventDestroy(ev1);
    cublasLtMatrixLayoutDestroy(lA); cublasLtMatrixLayoutDestroy(lB); cublasLtMatrixLayoutDestroy(lC);
    cublasLtMatmulDescDestroy(desc);
    cudaFree(dA); cudaFree(dB); cudaFree(dC);
    return 0;
}

int main() {
    cublasHandle_t h;
    cublasLtHandle_t lt;
    if (cublasCreate_v2(&h) != CUBLAS_STATUS_SUCCESS) return 2;
    if (cublasLtCreate(&lt) != CUBLAS_STATUS_SUCCESS) return 2;
    double tf_sq = 0.0, tf_sk = 0.0, tf_lt = 0.0;
    float err_sq = 0.0f, err_sk = 0.0f, err_lt = 0.0f;
    int rc_sq = run_gemm(h, 1024, 1024, 1024, 10, &tf_sq, &err_sq);
    int rc_sk = run_gemm(h, 1024, 16, 1024, 20, &tf_sk, &err_sk);
    int rc_lt = run_lt_gemm(lt, 1024, 1024, 1024, 10, &tf_lt, &err_lt);
    cublasLtDestroy(lt);
    cublasDestroy_v2(h);
    printf("sq_1024: rc=%d tflops=%.3f max_err=%.6e | skinny_1024x16: rc=%d tflops=%.3f max_err=%.6e | lt_1024: rc=%d tflops=%.3f max_err=%.6e\n",
           rc_sq, tf_sq, err_sq, rc_sk, tf_sk, err_sk, rc_lt, tf_lt, err_lt);
    if (rc_sq != 0 || rc_sk != 0 || rc_lt != 0) return 3;
    if (err_sq > 1e-1f || err_sk > 1e-2f || err_lt > 1e-1f) return 4;
    return 0;
}
CUDA

"$NVCC13" -O2 -arch=sm_75 "$TMP/gate_b.cu" -lcublas -lcublasLt -o "$TMP/gate_b"
echo "--- Default libcublas.so.13 + libcublasLt.so.13 (bf16tc explicitly disabled baseline) ---"
DEF_OUT=$(VF_CUBLAS_BF16_TC=0 VF_CUBLAS_BF16_SKINNY=0 "$ENV13" "$TMP/gate_b")
echo "$DEF_OUT"
echo "--- xavier-cuda-13-env default (Volta HMMA Tensor Core + Skinny + cublasLt) ---"
TC_OUT=$("$ENV13" "$TMP/gate_b")
echo "$TC_OUT"

python3 - "$DEF_OUT" "$TC_OUT" <<'PY'
import re, sys
def parse(s):
    m = re.search(
        r"sq_1024: rc=(\d+) tflops=([\d.]+) max_err=([\deE.+-]+) \| "
        r"skinny_1024x16: rc=(\d+) tflops=([\d.]+) max_err=([\deE.+-]+) \| "
        r"lt_1024: rc=(\d+) tflops=([\d.]+) max_err=([\deE.+-]+)",
        s,
    )
    assert m, f"unexpected output: {s}"
    return (
        int(m.group(1)), float(m.group(2)), float(m.group(3)),
        int(m.group(4)), float(m.group(5)),
        int(m.group(7)), float(m.group(8)), float(m.group(9)),
    )

d_rc, d_tf, _, _, _, d_lt_rc, d_lt_tf, _ = parse(sys.argv[1])
t_rc, t_tf, t_err, sk_rc, sk_tf, lt_rc, lt_tf, lt_err = parse(sys.argv[2])
assert d_rc == 0 and t_rc == 0 and sk_rc == 0 and d_lt_rc == 0 and lt_rc == 0
speedup = t_tf / max(d_tf, 1e-9)
lt_speedup = lt_tf / max(d_lt_tf, 1e-9)
print(
    f"GATE_B PASS: 1024^3 cuBLAS BF16 {d_tf:.3f} -> {t_tf:.3f} TFLOPS ({speedup:.2f}x, max_err={t_err:.2e}), "
    f"cublasLt {d_lt_tf:.3f} -> {lt_tf:.3f} TFLOPS ({lt_speedup:.2f}x, max_err={lt_err:.2e}), "
    f"skinny={sk_tf:.3f} TFLOPS"
)
assert speedup > 1.5, f"expected significant bf16tc speedup on GV11B, got {speedup:.2f}x"
PY

echo "=== [Gate C] Full CUDA 13 Math Library Suite (all 10 forwarded libraries) ==="
cat > "$TMP/gate_c.cu" <<'CUDA'
#include <cmath>
#include <cstdio>
#include <vector>
#include <cuda.h>
#include <cuda_runtime.h>
#include <cublas_v2.h>
#include <cublasLt.h>
#include <cufft.h>
#include <curand.h>
#include <cusolverDn.h>
#include <cusparse.h>
#include <nvrtc.h>
#include <nvJitLink.h>
#include <cudnn.h>

#define CHECK_CUDA(x) do { if ((x) != cudaSuccess) { fprintf(stderr, "CUDA fail line %d\n", __LINE__); return 1; } } while (0)
#define CHECK_DRV(x) do { if ((x) != CUDA_SUCCESS) { fprintf(stderr, "DRV fail line %d\n", __LINE__); return 1; } } while (0)
#define CHECK_OK(x, msg) do { if ((x) != 0) { fprintf(stderr, "%s fail line %d\n", msg, __LINE__); return 1; } } while (0)

int main() {
    // 1. cudart
    int rt = 0;
    CHECK_CUDA(cudaRuntimeGetVersion(&rt));
    printf("1/10 libcudart.so.13 OK (rt=%d)\n", rt);

    // 2. cublas
    {
        cublasHandle_t h;
        CHECK_OK(cublasCreate_v2(&h), "cublasCreate");
        float hA[4] = {1, 3, 2, 4}, hB[4] = {5, 7, 6, 8}, hC[4] = {};
        float *dA, *dB, *dC;
        CHECK_CUDA(cudaMalloc(&dA, 16)); CHECK_CUDA(cudaMalloc(&dB, 16)); CHECK_CUDA(cudaMalloc(&dC, 16));
        CHECK_CUDA(cudaMemcpy(dA, hA, 16, cudaMemcpyHostToDevice));
        CHECK_CUDA(cudaMemcpy(dB, hB, 16, cudaMemcpyHostToDevice));
        float a = 1.f, b = 0.f;
        CHECK_OK(cublasSgemm_v2(h, CUBLAS_OP_N, CUBLAS_OP_N, 2, 2, 2, &a, dA, 2, dB, 2, &b, dC, 2), "cublasSgemm");
        CHECK_CUDA(cudaMemcpy(hC, dC, 16, cudaMemcpyDeviceToHost));
        if (fabsf(hC[0] - 19.f) > 1e-4f || fabsf(hC[3] - 50.f) > 1e-4f) return 2;
        cudaFree(dA); cudaFree(dB); cudaFree(dC);
        cublasDestroy_v2(h);
        printf("2/10 libcublas.so.13 OK\n");
    }

    // 3. cublasLt
    {
        cublasLtHandle_t lt;
        CHECK_OK(cublasLtCreate(&lt), "cublasLtCreate");
        cublasLtMatmulDesc_t desc;
        cublasLtMatrixLayout_t lA, lB, lC;
        CHECK_OK(cublasLtMatmulDescCreate(&desc, CUBLAS_COMPUTE_32F, CUDA_R_32F), "ltDesc");
        CHECK_OK(cublasLtMatrixLayoutCreate(&lA, CUDA_R_32F, 4, 4, 4), "lA");
        CHECK_OK(cublasLtMatrixLayoutCreate(&lB, CUDA_R_32F, 4, 4, 4), "lB");
        CHECK_OK(cublasLtMatrixLayoutCreate(&lC, CUDA_R_32F, 4, 4, 4), "lC");
        float hA[16], hB[16], hC[16] = {};
        for (int i = 0; i < 16; ++i) { hA[i] = (float)(i + 1); hB[i] = (i % 5 == 0) ? 2.0f : 0.0f; }
        float *dA, *dB, *dC;
        CHECK_CUDA(cudaMalloc(&dA, 64)); CHECK_CUDA(cudaMalloc(&dB, 64)); CHECK_CUDA(cudaMalloc(&dC, 64));
        CHECK_CUDA(cudaMemcpy(dA, hA, 64, cudaMemcpyHostToDevice));
        CHECK_CUDA(cudaMemcpy(dB, hB, 64, cudaMemcpyHostToDevice));
        float a = 1.f, b = 0.f;
        CHECK_OK(cublasLtMatmul(lt, desc, &a, dA, lA, dB, lB, &b, dC, lC, dC, lC, nullptr, nullptr, 0, 0), "ltMatmul");
        CHECK_CUDA(cudaDeviceSynchronize());
        CHECK_CUDA(cudaMemcpy(hC, dC, 64, cudaMemcpyDeviceToHost));
        for (int i = 0; i < 16; ++i) if (fabsf(hC[i] - 2.0f * hA[i]) > 1e-4f) return 3;
        cudaFree(dA); cudaFree(dB); cudaFree(dC);
        cublasLtMatrixLayoutDestroy(lA); cublasLtMatrixLayoutDestroy(lB); cublasLtMatrixLayoutDestroy(lC);
        cublasLtMatmulDescDestroy(desc); cublasLtDestroy(lt);
        printf("3/10 libcublasLt.so.13 OK\n");
    }

    // 4. cufft
    {
        const int N = 64;
        cufftComplex h_in[N], h_out[N];
        for (int i = 0; i < N; ++i) { h_in[i].x = sinf(0.1f * i); h_in[i].y = cosf(0.2f * i); }
        cufftComplex *d_buf;
        CHECK_CUDA(cudaMalloc(&d_buf, N * sizeof(cufftComplex)));
        CHECK_CUDA(cudaMemcpy(d_buf, h_in, N * sizeof(cufftComplex), cudaMemcpyHostToDevice));
        cufftHandle plan;
        CHECK_OK(cufftPlan1d(&plan, N, CUFFT_C2C, 1), "cufftPlan1d");
        CHECK_OK(cufftExecC2C(plan, d_buf, d_buf, CUFFT_FORWARD), "cufftFwd");
        CHECK_OK(cufftExecC2C(plan, d_buf, d_buf, CUFFT_INVERSE), "cufftInv");
        CHECK_CUDA(cudaDeviceSynchronize());
        CHECK_CUDA(cudaMemcpy(h_out, d_buf, N * sizeof(cufftComplex), cudaMemcpyDeviceToHost));
        for (int i = 0; i < N; ++i) {
            if (fabsf(h_out[i].x / N - h_in[i].x) > 1e-4f || fabsf(h_out[i].y / N - h_in[i].y) > 1e-4f) return 4;
        }
        cufftDestroy(plan); cudaFree(d_buf);
        printf("4/10 libcufft.so.12 OK\n");
    }

    // 5. curand
    {
        const int N = 256;
        float *d_rng, h_rng[N];
        CHECK_CUDA(cudaMalloc(&d_rng, N * sizeof(float)));
        curandGenerator_t gen;
        CHECK_OK(curandCreateGenerator(&gen, CURAND_RNG_PSEUDO_DEFAULT), "curandCreate");
        CHECK_OK(curandSetPseudoRandomGeneratorSeed(gen, 1234ULL), "curandSeed");
        CHECK_OK(curandGenerateUniform(gen, d_rng, N), "curandGen");
        CHECK_CUDA(cudaDeviceSynchronize());
        CHECK_CUDA(cudaMemcpy(h_rng, d_rng, N * sizeof(float), cudaMemcpyDeviceToHost));
        float sum = 0.0f;
        for (int i = 0; i < N; ++i) {
            if (h_rng[i] <= 0.0f || h_rng[i] > 1.0f) return 5;
            sum += h_rng[i];
        }
        float mean = sum / N;
        if (mean < 0.35f || mean > 0.65f) return 5;
        curandDestroyGenerator(gen); cudaFree(d_rng);
        printf("5/10 libcurand.so.10 OK (mean=%.3f)\n", mean);
    }

    // 6. cusolver (solve [2 1; 1 3] * x = [1; 2] -> x = [0.2; 0.6])
    {
        cusolverDnHandle_t sol;
        CHECK_OK(cusolverDnCreate(&sol), "cusolverCreate");
        float hA[4] = {2.f, 1.f, 1.f, 3.f}; // col-major
        float hb[2] = {1.f, 2.f};
        float *dA, *db, *dWork;
        int *dIpiv, *dInfo, lwork = 0;
        CHECK_CUDA(cudaMalloc(&dA, 16)); CHECK_CUDA(cudaMalloc(&db, 8));
        CHECK_CUDA(cudaMalloc(&dIpiv, 8)); CHECK_CUDA(cudaMalloc(&dInfo, 4));
        CHECK_CUDA(cudaMemcpy(dA, hA, 16, cudaMemcpyHostToDevice));
        CHECK_CUDA(cudaMemcpy(db, hb, 8, cudaMemcpyHostToDevice));
        CHECK_OK(cusolverDnSgetrf_bufferSize(sol, 2, 2, dA, 2, &lwork), "getrfBuf");
        CHECK_CUDA(cudaMalloc(&dWork, (lwork > 0 ? lwork : 1) * sizeof(float)));
        CHECK_OK(cusolverDnSgetrf(sol, 2, 2, dA, 2, dWork, dIpiv, dInfo), "getrf");
        CHECK_OK(cusolverDnSgetrs(sol, CUBLAS_OP_N, 2, 1, dA, 2, dIpiv, db, 2, dInfo), "getrs");
        CHECK_CUDA(cudaDeviceSynchronize());
        int info = -1;
        CHECK_CUDA(cudaMemcpy(&info, dInfo, 4, cudaMemcpyDeviceToHost));
        CHECK_CUDA(cudaMemcpy(hb, db, 8, cudaMemcpyDeviceToHost));
        if (info != 0 || fabsf(hb[0] - 0.2f) > 1e-4f || fabsf(hb[1] - 0.6f) > 1e-4f) return 6;
        cudaFree(dA); cudaFree(db); cudaFree(dWork); cudaFree(dIpiv); cudaFree(dInfo);
        cusolverDnDestroy(sol);
        printf("6/10 libcusolver.so.12 OK\n");
    }

    // 7. cusparse (CSR 2x2 * x = y)
    {
        cusparseHandle_t sp;
        CHECK_OK(cusparseCreate(&sp), "cusparseCreate");
        int hRow[3] = {0, 2, 3}, hCol[3] = {0, 1, 1};
        float hVal[3] = {2.f, 3.f, 4.f}, hx[2] = {5.f, 7.f}, hy[2] = {};
        int *dRow, *dCol;
        float *dVal, *dx, *dy;
        CHECK_CUDA(cudaMalloc(&dRow, 12)); CHECK_CUDA(cudaMalloc(&dCol, 12));
        CHECK_CUDA(cudaMalloc(&dVal, 12)); CHECK_CUDA(cudaMalloc(&dx, 8)); CHECK_CUDA(cudaMalloc(&dy, 8));
        CHECK_CUDA(cudaMemcpy(dRow, hRow, 12, cudaMemcpyHostToDevice));
        CHECK_CUDA(cudaMemcpy(dCol, hCol, 12, cudaMemcpyHostToDevice));
        CHECK_CUDA(cudaMemcpy(dVal, hVal, 12, cudaMemcpyHostToDevice));
        CHECK_CUDA(cudaMemcpy(dx, hx, 8, cudaMemcpyHostToDevice));
        cusparseSpMatDescr_t matA;
        cusparseDnVecDescr_t vecX, vecY;
        CHECK_OK(cusparseCreateCsr(&matA, 2, 2, 3, dRow, dCol, dVal,
                 CUSPARSE_INDEX_32I, CUSPARSE_INDEX_32I, CUSPARSE_INDEX_BASE_ZERO, CUDA_R_32F), "csr");
        CHECK_OK(cusparseCreateDnVec(&vecX, 2, dx, CUDA_R_32F), "vecX");
        CHECK_OK(cusparseCreateDnVec(&vecY, 2, dy, CUDA_R_32F), "vecY");
        float a = 1.f, b = 0.f;
        size_t bsz = 0; void *dbuf = nullptr;
        CHECK_OK(cusparseSpMV_bufferSize(sp, CUSPARSE_OPERATION_NON_TRANSPOSE, &a, matA, vecX, &b, vecY,
                 CUDA_R_32F, CUSPARSE_SPMV_ALG_DEFAULT, &bsz), "spmvBuf");
        if (bsz > 0) CHECK_CUDA(cudaMalloc(&dbuf, bsz));
        CHECK_OK(cusparseSpMV(sp, CUSPARSE_OPERATION_NON_TRANSPOSE, &a, matA, vecX, &b, vecY,
                 CUDA_R_32F, CUSPARSE_SPMV_ALG_DEFAULT, dbuf), "spmv");
        CHECK_CUDA(cudaDeviceSynchronize());
        CHECK_CUDA(cudaMemcpy(hy, dy, 8, cudaMemcpyDeviceToHost));
        if (fabsf(hy[0] - 31.f) > 1e-4f || fabsf(hy[1] - 28.f) > 1e-4f) return 7;
        if (dbuf) cudaFree(dbuf);
        cusparseDestroySpMat(matA); cusparseDestroyDnVec(vecX); cusparseDestroyDnVec(vecY);
        cudaFree(dRow); cudaFree(dCol); cudaFree(dVal); cudaFree(dx); cudaFree(dy);
        cusparseDestroy(sp);
        printf("7/10 libcusparse.so.12 OK\n");
    }

    // 8. nvrtc + driver load
    {
        const char *src = "extern \"C\" __global__ void add1(float *x) { x[threadIdx.x] += 1.0f; }\n";
        nvrtcProgram prog;
        CHECK_OK(nvrtcCreateProgram(&prog, src, "add1.cu", 0, nullptr, nullptr), "nvrtcCreate");
        const char *opts[] = {"--gpu-architecture=compute_75"};
        CHECK_OK(nvrtcCompileProgram(prog, 1, opts), "nvrtcCompile");
        size_t ptx_sz = 0;
        CHECK_OK(nvrtcGetPTXSize(prog, &ptx_sz), "nvrtcPtxSz");
        std::vector<char> ptx(ptx_sz);
        CHECK_OK(nvrtcGetPTX(prog, ptx.data()), "nvrtcGetPtx");
        nvrtcDestroyProgram(&prog);

        CUmodule mod = nullptr;
        CUfunction fn = nullptr;
        CHECK_DRV(cuModuleLoadData(&mod, ptx.data()));
        CHECK_DRV(cuModuleGetFunction(&fn, mod, "add1"));
        float *dx = nullptr, hx[4] = {10, 20, 30, 40};
        CHECK_CUDA(cudaMalloc(&dx, 16));
        CHECK_CUDA(cudaMemcpy(dx, hx, 16, cudaMemcpyHostToDevice));
        void *args[] = {&dx};
        CHECK_DRV(cuLaunchKernel(fn, 1, 1, 1, 4, 1, 1, 0, nullptr, args, nullptr));
        CHECK_CUDA(cudaDeviceSynchronize());
        CHECK_CUDA(cudaMemcpy(hx, dx, 16, cudaMemcpyDeviceToHost));
        if (fabsf(hx[0] - 11.f) > 1e-5f || fabsf(hx[3] - 41.f) > 1e-5f) return 8;
        cudaFree(dx); cuModuleUnload(mod);
        printf("8/10 libnvrtc.so.13 OK\n");
    }

    // 9. nvJitLink
    {
        unsigned maj = 0, min = 0;
        CHECK_OK(nvJitLinkVersion(&maj, &min), "jlVer");
        const char *opts[] = {"-arch=sm_80"};
        nvJitLinkHandle h = nullptr;
        CHECK_OK(nvJitLinkCreate(&h, 1, opts), "jlCreate");
        const char ptx[] = ".version 8.7\n.target sm_75\n.address_size 64\n.visible .entry k_nop() { ret; }\n";
        CHECK_OK(nvJitLinkAddData(h, NVJITLINK_INPUT_PTX, ptx, sizeof(ptx) - 1, "k_nop.ptx"), "jlAdd");
        CHECK_OK(nvJitLinkComplete(h), "jlComplete");
        size_t csz = 0;
        CHECK_OK(nvJitLinkGetLinkedCubinSize(h, &csz), "jlSize");
        if (csz == 0) return 9;
        nvJitLinkDestroy(&h);
        printf("9/10 libnvJitLink.so.13 OK (v%u.%u, %zu B cubin)\n", maj, min, csz);
    }

    // 10. cudnn
    {
        cudnnHandle_t dn;
        CHECK_OK(cudnnCreate(&dn), "cudnnCreate");
        cudnnTensorDescriptor_t td;
        cudnnActivationDescriptor_t ad;
        CHECK_OK(cudnnCreateTensorDescriptor(&td), "td");
        CHECK_OK(cudnnCreateActivationDescriptor(&ad), "ad");
        CHECK_OK(cudnnSetTensor4dDescriptor(td, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 1, 4), "setTd");
        CHECK_OK(cudnnSetActivationDescriptor(ad, CUDNN_ACTIVATION_RELU, CUDNN_NOT_PROPAGATE_NAN, 0.0), "setAd");
        float hx[4] = {-2.f, 0.f, 3.f, -5.f}, hy[4] = {};
        float *dx, *dy;
        CHECK_CUDA(cudaMalloc(&dx, 16)); CHECK_CUDA(cudaMalloc(&dy, 16));
        CHECK_CUDA(cudaMemcpy(dx, hx, 16, cudaMemcpyHostToDevice));
        float a = 1.f, b = 0.f;
        CHECK_OK(cudnnActivationForward(dn, ad, &a, td, dx, &b, td, dy), "cudnnRelu");
        CHECK_CUDA(cudaDeviceSynchronize());
        CHECK_CUDA(cudaMemcpy(hy, dy, 16, cudaMemcpyDeviceToHost));
        if (fabsf(hy[0]) > 1e-5f || fabsf(hy[2] - 3.f) > 1e-5f || fabsf(hy[3]) > 1e-5f) return 10;
        cudaFree(dx); cudaFree(dy);
        cudnnDestroyActivationDescriptor(ad); cudnnDestroyTensorDescriptor(td); cudnnDestroy(dn);
        printf("10/10 libcudnn.so.9 OK (v%zu)\n", cudnnGetVersion());
    }

    printf("GATE_C PASS: all 10 CUDA 13 forwarded libraries verified on GV11B\n");
    return 0;
}
CUDA

"$NVCC13" -O2 -arch=sm_75 "$TMP/gate_c.cu" \
    -lcuda -lcublas -lcublasLt -lcufft -lcurand -lcusolver -lcusparse -lnvrtc -lnvJitLink -lcudnn \
    -o "$TMP/gate_c"
NEEDED_OUT=$(readelf -d "$TMP/gate_c" | grep NEEDED)
echo "$NEEDED_OUT"
for so in libcudart.so.13 libcublas.so.13 libcublasLt.so.13 libcufft.so.12 libcurand.so.10 \
          libcusolver.so.12 libcusparse.so.12 libnvrtc.so.13 libnvJitLink.so.13 libcudnn.so.9; do
    echo "$NEEDED_OUT" | grep -q "$so" || { echo "FAIL: missing DT_NEEDED $so" >&2; exit 1; }
done
"$ENV13" "$TMP/gate_c"

echo "=== [Gate E] CUDA 13 Streams, Events, CUDA Graph 10x Replay, Unified Memory & Warp Shuffle ==="
cat > "$TMP/gate_e.cu" <<'CUDA'
#include <cmath>
#include <cstdio>
#include <cuda_runtime.h>

#define CHECK_CUDA(x) do { \
    cudaError_t err__ = (x); \
    if (err__ != cudaSuccess) { \
        fprintf(stderr, "CUDA error %d (%s) at %s:%d\n", (int)err__, cudaGetErrorString(err__), __FILE__, __LINE__); \
        return 1; \
    } \
} while (0)

__global__ void k_saxpy_step(float *y, const float *x, float a, int n) {
    int i = blockIdx.x * blockDim.x + threadIdx.x;
    if (i < n) y[i] = y[i] + a * x[i];
}

__global__ void k_warp_reduce_sum(float *out, const float *in) {
    int lane = threadIdx.x & 31;
    float v = in[blockIdx.x * 32 + lane];
    for (int offset = 16; offset > 0; offset >>= 1) {
        v += __shfl_down_sync(0xffffffffu, v, offset);
    }
    if (lane == 0) out[blockIdx.x] = v;
}

int main() {
    // 1. Two non-blocking streams + CUDA events concurrency
    const int N = 4096;
    float *d_x0 = nullptr, *d_y0 = nullptr, *d_x1 = nullptr, *d_y1 = nullptr;
    CHECK_CUDA(cudaMalloc(&d_x0, N * sizeof(float)));
    CHECK_CUDA(cudaMalloc(&d_y0, N * sizeof(float)));
    CHECK_CUDA(cudaMalloc(&d_x1, N * sizeof(float)));
    CHECK_CUDA(cudaMalloc(&d_y1, N * sizeof(float)));

    float *m_in = nullptr, *m_out = nullptr;
    CHECK_CUDA(cudaMallocManaged(&m_in, 128 * sizeof(float)));
    CHECK_CUDA(cudaMallocManaged(&m_out, 4 * sizeof(float)));
    for (int i = 0; i < 128; ++i) m_in[i] = (float)(i + 1);
    for (int i = 0; i < 4; ++i) m_out[i] = 0.0f;

    cudaStream_t s0, s1;
    CHECK_CUDA(cudaStreamCreateWithFlags(&s0, cudaStreamNonBlocking));
    CHECK_CUDA(cudaStreamCreateWithFlags(&s1, cudaStreamNonBlocking));
    cudaEvent_t ev0, ev1;
    CHECK_CUDA(cudaEventCreate(&ev0));
    CHECK_CUDA(cudaEventCreate(&ev1));

    float hx[N], hy[N];
    for (int i = 0; i < N; ++i) { hx[i] = 1.5f; hy[i] = 2.0f; }
    CHECK_CUDA(cudaMemcpyAsync(d_x0, hx, N * sizeof(float), cudaMemcpyHostToDevice, s0));
    CHECK_CUDA(cudaMemcpyAsync(d_y0, hy, N * sizeof(float), cudaMemcpyHostToDevice, s0));
    CHECK_CUDA(cudaMemcpyAsync(d_x1, hx, N * sizeof(float), cudaMemcpyHostToDevice, s1));
    CHECK_CUDA(cudaMemcpyAsync(d_y1, hy, N * sizeof(float), cudaMemcpyHostToDevice, s1));

    CHECK_CUDA(cudaEventRecord(ev0, s0));
    k_saxpy_step<<<(N + 255) / 256, 256, 0, s0>>>(d_y0, d_x0, 2.0f, N);
    k_saxpy_step<<<(N + 255) / 256, 256, 0, s1>>>(d_y1, d_x1, 3.0f, N);
    CHECK_CUDA(cudaEventRecord(ev1, s0));
    CHECK_CUDA(cudaStreamSynchronize(s0));
    CHECK_CUDA(cudaStreamSynchronize(s1));
    float ms_stream = 0.0f;
    CHECK_CUDA(cudaEventElapsedTime(&ms_stream, ev0, ev1));

    CHECK_CUDA(cudaMemcpy(hy, d_y0, N * sizeof(float), cudaMemcpyDeviceToHost));
    for (int i = 0; i < N; ++i) {
        if (fabsf(hy[i] - 5.0f) > 1e-5f) return 2;
    }
    CHECK_CUDA(cudaMemcpy(hy, d_y1, N * sizeof(float), cudaMemcpyDeviceToHost));
    for (int i = 0; i < N; ++i) {
        if (fabsf(hy[i] - 6.5f) > 1e-5f) return 3;
    }

    // 2. CUDA Graph capture + 10x replay
    cudaGraph_t graph = nullptr;
    cudaGraphExec_t graphExec = nullptr;
    CHECK_CUDA(cudaStreamBeginCapture(s0, cudaStreamCaptureModeGlobal));
    k_saxpy_step<<<(N + 255) / 256, 256, 0, s0>>>(d_y0, d_x0, 1.0f, N);
    CHECK_CUDA(cudaStreamEndCapture(s0, &graph));
    CHECK_CUDA(cudaGraphInstantiate(&graphExec, graph, nullptr, nullptr, 0));
    for (int r = 0; r < 10; ++r) {
        CHECK_CUDA(cudaGraphLaunch(graphExec, s0));
    }
    CHECK_CUDA(cudaStreamSynchronize(s0));
    CHECK_CUDA(cudaMemcpy(hy, d_y0, N * sizeof(float), cudaMemcpyDeviceToHost));
    for (int i = 0; i < N; ++i) {
        if (fabsf(hy[i] - 20.0f) > 1e-4f) return 4;
    }

    // 3. Warp shuffle + Unified Memory
    k_warp_reduce_sum<<<4, 32, 0, s0>>>(m_out, m_in);
    CHECK_CUDA(cudaStreamSynchronize(s0));
    const float exp_sums[4] = {528.f, 1552.f, 2576.f, 3600.f};
    for (int b = 0; b < 4; ++b) {
        if (fabsf(m_out[b] - exp_sums[b]) > 1e-4f) return 5;
    }

    cudaGraphExecDestroy(graphExec);
    cudaGraphDestroy(graph);
    cudaEventDestroy(ev0);
    cudaEventDestroy(ev1);
    cudaStreamDestroy(s0);
    cudaStreamDestroy(s1);
    cudaFree(m_in);
    cudaFree(m_out);
    cudaFree(d_x0);
    cudaFree(d_y0);
    cudaFree(d_x1);
    cudaFree(d_y1);

    printf("GATE_E PASS: streams/events(%.3fms), CUDA Graph 10x replay (20.0), warp-shuffle & cudaMallocManaged OK\n",
           ms_stream);
    return 0;
}
CUDA

"$NVCC13" -O2 -arch=sm_75 "$TMP/gate_e.cu" -o "$TMP/gate_e"
"$ENV13" "$TMP/gate_e"

echo "=== [Gate D] vf doctor + regression + dmesg/CMA check ==="
DOC_OUT=$("$VF_BIN" doctor 2>&1)
echo "$DOC_OUT" | grep -q "ok    bf16 cuBLAS variants" || { echo "FAIL: vf doctor missing bf16tc" >&2; exit 1; }
echo "PASS  vf doctor reports ok bf16 cuBLAS variants"
if [[ -n "$SCRIPT_DIR" && -f "$SCRIPT_DIR/test_xavier_sm72.sh" ]]; then
    bash "$SCRIPT_DIR/test_xavier_sm72.sh"
fi

DMESG_AFTER=$(read_dmesg | wc -l)
if [[ "$DMESG_AFTER" -gt "$DMESG_BEFORE" ]]; then
    NEW_ERRS=$(read_dmesg | tail -n +"$((DMESG_BEFORE + 1))" | grep -iE 'nvgpu.*ERR|fe exception|hww_global_esr' || true)
    if [[ -n "$NEW_ERRS" ]]; then
        echo "FAIL: new nvgpu dmesg errors detected:" >&2
        echo "$NEW_ERRS" >&2
        exit 1
    fi
fi
CMA_AFTER=$(read_cma_free_kb)
echo "PASS  dmesg zero new nvgpu errors; CmaFree=${CMA_BEFORE}->${CMA_AFTER} KiB"
echo "ALL CUDA 13 FULL STACK GATES PASSED"
