// t_cublas.cu - CUDX-13: cuBLAS 12.2.5.6 beyond SGEMM: cublasHgemm, cublasGemmEx fp16 with tensor-op compute, strided-batched SGEMM, cuBLASLt fp16 matmul.
// Purpose: SGEMM is already GPU-05 (data/cuda_sanity.cu); here the tensor-core paths (fp16 in, fp32 accumulate) and cuBLASLt (the library llama.cpp
//   and PyTorch use) are verified against a CPU reference and timed (informational TFLOPS at the current, capped GPU clock).
// Why: cuBLAS 12.6/12.9 return CUBLAS_STATUS_ARCH_MISMATCH on Volta; 12.2.5.6 is the only Jetson build with sm_72 kernels (xavier-cuda-env header).
// Build: nvcc -arch=sm_72 -O2 t_cublas.cu -o t_cublas -lcublas -lcublasLt
#include "cudx.h"
#include <cublas_v2.h>
#include <cublasLt.h>
#include <cuda_fp16.h>
#include <cmath>
#include <vector>

#define CB(x) do { cublasStatus_t r_ = (x); if (r_ != CUBLAS_STATUS_SUCCESS) CUDX_FAIL("%s -> cublasStatus %d at line %d", #x, (int)r_, __LINE__); } while (0)

// column-major reference C = A*B for float matrices (m x k)(k x n)
static void ref_gemm(const std::vector<float>& A, const std::vector<float>& B, std::vector<float>& C, int m, int n, int k) {
  for (int j = 0; j < n; j++) for (int p = 0; p < k; p++) { float b = B[p + (size_t)j * k]; for (int i = 0; i < m; i++) C[i + (size_t)j * m] += A[i + (size_t)p * m] * b; }
}
static double maxdiff(const std::vector<float>& a, const std::vector<float>& b) { double d = 0; for (size_t i = 0; i < a.size(); i++) d = fmax(d, fabs((double)a[i] - b[i])); return d; }

