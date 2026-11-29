// t_driver.cu - CUDX-30: the CUDA driver API surface that frameworks and NCCL use directly, without the runtime API.
// Purpose: primary-context lifecycle (retain/release/push/pop across threads), pitched allocation and 2-D copies with the
//   driver calls, cuMemsetD32Async, stream write/wait value32 ordering (batch mem ops), default memory-pool async
//   allocation with an attribute round trip, event timing, and cuGetProcAddress symbol resolution.
// Why: a port that only exercises cuda*() is incomplete - PyTorch, NCCL and cuFile-class libraries call cu*() and manage
//   the primary context themselves; a mismatch there breaks them while the runtime API keeps working.
// Usage: t_driver.cu (no arguments)
// Build: nvcc -arch=sm_72 -O2 -std=c++14 data/t_driver.cu -o t_driver -L$CUDA_HOME/lib64/stubs -lcuda
#include "cudx.h"
#include <cuda.h>
#include <thread>

#define DK(x) do { CUresult r_ = (x); if (r_ != CUDA_SUCCESS) { const char* s_ = "?"; const char* n_ = "?"; cuGetErrorString(r_, &s_); cuGetErrorName(r_, &n_); CUDX_FAIL("%s -> CUDA driver %d (%s: %s) at line %d", #x, (int)r_, n_, s_, __LINE__); } } while (0)

