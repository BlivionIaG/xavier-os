// t_ort_cuda.cpp - does ONNX Runtime execute the whole graph on the Xavier GPU through the CUDA EP?
//
// Why: the Python check (run_ort_cuda_ep.py) asks for CUDAExecutionProvider first, but ONNX Runtime always
// appends the CPU EP as a fallback, so a passing run does not prove the GPU did the work. This program
// creates a session with `session.disable_cpu_ep_fallback=1`, which makes session creation fail unless every
// node is assigned to the CUDA provider. It then runs the same graph on the CPU EP and compares the outputs.
//
// Usage: t_ort_cuda MODEL.onnx
// Exit: 0 PASS, 1 FAIL. Build: see build.sh (links libonnxruntime.so and cudart).
// Owner: OrtCuda.

#include <onnxruntime_c_api.h>

#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#include <cuda_runtime.h>

static const OrtApi* g_ort = nullptr;

#define ORT_CHECK_RET(expr, retval)                                                      \
  do {                                                                                   \
    OrtStatus* _st = (expr);                                                             \
    if (_st != nullptr) {                                                                \
      std::fprintf(stderr, "FAIL %s: %s\n", #expr, g_ort->GetErrorMessage(_st));          \
      g_ort->ReleaseStatus(_st);                                                         \
      return retval;                                                                     \
    }                                                                                    \
  } while (0)

#define ORT_CHECK(expr) ORT_CHECK_RET(expr, 1)

struct Result {
  std::vector<float> data;
  std::vector<int64_t> shape;
  double init_ms = 0.0;
  double run_ms = 0.0;
};

// Deterministic input: an LCG so the CPU and CUDA runs see byte-identical data.
static void fill_input(std::vector<float>& v) {
  uint32_t s = 0x12345678u;
  for (float& x : v) {
    s = s * 1664525u + 1013904223u;
    x = (static_cast<float>(s >> 8) / 16777216.0f) * 2.0f - 1.0f;
  }
}

static bool run_session(const char* model, const char* provider, bool cuda_only, const std::vector<float>& input,
                        const std::vector<int64_t>& input_shape, Result& out) {
  OrtEnv* env = nullptr;
  OrtSessionOptions* opts = nullptr;
  OrtSession* session = nullptr;
  OrtMemoryInfo* meminfo = nullptr;
  OrtValue* in_value = nullptr;
  OrtValue* out_value = nullptr;
  OrtAllocator* allocator = nullptr;
  bool ok = false;

  auto start = std::chrono::steady_clock::now();
  ORT_CHECK_RET(g_ort->CreateEnv(ORT_LOGGING_LEVEL_WARNING, "xavier-ort", &env), false);
  ORT_CHECK_RET(g_ort->CreateSessionOptions(&opts), false);
  if (cuda_only) {
    // Every node must be assigned to CUDA or session creation fails.
    ORT_CHECK_RET(g_ort->AddSessionConfigEntry(opts, "session.disable_cpu_ep_fallback", "1"), false);
  }
  // The generic OrtApi::SessionOptionsAppendExecutionProvider only dispatches the providers compiled into
  // libonnxruntime itself. CUDA is a separate shared provider library (libonnxruntime_providers_cuda.so), so it
  // must be appended through the CUDA API, which loads the provider and reports a real error if it cannot.
  if (std::strcmp(provider, "CUDAExecutionProvider") == 0) {
    OrtCUDAProviderOptionsV2* cuda_opts = nullptr;
    ORT_CHECK_RET(g_ort->CreateCUDAProviderOptions(&cuda_opts), false);
    char device_id[] = "0";
    ORT_CHECK_RET(g_ort->UpdateCUDAProviderOptionsWithValue(cuda_opts, "device_id", device_id), false);
    OrtStatus* st = g_ort->SessionOptionsAppendExecutionProvider_CUDA_V2(opts, cuda_opts);
    g_ort->ReleaseCUDAProviderOptions(cuda_opts);
    ORT_CHECK_RET(st, false);
  } else if (std::strcmp(provider, "CPUExecutionProvider") != 0) {
    const char* keys[] = {"device_id"};
    const char* values[] = {"0"};
    ORT_CHECK_RET(g_ort->SessionOptionsAppendExecutionProvider(opts, provider, keys, values, 1), false);
  }
  ORT_CHECK_RET(g_ort->CreateSession(env, model, opts, &session), false);
  out.init_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();

  ORT_CHECK_RET(g_ort->GetAllocatorWithDefaultOptions(&allocator), false);
  char* in_name = nullptr;
  char* out_name = nullptr;
  ORT_CHECK_RET(g_ort->SessionGetInputName(session, 0, allocator, &in_name), false);
  ORT_CHECK_RET(g_ort->SessionGetOutputName(session, 0, allocator, &out_name), false);
  ORT_CHECK_RET(g_ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &meminfo), false);
  ORT_CHECK_RET(g_ort->CreateTensorWithDataAsOrtValue(meminfo, const_cast<float*>(input.data()),
                                                 input.size() * sizeof(float), input_shape.data(),
                                                 input_shape.size(), ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT,
                                                 &in_value), false);

  start = std::chrono::steady_clock::now();
  ORT_CHECK_RET(g_ort->Run(session, nullptr, &in_name, &in_value, 1, &out_name, 1, &out_value), false);
  out.run_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();

  OrtTensorTypeAndShapeInfo* info = nullptr;
  ORT_CHECK_RET(g_ort->GetTensorTypeAndShape(out_value, &info), false);
  size_t count = 0;
  size_t rank = 0;
  ORT_CHECK_RET(g_ort->GetTensorShapeElementCount(info, &count), false);
  ORT_CHECK_RET(g_ort->GetDimensionsCount(info, &rank), false);
  out.shape.resize(rank);
  ORT_CHECK_RET(g_ort->GetDimensions(info, out.shape.data(), rank), false);
  float* data = nullptr;
  ORT_CHECK_RET(g_ort->GetTensorMutableData(out_value, reinterpret_cast<void**>(&data)), false);
  out.data.assign(data, data + count);
  g_ort->ReleaseTensorTypeAndShapeInfo(info);
  ok = true;

  g_ort->ReleaseValue(out_value);
  g_ort->ReleaseValue(in_value);
  g_ort->ReleaseMemoryInfo(meminfo);
  g_ort->ReleaseSession(session);
  g_ort->ReleaseSessionOptions(opts);
  g_ort->ReleaseEnv(env);
  return ok;
}

