// Xavier (sm_72, Volta-class GV10B) FlashAttention forward pass.
//
// ABI: xavier_fa_forward (see signature at the bottom of the file).
//   Q,O  : __half [batch, heads, seq_q, dim]  contiguous
//   K,V  : __half [batch, heads, seq_k, dim]  contiguous
//   LSE  : float  [batch, heads, seq_q]       natural-log log-sum-exp of scaled scores
//   causal: 0 = no mask; 1 = bottom-right (key j visible to query i iff j <= i + (seq_k - seq_q));
//           2 = top-left (j <= i, SDPA is_causal=True for any seq_q/seq_k).
//   Rows with no visible key: O = 0, LSE = -INFINITY.
//   GQA/MQA (xavier_fa_forward_gqa): heads_q query heads share heads_k key/value heads; query head h reads K/V head
//   h / (heads_q / heads_k) (repeat_interleave convention). K/V are [batch, heads_k, seq_k, dim]; LSE/O stay per query head.
//
//   Dropout (xavier_fa_forward_dropout_gqa, contract in xavier_flash.h): softmax statistics (m, l, LSE) use the undropped
//   probabilities. After P = exp2(S - m) is formed in FP32, dropped elements are zeroed before the FP16 cast (kept elements
//   stay in [0, 1], so no FP16 overflow is possible) and the 1/(1-p) factor is applied once in the FP32 epilogue
//   O = (sum_j M_ij P_ij V_j) * (1/(1-p)) / l. The mask is Philox4x32-10 evaluated per element at the absolute stream index
//   offset + ((b * heads + h) * seq_q + i) * seq_k + j, so it does not depend on tiling and backward recomputes it exactly.
//   The no-dropout instantiation is the unchanged kernel (DROP == false removes all dropout code at compile time).
//   Device-resident state (xavier_fa_forward_dropout_gqa_device, contract in xavier_flash.h): the same DROP == true kernels
//   load seed and offset from two device words once per thread at kernel entry (never inside the tile loops), i.e. when the
//   kernel executes, in stream order; the by-value call passes them as kernel arguments instead. All code after that point is
//   shared, so equal values give bitwise equal results. The host never reads the words, so it cannot range-check
//   offset + count; that remains the caller's contract.
//
// Algorithm (FlashAttention-1/2 style, V100 lineage):
//   * One CTA = 4 warps = 64 query rows; each warp owns 16 query rows.
//   * Q tile is staged once in shared memory; K/V are streamed in 32-key tiles.
//   * S = Q K^T and O += P V use Volta tensor cores (WMMA m16n16k16, half in, FP32 accumulate).
//   * Online (streaming) softmax in the exp2 domain, FP32 running max / sum / O accumulator.
//     The S scores and the O accumulator stay in the WMMA accumulator fragments across the tile
//     loop; per-row statistics live in the four lanes that share a row (xor 2 and xor 8 reductions).
//     Only P is staged through shared memory (as halves) for the matrix_a load.
//   * P (probabilities, <= 1) is rounded to half for the PV tensor-core product, as in the
//     reference FlashAttention kernels; the softmax denominator is accumulated in FP32 from
//     the un-rounded probabilities.
//   * Only O(tile) shared memory is used; no S_q x S_k storage anywhere.
//   * Causal CTAs skip key tiles that are entirely masked for the whole CTA and the heaviest
//     (last) query tiles are scheduled first.
//
// Supported: 1 <= dim <= 256 (any value, zero-padded internally to 32/64/128/192/256), any
// seq_q/seq_k >= 0, batch*heads of any size. Static shared memory <= 44032 bytes for every
// instantiation (no opt-in attribute needed):
//   dim <=  32/64/128 : 4 warps / 64 query rows, 32-key tiles (<=128 path).
//   dim <= 192 / 256  : 2 warps / 32 query rows, 16-key tiles. The Q tile alone (rows x padded dim)
//     plus separate K and V tiles would exceed 48 KB with 64 rows or 32-key tiles, so rows and
//     keys per tile are halved; the O accumulator (16 rows x DP floats per warp, 8*DP/16 regs
//     per lane: 128 at DP=256) stays in registers. Smem: 38400 B (DP=256), 30208 B (DP=192).
//
// Status: tensor-core tiled implementation compiled for sm_72, not benchmarked.
// Not a scalar per-query kernel. Known remaining optimisation headroom (all unmeasured):
// register-staged double buffering of K/V, Q fragments held in registers, 64-key tiles for
// dim <= 64, raw mma.sync to avoid the shared-memory round trip for O rescale.
//
// Build (CUDA 12.6 on Xavier):
//   nvcc -O3 -std=c++17 -arch=sm_72 -lineinfo -c forward.cu -o forward.o
//   (add -Xptxas -v to inspect registers/spills; -shared -Xcompiler -fPIC for a .so)

#include "xavier_flash.h"

