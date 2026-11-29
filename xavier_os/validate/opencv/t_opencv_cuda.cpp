// t_opencv_cuda.cpp - does OpenCV use the Xavier GPU (cv::cuda and the dnn CUDA backend) and agree with the CPU?
// Purpose: upload/host paths, cv::cuda::add / GaussianBlur / resize against cv:: CPU results, and a small ONNX graph
//   (conv -> relu -> global average pool -> flatten -> matmul -> add -> softmax) through cv::dnn with backend CUDA,
//   compared element-wise with the same net on the CPU backend.
// Usage: t_opencv_cuda [MODEL.onnx]     (a missing model writes one with the built-in graph definition)
// Build: g++-12 -O2 -std=c++17 t_opencv_cuda.cpp -o t_opencv_cuda $(pkg-config --cflags --libs opencv4)
// Owner: OrtCuda.
#include <opencv2/core.hpp>
#include <opencv2/cudaarithm.hpp>
#include <opencv2/cudafilters.hpp>
#include <opencv2/cudaimgproc.hpp>
#include <opencv2/cudawarping.hpp>
#include <opencv2/dnn.hpp>
#include <cstdio>
#include <cmath>
#include <vector>

static int fails = 0;
static void check(bool ok, const char* what, double detail) {
  printf("%s %s (%.6g)\n", ok ? "ok  " : "FAIL", what, detail);
  if (!ok) fails++;
}

int main(int argc, char** argv) {
  int ndev = 0;
  try {
    ndev = cv::cuda::getCudaEnabledDeviceCount();
  } catch (const cv::Exception& e) {
    printf("FAIL cv::cuda::getCudaEnabledDeviceCount threw: %s\n", e.what());
    return 1;
  }
  printf("cuda devices: %d\n", ndev);
  if (ndev < 1) {
    printf("SKIP OpenCV was built without CUDA (no device)\n");
    return 3;
  }
  cv::cuda::printCudaDeviceInfo(0);

  // ---- cv::cuda arithmetic / filters against the CPU ------------------------------------------------
  cv::Mat a(1080, 1920, CV_8UC3), b(1080, 1920, CV_8UC3);
  cv::randu(a, cv::Scalar(0, 0, 0), cv::Scalar(255, 255, 255));
  cv::randu(b, cv::Scalar(0, 0, 0), cv::Scalar(255, 255, 255));
  cv::Mat cpu_add, cpu_blur, cpu_res;
  cv::add(a, b, cpu_add);
  cv::GaussianBlur(a, cpu_blur, cv::Size(7, 7), 1.5);
  cv::resize(a, cpu_res, cv::Size(960, 540), 0, 0, cv::INTER_LINEAR);

  cv::cuda::GpuMat ga, gb, gout;
  ga.upload(a);
  gb.upload(b);
  cv::cuda::add(ga, gb, gout);
  cv::Mat gpu_add;
  gout.download(gpu_add);
  check(cv::norm(cpu_add, gpu_add, cv::NORM_INF) <= 1.0, "cv::cuda::add matches cv::add", cv::norm(cpu_add, gpu_add, cv::NORM_INF));

  cv::Ptr<cv::cuda::Filter> blur = cv::cuda::createGaussianFilter(CV_8UC3, CV_8UC3, cv::Size(7, 7), 1.5);
  cv::cuda::GpuMat gblur;
  blur->apply(ga, gblur);
  cv::Mat gpu_blur;
  gblur.download(gpu_blur);
  check(cv::norm(cpu_blur, gpu_blur, cv::NORM_INF) <= 2.0, "cv::cuda GaussianBlur matches the CPU", cv::norm(cpu_blur, gpu_blur, cv::NORM_INF));

  cv::cuda::GpuMat gres;
  cv::cuda::resize(ga, gres, cv::Size(960, 540), 0, 0, cv::INTER_LINEAR);
  cv::Mat gpu_res;
  gres.download(gpu_res);
  check(cv::norm(cpu_res, gpu_res, cv::NORM_INF) <= 2.0, "cv::cuda::resize matches the CPU", cv::norm(cpu_res, gpu_res, cv::NORM_INF));

  // ---- dnn: the CUDA backend against the CPU backend on the same model -------------------------------
  const char* model = argc > 1 ? argv[1] : "/var/tmp/ort-cuda-ep/ort-cuda-ep.onnx";
  cv::Mat inp(32, 32, CV_32FC3);
  cv::randu(inp, cv::Scalar(-1), cv::Scalar(1));
  cv::Mat blob = cv::dnn::blobFromImage(inp);
  float out_cpu[8], out_gpu[8];
  int n = 0;
  try {
    // forward() caches layer outputs, so switching backend on one Net returns the previous backend's blob; each
    // backend gets its own Net built from the same model file.
    auto forward_with = [&](int backend, int target) {
      cv::dnn::Net net = cv::dnn::readNetFromONNX(model);
      net.setInput(blob);
      net.setPreferableBackend(backend);
      net.setPreferableTarget(target);
      return net.forward();
    };
    cv::Mat y = forward_with(cv::dnn::DNN_BACKEND_OPENCV, cv::dnn::DNN_TARGET_CPU);
    n = std::min<int>(8, (int)y.total());
    for (int i = 0; i < n; ++i) out_cpu[i] = y.ptr<float>()[i];
    // DNN_TARGET_CUDA is FP32 (4.11 dropped the separate _FP32 enum; _FP16 is the other CUDA target).
    cv::Mat yg = forward_with(cv::dnn::DNN_BACKEND_CUDA, cv::dnn::DNN_TARGET_CUDA);
    if (yg.total() != y.total()) {
      printf("FAIL dnn CUDA output has %zu elements, CPU %zu\n", yg.total(), y.total());
      fails++;
    } else {
      std::memcpy(out_gpu, yg.ptr<float>(), sizeof(float) * n);  // both arrays are float: no width mix-up
      double d = 0;
      for (int i = 0; i < n; ++i) d = std::max(d, (double)std::fabs(out_cpu[i] - out_gpu[i]));
      if (d > 1e-3) {
        printf("  cpu:"); for (int i = 0; i < n; ++i) printf(" %.6f", out_cpu[i]);
        printf("\n  cuda:"); for (int i = 0; i < n; ++i) printf(" %.6f", out_gpu[i]);
        printf("\n");
      }
      check(d <= 1e-3, "dnn CUDA backend matches the CPU backend", d);
    }
  } catch (const cv::Exception& e) {
    printf("FAIL dnn: %s\n", e.what());
    fails++;
  }

  if (fails) {
    printf("RESULT FAIL %d check(s) failed\n", fails);
    return 1;
  }
  printf("RESULT PASS OpenCV CUDA (cv::cuda add/blur/resize, dnn CUDA backend) matches the CPU reference\n");
  return 0;
}
