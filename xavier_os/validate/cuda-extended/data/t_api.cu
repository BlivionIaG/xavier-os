// t_api.cu - CUDX-28: the CUDA runtime API surface that real frameworks use but the older checks do not touch.
// Purpose: 2-D pitched copies, cudaMemsetAsync, a texture object read by a kernel, cudaGraphExecUpdate (kernel parameter
//   changed inside an instantiated graph), multi-threaded context use, and a cudaDeviceReset + re-init cycle. Every result is
//   verified on the host against arithmetic computed here; an unsupported feature is that feature's FAIL, never a silent skip.
// Why: PyTorch/TensorFlow-class stacks rely on these; a port that only proves memcpy+GEMV is not "CUDA support".
// Usage: t_api.cu (no arguments)
// Build: nvcc -arch=sm_72 -O2 -std=c++14 data/t_api.cu -o t_api
#include "cudx.h"
#include <cmath>
#include <thread>
#include <vector>

__global__ void fill2d(float* p, size_t stride, int w, int h, float base) {
  int x = blockIdx.x * blockDim.x + threadIdx.x;
  int y = blockIdx.y * blockDim.y + threadIdx.y;
  if (x < w && y < h) p[(size_t)y * stride + x] = base + x + 10.0f * y;
}

__global__ void add1(float* p, int n, float a) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) p[i] += a;
}

__global__ void texread(cudaTextureObject_t t, float* out, int w, int h) {
  int x = blockIdx.x * blockDim.x + threadIdx.x;
  int y = blockIdx.y * blockDim.y + threadIdx.y;
  if (x < w && y < h) out[y * w + x] = tex2D<float>(t, x + 0.5f, y + 0.5f);
}

__global__ void axpb(float* x, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) x[i] = 2.0f * x[i] + 1.0f;
}

static const int W = 64, H = 32;

