// t_cudnn_ext.cu - CUDX-29: cuDNN beyond convolution - softmax, activations, pooling and inference batch normalisation.
// Purpose: prove the cuDNN halves that deep-learning stacks actually call (attention softmax, activation layers, pooling,
//   inference batchnorm) against arithmetic computed on the host. SKIP when cuDNN is absent from the selected toolkit.
// Why: CUDX-26 only covers convolution; "cuDNN works" needs the layer set, not one kernel.
// Usage: t_cudnn_ext.cu (no arguments)
// Build: nvcc -arch=sm_72 -O2 -std=c++14 data/t_cudnn_ext.cu -o t_cudnn_ext -lcudnn
#include "cudx.h"
#include <cudnn.h>
#include <cmath>
#include <vector>
#define CD(x) do { cudnnStatus_t s_ = (x); if (s_ != CUDNN_STATUS_SUCCESS) CUDX_FAIL("%s -> cuDNN %d (%s)", #x, (int)s_, cudnnGetErrorString(s_)); } while (0)

static float* to_dev(const std::vector<float>& v) {
  float* p = nullptr;
  CK(cudaMalloc(&p, v.size() * sizeof(float)));
  CK(cudaMemcpy(p, v.data(), v.size() * sizeof(float), cudaMemcpyHostToDevice));
  return p;
}
static std::vector<float> from_dev(const float* p, size_t n) {
  std::vector<float> v(n);
  CK(cudaMemcpy(v.data(), p, n * sizeof(float), cudaMemcpyDeviceToHost));
  return v;
}
static void expect(const char* what, const std::vector<float>& got, const std::vector<float>& want, float tol) {
  for (size_t i = 0; i < want.size(); ++i)
    if (!(std::fabs(got[i] - want[i]) <= tol)) CUDX_FAIL("%s: element %zu = %.9g expected %.9g", what, i, got[i], want[i]);
}

