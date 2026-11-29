// t_cublaslt.cu - cuBLASLt heuristic matmul, compared against a double-precision CPU reference.
// Purpose: cuBLASLt is the GEMM path ONNX Runtime, TensorRT and PyTorch use; a working cuBLAS handle (CUDX-13)
//   does not prove the Lt API, its heuristic selection or its workspace handling work on this driver and GPU.
// Usage: ./t_cublaslt
// Owner: CudaExtended. Exit: 0 PASS, 1 FAIL, 3 SKIP (no device).
// cuda_runtime.h must come before cublasLt.h: cublasLt.h pulls in the C math headers, and if those are seen
// before CUDA's crt/math_functions.h the toolkit's rsqrt/sinpi/cospi declarations (no exception specification in
// 12.2 and unpatched 12.6) conflict with glibc's C23 noexcept(true) versions.
#include <cuda_runtime.h>
#include <cublasLt.h>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <vector>
#include "cudx.h"

#define CL(x)                                                          \
  do {                                                                 \
    cublasStatus_t s_ = (x);                                           \
    if (s_ != CUBLAS_STATUS_SUCCESS)                                   \
      CUDX_FAIL("cublasLt %s -> status %d at line %d", #x, (int)s_, __LINE__); \
  } while (0)

int main() {
  cudx_init("t_cublaslt");
  cudaDeviceProp prop{};
  CK(cudaGetDeviceProperties(&prop, 0));
  cudx_info("device %s compute %d.%d", prop.name, prop.major, prop.minor);

  // C[m x n] = A[m x k] * B[k x n], all column-major (the BLAS layout): A is stored m x k with leading
  // dimension m, B is stored k x n with leading dimension k.
  const int m = 512, n = 384, k = 256;
  std::vector<float> A(size_t(m) * k), B(size_t(k) * n), C(size_t(m) * n, 0.0f);
  for (size_t i = 0; i < A.size(); ++i) A[i] = float((i * 37) % 101) / 101.0f - 0.5f;
  for (size_t i = 0; i < B.size(); ++i) B[i] = float((i * 53) % 97) / 97.0f - 0.5f;

  cublasLtHandle_t lt;
  CL(cublasLtCreate(&lt));
  size_t ws_bytes = size_t(64) << 20;
  void* ws = nullptr;
  CK(cudaMalloc(&ws, ws_bytes));

  cublasLtMatrixLayout_t la, lb, lc;
  CL(cublasLtMatrixLayoutCreate(&la, CUDA_R_32F, m, k, m));
  CL(cublasLtMatrixLayoutCreate(&lb, CUDA_R_32F, k, n, k));
  CL(cublasLtMatrixLayoutCreate(&lc, CUDA_R_32F, m, n, m));

  cublasLtMatmulDesc_t op;
  CL(cublasLtMatmulDescCreate(&op, CUBLAS_COMPUTE_32F, CUDA_R_32F));
  cublasOperation_t tn = CUBLAS_OP_N;
  CL(cublasLtMatmulDescSetAttribute(op, CUBLASLT_MATMUL_DESC_TRANSA, &tn, sizeof tn));
  CL(cublasLtMatmulDescSetAttribute(op, CUBLASLT_MATMUL_DESC_TRANSB, &tn, sizeof tn));

  cublasLtMatmulPreference_t pref;
  CL(cublasLtMatmulPreferenceCreate(&pref));
  CL(cublasLtMatmulPreferenceSetAttribute(pref, CUBLASLT_MATMUL_PREF_MAX_WORKSPACE_BYTES, &ws_bytes, sizeof ws_bytes));

  cublasLtMatmulHeuristicResult_t heur[8];
  int found = 0;
  CL(cublasLtMatmulAlgoGetHeuristic(lt, op, la, lb, lc, lc, pref, 8, heur, &found));
  if (found <= 0) CUDX_FAIL("no cuBLASLt heuristic algorithm for %dx%dx%d", m, n, k);
  cudx_info("heuristic returned %d algorithm(s); wave count %g, workspace %zu bytes", found,
            double(heur[0].wavesCount), heur[0].workspaceSize);

  float* dA = nullptr;
  float* dB = nullptr;
  float* dC = nullptr;
  CK(cudaMalloc(&dA, A.size() * sizeof(float)));
  CK(cudaMalloc(&dB, B.size() * sizeof(float)));
  CK(cudaMalloc(&dC, C.size() * sizeof(float)));
  CK(cudaMemcpy(dA, A.data(), A.size() * sizeof(float), cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dB, B.data(), B.size() * sizeof(float), cudaMemcpyHostToDevice));
  CK(cudaMemset(dC, 0, C.size() * sizeof(float)));

  const float alpha = 1.0f, beta = 0.0f;
  CL(cublasLtMatmul(lt, op, &alpha, dA, la, dB, lb, &beta, dC, lc, dC, lc, &heur[0].algo, ws, ws_bytes, nullptr));
  CK(cudaDeviceSynchronize());
  CK(cudaMemcpy(C.data(), dC, C.size() * sizeof(float), cudaMemcpyDeviceToHost));

  // reference: C[i + j*m] = sum_t A[i + t*m] * B[t + j*k]
  double maxd = 0;
  for (int j = 0; j < n; ++j)
    for (int i = 0; i < m; ++i) {
      double s = 0;
      for (int t = 0; t < k; ++t) s += double(A[i + size_t(t) * m]) * double(B[t + size_t(j) * k]);
      maxd = std::fmax(maxd, std::fabs(s - double(C[i + size_t(j) * m])));
    }
  if (!(maxd < 5e-3)) CUDX_FAIL("cuBLASLt FP32 matmul %dx%dx%d differs from the reference by %g", m, n, k, maxd);

  cublasLtMatmulPreferenceDestroy(pref);
  cublasLtMatmulDescDestroy(op);
  cublasLtMatrixLayoutDestroy(lc);
  cublasLtMatrixLayoutDestroy(lb);
  cublasLtMatrixLayoutDestroy(la);
  cublasLtDestroy(lt);
  CK(cudaFree(ws));
  CK(cudaFree(dA));
  CK(cudaFree(dB));
  CK(cudaFree(dC));

  cudx_result("PASS", "cuBLASLt %dx%dx%d via a heuristic algorithm matches the double-precision reference (max |diff| %g)",
              m, n, k, maxd);
  return 0;
}

