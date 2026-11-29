// t_graphs.cu - CUDX-05: CUDA graphs (stream capture + explicit kernel-node graph), instantiate, replay, update-free launch loop.
// Purpose: capture memcpy+3 kernels+memcpy into a graph, replay it 200 times, verify the data; build a second graph with cudaGraphAddKernelNode.
// Why: llama.cpp and PyTorch use graphs for decode; a driver without graph support would show up here first.
// Build: nvcc -arch=sm_72 -O2 t_graphs.cu -o t_graphs
#include "cudx.h"

__global__ void addk(float* x, int n, float v) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) x[i] += v;
}

int main() {
  cudx_init("graphs");
  const int N = 1 << 20, ITERS = 200;
  float *h, *d;
  CK(cudaMallocHost(&h, N * sizeof(float)));
  CK(cudaMalloc(&d, N * sizeof(float)));
  cudaStream_t s;
  CK(cudaStreamCreateWithFlags(&s, cudaStreamNonBlocking));

  // 1. stream capture
  cudaGraph_t g;
  cudaGraphExec_t ge;
  CK(cudaStreamBeginCapture(s, cudaStreamCaptureModeGlobal));
  CK(cudaMemcpyAsync(d, h, N * sizeof(float), cudaMemcpyHostToDevice, s));
  addk<<<(N + 255) / 256, 256, 0, s>>>(d, N, 1.0f);
  addk<<<(N + 255) / 256, 256, 0, s>>>(d, N, 2.0f);
  addk<<<(N + 255) / 256, 256, 0, s>>>(d, N, 3.0f);
  CK(cudaMemcpyAsync(h, d, N * sizeof(float), cudaMemcpyDeviceToHost, s));
  CK(cudaStreamEndCapture(s, &g));
  size_t nodes = 0;
  CK(cudaGraphGetNodes(g, nullptr, &nodes));
  CK(cudaGraphInstantiate(&ge, g, 0));
  cudx_info("captured graph nodes=%zu", nodes);
  for (int i = 0; i < N; i++) h[i] = (float)(i & 1023);
  double t0 = cudx_now_s();
  for (int it = 0; it < ITERS; it++) CK(cudaGraphLaunch(ge, s));
  CK(cudaStreamSynchronize(s));
  double tg = cudx_now_s() - t0;
  for (int i = 0; i < N; i += 1009) {
    float want = (float)(i & 1023) + 6.0f * ITERS;  // every replay adds 6 to the value the previous replay copied back
    if (h[i] != want) CUDX_FAIL("captured graph replay x%d: h[%d]=%g expected %g", ITERS, i, h[i], want);
  }
  cudx_info("captured_graph replays=%d total_ms=%.2f per_launch_us=%.1f", ITERS, tg * 1e3, tg * 1e6 / ITERS);

  // the same work as plain stream launches, for the timing comparison
  t0 = cudx_now_s();
  for (int it = 0; it < ITERS; it++) {
    CK(cudaMemcpyAsync(d, h, N * sizeof(float), cudaMemcpyHostToDevice, s));
    addk<<<(N + 255) / 256, 256, 0, s>>>(d, N, 1.0f);
    addk<<<(N + 255) / 256, 256, 0, s>>>(d, N, 2.0f);
    addk<<<(N + 255) / 256, 256, 0, s>>>(d, N, 3.0f);
    CK(cudaMemcpyAsync(h, d, N * sizeof(float), cudaMemcpyDeviceToHost, s));
  }
  CK(cudaStreamSynchronize(s));
  cudx_info("plain_stream same_work total_ms=%.2f per_iter_us=%.1f", (cudx_now_s() - t0) * 1e3, (cudx_now_s() - t0) * 1e6 / ITERS);
  CK(cudaGraphExecDestroy(ge));
  CK(cudaGraphDestroy(g));

  // 2. explicit graph with a kernel node
  cudaGraph_t g2;
  CK(cudaGraphCreate(&g2, 0));
  cudaKernelNodeParams kp = {};
  int n = N;
  float v = 5.0f;
  void* args[] = {&d, &n, &v};
  kp.func = (void*)addk;
  kp.gridDim = dim3((N + 255) / 256);
  kp.blockDim = dim3(256);
  kp.sharedMemBytes = 0;
  kp.kernelParams = args;
  kp.extra = nullptr;
  cudaGraphNode_t kn;
  CK(cudaGraphAddKernelNode(&kn, g2, nullptr, 0, &kp));
  cudaGraphExec_t ge2;
  CK(cudaGraphInstantiate(&ge2, g2, 0));
  CK(cudaMemset(d, 0, N * sizeof(float)));
  for (int it = 0; it < 10; it++) CK(cudaGraphLaunch(ge2, s));
  CK(cudaStreamSynchronize(s));
  CK(cudaMemcpy(h, d, N * sizeof(float), cudaMemcpyDeviceToHost));
  for (int i = 0; i < N; i += 1009)
    if (h[i] != 50.0f) CUDX_FAIL("explicit kernel-node graph: h[%d]=%g expected 50", i, h[i]);
  CK(cudaGraphExecDestroy(ge2));
  CK(cudaGraphDestroy(g2));
  cudaStreamDestroy(s); cudaFreeHost(h); cudaFree(d);
  cudx_result("PASS", "stream-capture graph (%zu nodes) replayed x%d, explicit kernel-node graph x10, data verified", nodes, ITERS);
  return 0;
}
