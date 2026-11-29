// t_managed.cu - CUDX-04: unified (managed) memory and zero-copy host memory on the shared-DRAM iGPU.
// Purpose: cudaMallocManaged round trips CPU->GPU->CPU, the return codes of cudaMemPrefetchAsync / cudaMemAdvise (recorded, not assumed),
//   concurrent CPU access when supported, mapped pinned memory, and registered host memory when supported.
// Why: the Tegra driver does not implement all of the discrete-GPU managed-memory API; the suite records what each boot entry really does.
//   Verdict: FAIL when a data round trip is wrong or a call that must work fails; WARN when only the prefetch/advise hints are unsupported.
// Build: nvcc -arch=sm_72 -O2 t_managed.cu -o t_managed
#include "cudx.h"
#include <cstdlib>

__global__ void inc(unsigned* p, size_t n) {
  size_t i = (size_t)blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) p[i] += 1;
}
__global__ void readmapped(const unsigned* p, unsigned long long* sum, size_t n) {
  size_t i = (size_t)blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) atomicAdd(sum, (unsigned long long)p[i]);
}

int main() {
  cudx_init("managed");
  int dev = 0, mm = 0, cma = 0, pma = 0, dm = 0;
  CK(cudaDeviceGetAttribute(&mm, cudaDevAttrManagedMemory, dev));
  CK(cudaDeviceGetAttribute(&cma, cudaDevAttrConcurrentManagedAccess, dev));
  CK(cudaDeviceGetAttribute(&pma, cudaDevAttrPageableMemoryAccess, dev));
  CK(cudaDeviceGetAttribute(&dm, cudaDevAttrDirectManagedMemAccessFromHost, dev));
  cudx_info("attr managed_memory=%d concurrent_managed_access=%d pageable_memory_access=%d direct_managed_from_host=%d", mm, cma, pma, dm);
  if (!mm) CUDX_SKIP("device reports managedMemory=0");

  const size_t n = (size_t)64 << 18;  // 64 Mi bytes of unsigned (16 Mi elements)
  const size_t bytes = n * sizeof(unsigned);
  unsigned* m = nullptr;
  CK(cudaMallocManaged(&m, bytes));
  for (size_t i = 0; i < n; i++) m[i] = (unsigned)i;  // CPU first touch
  double t0 = cudx_now_s();
  inc<<<(unsigned)((n + 255) / 256), 256>>>(m, n);
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  cudx_info("gpu_kernel_after_cpu_touch_ms=%.2f", (cudx_now_s() - t0) * 1e3);
  for (size_t i = 0; i < n; i += 4093)
    if (m[i] != (unsigned)i + 1) CUDX_FAIL("managed CPU->GPU->CPU: element %zu = %u, expected %u", i, m[i], (unsigned)i + 1);
  cudx_info("roundtrip1 ok bytes=%zu", bytes);

  // Tegra's documented stream-attachment prefetch hints are a different API from cudaMemPrefetchAsync.
  const size_t an = 4096;
  unsigned* attached = nullptr;
  cudaStream_t stream;
  CK(cudaStreamCreate(&stream));
  CK(cudaMallocManaged(&attached, an * sizeof(*attached), cudaMemAttachHost));
  for (size_t i = 0; i < an; ++i) attached[i] = (unsigned)i;
  CK(cudaStreamAttachMemAsync(stream, attached, 0, cudaMemAttachGlobal));
  inc<<<(unsigned)((an + 255) / 256), 256, 0, stream>>>(attached, an);
  CK(cudaGetLastError());
  CK(cudaStreamAttachMemAsync(stream, attached, 0, cudaMemAttachHost));
  CK(cudaStreamSynchronize(stream));
  for (size_t i = 0; i < an; ++i)
    if (attached[i] != (unsigned)i + 1) CUDX_FAIL("stream attachment: element %zu = %u, expected %u", i, attached[i], (unsigned)i + 1);
  CK(cudaFree(attached));
  CK(cudaStreamDestroy(stream));
  cudx_info("stream-attachment prefetch hints and data round trip ok");

  // hints: record the error codes (a non-zero code is a WARN, the data path must still work afterwards)
  int hint_bad = 0;
  cudaError_t e;
#if CUDART_VERSION >= 13000
  cudaMemLocation loc_gpu = {};
  loc_gpu.type = cudaMemLocationTypeDevice;
  loc_gpu.id = dev;
  cudaMemLocation loc_cpu = {};
  loc_cpu.type = cudaMemLocationTypeHost;
  loc_cpu.id = 0;
  e = cudaMemPrefetchAsync(m, bytes, loc_gpu, 0, 0); cudx_info("prefetch_to_gpu err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess);
  cudaGetLastError();
  e = cudaDeviceSynchronize();                      if (e != cudaSuccess) CUDX_FAIL("sync after prefetch: %d (%s)", (int)e, cudaGetErrorString(e));
  e = cudaMemPrefetchAsync(m, bytes, loc_cpu, 0, 0); cudx_info("prefetch_to_cpu err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess);
  cudaGetLastError();
  CK(cudaDeviceSynchronize());
  e = cudaMemAdvise(m, bytes, cudaMemAdviseSetReadMostly, loc_gpu);        cudx_info("advise_read_mostly err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess); cudaGetLastError();
  e = cudaMemAdvise(m, bytes, cudaMemAdviseUnsetReadMostly, loc_gpu);      cudaGetLastError();
  e = cudaMemAdvise(m, bytes, cudaMemAdviseSetPreferredLocation, loc_gpu); cudx_info("advise_preferred_location err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess); cudaGetLastError();
  e = cudaMemAdvise(m, bytes, cudaMemAdviseSetAccessedBy, loc_cpu);        cudx_info("advise_accessed_by err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess); cudaGetLastError();
#else
  e = cudaMemPrefetchAsync(m, bytes, dev, 0);       cudx_info("prefetch_to_gpu err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess);
  cudaGetLastError();
  e = cudaDeviceSynchronize();                      if (e != cudaSuccess) CUDX_FAIL("sync after prefetch: %d (%s)", (int)e, cudaGetErrorString(e));
  e = cudaMemPrefetchAsync(m, bytes, cudaCpuDeviceId, 0); cudx_info("prefetch_to_cpu err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess);
  cudaGetLastError();
  CK(cudaDeviceSynchronize());
  e = cudaMemAdvise(m, bytes, cudaMemAdviseSetReadMostly, dev);        cudx_info("advise_read_mostly err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess); cudaGetLastError();
  e = cudaMemAdvise(m, bytes, cudaMemAdviseUnsetReadMostly, dev);      cudaGetLastError();
  e = cudaMemAdvise(m, bytes, cudaMemAdviseSetPreferredLocation, dev); cudx_info("advise_preferred_location err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess); cudaGetLastError();
  e = cudaMemAdvise(m, bytes, cudaMemAdviseSetAccessedBy, cudaCpuDeviceId); cudx_info("advise_accessed_by err=%d (%s)", (int)e, cudaGetErrorString(e)); hint_bad += (e != cudaSuccess); cudaGetLastError();
#endif

  inc<<<(unsigned)((n + 255) / 256), 256>>>(m, n);  // after the hints: the data path must be unaffected
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  for (size_t i = 0; i < n; i += 4093)
    if (m[i] != (unsigned)i + 2) CUDX_FAIL("managed after hints: element %zu = %u, expected %u", i, m[i], (unsigned)i + 2);
  cudx_info("roundtrip2 ok (after prefetch/advise hints, hint errors=%d)", hint_bad);

  // concurrent CPU access while the GPU kernel runs: legal only with concurrentManagedAccess
  if (cma) {
    unsigned* c = nullptr;
    CK(cudaMallocManaged(&c, bytes));
    for (size_t i = 0; i < n; i++) c[i] = 0;
    for (int k = 0; k < 20; k++) inc<<<(unsigned)((n + 255) / 256), 256>>>(c, n);
    volatile unsigned x = c[0];  // CPU touch while kernels are queued/running
    (void)x;
    CK(cudaDeviceSynchronize());
    if (c[n - 1] != 20u) CUDX_FAIL("concurrent managed access: c[n-1]=%u expected 20", c[n - 1]);
    cudx_info("concurrent_cpu_access ok");
    cudaFree(c);
  } else {
    cudx_info("concurrent_cpu_access not applicable (concurrentManagedAccess=0: CPU must not touch managed memory while a kernel runs)");
  }

  // zero-copy: mapped pinned host memory read directly by a kernel
  unsigned *hp = nullptr, *dp = nullptr;
  unsigned long long* dsum = nullptr;
  const size_t zn = (size_t)1 << 22;
  CK(cudaHostAlloc((void**)&hp, zn * sizeof(unsigned), cudaHostAllocMapped));
  for (size_t i = 0; i < zn; i++) hp[i] = 3;
  CK(cudaHostGetDevicePointer((void**)&dp, hp, 0));
  CK(cudaMallocManaged(&dsum, sizeof(*dsum)));
  *dsum = 0;
  readmapped<<<(unsigned)((zn + 255) / 256), 256>>>(dp, dsum, zn);
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  if (*dsum != 3ull * zn) CUDX_FAIL("zero-copy sum %llu expected %llu", *dsum, 3ull * zn);
  cudx_info("zero_copy ok sum=%llu", *dsum);

  // Xavier is I/O coherent: register ordinary host memory and verify GPU writes are visible.
  int can_register = 0;
  CK(cudaDeviceGetAttribute(&can_register, cudaDevAttrHostRegisterSupported, dev));
  if (can_register) {
    const size_t rn = 4096, rbytes = rn * sizeof(unsigned);
    void* allocation = nullptr;
    if (posix_memalign(&allocation, 4096, rbytes) != 0) CUDX_FAIL("host register allocation failed");
    unsigned* registered = static_cast<unsigned*>(allocation);
    for (size_t i = 0; i < rn; ++i) registered[i] = (unsigned)i;
    CK(cudaHostRegister(registered, rbytes, cudaHostRegisterMapped));
    unsigned* mapped = nullptr;
    CK(cudaHostGetDevicePointer((void**)&mapped, registered, 0));
    inc<<<(unsigned)((rn + 255) / 256), 256>>>(mapped, rn);
    CK(cudaGetLastError());
    CK(cudaDeviceSynchronize());
    for (size_t i = 0; i < rn; ++i)
      if (registered[i] != (unsigned)i + 1) CUDX_FAIL("registered host memory: element %zu = %u, expected %u", i, registered[i], (unsigned)i + 1);
    CK(cudaHostUnregister(registered));
    free(allocation);
    cudx_info("host_register GPU write and CPU readback ok");
  } else {
    cudx_info("host_register not applicable (hostRegisterSupported=0)");
  }
  cudaFreeHost(hp);
  cudaFree(dsum);
  cudaFree(m);
  if (hint_bad) cudx_result("WARN", "data paths PASS (CPU<->GPU managed round trips, zero-copy); %d prefetch/advise hint call(s) returned an error (see INFO lines)", hint_bad);
  else cudx_result("PASS", "managed round trips, prefetch+advise hints, zero-copy all PASS (concurrentManagedAccess=%d pageableMemoryAccess=%d)", cma, pma);
  return 0;
}
