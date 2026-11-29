// t_memstress.cu - CUDX-19: GPU memory stress on the 32 GB shared DRAM: allocate GiB-sized cudaMalloc chunks up to --gib, fill each with a
//   pattern kernel, verify every chunk with a checksum kernel, free, and compare MemAvailable before/after.
// Purpose: show that ~16-20 GiB of device allocations work on the unified-memory iGPU without an oops, an OOM kill or a wrong pattern.
// Safety: the process reads /proc/meminfo after every chunk and stops allocating (exit via WARN, never a crash) before RAM use would pass
//   --ram-stop-pct (default 85 % of MemTotal). run.sh additionally watches it from outside and kills it at stop+5 %.
// Usage: t_memstress [--gib 16] [--chunk-mib 512] [--ram-stop-pct 85]
// Build: nvcc -arch=sm_72 -O2 t_memstress.cu -o t_memstress
#include "cudx.h"
#include <vector>

static long meminfo_kib(const char* key) {
  FILE* f = fopen("/proc/meminfo", "r");
  if (!f) return -1;
  char line[256]; long v = -1;
  size_t kl = strlen(key);
  while (fgets(line, sizeof line, f)) if (!strncmp(line, key, kl)) { sscanf(line + kl, " %ld", &v); break; }
  fclose(f);
  return v;
}

__global__ void fill(unsigned long long* p, size_t n, unsigned long long seed) {
  size_t i = (size_t)blockIdx.x * blockDim.x + threadIdx.x;
  size_t stride = (size_t)gridDim.x * blockDim.x;
  for (; i < n; i += stride) p[i] = seed * 0x9E3779B97F4A7C15ull + i;
}
__global__ void check(const unsigned long long* p, size_t n, unsigned long long seed, unsigned long long* bad) {
  size_t i = (size_t)blockIdx.x * blockDim.x + threadIdx.x;
  size_t stride = (size_t)gridDim.x * blockDim.x;
  for (; i < n; i += stride) if (p[i] != seed * 0x9E3779B97F4A7C15ull + i) atomicAdd(bad, 1ull);
}

int main(int argc, char** argv) {
  cudx_init("memstress");
  const double gib = cudx_arg(argc, argv, "--gib", 16);
  const size_t chunk = (size_t)cudx_arg(argc, argv, "--chunk-mib", 512) << 20;
  const double stop_pct = cudx_arg(argc, argv, "--ram-stop-pct", 85);
  const long total_kib = meminfo_kib("MemTotal:");
  const long avail0 = meminfo_kib("MemAvailable:");
  const long cma0 = meminfo_kib("CmaFree:");
  size_t want = (size_t)(gib * (1ull << 30));
  cudx_info("target_gib=%.1f chunk_mib=%zu ram_stop_pct=%.0f memtotal_mib=%ld memavailable_mib=%ld", gib, chunk >> 20, stop_pct, total_kib >> 10, avail0 >> 10);
  unsigned long long* bad;
  CK(cudaMallocManaged(&bad, sizeof(*bad)));
  *bad = 0;
  std::vector<unsigned long long*> bufs;
  size_t got = 0;
  bool guard = false;
  double t0 = cudx_now_s();
  while (got < want) {
    long av = meminfo_kib("MemAvailable:");
    double used_after_pct = 100.0 * ((double)(total_kib - av) * 1024.0 + (double)chunk) / ((double)total_kib * 1024.0);
    if (used_after_pct > stop_pct) { guard = true; cudx_info("guard: next %zu MiB chunk would take RAM use to %.1f %% > %.0f %% (at %zu MiB allocated)", chunk >> 20, used_after_pct, stop_pct, got >> 20); break; }
    unsigned long long* p = nullptr;
    cudaError_t e = cudaMalloc(&p, chunk);
    if (e != cudaSuccess) { cudaGetLastError(); CUDX_FAIL("cudaMalloc of chunk %zu (%zu MiB already allocated) -> cudaError %d (%s)", bufs.size(), got >> 20, (int)e, cudaGetErrorString(e)); }
    unsigned long long seed = bufs.size() + 1;
    fill<<<256, 256>>>(p, chunk / 8, seed);
    CK(cudaGetLastError());
    CK(cudaDeviceSynchronize());
    bufs.push_back(p);
    got += chunk;
  }
  double t_alloc = cudx_now_s() - t0;
  long avail_peak = meminfo_kib("MemAvailable:");
  long cma_peak = meminfo_kib("CmaFree:");
  cudx_info("allocated_gib=%.2f in %.2f s; memavailable_mib at peak=%ld (used %.1f %% of RAM)", got / 1073741824.0, t_alloc, avail_peak >> 10, 100.0 * (total_kib - avail_peak) / total_kib);
  size_t fr = 0, tot = 0; CK(cudaMemGetInfo(&fr, &tot));
  cudx_info("cudaMemGetInfo free_mib=%zu total_mib=%zu", fr >> 20, tot >> 20);
  t0 = cudx_now_s();
  for (size_t i = 0; i < bufs.size(); i++) { check<<<256, 256>>>(bufs[i], chunk / 8, i + 1, bad); CK(cudaGetLastError()); }
  CK(cudaDeviceSynchronize());
  cudx_info("verify_pass_s=%.2f mismatches=%llu", cudx_now_s() - t0, *bad);
  if (*bad) CUDX_FAIL("memory pattern mismatches: %llu of %zu words after allocating %.2f GiB", *bad, got / 8, got / 1073741824.0);
  for (auto p : bufs) CK(cudaFree(p));
  CK(cudaDeviceSynchronize());
  long avail1 = meminfo_kib("MemAvailable:");
  long cma1 = meminfo_kib("CmaFree:");
  cudx_info("cma_free_kb start=%ld at_peak=%ld after_free=%ld (a drop that is not returned is judged by run.sh CUDX-25)", cma0, cma_peak, cma1);
  cudx_info("after_free memavailable_mib=%ld (before %ld; nvmap keeps a page pool, a gap is not a leak by itself)", avail1 >> 10, avail0 >> 10);
  cudaFree(bad);
  if (guard) cudx_result("WARN", "allocated and verified %.2f GiB (target %.1f), then the %.0f %% RAM guard stopped it; no mismatch", got / 1073741824.0, gib, stop_pct);
  else cudx_result("PASS", "allocated, filled and verified %.2f GiB in %zu MiB chunks (peak RAM use %.1f %%), freed", got / 1073741824.0, chunk >> 20, 100.0 * (total_kib - avail_peak) / total_kib);
  return 0;
}
