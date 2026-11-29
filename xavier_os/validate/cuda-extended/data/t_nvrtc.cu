// t_nvrtc.cu - CUDX-07: NVRTC run-time compilation + the CUDA driver API (cuInit, context, module load, kernel launch, memcpy).
// Purpose: compile a kernel string twice: (a) straight to an sm_72 CUBIN, (b) to compute_72 PTX that the driver then JIT-compiles with its
//   own PTX compiler (libnvidia-ptxjitcompiler): proves both the NVRTC library and the driver's JIT path; launch with cuLaunchKernel, verify.
// Why: PyTorch/Triton/CuPy-style stacks compile at run time; the driver API + JIT is the part the R36 userland on a mainline kernel must provide.
// Build: nvcc -arch=sm_72 -O2 t_nvrtc.cu -o t_nvrtc -lnvrtc -L$CUDA_HOME/lib64/stubs -lcuda   (the real libcuda.so.1 resolves at run time)
#include "cudx.h"
#include <cuda.h>
#include <nvrtc.h>
#include <string>
#include <vector>

#define NV(x) do { nvrtcResult r_ = (x); if (r_ != NVRTC_SUCCESS) CUDX_FAIL("%s -> nvrtcResult %d (%s) at line %d", #x, (int)r_, nvrtcGetErrorString(r_), __LINE__); } while (0)
#define CU(x) do { CUresult r_ = (x); if (r_ != CUDA_SUCCESS) { const char* s_ = "?"; cuGetErrorString(r_, &s_); CUDX_FAIL("%s -> CUresult %d (%s) at line %d", #x, (int)r_, s_, __LINE__); } } while (0)

static const char* kSrc = R"(
extern "C" __global__ void saxpy(float a, const float* x, float* y, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) y[i] = a * x[i] + y[i];
}
)";

static void run_module(const char* tag, const void* image, CUdevice dev) {
  CUmodule mod;
  CU(cuModuleLoadData(&mod, image));
  CUfunction fn;
  CU(cuModuleGetFunction(&fn, mod, "saxpy"));
  const int n = 1 << 20;
  std::vector<float> x(n), y(n), y0(n);
  for (int i = 0; i < n; i++) { x[i] = (float)(i % 100); y[i] = y0[i] = (float)(i % 7); }
  CUdeviceptr dx, dy;
  CU(cuMemAlloc(&dx, n * sizeof(float)));
  CU(cuMemAlloc(&dy, n * sizeof(float)));
  CU(cuMemcpyHtoD(dx, x.data(), n * sizeof(float)));
  CU(cuMemcpyHtoD(dy, y.data(), n * sizeof(float)));
  float a = 3.0f; int nn = n;
  void* args[] = {&a, &dx, &dy, &nn};
  CU(cuLaunchKernel(fn, (n + 255) / 256, 1, 1, 256, 1, 1, 0, 0, args, 0));
  CU(cuCtxSynchronize());
  CU(cuMemcpyDtoH(y.data(), dy, n * sizeof(float)));
  for (int i = 0; i < n; i += 211)
    if (y[i] != a * x[i] + y0[i]) CUDX_FAIL("%s: y[%d]=%g expected %g", tag, i, y[i], a * x[i] + y0[i]);
  cudx_info("%s launch+verify ok", tag);
  CU(cuMemFree(dx)); CU(cuMemFree(dy));
  CU(cuModuleUnload(mod));
  (void)dev;
}

int main() {
  cudx_init("nvrtc");
  CU(cuInit(0));
  int drv = 0; CU(cuDriverGetVersion(&drv));
  int nv_maj = 0, nv_min = 0; NV(nvrtcVersion(&nv_maj, &nv_min));
  CUdevice dev; CU(cuDeviceGet(&dev, 0));
  char name[128]; CU(cuDeviceGetName(name, sizeof(name), dev));
  int cmaj = 0, cmin = 0;
  CU(cuDeviceGetAttribute(&cmaj, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MAJOR, dev));
  CU(cuDeviceGetAttribute(&cmin, CU_DEVICE_ATTRIBUTE_COMPUTE_CAPABILITY_MINOR, dev));
  cudx_info("driver_api device=\"%s\" cc=%d.%d driver_version=%d nvrtc=%d.%d", name, cmaj, cmin, drv, nv_maj, nv_min);
  CUcontext ctx;
#if CUDA_VERSION >= 13000
  CU(cuCtxCreate(&ctx, nullptr, 0, dev));
#else
  CU(cuCtxCreate(&ctx, 0, dev));
#endif

  for (int mode = 0; mode < 2; mode++) {
    nvrtcProgram prog;
    NV(nvrtcCreateProgram(&prog, kSrc, "saxpy.cu", 0, nullptr, nullptr));
    const char* opt_cubin[] = {"--gpu-architecture=sm_72", "--std=c++14"};
    const char* opt_ptx[] = {"--gpu-architecture=compute_72", "--std=c++14"};
    nvrtcResult r = nvrtcCompileProgram(prog, 2, mode == 0 ? opt_cubin : opt_ptx);
    size_t ls = 0; nvrtcGetProgramLogSize(prog, &ls);
    std::string log(ls, '\0'); if (ls > 1) nvrtcGetProgramLog(prog, &log[0]);
    if (r != NVRTC_SUCCESS) CUDX_FAIL("nvrtcCompileProgram(%s) -> %d (%s): %s", mode == 0 ? "sm_72 cubin" : "compute_72 ptx", (int)r, nvrtcGetErrorString(r), log.c_str());
    size_t sz = 0;
    if (mode == 0) NV(nvrtcGetCUBINSize(prog, &sz)); else NV(nvrtcGetPTXSize(prog, &sz));
    std::vector<char> img(sz);
    if (mode == 0) NV(nvrtcGetCUBIN(prog, img.data())); else NV(nvrtcGetPTX(prog, img.data()));
    cudx_info("%s image_bytes=%zu", mode == 0 ? "nvrtc_sm72_cubin" : "nvrtc_compute72_ptx", sz);
    run_module(mode == 0 ? "cubin" : "ptx_jit", img.data(), dev);
    NV(nvrtcDestroyProgram(&prog));
  }
  CU(cuCtxDestroy(ctx));
  cudx_result("PASS", "NVRTC %d.%d: sm_72 CUBIN and compute_72 PTX (driver JIT) both compiled, loaded via the driver API, launched and verified (driver %d)", nv_maj, nv_min, drv);
  return 0;
}
