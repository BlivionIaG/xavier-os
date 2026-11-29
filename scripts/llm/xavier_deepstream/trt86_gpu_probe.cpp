// Purpose: prove TensorRT 8.6.2 engine build and numerical GPU inference on Xavier's R36 driver + CUDA 12.2,
//   and with TRT86_DLA=1 a DLA-requested convolution engine build and inference.
// Why: mirrors trt85_gpu_probe.cpp to establish Gate DS-1 before committing to DeepStream 7.0's libnvinfer8.
// Usage: build and run through validate_trt86.sh (TRT86_DLA=1 TRT86_DLA_CORE=N enables DLA). Owner: Xavier OS.
#include <NvInfer.h>
#include <cuda_fp16.h>
#include <cuda_runtime_api.h>
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>

namespace {
class Logger final : public nvinfer1::ILogger {
 public:
  void log(Severity level, const char* message) noexcept override {
    if (level <= Severity::kWARNING) std::fprintf(stderr, "TensorRT[%d]: %s\n", int(level), message);
  }
};

void require(bool ok, const char* operation) {
  if (!ok) {
    std::fprintf(stderr, "FAIL %s\n", operation);
    std::exit(1);
  }
}

void cuda_check(cudaError_t status, const char* operation) {
  if (status != cudaSuccess) {
    std::fprintf(stderr, "FAIL %s: CUDA %d %s\n", operation, int(status), cudaGetErrorString(status));
    std::exit(1);
  }
}
#define CUDA_OK(call) cuda_check((call), #call)
}  // namespace

