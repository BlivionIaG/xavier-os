// cudx.h - shared helpers of the CUDA extended tests (xavier_os/validate/cuda-extended). Header-only, CUDA 12.2, C++14.
// Purpose: one output contract for every data/t_*.cu program so run.sh can parse them uniformly.
// Contract: the program prints informational lines freely (`INFO key=value ...`) and exactly one final line
//   `RESULT <name> PASS|WARN|FAIL|SKIP <detail>`; the exit code is 0 (PASS/WARN), 1 (FAIL), 3 (SKIP).
// Why: the failure of one CUDA feature must be recorded as that feature's FAIL with the CUDA error code, never abort the suite.
#pragma once
#include <cstring>
#include <ctime>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cuda_runtime.h>

static const char* g_cudx_name = "?";
static inline void cudx_info(const char* fmt, ...) {
  printf("INFO ");
  va_list ap; va_start(ap, fmt); vprintf(fmt, ap); va_end(ap);
  printf("\n"); fflush(stdout);
}
static inline void cudx_result(const char* st, const char* fmt, ...) {
  printf("RESULT %s %s ", g_cudx_name, st);
  va_list ap; va_start(ap, fmt); vprintf(fmt, ap); va_end(ap);
  printf("\n"); fflush(stdout);
}
#define CUDX_START(n) (g_cudx_name = (n))
#define CUDX_FAIL(...) do { cudx_result("FAIL", __VA_ARGS__); exit(1); } while (0)
#define CUDX_SKIP(...) do { cudx_result("SKIP", __VA_ARGS__); exit(3); } while (0)
#define CK(x) do { cudaError_t e_ = (x); if (e_ != cudaSuccess) CUDX_FAIL("%s -> cudaError %d (%s) at line %d", #x, (int)e_, cudaGetErrorString(e_), __LINE__); } while (0)
// first CUDA call of every program: a missing device or a driver/runtime mismatch is a FAIL with the code
static inline void cudx_init(const char* name) {
  CUDX_START(name);
  int n = 0;
  cudaError_t e = cudaGetDeviceCount(&n);
  if (e != cudaSuccess || n < 1) CUDX_FAIL("no CUDA device: cudaGetDeviceCount err=%d (%s) count=%d", (int)e, cudaGetErrorString(e), n);
  e = cudaSetDevice(0);
  if (e != cudaSuccess) CUDX_FAIL("cudaSetDevice(0) err=%d (%s)", (int)e, cudaGetErrorString(e));
}
static inline double cudx_now_s() {
  struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec + ts.tv_nsec * 1e-9;
}
// --seconds N / --gib N style argument lookup: returns the value after `flag`, or dflt
static inline double cudx_arg(int argc, char** argv, const char* flag, double dflt) {
  for (int i = 1; i + 1 < argc; i++) if (!strcmp(argv[i], flag)) return atof(argv[i + 1]);
  return dflt;
}