int main() {
  cudx_init("cudnn_ext");
  cudnnHandle_t h;
  CD(cudnnCreate(&h));
  cudx_info("cuDNN %zu", cudnnGetVersion());

  cudnnTensorDescriptor_t x, y, p1;
  CD(cudnnCreateTensorDescriptor(&x));
  CD(cudnnCreateTensorDescriptor(&y));
  CD(cudnnCreateTensorDescriptor(&p1));

  // ---- softmax over the channel dimension: C=2, H=W=2 ---------------------------------------------------------------
  const int C = 2, HW = 4;
  CD(cudnnSetTensor4dDescriptor(x, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, C, 2, 2));
  CD(cudnnSetTensor4dDescriptor(y, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, C, 2, 2));
  std::vector<float> in_s = {0.5f, 1.0f, -0.5f, 2.0f, 1.5f, 0.0f, 0.5f, -1.0f};
  float* dx = to_dev(in_s);
  float* dy = nullptr;
  CK(cudaMalloc(&dy, in_s.size() * sizeof(float)));
  const float one = 1.0f, zero = 0.0f;
  CD(cudnnSoftmaxForward(h, CUDNN_SOFTMAX_ACCURATE, CUDNN_SOFTMAX_MODE_CHANNEL, &one, x, dx, &zero, y, dy));
  std::vector<float> want_s(in_s.size());
  for (int i = 0; i < HW; ++i) {
    const float a = std::exp(in_s[i]), b = std::exp(in_s[HW + i]);
    want_s[i] = a / (a + b);
    want_s[HW + i] = b / (a + b);
  }
  expect("softmax", from_dev(dy, in_s.size()), want_s, 1e-6f);
  cudx_info("softmax channel mode ok");

  // ---- activations ---------------------------------------------------------------------------------------------------
  cudnnActivationDescriptor_t act;
  CD(cudnnCreateActivationDescriptor(&act));
  const float act_in[] = {-2.0f, -0.5f, 0.0f, 0.25f, 1.0f, 3.0f, -1.5f, 0.75f};
  std::vector<float> v_act(act_in, act_in + 8);
  CD(cudnnSetTensor4dDescriptor(x, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 2, 2, 2));
  CD(cudnnSetTensor4dDescriptor(y, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 2, 2, 2));
  float* dax = to_dev(v_act);
  float* day = nullptr;
  CK(cudaMalloc(&day, 8 * sizeof(float)));
  struct { cudnnActivationMode_t m; const char* n; float (*f)(float); } modes[] = {
      {CUDNN_ACTIVATION_RELU, "relu", [](float v) { return v > 0 ? v : 0.0f; }},
      {CUDNN_ACTIVATION_SIGMOID, "sigmoid", [](float v) { return 1.0f / (1.0f + std::exp(-v)); }},
      {CUDNN_ACTIVATION_TANH, "tanh", [](float v) { return std::tanh(v); }},
  };
  for (auto& md : modes) {
    CD(cudnnSetActivationDescriptor(act, md.m, CUDNN_NOT_PROPAGATE_NAN, 0.0));
    CD(cudnnActivationForward(h, act, &one, x, dax, &zero, y, day));
    std::vector<float> want(8);
    for (int i = 0; i < 8; ++i) want[i] = md.f(v_act[i]);
    expect(md.n, from_dev(day, 8), want, 1e-6f);
    cudx_info("activation %s ok", md.n);
  }

  // ---- pooling: 4x4 -> 2x2, window 2, stride 2 ------------------------------------------------------------------------
  cudnnPoolingDescriptor_t pool;
  CD(cudnnCreatePoolingDescriptor(&pool));
  CD(cudnnSetTensor4dDescriptor(x, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 4, 4));
  CD(cudnnSetTensor4dDescriptor(y, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 2, 2));
  std::vector<float> v_pool(16);
  for (int i = 0; i < 16; ++i) v_pool[i] = float(i);
  float* dpx = to_dev(v_pool);
  float* dpy = nullptr;
  CK(cudaMalloc(&dpy, 4 * sizeof(float)));
  struct { cudnnPoolingMode_t m; const char* n; float want[4]; } pm[] = {
      {CUDNN_POOLING_AVERAGE_COUNT_EXCLUDE_PADDING, "avg", {2.5f, 4.5f, 10.5f, 12.5f}},
      {CUDNN_POOLING_MAX, "max", {5.0f, 7.0f, 13.0f, 15.0f}},
  };
  for (auto& p : pm) {
    CD(cudnnSetPooling2dDescriptor(pool, p.m, CUDNN_NOT_PROPAGATE_NAN, 2, 2, 0, 0, 2, 2));
    CD(cudnnPoolingForward(h, pool, &one, x, dpx, &zero, y, dpy));
    expect(p.n, from_dev(dpy, 4), std::vector<float>(p.want, p.want + 4), 1e-6f);
    cudx_info("pooling %s ok", p.n);
  }

  // ---- inference batch normalisation: per-channel scale/bias/mean/variance --------------------------------------------
  const int BN = 2;
  CD(cudnnSetTensor4dDescriptor(x, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, BN, 2, 2));
  CD(cudnnSetTensor4dDescriptor(y, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, BN, 2, 2));
  CD(cudnnSetTensor4dDescriptor(p1, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, BN, 1, 1));
  std::vector<float> v_bn = {0.0f, 10.0f, 1.0f, 2.0f, 3.0f, 4.0f, 5.0f, 6.0f};
  const float scale_v[2] = {2.0f, 0.5f}, bias_v[2] = {0.5f, -1.0f}, mean_v[2] = {1.0f, 3.0f}, var_v[2] = {4.0f, 9.0f};
  float *dbx = to_dev(v_bn), *dby = nullptr;
  CK(cudaMalloc(&dby, 8 * sizeof(float)));
  float *dsc = to_dev(std::vector<float>(scale_v, scale_v + 2)), *dbi = to_dev(std::vector<float>(bias_v, bias_v + 2));
  float *dme = to_dev(std::vector<float>(mean_v, mean_v + 2)), *dva = to_dev(std::vector<float>(var_v, var_v + 2));
  const double eps = 1e-5;
  CD(cudnnBatchNormalizationForwardInference(h, CUDNN_BATCHNORM_SPATIAL, &one, &zero, x, dbx, y, dby, p1, dsc, dbi, dme, dva, eps));
  std::vector<float> want_bn(8);
  for (int i = 0; i < 8; ++i) {
    const int c = i / HW;
    want_bn[i] = scale_v[c] * (v_bn[i] - mean_v[c]) / std::sqrt(var_v[c] + (float)eps) + bias_v[c];
  }
  expect("batchnorm", from_dev(dby, 8), want_bn, 1e-5f);
  cudx_info("inference batchnorm ok");

  // ---- grouped (depthwise) convolution: C=4 groups=4, 3x3 filters, 1x1 spatial -----------------------------
  {
    cudnnTensorDescriptor_t gx, gy;
    cudnnFilterDescriptor_t gw;
    cudnnConvolutionDescriptor_t gc;
    CD(cudnnCreateTensorDescriptor(&gx));
    CD(cudnnCreateTensorDescriptor(&gy));
    CD(cudnnCreateFilterDescriptor(&gw));
    CD(cudnnCreateConvolutionDescriptor(&gc));
    CD(cudnnSetTensor4dDescriptor(gx, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 4, 1, 1));
    CD(cudnnSetTensor4dDescriptor(gy, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 4, 1, 1));
    CD(cudnnSetFilter4dDescriptor(gw, CUDNN_DATA_FLOAT, CUDNN_TENSOR_NCHW, 4, 1, 3, 3));
    CD(cudnnSetConvolution2dDescriptor(gc, 1, 1, 1, 1, 1, 1, CUDNN_CROSS_CORRELATION, CUDNN_DATA_FLOAT));
    CD(cudnnSetConvolutionGroupCount(gc, 4));
    float gx_h[4] = {1.0f, 2.0f, 3.0f, 4.0f};
    float gw_h[4 * 3 * 3];
    for (int i = 0; i < 36; ++i) gw_h[i] = float(i % 5) - 2.0f;  // deterministic per-channel weights
    float gout_h[4];
    float *gdx = to_dev(std::vector<float>(gx_h, gx_h + 4)), *gdw = to_dev(std::vector<float>(gw_h, gw_h + 36));
    float* gdy = nullptr;
    CK(cudaMalloc(&gdy, 4 * sizeof(float)));
    size_t gws = 0;
    const auto galgo = CUDNN_CONVOLUTION_FWD_ALGO_IMPLICIT_PRECOMP_GEMM;
    CD(cudnnGetConvolutionForwardWorkspaceSize(h, gx, gw, gc, gy, galgo, &gws));
    void* gworkspace = nullptr;
    if (gws) CK(cudaMalloc(&gworkspace, gws));
    CD(cudnnConvolutionForward(h, &one, gx, gdx, gw, gdw, gc, galgo, gworkspace, gws, &zero, gy, gdy));
    CK(cudaMemcpy(gout_h, gdy, sizeof gout_h, cudaMemcpyDeviceToHost));
    // reference: with padding 1 and a 1x1 input, the output is the weight at the kernel centre for each channel
    for (int c = 0; c < 4; ++c) {
      float want = gx_h[c] * gw_h[c * 9 + 4];
      if (std::fabs(gout_h[c] - want) > 1e-5f)
        CUDX_FAIL("depthwise conv channel %d = %g, expected %g", c, gout_h[c], want);
    }
    if (gworkspace) CK(cudaFree(gworkspace));
    CK(cudaFree(gdx)); CK(cudaFree(gdw)); CK(cudaFree(gdy));
    CD(cudnnDestroyConvolutionDescriptor(gc)); CD(cudnnDestroyFilterDescriptor(gw));
    CD(cudnnDestroyTensorDescriptor(gy)); CD(cudnnDestroyTensorDescriptor(gx));
    cudx_info("grouped/depthwise convolution ok");
  }

  // ---- dilated convolution (dilation 2, 3x3, 5x5 input -> 1x1 output) --------------------------------------
  {
    cudnnTensorDescriptor_t ddx, ddy;
    cudnnFilterDescriptor_t ddw;
    cudnnConvolutionDescriptor_t ddc;
    CD(cudnnCreateTensorDescriptor(&ddx));
    CD(cudnnCreateTensorDescriptor(&ddy));
    CD(cudnnCreateFilterDescriptor(&ddw));
    CD(cudnnCreateConvolutionDescriptor(&ddc));
    CD(cudnnSetTensor4dDescriptor(ddx, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 5, 5));
    CD(cudnnSetTensor4dDescriptor(ddy, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 1, 1));
    CD(cudnnSetFilter4dDescriptor(ddw, CUDNN_DATA_FLOAT, CUDNN_TENSOR_NCHW, 1, 1, 3, 3));
    CD(cudnnSetConvolution2dDescriptor(ddc, 0, 0, 1, 1, 2, 2, CUDNN_CROSS_CORRELATION, CUDNN_DATA_FLOAT));
    std::vector<float> din(25), dfilter(9);
    for (int i = 0; i < 25; ++i) din[i] = float(i + 1);
    for (int i = 0; i < 9; ++i) dfilter[i] = 1.0f;
    float dout = 0;
    float* ddxd = to_dev(din);
    float* ddwd = to_dev(dfilter);
    float* ddyd = nullptr;
    CK(cudaMalloc(&ddyd, sizeof(float)));
    size_t dws = 0;
    const auto dalgo = CUDNN_CONVOLUTION_FWD_ALGO_IMPLICIT_GEMM;
    CD(cudnnGetConvolutionForwardWorkspaceSize(h, ddx, ddw, ddc, ddy, dalgo, &dws));
    void* dworkspace = nullptr;
    if (dws) CK(cudaMalloc(&dworkspace, dws));
    CD(cudnnConvolutionForward(h, &one, ddx, ddxd, ddw, ddwd, ddc, dalgo, dworkspace, dws, &zero, ddy, ddyd));
    CK(cudaMemcpy(&dout, ddyd, sizeof(float), cudaMemcpyDeviceToHost));
    // the sampled positions with stride 1 and dilation 2 from (0,0) are (0,0),(0,2),(0,4),(2,0)... = 1+3+5+11+13+15+21+23+25
    const float dwant = 1 + 3 + 5 + 11 + 13 + 15 + 21 + 23 + 25;
    if (std::fabs(dout - dwant) > 1e-5f) CUDX_FAIL("dilated conv = %g, expected %g", dout, dwant);
    if (dworkspace) CK(cudaFree(dworkspace));
    CK(cudaFree(ddxd)); CK(cudaFree(ddwd)); CK(cudaFree(ddyd));
    CD(cudnnDestroyConvolutionDescriptor(ddc)); CD(cudnnDestroyFilterDescriptor(ddw));
    CD(cudnnDestroyTensorDescriptor(ddy)); CD(cudnnDestroyTensorDescriptor(ddx));
    cudx_info("dilated convolution ok");
  }

  // ---- small-kernel 2-D convolution: 2x2 all-ones filter over a 4x4 ramp -> 3x3 output -------------------
  {
    cudnnTensorDescriptor_t tx, ty;
    cudnnFilterDescriptor_t tw;
    cudnnConvolutionDescriptor_t tc;
    CD(cudnnCreateTensorDescriptor(&tx));
    CD(cudnnCreateTensorDescriptor(&ty));
    CD(cudnnCreateFilterDescriptor(&tw));
    CD(cudnnCreateConvolutionDescriptor(&tc));
    CD(cudnnSetTensor4dDescriptor(tx, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 4, 4));
    CD(cudnnSetFilter4dDescriptor(tw, CUDNN_DATA_FLOAT, CUDNN_TENSOR_NCHW, 1, 1, 2, 2));
    CD(cudnnSetConvolution2dDescriptor(tc, 0, 0, 1, 1, 1, 1, CUDNN_CROSS_CORRELATION, CUDNN_DATA_FLOAT));
    CD(cudnnSetTensor4dDescriptor(ty, CUDNN_TENSOR_NCHW, CUDNN_DATA_FLOAT, 1, 1, 3, 3));
    std::vector<float> tin(16), tfilter(4, 1.0f);
    for (int i = 0; i < 16; ++i) tin[i] = float(i);
    float tout[9];
    float* tdx = to_dev(tin);
    float* tdw = to_dev(tfilter);
    float* tdy = nullptr;
    CK(cudaMalloc(&tdy, sizeof tout));
    size_t tws = 0;
    const auto talgo = CUDNN_CONVOLUTION_FWD_ALGO_IMPLICIT_GEMM;
    CD(cudnnGetConvolutionForwardWorkspaceSize(h, tx, tw, tc, ty, talgo, &tws));
    void* tworkspace = nullptr;
    if (tws) CK(cudaMalloc(&tworkspace, tws));
    CD(cudnnConvolutionForward(h, &one, tx, tdx, tw, tdw, tc, talgo, tworkspace, tws, &zero, ty, tdy));
    CK(cudaMemcpy(tout, tdy, sizeof tout, cudaMemcpyDeviceToHost));
    for (int y = 0; y < 3; ++y)
      for (int x = 0; x < 3; ++x) {
        const float want = tin[y * 4 + x] + tin[y * 4 + x + 1] + tin[(y + 1) * 4 + x] + tin[(y + 1) * 4 + x + 1];
        if (std::fabs(tout[y * 3 + x] - want) > 1e-5f)
          CUDX_FAIL("2x2 avg-by-ones conv (%d,%d) = %g, expected %g", x, y, tout[y * 3 + x], want);
      }
    if (tworkspace) CK(cudaFree(tworkspace));
    CK(cudaFree(tdx)); CK(cudaFree(tdw)); CK(cudaFree(tdy));
    CD(cudnnDestroyConvolutionDescriptor(tc)); CD(cudnnDestroyFilterDescriptor(tw));
    CD(cudnnDestroyTensorDescriptor(ty)); CD(cudnnDestroyTensorDescriptor(tx));
    cudx_info("small-kernel convolution on a 4x4 map ok");
  }

  CK(cudaFree(dx)); CK(cudaFree(dy)); CK(cudaFree(dax)); CK(cudaFree(day)); CK(cudaFree(dpx)); CK(cudaFree(dpy));
  CK(cudaFree(dbx)); CK(cudaFree(dby)); CK(cudaFree(dsc)); CK(cudaFree(dbi)); CK(cudaFree(dme)); CK(cudaFree(dva));
  CD(cudnnDestroyPoolingDescriptor(pool)); CD(cudnnDestroyActivationDescriptor(act));
  CD(cudnnDestroyTensorDescriptor(p1)); CD(cudnnDestroyTensorDescriptor(y)); CD(cudnnDestroyTensorDescriptor(x));
  CD(cudnnDestroy(h));
  cudx_result("PASS", "cuDNN %zu softmax/relu/sigmoid/tanh/avg+max pooling/inference batchnorm/grouped+dilated+small conv match the CPU reference", cudnnGetVersion());
  return 0;
}