int main(int argc, char** argv) {
  if (argc != 2) {
    std::fprintf(stderr, "usage: %s MODEL.onnx\n", argv[0]);
    return 1;
  }
  g_ort = OrtGetApiBase()->GetApi(ORT_API_VERSION);
  if (g_ort == nullptr) {
    std::fprintf(stderr, "FAIL OrtGetApiBase returned no API\n");
    return 1;
  }

  char** providers = nullptr;
  int provider_count = 0;
  ORT_CHECK(g_ort->GetAvailableProviders(&providers, &provider_count));
  bool has_cuda = false;
  std::printf("INFO providers:");
  for (int i = 0; i < provider_count; ++i) {
    std::printf(" %s", providers[i]);
    if (std::strcmp(providers[i], "CUDAExecutionProvider") == 0) has_cuda = true;
  }
  std::printf("\n");
  ORT_CHECK(g_ort->ReleaseAvailableProviders(providers, provider_count));
  if (!has_cuda) {
    std::printf("FAIL this build has no CUDAExecutionProvider\n");
    return 1;
  }

  const std::vector<int64_t> shape = {1, 3, 32, 32};
  std::vector<float> input(1 * 3 * 32 * 32);
  fill_input(input);

  size_t free_before = 0, total = 0;
  if (cudaMemGetInfo(&free_before, &total) != cudaSuccess) {
    std::printf("FAIL cudaMemGetInfo failed\n");
    return 1;
  }

  Result gpu, cpu;
  if (!run_session(argv[1], "CUDAExecutionProvider", true, input, shape, gpu)) return 1;
  size_t free_after = 0;
  cudaMemGetInfo(&free_after, &total);
  std::printf("INFO CUDA-only session: init %.1f ms, run %.2f ms, device memory %.1f MiB\n", gpu.init_ms,
              gpu.run_ms, (static_cast<double>(free_before) - static_cast<double>(free_after)) / (1024.0 * 1024.0));
  if (free_before <= free_after) {
    std::printf("FAIL the CUDA provider did not allocate device memory (free %zu -> %zu bytes)\n", free_before,
                free_after);
    return 1;
  }

  if (!run_session(argv[1], "CPUExecutionProvider", false, input, shape, cpu)) return 1;
  std::printf("INFO CPU session: init %.1f ms, run %.2f ms\n", cpu.init_ms, cpu.run_ms);

  if (gpu.data.size() != cpu.data.size() || gpu.shape != cpu.shape) {
    std::printf("FAIL output shape mismatch: CUDA %zu values, CPU %zu values\n", gpu.data.size(), cpu.data.size());
    return 1;
  }
  double max_diff = 0.0;
  for (size_t i = 0; i < gpu.data.size(); ++i) {
    max_diff = std::fmax(max_diff, std::fabs(static_cast<double>(gpu.data[i]) - static_cast<double>(cpu.data[i])));
  }
  std::printf("INFO max |CUDA - CPU| = %.3e over %zu values; first value CUDA %.6f CPU %.6f\n", max_diff,
              gpu.data.size(), gpu.data[0], cpu.data[0]);
  if (max_diff > 1e-4) {
    std::printf("FAIL the CUDA provider output disagrees with the CPU provider\n");
    return 1;
  }
  std::printf("PASS onnxruntime CUDAExecutionProvider ran the whole graph on the GPU (no CPU fallback) and matched the CPU EP\n");
  return 0;
}
