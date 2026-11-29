// t_ort_model.cpp - does ONNX Runtime run an arbitrary ONNX model with every node on the Xavier GPU (C API)?
//
// Why: t_ort_cuda.cpp proves the CUDA EP on a built-in graph and run_ort_model.py does it for any model through
// the Python bindings; this is the same model check through the C API, i.e. the path a native deployment uses.
// Two sessions are created for the model: CPU only, and CUDA only with `session.disable_cpu_ep_fallback=1` (session
// creation fails unless every node is assigned to the CUDA provider). Both run the same deterministic inputs and
// the float outputs are compared.
//
// Inputs must have fixed integer dimensions: a symbolic dimension is rejected (run freeze_shapes.py first).
// Supported input types: float (LCG values in [-1, 1)), int8/uint8 (LCG bytes), int32/int64/bool (zeros, which are
// valid token ids, indices and masks).
//
// Usage: t_ort_model MODEL.onnx [ITERS]   (ITERS timed runs per session after one warm-up run, default 10)
// Needs LD_LIBRARY_PATH with the install's lib/ (libonnxruntime_providers_cuda.so is dlopen()ed and needs
// libonnxruntime_providers_shared.so beside it) and the CUDA 12.6 lib64, as verify.sh sets it.
// Exit: 0 PASS, 1 FAIL. Build: see build.sh (links libonnxruntime.so and cudart).
// Owner: OrtCuda.

#include <onnxruntime_c_api.h>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

#include <cuda_runtime.h>

static const OrtApi* g_ort = nullptr;
static constexpr double kRtol = 1e-3;
static constexpr double kAtol = 1e-3;

// Every C-API status goes through check(): a failure becomes an exception carrying the ORT message.
static void check(OrtStatus* st, const char* what) {
  if (st == nullptr) return;
  std::string msg = std::string(what) + ": " + g_ort->GetErrorMessage(st);
  g_ort->ReleaseStatus(st);
  throw std::runtime_error(msg);
}

struct OrtDeleter {
  void operator()(OrtEnv* p) const { g_ort->ReleaseEnv(p); }
  void operator()(OrtSessionOptions* p) const { g_ort->ReleaseSessionOptions(p); }
  void operator()(OrtSession* p) const { g_ort->ReleaseSession(p); }
  void operator()(OrtMemoryInfo* p) const { g_ort->ReleaseMemoryInfo(p); }
  void operator()(OrtValue* p) const { g_ort->ReleaseValue(p); }
  void operator()(OrtTypeInfo* p) const { g_ort->ReleaseTypeInfo(p); }
  void operator()(OrtTensorTypeAndShapeInfo* p) const { g_ort->ReleaseTensorTypeAndShapeInfo(p); }
};
template <typename T>
using Ptr = std::unique_ptr<T, OrtDeleter>;

static double ms_since(std::chrono::steady_clock::time_point t) {
  return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t).count();
}

static const char* type_name(ONNXTensorElementDataType t) {
  switch (t) {
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT: return "float";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_DOUBLE: return "double";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT16: return "float16";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64: return "int64";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32: return "int32";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT16: return "int16";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT8: return "int8";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8: return "uint8";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL: return "bool";
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_STRING: return "string";
    default: return "other";
  }
}

static std::string shape_str(const std::vector<int64_t>& shape) {
  std::string s = "[";
  for (size_t i = 0; i < shape.size(); ++i) s += (i ? "," : "") + std::to_string(shape[i]);
  return s + "]";
}

// One model input: name, element type, fixed shape, and the bytes fed to both sessions.
struct Input {
  std::string name;
  ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
  std::vector<int64_t> shape;
  std::vector<uint8_t> bytes;
};