int main() {
  cudx_init("cublas");
  cublasHandle_t h;
  CB(cublasCreate(&h));
  int ver = 0;
  CB(cublasGetVersion(h, &ver));
  cudx_info("cublas_version=%d (12.2.5.6 = 120205)", ver);
  const int n = 256;
  std::vector<float> fA(n * n), fB(n * n), R(n * n, 0.f);
  std::vector<half> A(n * n), B(n * n);
  for (int i = 0; i < n * n; i++) { A[i] = __float2half(((i * 7) % 17 - 8) * 0.125f); fA[i] = __half2float(A[i]); B[i] = __float2half(((i * 5) % 13 - 6) * 0.25f); fB[i] = __half2float(B[i]); }
  ref_gemm(fA, fB, R, n, n, n);
  half *dA, *dB, *dC; CK(cudaMalloc(&dA, n * n * 2)); CK(cudaMalloc(&dB, n * n * 2)); CK(cudaMalloc(&dC, n * n * 2));
  CK(cudaMemcpy(dA, A.data(), n * n * 2, cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dB, B.data(), n * n * 2, cudaMemcpyHostToDevice));
  std::vector<half> hC(n * n);
  std::vector<float> C(n * n);
  auto fetch = [&]() { CK(cudaMemcpy(hC.data(), dC, n * n * 2, cudaMemcpyDeviceToHost)); for (int i = 0; i < n * n; i++) C[i] = __half2float(hC[i]); };

  // 1. cublasGemmEx fp16 x fp16 -> fp16, fp32 compute, tensor-op algo
  float one = 1.f, zero = 0.f;
  CB(cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, n, n, n, &one, dA, CUDA_R_16F, n, dB, CUDA_R_16F, n, &zero, dC, CUDA_R_16F, n, CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT_TENSOR_OP));
  CK(cudaDeviceSynchronize());
  fetch();
  double d_ex = maxdiff(C, R);
  cudx_info("gemmex_fp16_tensorop max_abs_diff=%g (fp16 output rounding, values up to ~%g)", d_ex, 100.0);
  if (!(d_ex < 0.25)) CUDX_FAIL("cublasGemmEx fp16 tensor-op max_abs_diff=%g", d_ex);

  // 2. cublasHgemm
  __half hone = __float2half(1.f), hzero = __float2half(0.f);
  CB(cublasHgemm(h, CUBLAS_OP_N, CUBLAS_OP_N, n, n, n, &hone, (const __half*)dA, n, (const __half*)dB, n, &hzero, (__half*)dC, n));
  CK(cudaDeviceSynchronize());
  fetch();
  double d_h = maxdiff(C, R);
  cudx_info("hgemm max_abs_diff=%g", d_h);
  if (!(d_h < 0.5)) CUDX_FAIL("cublasHgemm max_abs_diff=%g", d_h);

  // 3. strided batched SGEMM (fp32 inputs)
  {
    const int bt = 4, m = 128;
    std::vector<float> sa(m * m * bt), sb(m * m * bt), sc(m * m * bt, 0.f), sr(m * m * bt, 0.f);
    for (int i = 0; i < m * m * bt; i++) { sa[i] = ((i * 3) % 11 - 5) * 0.25f; sb[i] = ((i * 5) % 7 - 3) * 0.5f; }
    for (int q = 0; q < bt; q++) {
      std::vector<float> a(sa.begin() + (size_t)q * m * m, sa.begin() + (size_t)(q + 1) * m * m), b(sb.begin() + (size_t)q * m * m, sb.begin() + (size_t)(q + 1) * m * m), c(m * m, 0.f);
      ref_gemm(a, b, c, m, m, m);
      std::copy(c.begin(), c.end(), sr.begin() + (size_t)q * m * m);
    }
    float *xa, *xb, *xc;
    CK(cudaMalloc(&xa, sa.size() * 4)); CK(cudaMalloc(&xb, sb.size() * 4)); CK(cudaMalloc(&xc, sc.size() * 4));
    CK(cudaMemcpy(xa, sa.data(), sa.size() * 4, cudaMemcpyHostToDevice)); CK(cudaMemcpy(xb, sb.data(), sb.size() * 4, cudaMemcpyHostToDevice));
    CB(cublasSgemmStridedBatched(h, CUBLAS_OP_N, CUBLAS_OP_N, m, m, m, &one, xa, m, (long long)m * m, xb, m, (long long)m * m, &zero, xc, m, (long long)m * m, bt));
    CK(cudaMemcpy(sc.data(), xc, sc.size() * 4, cudaMemcpyDeviceToHost));
    double d = maxdiff(sc, sr);
    cudx_info("sgemm_strided_batched x%d max_abs_diff=%g", bt, d);
    if (!(d < 1e-2)) CUDX_FAIL("cublasSgemmStridedBatched max_abs_diff=%g", d);
    cudaFree(xa); cudaFree(xb); cudaFree(xc);
  }

  // 4. cuBLASLt fp16 matmul (heuristic-selected algo), column-major, fp32 compute
  {
    cublasLtHandle_t lt;
    CB(cublasLtCreate(&lt));
    cublasLtMatmulDesc_t op;
    CB(cublasLtMatmulDescCreate(&op, CUBLAS_COMPUTE_32F, CUDA_R_32F));
    cublasLtMatrixLayout_t la, lb, lc;
    CB(cublasLtMatrixLayoutCreate(&la, CUDA_R_16F, n, n, n));
    CB(cublasLtMatrixLayoutCreate(&lb, CUDA_R_16F, n, n, n));
    CB(cublasLtMatrixLayoutCreate(&lc, CUDA_R_16F, n, n, n));
    cublasLtMatmulPreference_t pref;
    CB(cublasLtMatmulPreferenceCreate(&pref));
    size_t wsz = 4 << 20;
    void* ws; CK(cudaMalloc(&ws, wsz));
    CB(cublasLtMatmulPreferenceSetAttribute(pref, CUBLASLT_MATMUL_PREF_MAX_WORKSPACE_BYTES, &wsz, sizeof(wsz)));
    cublasLtMatmulHeuristicResult_t hr;
    int found = 0;
    CB(cublasLtMatmulAlgoGetHeuristic(lt, op, la, lb, lc, lc, pref, 1, &hr, &found));
    if (found < 1) CUDX_FAIL("cublasLtMatmulAlgoGetHeuristic found no algorithm for fp16 %dx%dx%d on sm_72", n, n, n);
    CK(cudaMemset(dC, 0, n * n * 2));
    CB(cublasLtMatmul(lt, op, &one, dA, la, dB, lb, &zero, dC, lc, dC, lc, &hr.algo, ws, wsz, 0));
    CK(cudaDeviceSynchronize());
    fetch();
    double d_lt = maxdiff(C, R);
    cudx_info("cublasLt_fp16 algos_found=%d max_abs_diff=%g", found, d_lt);
    if (!(d_lt < 0.25)) CUDX_FAIL("cublasLtMatmul fp16 max_abs_diff=%g", d_lt);
    cudaFree(ws);
    cublasLtMatmulPreferenceDestroy(pref); cublasLtMatrixLayoutDestroy(la); cublasLtMatrixLayoutDestroy(lb); cublasLtMatrixLayoutDestroy(lc);
    cublasLtMatmulDescDestroy(op); cublasLtDestroy(lt);
  }

  // 5. throughput (informational): fp16 tensor-op GEMM and fp32 SGEMM at 1024^3
  {
    const int T = 1024;
    half *a, *b, *c; float *fa, *fb, *fc;
    CK(cudaMalloc(&a, (size_t)T * T * 2)); CK(cudaMalloc(&b, (size_t)T * T * 2)); CK(cudaMalloc(&c, (size_t)T * T * 2));
    CK(cudaMalloc(&fa, (size_t)T * T * 4)); CK(cudaMalloc(&fb, (size_t)T * T * 4)); CK(cudaMalloc(&fc, (size_t)T * T * 4));
    CK(cudaMemset(a, 0, (size_t)T * T * 2)); CK(cudaMemset(b, 0, (size_t)T * T * 2)); CK(cudaMemset(fa, 0, (size_t)T * T * 4)); CK(cudaMemset(fb, 0, (size_t)T * T * 4));
    cudaEvent_t e0, e1; CK(cudaEventCreate(&e0)); CK(cudaEventCreate(&e1));
    const int reps = 10;
    float ms = 0;
    CB(cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, T, T, T, &one, a, CUDA_R_16F, T, b, CUDA_R_16F, T, &zero, c, CUDA_R_16F, T, CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT_TENSOR_OP));
    CK(cudaEventRecord(e0));
    for (int r = 0; r < reps; r++) CB(cublasGemmEx(h, CUBLAS_OP_N, CUBLAS_OP_N, T, T, T, &one, a, CUDA_R_16F, T, b, CUDA_R_16F, T, &zero, c, CUDA_R_16F, T, CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT_TENSOR_OP));
    CK(cudaEventRecord(e1)); CK(cudaEventSynchronize(e1)); CK(cudaEventElapsedTime(&ms, e0, e1));
    cudx_info("perf gemmex_fp16_1024 tflops=%.3f", 2.0 * T * T * T / (ms / reps * 1e-3) / 1e12);
    CB(cublasSgemm(h, CUBLAS_OP_N, CUBLAS_OP_N, T, T, T, &one, fa, T, fb, T, &zero, fc, T));
    CK(cudaEventRecord(e0));
    for (int r = 0; r < reps; r++) CB(cublasSgemm(h, CUBLAS_OP_N, CUBLAS_OP_N, T, T, T, &one, fa, T, fb, T, &zero, fc, T));
    CK(cudaEventRecord(e1)); CK(cudaEventSynchronize(e1)); CK(cudaEventElapsedTime(&ms, e0, e1));
    cudx_info("perf sgemm_fp32_1024 tflops=%.3f", 2.0 * T * T * T / (ms / reps * 1e-3) / 1e12);
    cudaFree(a); cudaFree(b); cudaFree(c); cudaFree(fa); cudaFree(fb); cudaFree(fc);
  }
  cudaFree(dA); cudaFree(dB); cudaFree(dC);
  CB(cublasDestroy(h));
  cudx_result("PASS", "cuBLAS %d: GemmEx fp16 tensor-op (diff %g), Hgemm (%g), SgemmStridedBatched, cuBLASLt fp16 matmul all within tolerance", ver, d_ex, d_h);
  return 0;
}
