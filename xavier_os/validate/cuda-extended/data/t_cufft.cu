// t_cufft.cu - CUDX-09: cuFFT 11.0.8 (CUDA 12.2): 1-D C2C batched forward vs a CPU DFT and a forward+inverse round trip, then a 2-D R2C/C2R round trip.
// Purpose: prove the FFT library runs on sm_72 and is numerically right (not just that cufftPlan succeeds).
// Build: nvcc -arch=sm_72 -O2 t_cufft.cu -o t_cufft -lcufft
#include "cudx.h"
#include <cufft.h>
#include <cmath>
#include <vector>

#define CF(x) do { cufftResult r_ = (x); if (r_ != CUFFT_SUCCESS) CUDX_FAIL("%s -> cufftResult %d at line %d", #x, (int)r_, __LINE__); } while (0)

int main() {
  cudx_init("cufft");
  int ver = 0;
  cufftGetVersion(&ver);
  cudx_info("cufft_version=%d", ver);
  const int N = 1024, B = 8;
  std::vector<cufftComplex> h(N * B), o(N * B);
  for (int i = 0; i < N * B; i++) { h[i].x = sinf(0.01f * i) + 0.5f * cosf(0.37f * i); h[i].y = (float)((i * 13) % 11) * 0.1f - 0.5f; }
  cufftComplex* d;
  CK(cudaMalloc(&d, sizeof(cufftComplex) * N * B));
  CK(cudaMemcpy(d, h.data(), sizeof(cufftComplex) * N * B, cudaMemcpyHostToDevice));
  cufftHandle plan;
  CF(cufftPlan1d(&plan, N, CUFFT_C2C, B));
  CF(cufftExecC2C(plan, d, d, CUFFT_FORWARD));
  CK(cudaMemcpy(o.data(), d, sizeof(cufftComplex) * N * B, cudaMemcpyDeviceToHost));
  double md = 0;  // O(N^2) CPU DFT of batch 0, double precision
  for (int k = 0; k < N; k += 7) {
    double re = 0, im = 0;
    for (int n = 0; n < N; n++) {
      double ang = -2.0 * M_PI * (double)((long long)k * n % N) / N;
      re += h[n].x * cos(ang) - h[n].y * sin(ang);
      im += h[n].x * sin(ang) + h[n].y * cos(ang);
    }
    md = fmax(md, fmax(fabs(re - o[k].x), fabs(im - o[k].y)));
  }
  cudx_info("forward_vs_cpu_dft max_abs_diff=%g (|X| up to ~%d)", md, N);
  if (!(md < 0.1)) CUDX_FAIL("cuFFT C2C %d forward differs from the CPU DFT by %g", N, md);
  CF(cufftExecC2C(plan, d, d, CUFFT_INVERSE));
  CK(cudaMemcpy(o.data(), d, sizeof(cufftComplex) * N * B, cudaMemcpyDeviceToHost));
  double rt = 0;
  for (int i = 0; i < N * B; i++) rt = fmax(rt, fmax(fabs(o[i].x / N - h[i].x), fabs(o[i].y / N - h[i].y)));
  cudx_info("roundtrip_1d max_abs_diff=%g", rt);
  if (!(rt < 1e-4)) CUDX_FAIL("cuFFT 1-D round trip max_abs_diff=%g", rt);
  CF(cufftDestroy(plan));
  cudaFree(d);

  // 2-D real-to-complex and back
  const int NX = 256, NY = 256;
  std::vector<float> hr(NX * NY), ro(NX * NY);
  for (int i = 0; i < NX * NY; i++) hr[i] = sinf(0.05f * (i % NY)) * cosf(0.03f * (i / NY));
  float* dr; cufftComplex* dc;
  CK(cudaMalloc(&dr, sizeof(float) * NX * NY));
  CK(cudaMalloc(&dc, sizeof(cufftComplex) * NX * (NY / 2 + 1)));
  CK(cudaMemcpy(dr, hr.data(), sizeof(float) * NX * NY, cudaMemcpyHostToDevice));
  cufftHandle pf, pb;
  CF(cufftPlan2d(&pf, NX, NY, CUFFT_R2C));
  CF(cufftPlan2d(&pb, NX, NY, CUFFT_C2R));
  CF(cufftExecR2C(pf, dr, dc));
  CF(cufftExecC2R(pb, dc, dr));
  CK(cudaMemcpy(ro.data(), dr, sizeof(float) * NX * NY, cudaMemcpyDeviceToHost));
  double r2 = 0;
  for (int i = 0; i < NX * NY; i++) r2 = fmax(r2, fabs(ro[i] / (NX * NY) - hr[i]));
  cudx_info("roundtrip_2d_r2c max_abs_diff=%g", r2);
  if (!(r2 < 1e-4)) CUDX_FAIL("cuFFT 2-D R2C/C2R round trip max_abs_diff=%g", r2);
  CF(cufftDestroy(pf)); CF(cufftDestroy(pb));
  cudaFree(dr); cudaFree(dc);
  cudx_result("PASS", "cuFFT %d: C2C %dx%d vs CPU DFT max_abs_diff=%g, 1-D round trip %g, 2-D R2C/C2R %dx%d round trip %g", ver, N, B, md, rt, NX, NY, r2);
  return 0;
}