// Deterministic data: the same LCG as t_ort_cuda.cpp, seeded per input so the CPU and CUDA runs see identical bytes.
static void fill(Input& in, size_t count, uint32_t seed) {
  uint32_t s = 0x12345678u ^ (seed * 0x9E3779B9u);
  auto next = [&s] { return s = s * 1664525u + 1013904223u; };
  switch (in.type) {
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT: {
      in.bytes.resize(count * sizeof(float));
      float* p = reinterpret_cast<float*>(in.bytes.data());
      for (size_t i = 0; i < count; ++i) p[i] = (static_cast<float>(next() >> 8) / 16777216.0f) * 2.0f - 1.0f;
      break;
    }
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_UINT8:
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT8:
      in.bytes.resize(count);
      for (size_t i = 0; i < count; ++i) in.bytes[i] = static_cast<uint8_t>(next() >> 24);
      break;
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT32: in.bytes.assign(count * sizeof(int32_t), 0); break;
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_INT64: in.bytes.assign(count * sizeof(int64_t), 0); break;
    case ONNX_TENSOR_ELEMENT_DATA_TYPE_BOOL: in.bytes.assign(count, 0); break;
    default:
      throw std::runtime_error("input " + in.name + " has unsupported element type " + type_name(in.type) +
                               " (supported: float, int32, int64, uint8, int8, bool)");
  }
}

static Ptr<OrtSessionOptions> make_options(bool cuda) {
  OrtSessionOptions* raw = nullptr;
  check(g_ort->CreateSessionOptions(&raw), "CreateSessionOptions");
  Ptr<OrtSessionOptions> opts(raw);
  check(g_ort->SetIntraOpNumThreads(opts.get(), 4), "SetIntraOpNumThreads");
  check(g_ort->SetInterOpNumThreads(opts.get(), 1), "SetInterOpNumThreads");
  if (!cuda) return opts;
  // Every node must be assigned to CUDA or session creation fails.
  check(g_ort->AddSessionConfigEntry(opts.get(), "session.disable_cpu_ep_fallback", "1"),
        "AddSessionConfigEntry(session.disable_cpu_ep_fallback)");
  // CUDA is a shared provider library (libonnxruntime_providers_cuda.so), so it is appended through the CUDA API,
  // which loads the provider and reports a real error if it cannot (see t_ort_cuda.cpp).
  OrtCUDAProviderOptionsV2* cuda_opts = nullptr;
  check(g_ort->CreateCUDAProviderOptions(&cuda_opts), "CreateCUDAProviderOptions");
  const char* keys[] = {"device_id"};
  const char* values[] = {"0"};
  OrtStatus* st = g_ort->UpdateCUDAProviderOptions(cuda_opts, keys, values, 1);
  if (st == nullptr) st = g_ort->SessionOptionsAppendExecutionProvider_CUDA_V2(opts.get(), cuda_opts);
  g_ort->ReleaseCUDAProviderOptions(cuda_opts);
  check(st, "SessionOptionsAppendExecutionProvider_CUDA_V2");
  return opts;
}

// Reads the model's inputs from a session and builds the deterministic feeds; symbolic dims are rejected.
static std::vector<Input> make_inputs(OrtSession* session) {
  OrtAllocator* alloc = nullptr;
  check(g_ort->GetAllocatorWithDefaultOptions(&alloc), "GetAllocatorWithDefaultOptions");
  size_t n = 0;
  check(g_ort->SessionGetInputCount(session, &n), "SessionGetInputCount");
  std::vector<Input> inputs(n);
  for (size_t i = 0; i < n; ++i) {
    Input& in = inputs[i];
    char* name = nullptr;
    check(g_ort->SessionGetInputName(session, i, alloc, &name), "SessionGetInputName");
    in.name = name;
    check(g_ort->AllocatorFree(alloc, name), "AllocatorFree");

    OrtTypeInfo* ti_raw = nullptr;
    check(g_ort->SessionGetInputTypeInfo(session, i, &ti_raw), "SessionGetInputTypeInfo");
    Ptr<OrtTypeInfo> ti(ti_raw);
    const OrtTensorTypeAndShapeInfo* tinfo = nullptr;
    check(g_ort->CastTypeInfoToTensorInfo(ti.get(), &tinfo), "CastTypeInfoToTensorInfo");
    if (tinfo == nullptr) throw std::runtime_error("input " + in.name + " is not a tensor");
    check(g_ort->GetTensorElementType(tinfo, &in.type), "GetTensorElementType");
    size_t rank = 0;
    check(g_ort->GetDimensionsCount(tinfo, &rank), "GetDimensionsCount");
    in.shape.resize(rank);
    check(g_ort->GetDimensions(tinfo, in.shape.data(), rank), "GetDimensions");
    std::vector<const char*> sym(rank, nullptr);
    check(g_ort->GetSymbolicDimensions(tinfo, sym.data(), rank), "GetSymbolicDimensions");

    size_t count = 1;
    std::string dims;
    bool fixed = true;
    for (size_t d = 0; d < rank; ++d) {
      dims += d ? "," : "";
      if (in.shape[d] < 0) {
        fixed = false;
        dims += (sym[d] && sym[d][0]) ? sym[d] : "?";
      } else {
        dims += std::to_string(in.shape[d]);
        count *= static_cast<size_t>(in.shape[d]);
      }
    }
    if (!fixed) {
      throw std::runtime_error("input " + in.name + " has symbolic dimensions [" + dims +
                               "]; fix them first: freeze_shapes.py --model ... --output ...");
    }
    fill(in, count, static_cast<uint32_t>(i));
    std::printf("INFO input %zu %s %s %s\n", i, in.name.c_str(), type_name(in.type), shape_str(in.shape).c_str());
  }
  return inputs;
}