#include <cuda_runtime.h>
#include <cuda_fp16.h>
#include <mma.h>

#include <cmath>
#include <cstddef>
#include <cstdint>

namespace {

using namespace nvcuda;

constexpr int kMaxDim = 256;
constexpr unsigned kFull = 0xffffffffu;
constexpr float kLog2e = 1.4426950408889634f;
constexpr float kLn2 = 0.6931471805599453f;

// Dropout parameters, passed by value to the kernel (seed / offset are replaced by device words in the *_device entry
// points, see DropoutDeviceState; the library keeps no RNG state of its own). scale == 1 / (1 - p) in FP32.
struct DropoutArgs {
  unsigned long long seed;    // Philox key = (low32, high32)
  unsigned long long offset;  // stream index of attention element (b = 0, h = 0, i = 0, j = 0)
  float p;                    // drop probability, 0 < p < 1 when dropout is active
  float scale;                // 1 / (1 - p)
};

// Device-resident Philox state of the *_device entry points: both pointers are non-null (checked on the host before the
// launch) and replace DropoutArgs::seed / ::offset, or both are null (by-value call, or no dropout). Each thread loads the
// two words once at kernel entry; the library never writes them and never reads them on the host.
struct DropoutDeviceState {
  const unsigned long long* seed;
  const unsigned long long* offset;
};

// Philox4x32-10 (Salmon, Moraes, Dror, Shaw, "Parallel random numbers: as easy as 1, 2, 3", SC'11; same multipliers,
// Weyl key increments and round count as Random123 and cuRAND's curandStatePhilox4_32_10_t). Returns whether the attention
// element at stream index n is kept: 32-bit output word (n % 4) of the block with counter (low32(n/4), high32(n/4), 0, 0),
// u = fmaf(float(word), 2^-32, 2^-33) (the curand_uniform formula, FMA pinned explicitly), kept iff u > p.
// This function is duplicated verbatim in backward.cu (the two files are staged and compiled separately); selftest.cu checks
// both against an independent host implementation and the cuRAND device API.
__device__ __forceinline__ bool dropout_keep(const DropoutArgs& d, unsigned long long n) {
  unsigned c0 = static_cast<unsigned>(n >> 2), c1 = static_cast<unsigned>(n >> 34), c2 = 0u, c3 = 0u;
  unsigned k0 = static_cast<unsigned>(d.seed), k1 = static_cast<unsigned>(d.seed >> 32);
#pragma unroll
  for (int r = 0; r < 10; ++r) {
    const unsigned hi0 = __umulhi(0xD2511F53u, c0), lo0 = 0xD2511F53u * c0;
    const unsigned hi1 = __umulhi(0xCD9E8D57u, c2), lo1 = 0xCD9E8D57u * c2;
    c0 = hi1 ^ c1 ^ k0;
    c1 = lo1;
    c2 = hi0 ^ c3 ^ k1;
    c3 = lo0;
    k0 += 0x9E3779B9u;
    k1 += 0xBB67AE85u;
  }
  const unsigned sel = static_cast<unsigned>(n & 3ull);
  const unsigned w = sel == 0u ? c0 : (sel == 1u ? c1 : (sel == 2u ? c2 : c3));
  const float u = __fmaf_rn(__uint2float_rn(w), 0x1p-32f, 0x1p-33f);
  return u > d.p;
}

template <int DP, int WARPS, int BC>
struct Smem {
  static constexpr int ldq = DP + 8;  // halves; multiple of 8 (WMMA ldm), breaks bank patterns
  static_assert(BC == 16 || BC == 32, "key tile must be 1 or 2 WMMA blocks");
  __half q[WARPS * 16 * ldq];
  __half k[BC * ldq];
  __half v[BC * ldq];
  // P probabilities (16 x BC halves per warp) reuse the Q rows: Q is in fragments for the whole tile loop,
  // so its staging area is dead until the epilogue stages the output over it. Row stride ldq.
};
static_assert(sizeof(Smem<128, 4, 32>) <= 48 * 1024, "static shared memory must fit in 48 KB");
static_assert(sizeof(Smem<192, 2, 16>) <= 48 * 1024, "static shared memory must fit in 48 KB");
static_assert(sizeof(Smem<256, 2, 16>) <= 48 * 1024, "static shared memory must fit in 48 KB");
// WMMA needs 32-byte aligned fragment pointers: every sub-array offset must be a multiple of 32 B.
static_assert((16 * (256 + 8) * 2) % 32 == 0 && (16 * (192 + 8) * 2) % 32 == 0 &&
                  (16 * (128 + 8) * 2) % 32 == 0,
              "smem tile alignment");

// Copies `rows_valid` rows (row stride `dim` halves) into a [ROWS][DP+8] smem tile,
// zero-filling rows >= rows_valid and columns >= dim.
template <int DP, int ROWS, int NT>
__device__ __forceinline__ void load_tile(__half* dst, const __half* __restrict__ src,
                                          int rows_valid, int dim, bool vec, int tid) {
  constexpr int ld = DP + 8;
  if (vec) {  // dim % 8 == 0, src 16-byte aligned (host-checked)
    constexpr int kChunks = DP / 8;
    constexpr int kIters = (ROWS * kChunks) / NT;
    static_assert((ROWS * kChunks) % NT == 0, "smem tile must divide evenly across threads");
    if constexpr (kIters <= 4) {
      // Issue every load before the first store: each STS depends on its LDG, so an interleaved
      // load/store sequence serialises the L1/L2 latencies (measured: ~330 cycles per tile of
      // exposed stall, ~40% of the kernel's time even when the source is cache-resident). At
      // d64/d128 the whole tile is 2-4 uint4s per thread, so all the latencies overlap and only
      // one is exposed. Transient registers only; the store loop frees them.
      uint4 vals[kIters];
#pragma unroll
      for (int i = 0; i < kIters; ++i) {
        const int idx = tid + i * NT;
        const int r = idx / kChunks;
        const int col = (idx % kChunks) * 8;
        vals[i] = make_uint4(0u, 0u, 0u, 0u);
        if (r < rows_valid && col < dim) {
          vals[i] = __ldg(reinterpret_cast<const uint4*>(src + static_cast<size_t>(r) * dim + col));
        }
      }
#pragma unroll
      for (int i = 0; i < kIters; ++i) {
        const int idx = tid + i * NT;
        const int r = idx / kChunks;
        const int col = (idx % kChunks) * 8;
        *reinterpret_cast<uint4*>(dst + r * ld + col) = vals[i];
      }
    } else {
      // d192/d256 (2 warps) need 6-8 chunks per thread; staging the whole tile would cost 24-32
      // transient registers and push those instantiations (already at 255 registers) into more
      // spills, so keep the streaming form there.
      for (int idx = tid; idx < ROWS * kChunks; idx += NT) {
        const int r = idx / kChunks;
        const int col = (idx % kChunks) * 8;
        uint4 val = make_uint4(0u, 0u, 0u, 0u);
        if (r < rows_valid && col < dim) {
          val = __ldg(reinterpret_cast<const uint4*>(src + static_cast<size_t>(r) * dim + col));
        }
        *reinterpret_cast<uint4*>(dst + r * ld + col) = val;
      }
    }
  } else {
    for (int idx = tid; idx < ROWS * DP; idx += NT) {
      const int r = idx / DP;
      const int c = idx % DP;
      __half val = __float2half(0.f);
      if (r < rows_valid && c < dim) val = __ldg(src + static_cast<size_t>(r) * dim + c);
      dst[r * ld + c] = val;
    }
  }
}

template <int DP, int WARPS, int BC, bool DROP>
__global__ void __launch_bounds__(WARPS * 32, DP <= 64 ? 3 : 2)
xavier_fa_fwd_kernel(const __half* __restrict__ q, const __half* __restrict__ k,
                     const __half* __restrict__ v, __half* __restrict__ out,
                     float* __restrict__ lse, long long bh_count, int heads, int heads_k, int group, int seq_q,
                     int seq_k, int dim, float scale, int causal, int vec, const DropoutArgs drop_in,
                     const DropoutDeviceState dev) {
  constexpr int kThreads = WARPS * 32;
  constexpr int kBr = WARPS * 16;    // query rows per CTA
  constexpr int kBc = BC;            // keys per streamed tile
  constexpr int ldq = Smem<DP, WARPS, BC>::ldq;
  constexpr int kKSteps = DP / 16;   // k-steps of QK^T and output column chunks of PV
  constexpr int kNBlocks = kBc / 16; // 16-key blocks per tile
  __shared__ __align__(128) Smem<DP, WARPS, BC> sm;

  const int tid = threadIdx.x;
  const int warp = tid >> 5;
  const int lane = tid & 31;
  // WMMA m16n16k16 accumulator element mapping (probe-verified on this board): lane l = 4*g + tg owns
  // element e at row rbase + 2*((e>>1)&1) and column cbase + (e&1) + 4*(e>>2), where
  // rbase = 8*(g&1) + 4*((g>>2)&1) + (tg&1), cbase = 8*((g>>1)&1) + 2*(tg>>1).
  // The four lanes sharing a row are lane, lane^2, lane^8, lane^10.
  const int g = lane >> 2;
  const int tg = lane & 3;
  const int rbase = 8 * (g & 1) + 4 * ((g >> 2) & 1) + (tg & 1);
  const int cbase = 8 * ((g >> 1) & 1) + 2 * (tg >> 1);

  // Heaviest causal tiles first.
  const int q_tile = static_cast<int>(gridDim.x) - 1 - static_cast<int>(blockIdx.x);
  const int q0 = q_tile * kBr;
  const int rows_valid_q = min(kBr, seq_q - q0);
  const long long diff = causal == 2 ? 0 : static_cast<long long>(seq_k) - seq_q;
  const float sl2 = scale * kLog2e;

  // Philox state: by-value kernel arguments, or the two device words (device-state entry points). Resolved once per thread
  // here, into registers, so the tile loops never touch global memory for it; the loads execute with the kernel, i.e. after
  // all earlier work in the stream. dev.seed is kernel-uniform (null or non-null for every thread of the launch).
  [[maybe_unused]] DropoutArgs drop = drop_in;
  if constexpr (DROP) {
    if (dev.seed != nullptr) {
      drop.seed = *dev.seed;
      drop.offset = *dev.offset;
    }
  }

  int kv_end = seq_k;
  if (causal) {
    const long long last_row = static_cast<long long>(q0) + rows_valid_q - 1;
    long long lim = last_row + diff + 1;
    lim = lim < 0 ? 0 : lim;
    kv_end = lim < seq_k ? static_cast<int>(lim) : seq_k;
  }
  const int n_tiles = kv_end / kBc + ((kv_end % kBc) != 0 ? 1 : 0);  // no int overflow near INT_MAX

  // Global query row of this lane's element e: q0 + warp*16 + rbase + 2*((e>>1)&1).
  const long long row_base = static_cast<long long>(q0) + warp * 16 + rbase;
  __half* p_w = sm.q + warp * 16 * ldq;  // P halves for the matrix_a load, reusing this warp's Q rows (row stride ldq)

  for (long long bh = blockIdx.y; bh < bh_count; bh += gridDim.y) {
    const __half* qb = q + (bh * seq_q + q0) * dim;
    // Key/value (batch, head) slice of this query slice; group == 1 and heads_k == heads give kv_bh == bh.
    const long long kv_bh = (bh / heads) * heads_k + (bh % heads) / group;
    // K/V pointers are formed only inside the tile loop (n_tiles > 0 implies seq_k > 0, so they
    // are non-null); with seq_k == 0 no arithmetic is ever done on a possibly-null k/v.

    __syncthreads();  // previous bh iteration finished with smem
    load_tile<DP, kBr, kThreads>(sm.q, qb, rows_valid_q, dim, vec != 0, tid);
    __syncthreads();  // Q staging complete for all warps
    // Q is invariant across the key-tile loop: load its fragments once into registers instead of
    // re-reading shared memory for every tile.
    wmma::fragment<wmma::matrix_a, 16, 16, 16, __half, wmma::row_major> fq[kKSteps];
#pragma unroll
    for (int dk = 0; dk < kKSteps; ++dk)
      wmma::load_matrix_sync(fq[dk], sm.q + warp * 16 * ldq + dk * 16, ldq);

    float m[2] = {-INFINITY, -INFINITY};  // running max per owned row (rbase, rbase+2)
    float l[2] = {0.f, 0.f};              // running softmax denominator per owned row
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> o[kKSteps];
#pragma unroll
    for (int i = 0; i < kKSteps; ++i) wmma::fill_fragment(o[i], 0.f);

    for (int t = 0; t < n_tiles; ++t) {
      const int kv0 = t * kBc;
      __syncthreads();  // all warps done with the previous K/V tile (and Q load complete for t == 0)
      const int rows_valid_k = min(kBc, seq_k - kv0);
      const __half* kt = k + (kv_bh * seq_k + kv0) * dim;
      const __half* vt = v + (kv_bh * seq_k + kv0) * dim;
      load_tile<DP, kBc, kThreads>(sm.k, kt, rows_valid_k, dim, vec != 0, tid);
      load_tile<DP, kBc, kThreads>(sm.v, vt, rows_valid_k, dim, vec != 0, tid);
      __syncthreads();

      // ---- S = Q K^T (16 x kBc per warp), FP32 accumulate; stays in registers ----
      wmma::fragment<wmma::accumulator, 16, 16, 16, float> sacc[kNBlocks];
#pragma unroll
      for (int nb = 0; nb < kNBlocks; ++nb) wmma::fill_fragment(sacc[nb], 0.f);
#pragma unroll
      for (int dk = 0; dk < kKSteps; ++dk) {
#pragma unroll
        for (int nb = 0; nb < kNBlocks; ++nb) {
          wmma::fragment<wmma::matrix_b, 16, 16, 16, __half, wmma::col_major> fb;
          wmma::load_matrix_sync(fb, sm.k + nb * 16 * ldq + dk * 16, ldq);
          wmma::mma_sync(sacc[nb], fq[dk], fb, sacc[nb]);
        }
      }

      // ---- online softmax in the accumulator layout: element e of fragment nb is row
      // rbase + 2*((e>>1)&1), column nb*16 + cbase + (e&1) + 4*(e>>2); the four lanes sharing
      // a row reduce with xor 2 and xor 8 ----
      float mx[2] = {-INFINITY, -INFINITY};
#pragma unroll
      for (int nb = 0; nb < kNBlocks; ++nb)
#pragma unroll
        for (int e = 0; e < 8; ++e) {
          const int r = (e >> 1) & 1;
          const long long grow = row_base + 2 * r;
          const long long j = static_cast<long long>(kv0) + nb * 16 + cbase + (e & 1) + 4 * (e >> 2);
          const bool valid = grow < seq_q && j < seq_k && (!causal || j <= grow + diff);
          const float val = valid ? sacc[nb].x[e] * sl2 : -INFINITY;
          sacc[nb].x[e] = val;  // masked/scaled score, consumed by the exponent step below
          mx[r] = fmaxf(mx[r], val);
        }
#pragma unroll
      for (int r = 0; r < 2; ++r) {
        mx[r] = fmaxf(mx[r], __shfl_xor_sync(kFull, mx[r], 2));
        mx[r] = fmaxf(mx[r], __shfl_xor_sync(kFull, mx[r], 8));
      }
      float m_use[2], alpha[2];
#pragma unroll
      for (int r = 0; r < 2; ++r) {
        const float m_new = fmaxf(m[r], mx[r]);
        m_use[r] = (m_new == -INFINITY) ? 0.f : m_new;  // avoid (-inf) - (-inf)
        alpha[r] = exp2f(m[r] - m_use[r]);              // m = -inf -> 0
        m[r] = m_new;
      }
      float psum[2] = {0.f, 0.f};
#pragma unroll
      for (int nb = 0; nb < kNBlocks; ++nb)
#pragma unroll
        for (int e = 0; e < 8; ++e) {
          const int r = (e >> 1) & 1;
          const float p = exp2f(sacc[nb].x[e] - m_use[r]);  // masked (-inf) -> 0
          sacc[nb].x[e] = p;
          psum[r] += p;
        }
#pragma unroll
      for (int r = 0; r < 2; ++r) {
        psum[r] += __shfl_xor_sync(kFull, psum[r], 2);
        psum[r] += __shfl_xor_sync(kFull, psum[r], 8);
        l[r] = l[r] * alpha[r] + psum[r];
      }

      // ---- P: probabilities into the per-warp staging buffer for the matrix_a load ----
#pragma unroll
      for (int nb = 0; nb < kNBlocks; ++nb)
#pragma unroll
        for (int e = 0; e < 8; ++e) {
          float pv = sacc[nb].x[e];
          if constexpr (DROP) {
            // Only positive probabilities can survive; masked / padded / underflowed entries are 0 and need no draw.
            if (pv > 0.f) {
              const long long grow = row_base + 2 * ((e >> 1) & 1);
              const unsigned long long col_abs =
                  static_cast<unsigned long long>(kv0 + nb * 16 + cbase + (e & 1) + 4 * (e >> 2));
              const unsigned long long n =
                  drop.offset +
                  (static_cast<unsigned long long>(bh) * static_cast<unsigned long long>(seq_q) +
                   static_cast<unsigned long long>(grow)) *
                      static_cast<unsigned long long>(seq_k) +
                  col_abs;
              if (!dropout_keep(drop, n)) pv = 0.f;
            }
          }
          p_w[(rbase + 2 * ((e >> 1) & 1)) * ldq + nb * 16 + cbase + (e & 1) + 4 * (e >> 2)] =
              __float2half(pv);
        }
      __syncwarp();

      // ---- O = alpha * O + P V, all in accumulator fragments ----
      wmma::fragment<wmma::matrix_a, 16, 16, 16, __half, wmma::row_major> fp[kNBlocks];
#pragma unroll
      for (int kb2 = 0; kb2 < kNBlocks; ++kb2) wmma::load_matrix_sync(fp[kb2], p_w + kb2 * 16, ldq);
#pragma unroll
      for (int dc = 0; dc < kKSteps; ++dc) {
#pragma unroll
        for (int e = 0; e < 8; ++e) o[dc].x[e] *= alpha[(e >> 1) & 1];
#pragma unroll
        for (int kb2 = 0; kb2 < kNBlocks; ++kb2) {
          wmma::fragment<wmma::matrix_b, 16, 16, 16, __half, wmma::row_major> fv;
          wmma::load_matrix_sync(fv, sm.v + kb2 * 16 * ldq + dc * 16, ldq);
          wmma::mma_sync(o[dc], fp[kb2], fv, o[dc]);
        }
      }
    }

    // ---- epilogue: normalise, stage through this warp's own Q rows, coalesced store ----
    float inv_l[2];
#pragma unroll
    for (int r = 0; r < 2; ++r) {
      inv_l[r] = (l[r] > 0.f) ? 1.f / l[r] : 0.f;
      if constexpr (DROP) inv_l[r] *= drop.scale;  // 1/(1-p) applied once, in FP32
    }
    __syncthreads();  // every warp finished the tile loop, so its P reads from sm.q are done before the output stage reuses those rows
    __half* stage = sm.q + (warp * 16) * ldq;
#pragma unroll
    for (int dc = 0; dc < kKSteps; ++dc)
#pragma unroll
      for (int e = 0; e < 8; ++e)
        stage[(rbase + 2 * ((e >> 1) & 1)) * ldq + dc * 16 + cbase + (e & 1) + 4 * (e >> 2)] =
            __float2half(l[(e >> 1) & 1] > 0.f ? o[dc].x[e] * inv_l[(e >> 1) & 1] : 0.f);  // fully masked row: exactly 0
    // Exactly one lane per row group owns both LSE entries: bit 1 of g and of tg clear.
    if ((g & 2) == 0 && (tg & 2) == 0) {
#pragma unroll
      for (int r = 0; r < 2; ++r) {
        const long long grow = row_base + 2 * r;
        if (grow < seq_q)
          lse[bh * seq_q + grow] = (l[r] > 0.f) ? (m[r] + log2f(l[r])) * kLn2 : -INFINITY;
      }
    }
    __syncwarp();
    for (int rr = 0; rr < 16; ++rr) {
      const long long gi = static_cast<long long>(q0) + warp * 16 + rr;
      if (gi >= seq_q) break;
      __half* orow = out + (bh * seq_q + gi) * dim;
      const __half* srow = stage + rr * ldq;
      if (vec) {
        for (int c8 = lane; c8 < dim / 8; c8 += 32)
          *reinterpret_cast<uint4*>(orow + c8 * 8) = *reinterpret_cast<const uint4*>(srow + c8 * 8);
      } else {
        for (int c = lane; c < dim; c += 32) orow[c] = srow[c];
      }
    }
  }
}

bool overlaps(const void* a, size_t a_bytes, const void* b, size_t b_bytes) {
  const uintptr_t pa = reinterpret_cast<uintptr_t>(a), pb = reinterpret_cast<uintptr_t>(b);
  return pa < pb + b_bytes && pb < pa + a_bytes;
}

template <int DP, int WARPS, int BC, bool DROP>
cudaError_t launch(const __half* q, const __half* k, const __half* v, __half* out, float* lse,
                   long long bh, int heads, int heads_k, int seq_q, int seq_k, int dim_, float scale, int causal,
                   int vec, const DropoutArgs& drop, const DropoutDeviceState& dev, cudaStream_t stream) {
  constexpr int kBr = WARPS * 16;
  const unsigned q_tiles = static_cast<unsigned>((static_cast<long long>(seq_q) + kBr - 1) / kBr);
  const unsigned gy = static_cast<unsigned>(bh < 65535 ? bh : 65535);
  xavier_fa_fwd_kernel<DP, WARPS, BC, DROP><<<dim3(q_tiles, gy, 1), dim3(WARPS * 32, 1, 1), 0, stream>>>(
      q, k, v, out, lse, bh, heads, heads_k, heads / heads_k, seq_q, seq_k, dim_, scale, causal, vec, drop, dev);
  return cudaGetLastError();
}

template <bool DROP>
cudaError_t dispatch(const __half* q, const __half* k, const __half* v, __half* out, float* lse, long long bh,
                     int heads, int heads_k, int seq_q, int seq_k, int dim, float scale, int causal, int vec,
                     const DropoutArgs& drop, const DropoutDeviceState& dev, cudaStream_t stream) {
  if (dim <= 32) return launch<32, 4, 32, DROP>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, drop, dev, stream);
  if (dim <= 64) return launch<64, 4, 32, DROP>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, drop, dev, stream);
  if (dim <= 128) return launch<128, 4, 32, DROP>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, drop, dev, stream);
  if (dim <= 192) return launch<192, 2, 16, DROP>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, drop, dev, stream);
  return launch<256, 2, 16, DROP>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, drop, dev, stream);
}