int main() {
  using namespace nvinfer1;
  int rt = 0, driver = 0;
  cudaDeviceProp gpu{};
  CUDA_OK(cudaRuntimeGetVersion(&rt));
  CUDA_OK(cudaDriverGetVersion(&driver));
  CUDA_OK(cudaGetDeviceProperties(&gpu, 0));
  const auto trt = getInferLibVersion();
  std::printf("TensorRT=%d CUDA runtime=%d driver=%d GPU=%s sm_%d%d\n",
              trt, rt, driver, gpu.name, gpu.major, gpu.minor);
  std::fflush(stdout);
  require(trt == NV_TENSORRT_VERSION && NV_TENSORRT_MAJOR == 8 && NV_TENSORRT_MINOR == 6 && NV_TENSORRT_PATCH == 2,
          "TensorRT 8.6.2 headers and library must match");
  require(rt == 12020 && driver >= 12020 && gpu.major == 7 && gpu.minor == 2,
          "expected Xavier R36 driver and CUDA 12.2 runtime");

  Logger logger;
  std::unique_ptr<IBuilder> builder(createInferBuilder(logger));
  require(bool(builder), "createInferBuilder");
  std::unique_ptr<IBuilderConfig> config(builder->createBuilderConfig());
  require(bool(config), "createBuilderConfig");
  std::puts("PASS createBuilderConfig");
  config->setDefaultDeviceType(DeviceType::kGPU);
  config->clearFlag(BuilderFlag::kGPU_FALLBACK);
  config->clearFlag(BuilderFlag::kTF32);
  config->setMemoryPoolLimit(MemoryPoolType::kWORKSPACE, 64 << 20);

  std::unique_ptr<INetworkDefinition> network(
      builder->createNetworkV2(1U << int(NetworkDefinitionCreationFlag::kEXPLICIT_BATCH)));
  require(bool(network), "createNetworkV2");

  const float weights[] = {1, 2, -1, 0, -2, 1, 0, 3, 0, 0, 2, 1};
  const float bias[] = {1, -2, 3};
  auto* input = network->addInput("x", DataType::kFLOAT, Dims4{2, 4, 1, 1});
  require(input != nullptr, "addInput");
  auto* fc = network->addFullyConnected(*input, 3, {DataType::kFLOAT, weights, 12}, {DataType::kFLOAT, bias, 3});
  require(fc != nullptr, "addFullyConnected");
  auto* relu = network->addActivation(*fc->getOutput(0), ActivationType::kRELU);
  require(relu != nullptr, "addActivation");
  relu->getOutput(0)->setName("y");
  network->markOutput(*relu->getOutput(0));

  std::unique_ptr<IHostMemory> plan(builder->buildSerializedNetwork(*network, *config));
  require(plan && plan->size() > 0, "buildSerializedNetwork");
  std::printf("PASS serialize GPU engine: %zu bytes\n", plan->size());

  std::unique_ptr<IRuntime> runtime(createInferRuntime(logger));
  require(bool(runtime), "createInferRuntime");
  std::unique_ptr<ICudaEngine> engine(runtime->deserializeCudaEngine(plan->data(), plan->size()));
  require(engine && engine->getNbIOTensors() == 2, "deserializeCudaEngine");
  const int32_t nb = engine->getNbBindings();
  const int x_index = engine->getBindingIndex("x"), y_index = engine->getBindingIndex("y");
  require(nb == 2 && x_index >= 0 && y_index >= 0 && x_index != y_index &&
              engine->bindingIsInput(x_index) && !engine->bindingIsInput(y_index),
          "binding names/directions");
  require(engine->getBindingDataType(x_index) == DataType::kFLOAT &&
              engine->getBindingDataType(y_index) == DataType::kFLOAT,
          "binding dtypes");
  std::unique_ptr<IExecutionContext> context(engine->createExecutionContext());
  require(bool(context), "createExecutionContext");

  cudaStream_t stream;
  CUDA_OK(cudaStreamCreateWithFlags(&stream, cudaStreamNonBlocking));
  void* bindings[2]{};
  CUDA_OK(cudaMalloc(&bindings[x_index], 8 * sizeof(float)));
  CUDA_OK(cudaMalloc(&bindings[y_index], 6 * sizeof(float)));
  for (const auto& x : {std::array<float, 8>{1, 3, 2, -4, -2, 0, 4, 3},
                        std::array<float, 8>{-3, 1, -1, 2, 0, -3, 6, -1}}) {
    std::array<float, 6> y{};
    CUDA_OK(cudaMemsetAsync(bindings[y_index], 0xff, sizeof y, stream));
    CUDA_OK(cudaMemcpyAsync(bindings[x_index], x.data(), sizeof x, cudaMemcpyHostToDevice, stream));
    require(context->enqueueV2(bindings, stream, nullptr), "enqueueV2");
    CUDA_OK(cudaMemcpyAsync(y.data(), bindings[y_index], sizeof y, cudaMemcpyDeviceToHost, stream));
    CUDA_OK(cudaStreamSynchronize(stream));
    for (int n = 0; n != 2; ++n) {
      for (int c = 0; c != 3; ++c) {
        float expected = bias[c];
        for (int j = 0; j != 4; ++j) expected += x[4 * n + j] * weights[4 * c + j];
        expected = std::fmax(0.f, expected);
        if (!(y[3 * n + c] == expected)) {
          std::fprintf(stderr, "FAIL output[%d,%d] got=%g expected=%g\n", n, c, y[3 * n + c], expected);
          return 1;
        }
      }
    }
  }
  CUDA_OK(cudaFree(bindings[y_index]));
  CUDA_OK(cudaFree(bindings[x_index]));
  CUDA_OK(cudaStreamDestroy(stream));
  std::puts("PASS GPU-only TensorRT 8.6.2 engine build, deserialize and two inferences (12 exact values)");

  const char* dla_env = std::getenv("TRT86_DLA");
  if (dla_env != nullptr && *dla_env != '\0' && std::strcmp(dla_env, "0") != 0) {
    const char* core_env = std::getenv("TRT86_DLA_CORE");
    const int core = std::atoi(core_env != nullptr ? core_env : "0");
    std::printf("DLA: builder reports %d DLA core(s); requesting core %d\n", builder->getNbDLACores(), core);
    std::unique_ptr<IBuilderConfig> dcfg(builder->createBuilderConfig());
    require(bool(dcfg), "DLA createBuilderConfig");
    dcfg->setFlag(BuilderFlag::kFP16);
    dcfg->setDefaultDeviceType(DeviceType::kDLA);
    dcfg->setDLACore(core);
    dcfg->setFlag(BuilderFlag::kGPU_FALLBACK);
    dcfg->setMemoryPoolLimit(MemoryPoolType::kWORKSPACE, 64 << 20);
    dcfg->setMemoryPoolLimit(MemoryPoolType::kDLA_MANAGED_SRAM, 0);
    std::unique_ptr<INetworkDefinition> dnet(
        builder->createNetworkV2(1U << int(NetworkDefinitionCreationFlag::kEXPLICIT_BATCH)));
    require(bool(dnet), "DLA createNetworkV2");
    constexpr int kC = 8, kH = 16, kK = 8;
    float dw[kK * kC * 3 * 3], db[kK];
    for (int i = 0; i != kK * kC * 9; ++i) dw[i] = float((i * 5) % 5) - 2.f;
    for (int i = 0; i != kK; ++i) db[i] = float((i * 3) % 3) - 1.f;
    auto* din = dnet->addInput("x", DataType::kFLOAT, Dims4{1, kC, kH, kH});
    require(din != nullptr, "DLA addInput");
    auto* conv = dnet->addConvolutionNd(*din, kK, DimsHW{3, 3}, {DataType::kFLOAT, dw, kK * kC * 9},
                                        {DataType::kFLOAT, db, kK});
    require(conv != nullptr, "DLA addConvolutionNd");
    conv->setStrideNd(DimsHW{1, 1});
    auto* drelu = dnet->addActivation(*conv->getOutput(0), ActivationType::kRELU);
    require(drelu != nullptr, "DLA addActivation");
    drelu->getOutput(0)->setName("y");
    dnet->markOutput(*drelu->getOutput(0));
    std::unique_ptr<IHostMemory> dplan(builder->buildSerializedNetwork(*dnet, *dcfg));
    if (!dplan) {
      std::fprintf(stderr, "FAIL DLA-requested buildSerializedNetwork returned no engine\n");
      return 21;
    }
    std::printf("PASS serialize DLA-requested engine: %zu bytes\n", dplan->size());

    std::unique_ptr<IRuntime> druntime(createInferRuntime(logger));
    require(bool(druntime), "DLA createInferRuntime");
    std::unique_ptr<ICudaEngine> deng(druntime->deserializeCudaEngine(dplan->data(), dplan->size()));
    require(bool(deng), "DLA deserializeCudaEngine");
    std::unique_ptr<IEngineInspector> insp(deng->createEngineInspector());
    if (insp) {
      std::printf("DLA engine layers: %s\n", insp->getEngineInformation(LayerInformationFormat::kJSON));
    }
    std::unique_ptr<IExecutionContext> dctx(deng->createExecutionContext());
    require(bool(dctx), "DLA createExecutionContext");
    const int dx = deng->getBindingIndex("x"), dy = deng->getBindingIndex("y");
    require(dx >= 0 && dy >= 0 && dx != dy && dx < deng->getNbBindings() && dy < deng->getNbBindings(),
            "DLA binding names");
    const bool dx_half = deng->getBindingDataType(dx) == DataType::kHALF;
    const bool dy_half = deng->getBindingDataType(dy) == DataType::kHALF;
    cudaStream_t dstream;
    CUDA_OK(cudaStreamCreateWithFlags(&dstream, cudaStreamNonBlocking));
    void* dbind[2]{};
    const size_t x_elems = kC * kH * kH, y_elems = kK * (kH - 2) * (kH - 2);
    CUDA_OK(cudaMalloc(&dbind[dx], x_elems * (dx_half ? 2 : 4)));
    CUDA_OK(cudaMalloc(&dbind[dy], y_elems * (dy_half ? 2 : 4)));

    auto snapshot_nvdla_irqs = [](const char* tag) -> unsigned long long {
      unsigned long long total = 0;
      std::FILE* f = std::fopen("/proc/interrupts", "r");
      if (!f) return 0;
      char buf[512];
      while (std::fgets(buf, sizeof(buf), f)) {
        if (std::strstr(buf, "nvdla")) {
          std::printf("IRQ[%s]: %s", tag, buf);
          char* p = std::strchr(buf, ':');
          if (p) {
            ++p;
            while (*p) {
              while (*p == ' ' || *p == '\t') ++p;
              if (*p >= '0' && *p <= '9') {
                char* end = nullptr;
                unsigned long long v = std::strtoull(p, &end, 10);
                if (end != p && (*end == ' ' || *end == '\t')) {
                  total += v;
                  p = end;
                  continue;
                }
              }
              break;
            }
          }
        }
      }
      std::fclose(f);
      return total;
    };

    const unsigned long long irq_before = snapshot_nvdla_irqs("before_enqueue");
    for (int run = 0; run != 3; ++run) {
      std::array<float, kC * kH * kH> x{};
      std::array<float, kK * (kH - 2) * (kH - 2)> y{};
      std::array<__half, kC * kH * kH> xh{};
      std::array<__half, kK * (kH - 2) * (kH - 2)> yh{};
      for (int i = 0; i != kC * kH * kH; ++i) x[i] = float((i * 7 + run * 3) % 5) - 2.f;
      if (dx_half) for (int i = 0; i != kC * kH * kH; ++i) xh[i] = __float2half_rn(x[i]);
      CUDA_OK(cudaMemsetAsync(dbind[dy], 0xff, y_elems * (dy_half ? 2 : 4), dstream));
      CUDA_OK(cudaMemcpyAsync(dbind[dx],
                              dx_half ? static_cast<const void*>(xh.data()) : static_cast<const void*>(x.data()),
                              x_elems * (dx_half ? 2 : 4), cudaMemcpyHostToDevice, dstream));
      require(dctx->enqueueV2(dbind, dstream, nullptr), "DLA enqueueV2");
      CUDA_OK(cudaMemcpyAsync(dy_half ? static_cast<void*>(yh.data()) : static_cast<void*>(y.data()),
                              dbind[dy], y_elems * (dy_half ? 2 : 4), cudaMemcpyDeviceToHost, dstream));
      CUDA_OK(cudaStreamSynchronize(dstream));
      if (dy_half) for (size_t i = 0; i != y_elems; ++i) y[i] = __half2float(yh[i]);
      for (int k = 0; k != kK; ++k) {
        for (int oy = 0; oy != kH - 2; ++oy) {
          for (int ox = 0; ox != kH - 2; ++ox) {
            float expected = db[k];
            for (int c = 0; c != kC; ++c) {
              for (int ky = 0; ky != 3; ++ky) {
                for (int kx = 0; kx != 3; ++kx) {
                  expected += x[(c * kH + oy + ky) * kH + ox + kx] *
                              dw[((k * kC + c) * 3 + ky) * 3 + kx];
                }
              }
            }
            expected = std::fmax(0.f, expected);
            const int idx = (k * (kH - 2) + oy) * (kH - 2) + ox;
            if (!(y[idx] == expected)) {
              std::fprintf(stderr, "FAIL DLA run %d output[%d,%d,%d] got=%g expected=%g\n",
                           run, k, oy, ox, y[idx], expected);
              return 1;
            }
          }
        }
      }
    }
    const unsigned long long irq_after = snapshot_nvdla_irqs("after_enqueue");
    CUDA_OK(cudaFree(dbind[dy]));
    CUDA_OK(cudaFree(dbind[dx]));
    CUDA_OK(cudaStreamDestroy(dstream));
    std::puts("PASS DLA-requested TensorRT 8.6.2 engine build, deserialize and three exact inferences");
    if (irq_after > irq_before) {
      std::printf("DLA: runtime nvdla IRQ delta observed during enqueueV2 (core %d, delta=%llu)\n",
                  core, irq_after - irq_before);
    } else {
      std::printf("DLA: runtime nvdla IRQ delta=0 during enqueueV2 (core %d)\n", core);
    }
  }
  return 0;
}
