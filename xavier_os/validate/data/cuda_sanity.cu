// cuda_sanity.cu - device properties, 1M-float vector add and a 512x512 cuBLAS SGEMM; used by xavier-validate GPU-03/04/05.
// Purpose: a tiny CUDA 12.2 program that proves driver (compat libcuda), runtime, kernel launch and cuBLAS work at sm_72.
// Why: the board has no stock CUDA toolkit samples; deviceQuery built on Ubuntu is gone with the migration (report 17 section 9).
// Build: cuda-12.2-env nvcc -arch=sm_72 -O2 cuda_sanity.cu -o cuda_sanity -lcublas   (xavier-validate does this itself, caches the binary)
// Output (one line each): DEVICE name=.. sm=7.2 driver=12020 runtime=12020 sms=8 | VECADD PASS n=1048576 | SGEMM PASS max_abs_diff=..
// Same algorithms as xavier_os/scripts/phase_a_tests.sh (d) and (e). Exit 0 only when everything passed. Owner: BaseValidation.
#include <cmath>
#include <cstdio>
#include <vector>
#include <cuda_runtime.h>
#include <cublas_v2.h>

__global__ void add(const float* a, const float* b, float* c, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) c[i] = a[i] + b[i];
}

int main() {
  int rc = 0, drv = 0, rt = 0, count = 0;
  cudaError_t e = cudaGetDeviceCount(&count);
  if (e != cudaSuccess || count < 1) { printf("DEVICE FAIL err=%d count=%d\n", (int)e, count); return 2; }
  cudaDriverGetVersion(&drv);
  cudaRuntimeGetVersion(&rt);
  cudaDeviceProp p;
  cudaGetDeviceProperties(&p, 0);
  printf("DEVICE name=%s sm=%d.%d driver=%d runtime=%d sms=%d\n", p.name, p.major, p.minor, drv, rt, p.multiProcessorCount);

  const int n = 1 << 20;
  size_t sz = n * sizeof(float);
  float *a, *b, *c;
  cudaMallocManaged(&a, sz); cudaMallocManaged(&b, sz); cudaMallocManaged(&c, sz);
  for (int i = 0; i < n; i++) { a[i] = (float)i; b[i] = 2.f * i; }
  add<<<(n + 255) / 256, 256>>>(a, b, c, n);
  e = cudaDeviceSynchronize();
  int bad = 0;
  for (int i = 0; i < n; i++) if (c[i] != 3.f * i) bad++;
  if (e == cudaSuccess && bad == 0) printf("VECADD PASS n=%d\n", n);
  else { printf("VECADD FAIL err=%d mismatches=%d\n", (int)e, bad); rc = 1; }
  cudaFree(a); cudaFree(b); cudaFree(c);

  const int m = 512;
  std::vector<float> A(m * m), B(m * m), C(m * m), R(m * m, 0.f);
  for (int i = 0; i < m * m; i++) { A[i] = (i % 13) * 0.25f; B[i] = (i % 7) * 0.5f; }
  float *dA, *dB, *dC;
  size_t ms = m * m * sizeof(float);
  cudaMalloc(&dA, ms); cudaMalloc(&dB, ms); cudaMalloc(&dC, ms);
  cudaMemcpy(dA, A.data(), ms, cudaMemcpyHostToDevice);
  cudaMemcpy(dB, B.data(), ms, cudaMemcpyHostToDevice);
  cublasHandle_t h;
  if (cublasCreate(&h)) { puts("SGEMM FAIL cublasCreate"); return 2; }
  float one = 1.f, zero = 0.f;
  cublasStatus_t st = cublasSgemm(h, CUBLAS_OP_N, CUBLAS_OP_N, m, m, m, &one, dA, m, dB, m, &zero, dC, m);
  cudaMemcpy(C.data(), dC, ms, cudaMemcpyDeviceToHost);
  e = cudaDeviceSynchronize();
  for (int j = 0; j < m; j++)
    for (int k = 0; k < m; k++) { float bb = B[k + j * m]; for (int i = 0; i < m; i++) R[i + j * m] += A[i + k * m] * bb; }
  double md = 0;
  for (int i = 0; i < m * m; i++) md = fmax(md, fabs(C[i] - R[i]));
  if (st == 0 && e == cudaSuccess && md < 1e-2) printf("SGEMM PASS max_abs_diff=%g\n", md);
  else { printf("SGEMM FAIL status=%d err=%d max_abs_diff=%g\n", (int)st, (int)e, md); rc = 1; }
  return rc;
}