int main() {
  cudx_init("api");

  // ---- 1. pitched 2-D copy round trip -------------------------------------------------------------------------------------
  float* dpitched = nullptr;
  size_t pitch = 0;
  CK(cudaMallocPitch((void**)&dpitched, &pitch, W * sizeof(float), H));
  std::vector<float> host(size_t(W) * H), back(size_t(W) * H);
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) host[size_t(y) * W + x] = 100.0f + x + 11.0f * y;
  CK(cudaMemcpy2D(dpitched, pitch, host.data(), W * sizeof(float), W * sizeof(float), H, cudaMemcpyHostToDevice));
  CK(cudaMemcpy2D( back.data(), W * sizeof(float), dpitched, pitch, W * sizeof(float), H, cudaMemcpyDeviceToHost));
  for (size_t i = 0; i < host.size(); ++i)
    if (back[i] != host[i]) CUDX_FAIL("2-D pitched copy differs at %zu: %g vs %g", i, back[i], host[i]);
  cudx_info("cudaMemcpy2D round trip ok, pitch=%zu B", pitch);

  // ---- 2. memset then kernel adds ------------------------------------------------------------------------------------
  const int N = 1 << 20;
  float* d1 = nullptr;
  CK(cudaMalloc(&d1, N * sizeof(float)));
  CK(cudaMemsetAsync(d1, 0, N * sizeof(float), 0));
  add1<<<(N + 255) / 256, 256>>>(d1, N, 5.0f);
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  std::vector<float> chk(1024);
  CK(cudaMemcpy(chk.data(), d1, chk.size() * sizeof(float), cudaMemcpyDeviceToHost));
  for (float v : chk)
    if (v != 5.0f) CUDX_FAIL("memset+add: %g expected 5", v);
  cudx_info("cudaMemsetAsync + kernel ok");

  // ---- 3. texture object on pitched memory ---------------------------------------------------------------------------
  CK(cudaMemset(dpitched, 0, pitch * H));
  fill2d<<<dim3((W + 31) / 32, 1), dim3(32, 32)>>>(dpitched, pitch / sizeof(float), W, H, 7.0f);
  CK(cudaGetLastError());
  cudaResourceDesc rd;
  memset(&rd, 0, sizeof rd);
  rd.resType = cudaResourceTypePitch2D;
  rd.res.pitch2D.devPtr = dpitched;
  rd.res.pitch2D.desc = cudaCreateChannelDesc<float>();
  rd.res.pitch2D.width = W;
  rd.res.pitch2D.height = H;
  rd.res.pitch2D.pitchInBytes = pitch;
  cudaTextureDesc td;
  memset(&td, 0, sizeof td);
  td.addressMode[0] = td.addressMode[1] = cudaAddressModeClamp;
  td.filterMode = cudaFilterModePoint;
  td.readMode = cudaReadModeElementType;
  td.normalizedCoords = 0;
  cudaTextureObject_t tex = 0;
  CK(cudaCreateTextureObject(&tex, &rd, &td, nullptr));
  float* dtex = nullptr;
  CK(cudaMalloc(&dtex, W * H * sizeof(float)));
  texread<<<dim3((W + 31) / 32, (H + 7) / 8), dim3(32, 8)>>>(tex, dtex, W, H);
  CK(cudaGetLastError());
  CK(cudaMemcpy(back.data(), dtex, W * H * sizeof(float), cudaMemcpyDeviceToHost));
  for (int y = 0; y < H; ++y)
    for (int x = 0; x < W; ++x) {
      const float want = 7.0f + x + 10.0f * y;
      if (back[size_t(y) * W + x] != want) CUDX_FAIL("texture read (%d,%d) = %g expected %g", x, y, back[size_t(y) * W + x], want);
    }
  CK(cudaDestroyTextureObject(tex));
  cudx_info("texture object read via tex2D ok");

  // ---- 4. cudaGraphExecUpdate: change a kernel parameter of an instantiated graph -------------------------------------
  cudaStream_t s;
  CK(cudaStreamCreate(&s));
  cudaGraph_t g = nullptr;
  cudaGraphExec_t exec = nullptr;
  CK(cudaStreamBeginCapture(s, cudaStreamCaptureModeThreadLocal));
  fill2d<<<dim3((W + 31) / 32, 1), dim3(32, 32), 0, s>>>(dpitched, pitch / sizeof(float), W, H, 3.0f);
  CK(cudaStreamEndCapture(s, &g));
  CK(cudaGraphInstantiate(&exec, g, nullptr, nullptr, 0));
  CK(cudaGraphLaunch(exec, s));
  CK(cudaStreamSynchronize(s));
  CK(cudaMemcpy2D(back.data(), W * sizeof(float), dpitched, pitch, W * sizeof(float), H, cudaMemcpyDeviceToHost));
  if (back[0] != 3.0f || back[W + 1] != 14.0f) CUDX_FAIL("graph first launch: %g/%g expected 3/14", back[0], back[W + 1]);
  cudaGraph_t g2 = nullptr;
  CK(cudaStreamBeginCapture(s, cudaStreamCaptureModeThreadLocal));
  fill2d<<<dim3((W + 31) / 32, 1), dim3(32, 32), 0, s>>>(dpitched, pitch / sizeof(float), W, H, 40.0f);
  CK(cudaStreamEndCapture(s, &g2));
  cudaGraphExecUpdateResultInfo ui;
  memset(&ui, 0, sizeof ui);
  CK(cudaGraphExecUpdate(exec, g2, &ui));
  if (ui.errorNode != nullptr || ui.result != cudaGraphExecUpdateSuccess)
    CUDX_FAIL("cudaGraphExecUpdate result=%d", (int)ui.result);
  CK(cudaGraphLaunch(exec, s));
  CK(cudaStreamSynchronize(s));
  CK(cudaMemcpy2D(back.data(), W * sizeof(float), dpitched, pitch, W * sizeof(float), H, cudaMemcpyDeviceToHost));
  if (back[0] != 40.0f || back[W + 1] != 51.0f) CUDX_FAIL("graph after ExecUpdate: %g/%g expected 40/51", back[0], back[W + 1]);
  CK(cudaGraphExecDestroy(exec));
  CK(cudaGraphDestroy(g));
  CK(cudaGraphDestroy(g2));
  CK(cudaStreamDestroy(s));
  cudx_info("cudaGraphExecUpdate changed the kernel parameter and re-ran ok");

  // ---- 5. four host threads sharing the device, each with its own stream and allocation -------------------------------
  const int NT = 4, ITER = 25, TN = 1 << 16;
  std::vector<std::thread> th;
  std::vector<int> terr(NT, -1);
  for (int t = 0; t < NT; ++t)
    th.emplace_back([&, t]() {
      if (cudaSetDevice(0) != cudaSuccess) return;
      cudaStream_t ts;
      if (cudaStreamCreate(&ts) != cudaSuccess) return;
      float* d = nullptr;
      if (cudaMalloc(&d, TN * sizeof(float)) != cudaSuccess) { cudaStreamDestroy(ts); return; }
      float* h = nullptr;
      if (cudaMallocHost(&h, TN * sizeof(float)) != cudaSuccess) { cudaFree(d); cudaStreamDestroy(ts); return; }
      int good = 0;
      for (int i = 0; i < ITER; ++i) {
        cudaMemsetAsync(d, 0, TN * sizeof(float), ts);
        axpb<<<(TN + 255) / 256, 256, 0, ts>>>(d, TN);
        cudaMemcpyAsync(h, d, TN * sizeof(float), cudaMemcpyDeviceToHost, ts);
        if (cudaStreamSynchronize(ts) != cudaSuccess) break;
        bool ok = true;
        for (int k = 0; k < TN && ok; k += 4096) ok = (h[k] == 1.0f);
        if (!ok) break;
        good++;
      }
      cudaFreeHost(h);
      cudaFree(d);
      cudaStreamDestroy(ts);
      terr[t] = good;
    });
  for (auto& x : th) x.join();
  for (int t = 0; t < NT; ++t)
    if (terr[t] != ITER) CUDX_FAIL("thread %d completed %d of %d verified passes", t, terr[t], ITER);
  cudx_info("%d threads x %d verified passes each", NT, ITER);

  // ---- 6. cudaDeviceReset and re-initialisation (PyTorch and servers rely on it) --------------------------------------
  CK(cudaFree(d1));
  CK(cudaFree(dtex));
  CK(cudaFree(dpitched));
  CK(cudaDeviceReset());
  CK(cudaSetDevice(0));
  float* d2 = nullptr;
  CK(cudaMalloc(&d2, 4096));
  CK(cudaMemset(d2, 0, 4096));
  CK(cudaFree(d2));
  int devs = 0;
  CK(cudaGetDeviceCount(&devs));
  cudx_info("cudaDeviceReset + re-init ok (devices=%d)", devs);

  cudx_result("PASS", "2-D copy, memset, texture, GraphExecUpdate, 4 threads, device reset all verified");
  return 0;
}
