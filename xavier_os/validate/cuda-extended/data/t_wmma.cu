// t_wmma.cu - CUDX-08: Volta (sm_72) first-generation tensor cores through the WMMA API: fp16 inputs, fp32 accumulate, 16x16x16 tiles.
// Purpose: C = A*B for 256x256x256 against a CPU reference, then a 1024^3 timing run for an (informational) TFLOPS figure at the current GPU clock.
// Why: proves tensor cores execute and give right answers on the Tegra GV11B (check: SASS contains HMMA; result within fp16 tolerance).
// Build: nvcc -arch=sm_72 -O2 t_wmma.cu -o t_wmma
#include "cudx.h"
#include <cuda_fp16.h>
#include <mma.h>
#include <cmath>
#include <vector>
using namespace nvcuda;

// one warp per 16x16 tile of C; A row-major MxK, B row-major KxN, C row-major MxN
__global__ void wmma_gemm(const half* A, const half* B, float* C, int M, int N, int K) {
  int tm = blockIdx.y * 16, tn = blockIdx.x * 16;
  wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> fa;
  wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> fb;
  wmma::fragment<wmma::accumulator, 16, 16, 16, float> fc;
  wmma::fill_fragment(fc, 0.0f);
  for (int k = 0; k < K; k += 16) {
    wmma::load_matrix_sync(fa, A + (size_t)tm * K + k, K);
    wmma::load_matrix_sync(fb, B + (size_t)k * N + tn, N);
    wmma::mma_sync(fc, fa, fb, fc);
  }
  wmma::store_matrix_sync(C + (size_t)tm * N + tn, fc, N, wmma::mem_row_major);
}

int main() {
  cudx_init("wmma");
  const int M = 256, N = 256, K = 256;
  std::vector<half> A(M * K), B(K * N);
  std::vector<float> fA(M * K), fB(K * N), R(M * N, 0.f), C(M * N);
  for (int i = 0; i < M * K; i++) { float v = ((i * 7) % 17 - 8) * 0.125f; A[i] = __float2half(v); fA[i] = __half2float(A[i]); }
  for (int i = 0; i < K * N; i++) { float v = ((i * 5) % 13 - 6) * 0.25f; B[i] = __float2half(v); fB[i] = __half2float(B[i]); }
  for (int i = 0; i < M; i++)
    for (int k = 0; k < K; k++) { float a = fA[i * K + k]; for (int j = 0; j < N; j++) R[i * N + j] += a * fB[k * N + j]; }
  half *dA, *dB; float* dC;
  CK(cudaMalloc(&dA, M * K * sizeof(half))); CK(cudaMalloc(&dB, K * N * sizeof(half))); CK(cudaMalloc(&dC, M * N * sizeof(float)));
  CK(cudaMemcpy(dA, A.data(), M * K * sizeof(half), cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dB, B.data(), K * N * sizeof(half), cudaMemcpyHostToDevice));
  wmma_gemm<<<dim3(N / 16, M / 16), 32>>>(dA, dB, dC, M, N, K);
  CK(cudaGetLastError());
  CK(cudaMemcpy(C.data(), dC, M * N * sizeof(float), cudaMemcpyDeviceToHost));
  double md = 0;
  for (int i = 0; i < M * N; i++) md = fmax(md, fabs((double)C[i] - R[i]));
  cudx_info("max_abs_diff=%g (inputs are exactly representable in fp16, fp32 accumulate: expected ~1e-3)", md);
  if (!(md < 0.05)) CUDX_FAIL("WMMA fp16 GEMM 256^3 max_abs_diff=%g (limit 0.05)", md);

  // timing at 1024^3 (no verification; informational)
  const int T = 1024;
  half *tA, *tB; float* tC;
  CK(cudaMalloc(&tA, (size_t)T * T * sizeof(half))); CK(cudaMalloc(&tB, (size_t)T * T * sizeof(half))); CK(cudaMalloc(&tC, (size_t)T * T * sizeof(float)));
  CK(cudaMemset(tA, 0, (size_t)T * T * sizeof(half))); CK(cudaMemset(tB, 0, (size_t)T * T * sizeof(half)));
  cudaEvent_t e0, e1; CK(cudaEventCreate(&e0)); CK(cudaEventCreate(&e1));
  wmma_gemm<<<dim3(T / 16, T / 16), 32>>>(tA, tB, tC, T, T, T);  // warm-up
  CK(cudaEventRecord(e0));
  const int reps = 10;
  for (int r = 0; r < reps; r++) wmma_gemm<<<dim3(T / 16, T / 16), 32>>>(tA, tB, tC, T, T, T);
  CK(cudaEventRecord(e1));
  CK(cudaEventSynchronize(e1));
  float ms = 0; CK(cudaEventElapsedTime(&ms, e0, e1));
  cudx_info("wmma_1024 ms_per_gemm=%.3f tflops=%.3f (naive 1-warp-per-tile kernel, not cuBLAS; GPU clock capped on MODE_15W_DESKTOP)", ms / reps, 2.0 * T * T * T / (ms / reps * 1e-3) / 1e12);
  cudaFree(dA); cudaFree(dB); cudaFree(dC); cudaFree(tA); cudaFree(tB); cudaFree(tC);
  cudx_result("PASS", "fp16 WMMA tensor-core GEMM 256^3 max_abs_diff=%g", md);
  return 0;
}