int main() {
  cudx_init("driver");
  int drv = 0;
  DK(cuDriverGetVersion(&drv));
  cudx_info("driver API version %d", drv);
  CUdevice dev;
  DK(cuDeviceGet(&dev, 0));
  char name[64];
  DK(cuDeviceGetName(name, sizeof name, dev));
  int attr = 0;
  DK(cuDeviceGetAttribute(&attr, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR, dev));
  const int cc_major = attr;
  DK(cuDeviceGetAttribute(&attr, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR, dev));
  cudx_info("device %s, cc %d.%d", name, cc_major, attr);

  // ---- primary context: retain twice, use it, release both ----------------------------------------------
  CUcontext ctx = nullptr;
  DK(cuDevicePrimaryCtxRetain(&ctx, dev));
  CUcontext ctx2 = nullptr;
  DK(cuDevicePrimaryCtxRetain(&ctx2, dev));
  if (ctx != ctx2) CUDX_FAIL("two primary-context retains returned different handles");
  DK(cuCtxSetCurrent(ctx));
  CUcontext cur = nullptr;
  DK(cuCtxGetCurrent(&cur));
  if (cur != ctx) CUDX_FAIL("cuCtxGetCurrent does not report the retained primary context");
  unsigned int flags = 0;
  int active = 0;
  DK(cuDevicePrimaryCtxGetState(dev, &flags, &active));
  cudx_info("primary context flags=0x%x active=%d", flags, active);

  // ---- pitched allocation + driver 2-D copy round trip ---------------------------------------------------
  const int W = 64, H = 32;
  CUdeviceptr dpitch = 0;
  size_t pitch = 0;
  DK(cuMemAllocPitch(&dpitch, &pitch, W * sizeof(float), H, 4));
  float host[64 * 32], back[64 * 32];
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) host[y * W + x] = 3.0f + x + 13.0f * y;
  CUDA_MEMCPY2D c2d;
  memset(&c2d, 0, sizeof c2d);
  c2d.srcMemoryType = CU_MEMORYTYPE_HOST;
  c2d.srcHost = host;
  c2d.srcPitch = W * sizeof(float);
  c2d.dstMemoryType = CU_MEMORYTYPE_DEVICE;
  c2d.dstDevice = dpitch;
  c2d.dstPitch = pitch;
  c2d.WidthInBytes = W * sizeof(float);
  c2d.Height = H;
  DK(cuMemcpy2D(&c2d));
  c2d.srcMemoryType = CU_MEMORYTYPE_DEVICE;
  c2d.srcDevice = dpitch;
  c2d.srcPitch = pitch;
  c2d.dstMemoryType = CU_MEMORYTYPE_HOST;
  c2d.dstHost = back;
  c2d.dstPitch = W * sizeof(float);
  DK(cuMemcpy2D(&c2d));
  for (int i = 0; i < W * H; ++i)
    if (back[i] != host[i]) CUDX_FAIL("driver 2-D copy differs at %d: %g vs %g", i, back[i], host[i]);
  cudx_info("cuMemAllocPitch + cuMemcpy2D round trip ok (pitch %zu B)", pitch);

  // ---- stream, memsetD32, event timing ------------------------------------------------------------------
  CUstream st = nullptr;
  DK(cuStreamCreate(&st, CU_STREAM_NON_BLOCKING));
  CUdeviceptr d32 = 0;
  DK(cuMemAlloc(&d32, 1 << 20));
  DK(cuMemsetD32Async(d32, 0x3f800000u, (1 << 20) / 4, st));  // 1.0f everywhere
  CUevent e0, e1;
  DK(cuEventCreate(&e0, CU_EVENT_DEFAULT));
  DK(cuEventCreate(&e1, CU_EVENT_DEFAULT));
  DK(cuEventRecord(e0, st));
  DK(cuMemcpyDtoDAsync(dpitch, d32, W * sizeof(float), st));
  DK(cuEventRecord(e1, st));
  DK(cuStreamSynchronize(st));
  float timing = 0;
  DK(cuEventElapsedTime(&timing, e0, e1));
  if (!(timing >= 0)) CUDX_FAIL("cuEventElapsedTime returned %g", timing);
  float first = 0;
  DK(cuMemcpyDtoH(&first, d32, sizeof(float)));
  if (first != 1.0f) CUDX_FAIL("cuMemsetD32Async wrote %g, expected 1.0", first);
  cudx_info("cuMemsetD32Async ok, event delta %.3f ms", timing);

  // ---- batch mem ops: stream waits for a value written by the same stream -------------------------------
  CUdeviceptr flag = 0;
  DK(cuMemAlloc(&flag, 4));
  DK(cuMemsetD32Async(flag, 0, 1, st));
  DK(cuStreamWriteValue32(st, flag, 7, 0));
  DK(cuStreamWaitValue32(st, flag, 7, CU_STREAM_WAIT_VALUE_EQ));
  DK(cuStreamWriteValue32(st, d32, 0x40000000u, 0));  // 2.0f, only reached when the wait passed
  DK(cuStreamSynchronize(st));
  float second = 0;
  DK(cuMemcpyDtoH(&second, d32, sizeof(float)));
  if (second != 2.0f) CUDX_FAIL("stream write/wait value32 did not order the writes (got %g)", second);
  cudx_info("cuStreamWriteValue32/cuStreamWaitValue32 ordering ok");

  // ---- default memory pool ----------------------------------------------------------------------------
  CUmemPoolProps props;
  memset(&props, 0, sizeof props);
  props.allocType = CU_MEM_ALLOCATION_TYPE_PINNED;
  props.location.type = CU_MEM_LOCATION_TYPE_DEVICE;
  props.location.id = 0;
  CUmemoryPool pool = nullptr;
  DK(cuMemPoolCreate(&pool, &props));
  CUdeviceptr pooled = 0;
  DK(cuMemAllocFromPoolAsync(&pooled, 1 << 16, pool, st));
  DK(cuMemsetD8Async(pooled, 0x5a, 1 << 16, st));
  DK(cuStreamSynchronize(st));
  unsigned char probe[4] = {0};
  DK(cuMemcpyDtoH(probe, pooled, 4));
  if (probe[0] != 0x5a) CUDX_FAIL("pool allocation content 0x%02x, expected 0x5a", probe[0]);
  size_t used = 0;
  DK(cuMemPoolGetAttribute(pool, CU_MEMPOOL_ATTR_USED_MEM_CURRENT, &used));
  DK(cuMemFreeAsync(pooled, st));
  DK(cuStreamSynchronize(st));
  DK(cuMemPoolDestroy(pool));
  cudx_info("explicit memory pool alloc/free ok (used %zu B at peak)", used);

  // ---- context push/pop across threads -----------------------------------------------------------------
  int ok_threads = 0;
  std::thread t([&]() {
    CUcontext c = nullptr;
    if (cuCtxGetCurrent(&c) != CUDA_SUCCESS || c != nullptr) return;  // no current context in a fresh thread
    if (cuDevicePrimaryCtxRetain(&c, dev) != CUDA_SUCCESS) return;
    if (cuCtxPushCurrent(c) != CUDA_SUCCESS) return;
    CUdeviceptr p = 0;
    if (cuMemAlloc(&p, 4096) == CUDA_SUCCESS) {
      if (cuMemsetD8(p, 1, 4096) == CUDA_SUCCESS) ok_threads = 1;
      cuMemFree(p);
    }
    CUcontext popped = nullptr;
    cuCtxPopCurrent(&popped);
    cuDevicePrimaryCtxRelease(dev);
  });
  t.join();
  if (!ok_threads) CUDX_FAIL("a second thread could not retain/push the primary context and allocate");
  cudx_info("primary context retained and pushed from a second thread ok");

  // ---- cuGetProcAddress (CUDA 12 versioned symbol lookup) ------------------------------------------------
  void* sym = nullptr;
  CUdriverProcAddressQueryResult qr = CU_GET_PROC_ADDRESS_SUCCESS;
  DK(cuGetProcAddress("cuMemAlloc", &sym, 12000, CU_GET_PROC_ADDRESS_DEFAULT, &qr));
  if (!sym) CUDX_FAIL("cuGetProcAddress did not resolve cuMemAlloc");
  cudx_info("cuGetProcAddress resolved cuMemAlloc (query result %d)", (int)qr);

  DK(cuMemFree(flag));
  DK(cuMemFree(d32));
  DK(cuMemFree(dpitch));
  DK(cuEventDestroy(e1));
  DK(cuEventDestroy(e0));
  DK(cuStreamDestroy(st));
  DK(cuCtxSetCurrent(nullptr));
  DK(cuDevicePrimaryCtxRelease(dev));
  DK(cuDevicePrimaryCtxRelease(dev));
  cudx_result("PASS", "driver API: primary context x2, 2-D pitch copy, memsetD32, mem-op ordering, pool, cross-thread push, cuGetProcAddress");
  return 0;
}