bool mul_ok(unsigned long long a, unsigned long long b, unsigned long long* r) {
  if (a != 0 && b > UINT64_MAX / a) return false;
  *r = a * b;
  return true;
}

// [p, p + bytes) must not wrap around the address space.
bool range_ok(const void* p, size_t bytes) {
  return bytes <= UINTPTR_MAX - reinterpret_cast<uintptr_t>(p);
}

}  // namespace

// drop == nullptr is the unchanged no-dropout path (dev must then be nullptr); otherwise *drop is already range-checked
// (0 < p < 1). dev == nullptr: drop->seed / drop->offset are the by-value Philox state; dev != nullptr: the state lives in
// the two device words of *dev (drop->seed / drop->offset are ignored) and is only read by the kernels.
static cudaError_t forward_impl(const __half* q, const __half* k, const __half* v, __half* out, float* lse, int batch,
                                int heads, int heads_k, int seq_q, int seq_k, int dim, float scale, int causal,
                                cudaStream_t stream, const DropoutArgs* drop, const DropoutDeviceState* dev) {
  if (batch < 0 || heads < 0 || heads_k < 0 || seq_q < 0 || seq_k < 0 || dim < 1 || dim > kMaxDim)
    return cudaErrorInvalidValue;
  // heads == 0 needs heads_k == 0; otherwise heads must be a positive multiple of heads_k.
  if (heads == 0 ? heads_k != 0 : (heads_k == 0 || heads % heads_k != 0)) return cudaErrorInvalidValue;
  if (causal < 0 || causal > 2) return cudaErrorInvalidValue;
  if (!std::isfinite(scale)) return cudaErrorInvalidValue;
  const long long bh = static_cast<long long>(batch) * heads;
  if (bh == 0 || seq_q == 0) return cudaSuccess;  // nothing to produce

  if (q == nullptr || out == nullptr || lse == nullptr) return cudaErrorInvalidValue;
  if (seq_k > 0 && (k == nullptr || v == nullptr)) return cudaErrorInvalidValue;

  // Tensor sizes must be representable: element counts and byte sizes without 64-bit overflow,
  // byte sizes within INT64_MAX (the kernel indexes with long long), and no address-range wrap.
  const unsigned long long ubh = static_cast<unsigned long long>(bh);
  const unsigned long long ubh_kv = static_cast<unsigned long long>(batch) * static_cast<unsigned long long>(heads_k);
  unsigned long long q_elems = 0, kv_elems = 0, lse_elems = 0;
  if (!mul_ok(ubh, static_cast<unsigned long long>(seq_q), &lse_elems) ||
      !mul_ok(lse_elems, static_cast<unsigned long long>(dim), &q_elems) ||
      !mul_ok(ubh_kv, static_cast<unsigned long long>(seq_k), &kv_elems) ||
      !mul_ok(kv_elems, static_cast<unsigned long long>(dim), &kv_elems))
    return cudaErrorInvalidValue;
  constexpr unsigned long long kMaxBytes = static_cast<unsigned long long>(INT64_MAX);
  if (q_elems > kMaxBytes / sizeof(__half) || kv_elems > kMaxBytes / sizeof(__half) ||
      lse_elems > kMaxBytes / sizeof(float))
    return cudaErrorInvalidValue;
  const size_t q_bytes = static_cast<size_t>(q_elems * sizeof(__half));
  const size_t kv_bytes = static_cast<size_t>(kv_elems * sizeof(__half));
  const size_t lse_bytes = static_cast<size_t>(lse_elems * sizeof(float));
  if (!range_ok(q, q_bytes) || !range_ok(out, q_bytes) || !range_ok(lse, lse_bytes) ||
      (seq_k > 0 && (!range_ok(k, kv_bytes) || !range_ok(v, kv_bytes))))
    return cudaErrorInvalidValue;
  // Outputs must not alias any input (K/V tiles are re-read while O is being produced).
  if (overlaps(out, q_bytes, q, q_bytes) || overlaps(lse, lse_bytes, q, q_bytes) ||
      overlaps(out, q_bytes, lse, lse_bytes))
    return cudaErrorInvalidValue;
  if (seq_k > 0 && (overlaps(out, q_bytes, k, kv_bytes) || overlaps(out, q_bytes, v, kv_bytes) ||
                    overlaps(lse, lse_bytes, k, kv_bytes) || overlaps(lse, lse_bytes, v, kv_bytes)))
    return cudaErrorInvalidValue;
  if (reinterpret_cast<uintptr_t>(lse) % alignof(float) != 0) return cudaErrorInvalidValue;
  if (reinterpret_cast<uintptr_t>(q) % alignof(__half) != 0 ||
      reinterpret_cast<uintptr_t>(out) % alignof(__half) != 0 ||
      (seq_k > 0 && (reinterpret_cast<uintptr_t>(k) % alignof(__half) != 0 ||
                     reinterpret_cast<uintptr_t>(v) % alignof(__half) != 0)))
    return cudaErrorInvalidValue;

  // Dropout stream indices offset + [0, bh * seq_q * seq_k) must fit in 64 bits.
  if (drop != nullptr) {
    unsigned long long total = 0;
    if (!mul_ok(lse_elems, static_cast<unsigned long long>(seq_k), &total)) return cudaErrorInvalidValue;
    if (dev == nullptr) {
      if (drop->offset > UINT64_MAX - total) return cudaErrorInvalidValue;
    } else {
      // Device-resident state: the offset is not available on the host without a synchronisation, so offset + total
      // cannot be range-checked here (caller contract, xavier_flash.h). The two words must be readable 8-byte aligned
      // words that do not overlap anything this call writes; that they are device-accessible memory cannot be checked.
      constexpr size_t kWord = sizeof(unsigned long long);
      if (dev->seed == nullptr || dev->offset == nullptr) return cudaErrorInvalidValue;
      const void* words[2] = {dev->seed, dev->offset};
      for (const void* w : words) {
        if (reinterpret_cast<uintptr_t>(w) % alignof(unsigned long long) != 0 || !range_ok(w, kWord) ||
            overlaps(out, q_bytes, w, kWord) || overlaps(lse, lse_bytes, w, kWord))
          return cudaErrorInvalidValue;
      }
    }
  }

  // 16-byte vectorised global access path: same algorithm, wider loads/stores.
  auto a16 = [](const void* p) { return p == nullptr || reinterpret_cast<uintptr_t>(p) % 16 == 0; };
  const int vec = (dim % 8 == 0 && a16(q) && a16(k) && a16(v) && a16(out)) ? 1 : 0;

  if (drop != nullptr) {
    const DropoutDeviceState no_dev = {nullptr, nullptr};
    return dispatch<true>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, *drop,
                          dev != nullptr ? *dev : no_dev, stream);
  }
  const DropoutArgs none = {0ull, 0ull, 0.f, 1.f};
  const DropoutDeviceState no_dev = {nullptr, nullptr};
  return dispatch<false>(q, k, v, out, lse, bh, heads, heads_k, seq_q, seq_k, dim, scale, causal, vec, none, no_dev,
                         stream);
}

