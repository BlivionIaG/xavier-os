// t_curand.cu - CUDX-10: cuRAND 10.3.3: host-API generators (XORWOW, MRG32k3a, Philox) and the device API; statistics must match the distribution.
// Purpose: 16 Mi uniform and normal samples per generator: mean/variance within 5 sigma of theory; device-API curand_init/curand_uniform kernel.
// Build: nvcc -arch=sm_72 -O2 t_curand.cu -o t_curand -lcurand
#include "cudx.h"
#include <curand.h>
#include <curand_kernel.h>
#include <cmath>
#include <vector>

#define CR(x) do { curandStatus_t r_ = (x); if (r_ != CURAND_STATUS_SUCCESS) CUDX_FAIL("%s -> curandStatus %d at line %d", #x, (int)r_, __LINE__); } while (0)

__global__ void devgen(float* out, int n, unsigned long long seed) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i >= n) return;
  curandState st;
  curand_init(seed, i, 0, &st);
  out[i] = curand_uniform(&st);
}

static void stats(const std::vector<float>& v, double* mean, double* var) {
  double s = 0, s2 = 0;
  for (float x : v) { s += x; s2 += (double)x * x; }
  *mean = s / v.size();
  *var = s2 / v.size() - *mean * *mean;
}

int main() {
  cudx_init("curand");
  int ver = 0;
  curandGetVersion(&ver);
  cudx_info("curand_version=%d", ver);
  const size_t n = (size_t)1 << 24;
  float* d;
  CK(cudaMalloc(&d, n * sizeof(float)));
  std::vector<float> h(n);
  struct { curandRngType_t t; const char* name; } gens[] = {{CURAND_RNG_PSEUDO_XORWOW, "XORWOW"}, {CURAND_RNG_PSEUDO_MRG32K3A, "MRG32K3A"}, {CURAND_RNG_PSEUDO_PHILOX4_32_10, "PHILOX4_32_10"}};
  const double sd_mean = sqrt(1.0 / 12.0 / n), sd_nmean = 1.0 / sqrt((double)n);
  for (auto& g : gens) {
    curandGenerator_t gen;
    CR(curandCreateGenerator(&gen, g.t));
    CR(curandSetPseudoRandomGeneratorSeed(gen, 1234ULL));
    CR(curandGenerateUniform(gen, d, n));
    CK(cudaMemcpy(h.data(), d, n * sizeof(float), cudaMemcpyDeviceToHost));
    double m, v;
    stats(h, &m, &v);
    cudx_info("%s uniform mean=%.6f var=%.6f (want 0.5 / 0.083333)", g.name, m, v);
    if (fabs(m - 0.5) > 5 * sd_mean || fabs(v - 1.0 / 12.0) > 0.001) CUDX_FAIL("%s uniform mean=%.6f var=%.6f outside tolerance", g.name, m, v);
    CR(curandGenerateNormal(gen, d, n, 0.0f, 1.0f));
    CK(cudaMemcpy(h.data(), d, n * sizeof(float), cudaMemcpyDeviceToHost));
    stats(h, &m, &v);
    cudx_info("%s normal mean=%.6f var=%.6f (want 0 / 1)", g.name, m, v);
    if (fabs(m) > 5 * sd_nmean || fabs(v - 1.0) > 0.005) CUDX_FAIL("%s normal mean=%.6f var=%.6f outside tolerance", g.name, m, v);
    CR(curandDestroyGenerator(gen));
  }
  const int dn = 1 << 20;
  devgen<<<dn / 256, 256>>>(d, dn, 42ULL);
  CK(cudaGetLastError());
  CK(cudaMemcpy(h.data(), d, dn * sizeof(float), cudaMemcpyDeviceToHost));
  double m = 0;
  for (int i = 0; i < dn; i++) { if (!(h[i] > 0.0f && h[i] <= 1.0f)) CUDX_FAIL("device API sample %d = %g outside (0,1]", i, h[i]); m += h[i]; }
  m /= dn;
  cudx_info("device_api uniform mean=%.6f", m);
  if (fabs(m - 0.5) > 0.005) CUDX_FAIL("device API mean %.6f", m);
  cudaFree(d);
  cudx_result("PASS", "cuRAND %d: XORWOW/MRG32K3A/PHILOX uniform+normal on %zu samples within 5 sigma, device API OK", ver, n);
  return 0;
}
