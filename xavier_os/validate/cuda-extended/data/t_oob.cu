// t_oob.cu - CUDX-14 control program: deliberately writes one element past the end of a device buffer.
// Purpose: a negative control for compute-sanitizer. Run bare it must "pass" silently (an out-of-bounds write inside the allocator's padding is not
//   a fault); run under `compute-sanitizer --tool memcheck` the tool must report at least one error. If the sanitizer reports 0 errors here, it is
//   not instrumenting kernels on this driver and its clean verdict on the real tests (t_streams) would be meaningless.
// Build: nvcc -arch=sm_72 -O2 t_oob.cu -o t_oob
#include "cudx.h"

__global__ void oob(int* p, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i <= n) p[i] = i;  // BUG on purpose: <= writes p[n]
}

int main() {
  cudx_init("oob");
  const int n = 1000;
  int* d;
  CK(cudaMalloc(&d, n * sizeof(int)));
  oob<<<(n + 255) / 256, 256>>>(d, n);
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  cudaFree(d);
  cudx_result("PASS", "planted out-of-bounds write executed (only a sanitizer sees it)");
  return 0;
}