struct Output {
  std::string name;
  ONNXTensorElementDataType type = ONNX_TENSOR_ELEMENT_DATA_TYPE_UNDEFINED;
  std::vector<int64_t> shape;
  std::vector<double> values;  // float/double outputs only
};

struct Run {
  double init_ms = 0.0;
  double first_ms = 0.0;
  double median_ms = 0.0;
  std::vector<Output> outputs;
};

static std::vector<std::string> output_names(OrtSession* session) {
  OrtAllocator* alloc = nullptr;
  check(g_ort->GetAllocatorWithDefaultOptions(&alloc), "GetAllocatorWithDefaultOptions");
  size_t n = 0;
  check(g_ort->SessionGetOutputCount(session, &n), "SessionGetOutputCount");
  std::vector<std::string> names(n);
  for (size_t i = 0; i < n; ++i) {
    char* name = nullptr;
    check(g_ort->SessionGetOutputName(session, i, alloc, &name), "SessionGetOutputName");
    names[i] = name;
    check(g_ort->AllocatorFree(alloc, name), "AllocatorFree");
  }
  return names;
}

// One warm-up run (kept as the result) and `iters` timed runs; outputs land in CPU memory (ORT copies them back).
static void run_model(OrtSession* session, const std::vector<Input>& inputs, int iters, Run& run) {
  OrtMemoryInfo* mi_raw = nullptr;
  check(g_ort->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &mi_raw), "CreateCpuMemoryInfo");
  Ptr<OrtMemoryInfo> meminfo(mi_raw);
  std::vector<Ptr<OrtValue>> in_values;
  std::vector<const OrtValue*> in_ptrs;
  std::vector<const char*> in_names;
  for (const Input& in : inputs) {
    OrtValue* v = nullptr;
    check(g_ort->CreateTensorWithDataAsOrtValue(meminfo.get(), const_cast<uint8_t*>(in.bytes.data()), in.bytes.size(),
                                                in.shape.data(), in.shape.size(), in.type, &v),
          "CreateTensorWithDataAsOrtValue");
    in_values.emplace_back(v);
    in_ptrs.push_back(v);
    in_names.push_back(in.name.c_str());
  }
  const std::vector<std::string> names = output_names(session);
  std::vector<const char*> out_names;
  for (const std::string& s : names) out_names.push_back(s.c_str());

  auto run_once = [&](std::vector<Ptr<OrtValue>>& outs) {
    std::vector<OrtValue*> raw(out_names.size(), nullptr);
    OrtStatus* st = g_ort->Run(session, nullptr, in_names.data(), in_ptrs.data(), in_ptrs.size(), out_names.data(),
                               out_names.size(), raw.data());
    outs.clear();
    for (OrtValue* v : raw) outs.emplace_back(v);
    check(st, "Run");
  };

  std::vector<Ptr<OrtValue>> outs;
  auto t = std::chrono::steady_clock::now();
  run_once(outs);
  run.first_ms = ms_since(t);
  std::vector<double> times;
  for (int i = 0; i < iters; ++i) {
    std::vector<Ptr<OrtValue>> tmp;
    t = std::chrono::steady_clock::now();
    run_once(tmp);
    times.push_back(ms_since(t));
  }
  std::sort(times.begin(), times.end());
  const size_t n = times.size();
  run.median_ms = n ? (n % 2 ? times[n / 2] : 0.5 * (times[n / 2 - 1] + times[n / 2])) : run.first_ms;

  for (size_t i = 0; i < outs.size(); ++i) {
    Output o;
    o.name = names[i];
    int is_tensor = 0;
    check(g_ort->IsTensor(outs[i].get(), &is_tensor), "IsTensor");
    if (is_tensor) {
      OrtTensorTypeAndShapeInfo* info_raw = nullptr;
      check(g_ort->GetTensorTypeAndShape(outs[i].get(), &info_raw), "GetTensorTypeAndShape");
      Ptr<OrtTensorTypeAndShapeInfo> info(info_raw);
      check(g_ort->GetTensorElementType(info.get(), &o.type), "GetTensorElementType");
      size_t rank = 0, count = 0;
      check(g_ort->GetDimensionsCount(info.get(), &rank), "GetDimensionsCount");
      o.shape.resize(rank);
      check(g_ort->GetDimensions(info.get(), o.shape.data(), rank), "GetDimensions");
      check(g_ort->GetTensorShapeElementCount(info.get(), &count), "GetTensorShapeElementCount");
      void* data = nullptr;
      if (count > 0 && (o.type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT || o.type == ONNX_TENSOR_ELEMENT_DATA_TYPE_DOUBLE)) {
        check(g_ort->GetTensorMutableData(outs[i].get(), &data), "GetTensorMutableData");
        o.values.resize(count);
        for (size_t k = 0; k < count; ++k) {
          o.values[k] = o.type == ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT ? static_cast<const float*>(data)[k]
                                                                      : static_cast<const double*>(data)[k];
        }
      }
    }
    run.outputs.push_back(std::move(o));
  }
}

