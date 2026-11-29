// t_coop.cu - CUDX-06: cooperative groups (tiled partitions always, grid-wide sync when the device supports cooperative launch).
// Purpose: warp-tile shuffle reduction via cg::tiled_partition<32>, block-level cg::this_thread_block().sync(), and a cg::this_grid().sync()
//   kernel launched with cudaLaunchCooperativeKernel (all resident blocks: SMs x occupancy).
// Why: grid sync is the part of cooperative groups that needs driver support (cudaDevAttrCooperativeLaunch). SKIP-free: if the attribute is 0
//   the grid part is reported as `grid_sync=unsupported` and the result is WARN, never silently PASS.
// Build: nvcc -arch=sm_72 -O2 t_coop.cu -o t_coop
#include "cudx.h"
#include <cooperative_groups.h>
namespace cg = cooperative_groups;

__global__ void tile_sum(const int* in, int* out, int n) {
  cg::thread_block blk = cg::this_thread_block();
  cg::thread_block_tile<32> tile = cg::tiled_partition<32>(blk);
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  int v = i < n ? in[i] : 0;
  for (int off = tile.size() / 2; off > 0; off >>= 1) v += tile.shfl_down(v, off);
  if (tile.thread_rank() == 0) atomicAdd(out, v);
  blk.sync();
}

__global__ void grid_phase(int* a, int* b, int n) {
  cg::grid_group g = cg::this_grid();
  for (int i = g.thread_rank(); i < n; i += g.size()) a[i] = i;
  g.sync();  // every element of a[] written by any block is visible below
  for (int i = g.thread_rank(); i < n; i += g.size()) b[i] = a[(i + 12345) % n];
}

int main() {
  cudx_init("coop");
  const int n = 1 << 20;
  int *in, *out;
  CK(cudaMallocManaged(&in, n * sizeof(int)));
  CK(cudaMallocManaged(&out, sizeof(int)));
  long long want = 0;
  for (int i = 0; i < n; i++) { in[i] = i % 7; want += in[i]; }
  *out = 0;
  tile_sum<<<n / 256, 256>>>(in, out, n);
  CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  if (*out != want) CUDX_FAIL("tiled_partition<32> shfl reduction %d != %lld", *out, want);
  cudx_info("tile_reduce ok sum=%d", *out);

  int coop = 0, sms = 0;
  CK(cudaDeviceGetAttribute(&coop, cudaDevAttrCooperativeLaunch, 0));
  CK(cudaDeviceGetAttribute(&sms, cudaDevAttrMultiProcessorCount, 0));
  if (!coop) {
    cudx_result("WARN", "tiled partition reduce PASS; grid_sync=unsupported (cudaDevAttrCooperativeLaunch=0)");
    return 0;
  }
  int bpsm = 0;
  CK(cudaOccupancyMaxActiveBlocksPerMultiprocessor(&bpsm, grid_phase, 256, 0));
  int blocks = bpsm * sms;
  int *a, *b;
  CK(cudaMallocManaged(&a, n * sizeof(int)));
  CK(cudaMallocManaged(&b, n * sizeof(int)));
  int nn = n;
  void* args[] = {&a, &b, &nn};
  cudaError_t e = cudaLaunchCooperativeKernel((void*)grid_phase, dim3(blocks), dim3(256), args, 0, 0);
  if (e != cudaSuccess) CUDX_FAIL("cudaLaunchCooperativeKernel(%d blocks) -> %d (%s)", blocks, (int)e, cudaGetErrorString(e));
  CK(cudaDeviceSynchronize());
  for (int i = 0; i < n; i += 997)
    if (b[i] != (i + 12345) % n) CUDX_FAIL("grid.sync(): b[%d]=%d expected %d", i, b[i], (i + 12345) % n);
  cudx_result("PASS", "tile reduce + grid.sync() cooperative launch (%d blocks = %d SMs x %d resident)", blocks, sms, bpsm);
  return 0;
}