extern "C" cudaError_t xavier_fa_forward_gqa(const __half* q, const __half* k, const __half* v,
                                             __half* out, float* lse, int batch, int heads, int heads_k,
                                             int seq_q, int seq_k, int dim, float scale, int causal,
                                             cudaStream_t stream) {
  return forward_impl(q, k, v, out, lse, batch, heads, heads_k, seq_q, seq_k, dim, scale, causal, stream, nullptr,
                      nullptr);
}

extern "C" cudaError_t xavier_fa_forward_dropout_gqa(const __half* q, const __half* k, const __half* v, __half* out,
                                                     float* lse, int batch, int heads, int heads_k, int seq_q,
                                                     int seq_k, int dim, float scale, int causal, float dropout_p,
                                                     unsigned long long seed, unsigned long long philox_offset,
                                                     cudaStream_t stream) {
  if (!(dropout_p >= 0.f && dropout_p < 1.f)) return cudaErrorInvalidValue;  // also rejects NaN
  if (dropout_p == 0.f)  // exactly the no-dropout call
    return forward_impl(q, k, v, out, lse, batch, heads, heads_k, seq_q, seq_k, dim, scale, causal, stream, nullptr,
                        nullptr);
  const float keep_scale = static_cast<float>(1.0 / (1.0 - static_cast<double>(dropout_p)));
  const DropoutArgs drop = {seed, philox_offset, dropout_p, keep_scale};
  return forward_impl(q, k, v, out, lse, batch, heads, heads_k, seq_q, seq_k, dim, scale, causal, stream, &drop,
                      nullptr);
}