static Ptr<OrtSession> create_session(OrtEnv* env, const char* model, bool cuda, double& init_ms) {
  auto t = std::chrono::steady_clock::now();
  Ptr<OrtSessionOptions> opts = make_options(cuda);
  OrtSession* raw = nullptr;
  check(g_ort->CreateSession(env, model, opts.get(), &raw), "CreateSession");
  init_ms = ms_since(t);
  return Ptr<OrtSession>(raw);
}

static int run_check(const char* model, int iters) {
  char** providers = nullptr;
  int provider_count = 0;
  check(g_ort->GetAvailableProviders(&providers, &provider_count), "GetAvailableProviders");
  bool has_cuda = false;
  std::printf("INFO onnxruntime %s providers:", OrtGetApiBase()->GetVersionString());
  for (int i = 0; i < provider_count; ++i) {
    std::printf(" %s", providers[i]);
    if (std::strcmp(providers[i], "CUDAExecutionProvider") == 0) has_cuda = true;
  }
  std::printf("\n");
  check(g_ort->ReleaseAvailableProviders(providers, provider_count), "ReleaseAvailableProviders");
  if (!has_cuda) {
    std::printf("FAIL this build has no CUDAExecutionProvider\n");
    return 1;
  }
  std::printf("INFO model %s\n", model);

  OrtEnv* env_raw = nullptr;
  check(g_ort->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "xavier-ort-model", &env_raw), "CreateEnv");
  Ptr<OrtEnv> env(env_raw);

  Run cpu, gpu;
  std::vector<Input> inputs;
  {
    Ptr<OrtSession> s = create_session(env.get(), model, false, cpu.init_ms);
    inputs = make_inputs(s.get());
    run_model(s.get(), inputs, iters, cpu);
  }
  std::printf("INFO cpu  session: init %8.1f ms, first run %8.2f ms, median of %d runs %8.2f ms\n", cpu.init_ms,
              cpu.first_ms, iters, cpu.median_ms);

  size_t free_before = 0, free_after = 0, total = 0;
  const bool have_mem = cudaMemGetInfo(&free_before, &total) == cudaSuccess;
  try {
    Ptr<OrtSession> s = create_session(env.get(), model, true, gpu.init_ms);
    run_model(s.get(), inputs, iters, gpu);
    if (have_mem) cudaMemGetInfo(&free_after, &total);
  } catch (const std::exception& e) {
    std::string msg = e.what();
    std::printf("FAIL CUDA-only session (session.disable_cpu_ep_fallback=1): %s\n", msg.c_str());
    return 1;
  }
  std::printf("INFO cuda session: init %8.1f ms, first run %8.2f ms, median of %d runs %8.2f ms\n", gpu.init_ms,
              gpu.first_ms, iters, gpu.median_ms);
  // Informational only: Xavier memory is shared with the CPU, so other processes move the free figure as well.
  if (have_mem) {
    std::printf("INFO device free memory %.1f -> %.1f MiB during the CUDA session\n", free_before / 1048576.0,
                free_after / 1048576.0);
  }

  if (cpu.outputs.size() != gpu.outputs.size()) {
    std::printf("FAIL output count differs: CPU %zu, CUDA %zu\n", cpu.outputs.size(), gpu.outputs.size());
    return 1;
  }
  int compared = 0, skipped = 0;
  bool ok = true;
  double worst_abs = 0.0, worst_rel = 0.0;
  for (size_t i = 0; i < cpu.outputs.size(); ++i) {
    const Output& c = cpu.outputs[i];
    const Output& g = gpu.outputs[i];
    if (c.type != g.type || c.shape != g.shape) {
      std::printf("FAIL output %s differs in type/shape: CPU %s %s, CUDA %s %s\n", c.name.c_str(), type_name(c.type),
                  shape_str(c.shape).c_str(), type_name(g.type), shape_str(g.shape).c_str());
      return 1;
    }
    if (c.type != ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT && c.type != ONNX_TENSOR_ELEMENT_DATA_TYPE_DOUBLE) {
      std::printf("INFO output %s %s %s: not compared (non-float)\n", c.name.c_str(), type_name(c.type),
                  shape_str(c.shape).c_str());
      ++skipped;
      continue;
    }
    double out_abs = 0.0, out_rel = 0.0;
    size_t bad = 0;
    for (size_t k = 0; k < c.values.size(); ++k) {
      const double x = c.values[k], y = g.values[k];
      if (std::isnan(x) || std::isnan(y)) {
        if (!(std::isnan(x) && std::isnan(y))) ++bad;
        continue;
      }
      const double diff = std::fabs(x - y);
      out_abs = std::max(out_abs, diff);
      if (x != 0.0) out_rel = std::max(out_rel, diff / std::fabs(x));
      if (!(diff <= kAtol + kRtol * std::fabs(x))) ++bad;
    }
    std::printf("INFO output %s %s %s: max abs %.3e, max rel %.3e, %zu/%zu outside tolerance\n", c.name.c_str(),
                type_name(c.type), shape_str(c.shape).c_str(), out_abs, out_rel, bad, c.values.size());
    worst_abs = std::max(worst_abs, out_abs);
    worst_rel = std::max(worst_rel, out_rel);
    ok = ok && bad == 0;
    ++compared;
  }
  std::printf("INFO compared %d float output(s) (%d other): max abs %.3e, max rel %.3e (rtol %g, atol %g)\n",
              compared, skipped, worst_abs, worst_rel, kRtol, kAtol);
  if (!ok) {
    std::printf("FAIL CUDA outputs differ from the CPU EP beyond rtol=%g atol=%g\n", kRtol, kAtol);
    return 1;
  }
  if (compared == 0) {
    std::printf("FAIL no float output to compare\n");
    return 1;
  }
  std::printf("PASS whole graph on CUDAExecutionProvider (no CPU fallback), outputs match the CPU EP, %.2fx vs CPU\n",
              cpu.median_ms / gpu.median_ms);
  return 0;
}

int main(int argc, char** argv) {
  if (argc < 2 || argc > 3) {
    std::fprintf(stderr, "usage: %s MODEL.onnx [ITERS]\n", argv[0]);
    return 1;
  }
  int iters = 10;
  if (argc == 3) {
    char* end = nullptr;
    long v = std::strtol(argv[2], &end, 10);
    if (end == argv[2] || *end != '\0' || v < 1 || v > 100000) {
      std::fprintf(stderr, "usage: %s MODEL.onnx [ITERS]  (ITERS: positive integer)\n", argv[0]);
      return 1;
    }
    iters = static_cast<int>(v);
  }
  std::setvbuf(stdout, nullptr, _IOLBF, 0);  // keep our lines in order with ORT's stderr log when piped
  g_ort = OrtGetApiBase()->GetApi(ORT_API_VERSION);
  if (g_ort == nullptr) {
    std::fprintf(stderr, "FAIL OrtGetApiBase returned no API\n");
    return 1;
  }
  try {
    return run_check(argv[1], iters);
  } catch (const std::exception& e) {
    std::printf("FAIL %s\n", e.what());
    return 1;
  }
}
