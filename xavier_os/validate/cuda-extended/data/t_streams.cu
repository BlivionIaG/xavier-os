// t_streams.cu - CUDX-03 (and the load generator of CUDX-18 multi-process / CUDX-21 session): streams, events, pinned async copies.
// Purpose: 4 non-blocking streams (one high priority), pinned H2D -> 16 chained kernels -> D2H, event timing, cross-stream cudaStreamWaitEvent
//   dependency, stream-ordered allocation when supported, cudaStreamQuery/cudaEventQuery; every result verified on the host.
// Usage: t_streams [--seconds S]   (default: one pass; with --seconds repeat verified passes for S seconds and report the count)
// Build: nvcc -arch=sm_72 -O2 t_streams.cu -o t_streams
#include "cudx.h"
#include <vector>

__global__ void axpb(float* x, int n, float a, float b) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) x[i] = a * x[i] + b;
}

int main(int argc, char** argv) {
  cudx_init("streams");
  const double secs = cudx_arg(argc, argv, "--seconds", 0);
  const int NS = 4, N = 1 << 21;  // 8 MiB per stream
  int lo = 0, hi = 0;
  CK(cudaDeviceGetStreamPriorityRange(&lo, &hi));
  cudx_info("priority_range least=%d greatest=%d", lo, hi);
  cudaStream_t st[NS];
  cudaEvent_t ev0[NS], ev1[NS], dep;
  float *h[NS], *d[NS];
  for (int s = 0; s < NS; s++) {
    CK(cudaStreamCreateWithPriority(&st[s], cudaStreamNonBlocking, s == 0 ? hi : lo));
    CK(cudaEventCreate(&ev0[s]));
    CK(cudaEventCreate(&ev1[s]));
    CK(cudaMallocHost(&h[s], N * sizeof(float)));
    CK(cudaMalloc(&d[s], N * sizeof(float)));
  }
  CK(cudaEventCreateWithFlags(&dep, cudaEventDisableTiming));
  int pools = 0;
  CK(cudaDeviceGetAttribute(&pools, cudaDevAttrMemoryPoolsSupported, 0));
  if (pools) {
    const int count = 4096;
    float* pooled = nullptr;
    CK(cudaMallocAsync(&pooled, count * sizeof(float), st[0]));
    CK(cudaMemsetAsync(pooled, 0, count * sizeof(float), st[0]));
    axpb<<<(count + 255) / 256, 256, 0, st[0]>>>(pooled, count, 1.0f, 1.0f);
    CK(cudaGetLastError());
    CK(cudaMemcpyAsync(h[0], pooled, count * sizeof(float), cudaMemcpyDeviceToHost, st[0]));
    CK(cudaFreeAsync(pooled, st[0]));
    CK(cudaStreamSynchronize(st[0]));
    for (int i = 0; i < count; ++i)
      if (h[0][i] != 1.0f) CUDX_FAIL("stream-ordered allocation: element %d = %g expected 1", i, h[0][i]);
    cudx_info("stream-ordered allocation and free ok");
  } else {
    cudx_info("stream-ordered allocation not applicable (memoryPoolsSupported=0)");
  }
  const int dependent_count = 4096;
  CK(cudaMemsetAsync(d[0], 0, dependent_count * sizeof(float), st[0]));
  axpb<<<(dependent_count + 255) / 256, 256, 0, st[0]>>>(d[0], dependent_count, 1.0f, 3.0f);
  CK(cudaGetLastError());
  CK(cudaEventRecord(dep, st[0]));
  CK(cudaStreamWaitEvent(st[1], dep, 0));
  CK(cudaMemcpyAsync(h[1], d[0], dependent_count * sizeof(float), cudaMemcpyDeviceToHost, st[1]));
  CK(cudaStreamSynchronize(st[1]));
  for (int i = 0; i < dependent_count; ++i)
    if (h[1][i] != 3.0f) CUDX_FAIL("cross-stream dependency: element %d = %g expected 3", i, h[1][i]);
  cudx_info("cross-stream producer/consumer dependency ok");
  double t0 = cudx_now_s();
  long passes = 0;
  float tot_ms = 0;
  do {
    for (int s = 0; s < NS; s++) {
      for (int i = 0; i < N; i++) h[s][i] = (float)(i % 1000) + s;
      CK(cudaEventRecord(ev0[s], st[s]));
      CK(cudaMemcpyAsync(d[s], h[s], N * sizeof(float), cudaMemcpyHostToDevice, st[s]));
      if (s == 1) {  // stream 1 waits for stream 0's copy and kernels
        CK(cudaStreamWaitEvent(st[1], dep, 0));
      }
      for (int k = 0; k < 16; k++) axpb<<<(N + 255) / 256, 256, 0, st[s]>>>(d[s], N, 1.0f, 1.0f);
      CK(cudaGetLastError());
      CK(cudaMemcpyAsync(h[s], d[s], N * sizeof(float), cudaMemcpyDeviceToHost, st[s]));
      CK(cudaEventRecord(ev1[s], st[s]));
      if (s == 0) CK(cudaEventRecord(dep, st[0]));
    }
    cudaError_t q = cudaStreamQuery(st[0]);  // may be cudaSuccess or cudaErrorNotReady, never anything else
    if (q != cudaSuccess && q != cudaErrorNotReady) CUDX_FAIL("cudaStreamQuery -> %d (%s)", (int)q, cudaGetErrorString(q));
    CK(cudaDeviceSynchronize());
    if (cudaEventQuery(ev1[NS - 1]) != cudaSuccess) CUDX_FAIL("event not complete after cudaDeviceSynchronize");
    for (int s = 0; s < NS; s++) {
      float ms = 0;
      CK(cudaEventElapsedTime(&ms, ev0[s], ev1[s]));
      if (!(ms > 0)) CUDX_FAIL("stream %d event elapsed %.3f ms (expected > 0)", s, ms);
      tot_ms += ms;
      for (int i = 0; i < N; i += 997) {
        float want = (float)(i % 1000) + s + 16.0f;
        if (h[s][i] != want) CUDX_FAIL("stream %d element %d = %g, expected %g (pass %ld)", s, i, h[s][i], want, passes);
      }
    }
    passes++;
  } while (cudx_now_s() - t0 < secs);
  cudx_info("passes=%ld total_event_ms=%.2f wall_s=%.2f", passes, tot_ms, cudx_now_s() - t0);
  for (int s = 0; s < NS; s++) { cudaFreeHost(h[s]); cudaFree(d[s]); cudaStreamDestroy(st[s]); }
  cudx_result("PASS", "%d streams (1 high priority), %ld verified passes, stream-wait event, event timing > 0", NS, passes);
  return 0;
}
