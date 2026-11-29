// t_props.cu - CUDX-02: device properties and CUDA capability attributes (a deviceQuery that prints one parseable line per fact).
// Purpose: record what the running boot entry's driver reports: compute capability, SM count, memory, versions, feature attributes.
// Why: sm_72 on a shared-memory iGPU has attributes (integrated, managed memory, pageable access) that decide what the other tests can do.
// Build: nvcc -arch=sm_72 -O2 t_props.cu -o t_props     Output: `DEVICE ...` line (parsed by run.sh), INFO lines, final RESULT line.
#include "cudx.h"

int main() {
  cudx_init("props");
  int drv = 0, rt = 0;
  CK(cudaDriverGetVersion(&drv));
  CK(cudaRuntimeGetVersion(&rt));
  cudaDeviceProp p;
  CK(cudaGetDeviceProperties(&p, 0));
  size_t fr = 0, tot = 0;
  CK(cudaMemGetInfo(&fr, &tot));
  printf("DEVICE name=\"%s\" sm=%d.%d sms=%d driver=%d runtime=%d integrated=%d\n", p.name, p.major, p.minor, p.multiProcessorCount, drv, rt, p.integrated);
  auto at = [&](cudaDeviceAttr a) { int v = -1; cudaError_t e = cudaDeviceGetAttribute(&v, a, 0); return e == cudaSuccess ? v : -1000 - (int)e; };
  cudx_info("memory total_mib=%zu free_mib=%zu", tot >> 20, fr >> 20);
  cudx_info("limits warp=%d max_threads_block=%d regs_block=%d smem_block=%zu smem_sm=%zu l2_kib=%d max_threads_sm=%d", p.warpSize, p.maxThreadsPerBlock, p.regsPerBlock, p.sharedMemPerBlock,
            p.sharedMemPerMultiprocessor, p.l2CacheSize >> 10, p.maxThreadsPerMultiProcessor);
  cudx_info("clocks sm_khz=%d mem_khz=%d bus_bits=%d", at(cudaDevAttrClockRate), at(cudaDevAttrMemoryClockRate), at(cudaDevAttrGlobalMemoryBusWidth));
  cudx_info("attr unified_addressing=%d managed_memory=%d concurrent_managed_access=%d pageable_memory_access=%d direct_managed_from_host=%d can_map_host=%d", p.unifiedAddressing,
            at(cudaDevAttrManagedMemory), at(cudaDevAttrConcurrentManagedAccess), at(cudaDevAttrPageableMemoryAccess), at(cudaDevAttrDirectManagedMemAccessFromHost), p.canMapHostMemory);
  cudx_info("attr concurrent_kernels=%d async_engines=%d cooperative_launch=%d compute_mode=%d ecc=%d memory_pools=%d stream_priorities=%d host_native_atomics=%d", p.concurrentKernels, p.asyncEngineCount,
            at(cudaDevAttrCooperativeLaunch), at(cudaDevAttrComputeMode), p.ECCEnabled, at(cudaDevAttrMemoryPoolsSupported), p.streamPrioritiesSupported, at(cudaDevAttrHostNativeAtomicSupported));
  if (p.major != 7 || p.minor != 2) cudx_result("WARN", "compute capability %d.%d is not 7.2", p.major, p.minor);
  else cudx_result("PASS", "sm_%d%d %d SMs driver=%d runtime=%d", p.major, p.minor, p.multiProcessorCount, drv, rt);
  return 0;
}
