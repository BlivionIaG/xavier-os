// SPDX-License-Identifier: Apache-2.0
#include <cuda_fp16.h>
#include <cuda_runtime.h>
#include <math.h>
#include <stdint.h>

/*
 * Native Volta sm_72 kernels for xavier_lite:
 *   1. awq_gemm_f16: W4A16 dequantize-on-the-fly GEMM/GEMV with shared input tile.
 *   2. flash_attn_paged_f16: GQA paged KV-cache scaled dot-product attention with online softmax.
 */

namespace {

__global__ void awq_gemm_kernel(
    const __half *__restrict__ x,
    const int32_t *__restrict__ qweight,
    const __half *__restrict__ scales,
    const int32_t *__restrict__ qzeros,
    const __half *__restrict__ bias,
    __half *__restrict__ out,
    int batch,
    int in_features,
    int out_features,
    int num_groups) {
  const int row = blockIdx.x * blockDim.x + threadIdx.x;
  const int b = blockIdx.y;
  if (row >= out_features || b >= batch) return;

  const int packed_in = in_features >> 3;
  const int group_size = in_features / num_groups;
  const int packed_per_group = group_size >> 3;
  const __half *x_row = x + (size_t)b * (size_t)in_features;
  const int32_t *qw_row = qweight + (size_t)row * (size_t)packed_in;
  const __half *sc_row = scales + (size_t)row * (size_t)num_groups;
  const int packed_groups = (num_groups + 7) >> 3;
  const int32_t *qz_row = qzeros + (size_t)row * (size_t)packed_groups;

  float acc = 0.0f;

  if ((group_size & 7) == 0 && packed_per_group > 0) {
    for (int g = 0; g < num_groups; ++g) {
      const float sc = __half2float(sc_row[g]);
      const uint32_t qz_word = (uint32_t)qz_row[g >> 3];
      const int zp_nibble = (int)((qz_word >> ((g & 7) << 2)) & 0x0FU);
      const float zp = (float)(zp_nibble - 8);
      const int base_p = g * packed_per_group;

      float gsum = 0.0f;
      for (int p = 0; p < packed_per_group; ++p) {
        const uint32_t qw = (uint32_t)qw_row[base_p + p];
        const int base_k = (base_p + p) << 3;
        #pragma unroll
        for (int n = 0; n < 8; ++n) {
          const int w_nibble = (int)((qw >> (n << 2)) & 0x0FU);
          const float wf = (float)(w_nibble - 8) - zp;
          gsum = fmaf(wf, __half2float(x_row[base_k + n]), gsum);
        }
      }
      acc = fmaf(sc, gsum, acc);
    }
  } else {
    for (int p = 0; p < packed_in; ++p) {
      const uint32_t qw = (uint32_t)qw_row[p];
      const int base_k = p << 3;
      #pragma unroll
      for (int n = 0; n < 8; ++n) {
        const int k = base_k + n;
        const int g = k / group_size;
        const float sc = __half2float(sc_row[g]);
        const uint32_t qz_word = (uint32_t)qz_row[g >> 3];
        const int zp_nibble = (int)((qz_word >> ((g & 7) << 2)) & 0x0FU);
        const int w_nibble = (int)((qw >> (n << 2)) & 0x0FU);
        const float wf = sc * ((float)w_nibble - (float)zp_nibble);
        acc = fmaf(wf, __half2float(x_row[k]), acc);
      }
    }
  }

  if (bias != nullptr) acc += __half2float(bias[row]);
  out[(size_t)b * (size_t)out_features + (size_t)row] = __float2half(acc);
}

/* One block per (batch, head), 1 thread per head_dim lane (up to 256) */
__global__ void flash_attn_paged_kernel(
    const __half *__restrict__ q,
    const __half *__restrict__ k,
    const __half *__restrict__ v,
    const int32_t *__restrict__ page_table,
    __half *__restrict__ out,
    int batch,
    int num_heads,
    int num_kv_heads,
    int head_dim,
    int num_blocks,
    int block_size,
    int max_blocks) {
  const int b = blockIdx.y;
  const int h = blockIdx.x;
  const int d = threadIdx.x;
  if (b >= batch || h >= num_heads) return;

  const int gqa_ratio = num_heads / num_kv_heads;
  const int kv_h = h / gqa_ratio;
  const float scale = rsqrtf((float)head_dim);

  __shared__ float q_sh[256];
  __shared__ float acc_sh[256];
  __shared__ float red_sh[256];
  __shared__ float m_shared;
  __shared__ float l_shared;

  if (d < head_dim) {
    q_sh[d] = __half2float(q[((size_t)b * (size_t)num_heads + (size_t)h) * (size_t)head_dim + (size_t)d]);
    acc_sh[d] = 0.0f;
  }
  if (d == 0) {
    m_shared = -INFINITY;
    l_shared = 0.0f;
  }
  __syncthreads();

  const int32_t *pt_row = page_table + (size_t)b * (size_t)max_blocks;
  const size_t kv_stride_block = (size_t)block_size * (size_t)num_kv_heads * (size_t)head_dim;
  const size_t kv_stride_tok = (size_t)num_kv_heads * (size_t)head_dim;

  for (int bi = 0; bi < max_blocks; ++bi) {
    const int32_t blk_id = pt_row[bi];
    if (blk_id < 0 || blk_id >= num_blocks) continue;

    for (int t = 0; t < block_size; ++t) {
      const size_t kv_off = (size_t)blk_id * kv_stride_block + (size_t)t * kv_stride_tok + (size_t)kv_h * (size_t)head_dim;
      float partial = 0.0f;
      if (d < head_dim) partial = q_sh[d] * __half2float(k[kv_off + (size_t)d]);
      red_sh[d] = partial;
      __syncthreads();

      for (int stride = blockDim.x >> 1; stride > 0; stride >>= 1) {
        if (d < stride) red_sh[d] += red_sh[d + stride];
        __syncthreads();
      }

      const float score = red_sh[0] * scale;
      const float old_m = m_shared;
      const float new_m = fmaxf(old_m, score);
      const float exp_old = isinf(old_m) ? 0.0f : expf(old_m - new_m);
      const float exp_cur = expf(score - new_m);

      if (d < head_dim) {
        const float vv = __half2float(v[kv_off + (size_t)d]);
        acc_sh[d] = acc_sh[d] * exp_old + exp_cur * vv;
      }
      if (d == 0) {
        l_shared = l_shared * exp_old + exp_cur;
        m_shared = new_m;
      }
      __syncthreads();
    }
  }

  if (d < head_dim) {
    const float inv_l = (l_shared > 0.0f) ? (1.0f / l_shared) : 0.0f;
    out[((size_t)b * (size_t)num_heads + (size_t)h) * (size_t)head_dim + (size_t)d] =
        __float2half(acc_sh[d] * inv_l);
  }
}

}  // namespace