// Same as xavier_fa_forward_dropout_gqa, but seed and philox_offset are read on the GPU from *seed_device / *offset_device
// when the kernel executes (stream order). Never reads, copies or synchronises the words on the host. p == 0 is the plain
// no-dropout call and does not inspect the two pointers (they may be null). See xavier_flash.h for the full contract.
extern "C" cudaError_t xavier_fa_forward_dropout_gqa_device(const __half* q, const __half* k, const __half* v,
                                                            __half* out, float* lse, int batch, int heads, int heads_k,
                                                            int seq_q, int seq_k, int dim, float scale, int causal,
                                                            float dropout_p, const unsigned long long* seed_device,
                                                            const unsigned long long* offset_device,
                                                            cudaStream_t stream) {
  if (!(dropout_p >= 0.f && dropout_p < 1.f)) return cudaErrorInvalidValue;  // also rejects NaN
  if (dropout_p == 0.f)  // exactly the no-dropout call
    return forward_impl(q, k, v, out, lse, batch, heads, heads_k, seq_q, seq_k, dim, scale, causal, stream, nullptr,
                        nullptr);
  const float keep_scale = static_cast<float>(1.0 / (1.0 - static_cast<double>(dropout_p)));
  const DropoutArgs drop = {0ull, 0ull, dropout_p, keep_scale};  // seed / offset come from the device words
  const DropoutDeviceState dev = {seed_device, offset_device};
  return forward_impl(q, k, v, out, lse, batch, heads, heads_k, seq_q, seq_k, dim, scale, causal, stream, &drop, &dev);
}

extern "C" cudaError_t xavier_fa_forward(const __half* q, const __half* k, const __half* v,
                                         __half* out, float* lse, int batch, int heads, int seq_q,
                                         int seq_k, int dim, float scale, int causal,
                                         cudaStream_t stream) {
  return xavier_fa_forward_gqa(q, k, v, out, lse, batch, heads, heads, seq_q, seq_k, dim, scale, causal, stream);
}