extern "C" int awq_gemm_f16(
    const void *x,
    const void *qweight,
    const void *scales,
    const void *qzeros,
    const void *bias,
    void *out,
    int batch,
    int in_features,
    int out_features,
    int num_groups,
    cudaStream_t stream) {
  if (!x || !qweight || !scales || !qzeros || !out ||
      batch <= 0 || in_features <= 0 || out_features <= 0 || num_groups <= 0) {
    return -1;
  }
  const int threads = 128;
  dim3 block(threads, 1, 1);
  dim3 grid((out_features + threads - 1) / threads, batch, 1);
  awq_gemm_kernel<<<grid, block, 0, stream>>>(
      (const __half *)x,
      (const int32_t *)qweight,
      (const __half *)scales,
      (const int32_t *)qzeros,
      (const __half *)bias,
      (__half *)out,
      batch,
      in_features,
      out_features,
      num_groups);
  return cudaGetLastError() == cudaSuccess ? 0 : -2;
}

extern "C" int flash_attn_paged_f16(
    const void *q,
    const void *k,
    const void *v,
    const void *page_table,
    void *out,
    int batch,
    int num_heads,
    int num_kv_heads,
    int head_dim,
    int num_blocks,
    int block_size,
    int max_blocks,
    cudaStream_t stream) {
  if (!q || !k || !v || !page_table || !out ||
      batch <= 0 || num_heads <= 0 || num_kv_heads <= 0 ||
      head_dim <= 0 || head_dim > 256 || num_blocks <= 0 ||
      block_size <= 0 || max_blocks <= 0 || (num_heads % num_kv_heads) != 0) {
    return -1;
  }
  int threads = 32;
  while (threads < head_dim) threads <<= 1;
  dim3 block(threads, 1, 1);
  dim3 grid(num_heads, batch, 1);
  flash_attn_paged_kernel<<<grid, block, 0, stream>>>(
      (const __half *)q,
      (const __half *)k,
      (const __half *)v,
      (const int32_t *)page_table,
      (__half *)out,
      batch,
      num_heads,
      num_kv_heads,
      head_dim,
      num_blocks,
      block_size,
      max_blocks);
  return cudaGetLastError() == cudaSuccess ? 0 : -2;
}
