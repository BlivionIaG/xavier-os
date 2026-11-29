// Xavier (sm_72, Volta-class GV10B) FlashAttention backward pass.
//
// ABI: xavier_fa_backward (signature in xavier_flash.h, definition at the bottom of this file).
//   Q,O,dO,dQ : __half [batch, heads, seq_q, dim]  contiguous
//   K,V,dK,dV : __half [batch, heads, seq_k, dim]  contiguous
//   LSE       : float  [batch, heads, seq_q]       natural-log log-sum-exp of scaled scores (as written by forward)
//   causal    : 0 = no mask; 1 = bottom-right (key j visible to query i iff j <= i + (seq_k - seq_q));
//               2 = top-left (j <= i, SDPA is_causal=True for any seq_q/seq_k).
//   Rows with no visible key (LSE == -INFINITY, O == 0): dQ row = 0 and they contribute nothing to dK/dV.
//   GQA/MQA (xavier_fa_backward_gqa): Q/O/dO/dQ/LSE have heads_q heads, K/V/dK/dV have heads_k heads; query head h uses
//   K/V head h / (heads_q / heads_k). dQ is per query head; dK and dV are the sums over the query heads of each group.
//   Dropout (xavier_fa_backward_dropout_gqa, contract in xavier_flash.h): O = (M * P / (1-p)) V with P = softmax(S) undropped.
//   With s = 1/(1-p): dV = (M s P)^T dO, dP = M s (dO V^T), dS = P * (dP - D) with D_i = dO_i . O_i computed from the saved
//   dropout-forward O (D = sum_j P_ij dP_ij holds with the dropped O). Dropped entries therefore still contribute
//   dS = -P * D. The mask is recomputed in every kernel from the same per-element Philox stream index as the forward pass
//   (offset + ((b * heads_q + h) * seq_q + i) * seq_k + j, absolute i / j, query-head h), identically for every query head of a
//   GQA group, so no mask is stored and dQ / dK / dV see exactly the forward mask. All FP32 products (P', dP', dS) go through
//   the existing per-block power-of-two operand scaling before the FP16 cast, so 1/(1-p) cannot overflow an FP16 operand.
//   DROP == false instantiations are the unchanged no-dropout kernels.
//   Device-resident state (xavier_fa_backward_dropout_gqa_device, contract in xavier_flash.h): the DROP == true kernels load
//   seed and offset from two device words once per thread at kernel entry (resolve_dropout), when each of the two kernels
//   executes in stream order; the tile loops only see the registers. The by-value call passes them in Params instead and
//   shares all later code, so equal values give bitwise equal results. The host never reads the words, so it cannot
//   range-check offset + count; that remains the caller's contract.
//
// Provenance: independent implementation written from the published FlashAttention-2 equations
// (Dao 2023, Alg. 2) and the standard softmax-gradient derivation below. No source code was copied or
// adapted from ai-bond/flash-attention-v100 (BSD-3), xormal/V100-SM_70-Flash-Attn-2-v1 (MIT) or
// Dao-AILab/flash-attention (BSD-3); no third-party licence notice is carried by this file.
//
// Math (S = scale * Q K^T, P = exp(S - LSE), O = P V, D_i = sum_d dO[i,d] * O[i,d]):
//   dV = P^T dO          dP = dO V^T          dS = P * (dP - D)
//   dQ = scale * dS K    dK = scale * dS^T Q
// P is recomputed tile by tile from Q, K and the saved LSE; no S_q x S_k storage exists anywhere.
//
// Design (two kernels, no atomics, no workspace, deterministic):
//   * dK/dV kernel: one CTA = one tile of 64 keys (32 for dim > 128) of one (batch, head). It streams 32-query
//     tiles, keeps the dK and dV accumulators (keys x dim FP32 each) in registers across the whole query loop
//     and writes each output element exactly once. D_i is recomputed per streamed query tile from dO and O (FP32).
//   * dQ kernel: one CTA = one tile of 64 queries (32 for dim > 128). It keeps Q, dO, LSE, D resident in shared
//     memory, streams 32-key tiles and keeps the dQ accumulator (queries x dim FP32) in registers.
//   Every gradient element has exactly one owning CTA, so multi-tile reductions need no atomics and cannot
//   race; the cost is that S and dP are recomputed once per kernel (7 tile GEMMs instead of 5).
//   * GQA/MQA: the dK/dV CTA owns one (batch, K/V head, key tile) and streams the query tiles of every query head of
//     its group in fixed order (query head outer, query tile inner) into the same FP32 accumulators, so the group sum
//     needs no atomics or workspace, is deterministic and is rounded to half once. The dQ kernel maps each query head
//     onto its K/V head. Cost: the dK/dV CTA count shrinks with heads_q / heads_k (MQA: batch * key tiles CTAs).
//   * All GEMMs use Volta tensor cores (WMMA m16n16k16, half inputs, FP32 accumulate). P and dS are
//     rounded to half only as GEMM operands (as in the reference FlashAttention kernels); the softmax
//     gradient arithmetic itself (exp, D, dP - D) is FP32 and runs on per-warp FP32 scratch tiles so no
//     dependence on the opaque WMMA accumulator layout exists.
//   * Operand range scaling: P (down to ~1e-30) and dS = P * (dP - D) (routinely 1e-9 .. 1e-4 for sharp
//     softmax rows) are far below the half normal range (>= 6.1e-5) and mostly below its smallest
//     subnormal (6e-8), where an unscaled half cast flushes them or leaves only 1-3 significant bits; summed
//     over hundreds of queries that dominates dK/dV/dQ elements whose true magnitude is ~1e-7. Every
//     16x16 score block therefore multiplies its P and dS values by an exact power of two 2^e (chosen from the
//     block max so the largest operand lands in [2^14, 2^15), e clamped to [-60, 60]) before the half cast.
//     The block exponent is published in shared memory; the consuming warp keeps its FP32 accumulator in
//     "true value * 2^cur" units and, when the next block's exponent differs, multiplies the whole accumulator
//     by the exact power of two 2^(e - cur) (a uniform scalar op, independent of the opaque WMMA layout),
//     and rescales to 2^0 before the epilogue. Power-of-two scalings are exact, so the only change is that the
//     half cast keeps full 11-bit relative precision for the block's dominant elements and abs. resolution
//     ~2^-38 of the block max for the rest. Blocks whose operand is exactly zero publish a "zero" marker and
//     leave the accumulator scale untouched (the zero GEMM contribution is exact at any scale).
//   * Causal CTAs skip query tiles (dK/dV) or key tiles (dQ) that are entirely masked and warps skip
//     16x16 score blocks that are entirely masked.
//
// Supported: 1 <= dim <= 256 (any value, zero-padded internally to 32/64/96/128/160/192/224/256), any
// seq_q/seq_k >= 0 (<= 2^30), any batch*heads. Dynamic shared memory: <= 78144 B for dim <= 128 (dK/dV kernel,
// dim > 96), 89408 B (dK/dV) / 86848 B (dQ) at dim 256; the >48 KB opt-in is required, so the device must report
// sharedMemPerBlockOptin >= that (sm_72 reports 96 KB). dim > 128 uses 32x32 tiles; since only 4 score blocks
// then exist for 8 warps, warp pairs split the head-dim reduction of S = Q K^T / dP = dO V^T (FP32 partials
// combined through shared scratch) so all warps stay busy. Accumulator col blocks are interleaved across warps
// (dim 160/224 give uneven 3/3/2/2 and 4/4/3/3 splits).
// Unsupported inputs return an error code; nothing is silently approximated or skipped.
//
// Status: first tensor-core tiled implementation, NOT yet compiled, validated or measured on sm_72.
// Not a scalar baseline. Known unmeasured optimisation headroom: no register/smem double buffering of the
// streamed tiles (sm_72 has no cp.async), Q/dO fragments are re-read from shared memory per k-step, the
// 8-warp CTAs hold one CTA per SM for large dim, and a fused single-kernel
// variant with FP32 dQ atomics would avoid the duplicated S/dP recompute but needs a workspace the ABI
// does not provide.
//
// Build (CUDA 12.6 on Xavier):
//   nvcc -O3 -std=c++17 -arch=sm_72 -lineinfo -c backward.cu -o backward.o
//   (add -Xptxas -v to inspect registers/spills; link together with forward.o)

#include "xavier_flash.h"

#include <cuda_fp16.h>
#include <cuda_runtime.h>
#include <mma.h>

#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstring>

#if defined(__CUDA_ARCH__) && __CUDA_ARCH__ < 700
#error "xavier_flash backward requires Volta tensor cores (sm_70 or newer)"
#endif

namespace {

using namespace nvcuda;

constexpr int kThreads = 256;  // 8 warps
constexpr int kWarps = kThreads / 32;
constexpr int kPad = 8;  // halves of padding per smem row (keeps WMMA ldm a multiple of 8, spreads banks)
constexpr int kMaxDim = 256;
constexpr int kMaxSeq = 1 << 30;
constexpr unsigned kFull = 0xffffffffu;
constexpr size_t kStaticSmemLimit = 48 * 1024;

// Tile shapes. dim <= 128 keeps the original shapes (dK/dV: 64 keys x 32 streamed queries; dQ: 64 queries x 32
// streamed keys). dim > 128 uses 32 x 32 tiles in both kernels: at dim 256 a 64-row tile pair alone
// (K+V or Q+dO, 2 x 64 x 264 halves) would take 67 KB, so the row tiles shrink to 32 to keep the whole CTA
// (K, V, Q, dO, P/dS, scratch) at ~89 KB < 96 KB, the sm_72 per-block opt-in limit.
template <int DPAD>
struct Tiles {
  static constexpr bool big = DPAD > 128;
  static constexpr int kv_keys = big ? 32 : 64;     // dK/dV kernel: keys owned by one CTA
  static constexpr int kv_queries = 32;             // dK/dV kernel: streamed queries per iteration
  static constexpr int q_queries = big ? 32 : 64;   // dQ kernel: queries owned by one CTA
  static constexpr int q_keys = 32;                 // dQ kernel: streamed keys per iteration
};

using FragAcc = wmma::fragment<wmma::accumulator, 16, 16, 16, float>;
using FragARow = wmma::fragment<wmma::matrix_a, 16, 16, 16, __half, wmma::row_major>;
using FragACol = wmma::fragment<wmma::matrix_a, 16, 16, 16, __half, wmma::col_major>;
using FragBRow = wmma::fragment<wmma::matrix_b, 16, 16, 16, __half, wmma::row_major>;
using FragBCol = wmma::fragment<wmma::matrix_b, 16, 16, 16, __half, wmma::col_major>;

// Block exponent value meaning "operand block is exactly zero": consumers neither rescale nor care.
constexpr int kZeroBlock = INT32_MIN;
constexpr int kScaleTarget = 14;  // largest scaled operand lies in [2^14, 2^15) < 65504
constexpr int kScaleMaxExp = 60;  // |e| bound; keeps accumulator rescale ratios 2^(e - cur) within fp32 range

// Exponent e such that max_abs * 2^e lies in [2^kScaleTarget, 2^(kScaleTarget + 1)) (clamped), or kZeroBlock
// when max_abs is 0 / NaN, or 0 (no scaling) when max_abs is infinite. Warp-uniform when max_abs is.
__device__ __forceinline__ int block_exponent(float max_abs) {
  if (!(max_abs > 0.f)) return kZeroBlock;
  if (!(max_abs <= 3.4028234663852886e38f)) return 0;
  const int ex = static_cast<int>((__float_as_uint(max_abs) >> 23) & 0xffu) - 127;
  const int e = kScaleTarget - ex;
  return e < -kScaleMaxExp ? -kScaleMaxExp : (e > kScaleMaxExp ? kScaleMaxExp : e);
}

// 2^e as an exact float for e in [-120, 120].
__device__ __forceinline__ float pow2i(int e) { return __uint_as_float(static_cast<unsigned>(e + 127) << 23); }

// Dropout parameters (by-value device argument; the *_device entry points replace seed / offset by device words, see
// DropoutDeviceState; the library keeps no RNG state of its own). In Params the offset is the stream index of the first
// attention element of the whole call; kernels rebase it to the current (batch, query head) slice. scale == 1 / (1 - p).
struct DropoutArgs {
  unsigned long long seed;    // Philox key = (low32, high32)
  unsigned long long offset;  // stream index of attention element (i = 0, j = 0) of the slice
  float p;                    // drop probability, 0 < p < 1 when dropout is active
  float scale;                // 1 / (1 - p)
};

// Device-resident Philox state of the *_device entry points: both pointers are non-null (checked on the host before any
// launch) and replace DropoutArgs::seed / ::offset, or both are null (by-value call, or no dropout). Each thread loads the
// two words once at kernel entry; the library never writes them and never reads them on the host.
struct DropoutDeviceState {
  const unsigned long long* seed;
  const unsigned long long* offset;
};

// Philox4x32-10 keep decision for stream index n; verbatim copy of the function in forward.cu (see its comment for the
// definition and references). Kept iff fmaf(float(word), 2^-32, 2^-33) > p.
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

// Multiplies every accumulator element by the exact power of two 2^delta (delta in [-120, 120]).
template <int N>
__device__ __forceinline__ void rescale_acc(FragAcc (&acc)[N], int delta) {
  const float f = pow2i(delta);
#pragma unroll
  for (int j = 0; j < N; ++j) {
#pragma unroll
    for (int i = 0; i < FragAcc::num_elements; ++i) acc[j].x[i] *= f;
  }
}

struct Params {
  const __half* q;
  const __half* k;
  const __half* v;
  const __half* o;
  const __half* dout;
  const float* lse;
  __half* dq;
  __half* dk;
  __half* dv;
  long long bh_count;  // batch * heads_q: (batch, query head) slices
  long long kv_count;  // batch * heads_k: (batch, K/V head) slices
  long long off;  // 0 for top-left, seq_k - seq_q for bottom-right: causal permits key j <= query i + off
  int heads_q;
  int heads_k;
  int group;  // heads_q / heads_k: query heads per K/V head (>= 1)
  int seq_q;
  int seq_k;
  int dim;
  int causal;
  int vec;  // 16-byte vectorised global access (dim % 8 == 0 and all tensors 16-byte aligned)
  float scale;
  DropoutArgs drop;  // active only in DROP == true instantiations; offset is the call's base stream index
  const unsigned long long* drop_seed_dev;    // non-null (with drop_offset_dev): drop.seed / drop.offset are ignored and
  const unsigned long long* drop_offset_dev;  // read from these device words at kernel entry (DROP == true only)
};

// Philox state of this launch for the calling thread: the by-value arguments, or (device-state entry points) the two device
// words, loaded here once per thread when the kernel executes; the (query head, tile) loops reuse the registers. The
// pointer test is kernel-uniform. No-dropout instantiations never reach the load.
template <bool DROP>
__device__ __forceinline__ DropoutArgs resolve_dropout(const Params& p) {
  DropoutArgs d = p.drop;
  if constexpr (DROP) {
    if (p.drop_seed_dev != nullptr) {
      d.seed = *p.drop_seed_dev;
      d.offset = *p.drop_offset_dev;
    }
  }
  return d;
}

constexpr size_t align32(size_t x) { return (x + 31) & ~static_cast<size_t>(31); }

// Dynamic shared memory layout of the dK/dV kernel. Every region start is 32-byte aligned (WMMA requirement).
template <int DPAD>
struct DkdvLayout {
  static constexpr int BR = Tiles<DPAD>::kv_queries;
  static constexpr int BC = Tiles<DPAD>::kv_keys;
  static constexpr int LD = DPAD + kPad;
  static constexpr int LDP = BC + kPad;
  static constexpr size_t k_off = 0;
  static constexpr size_t v_off = k_off + align32(sizeof(__half) * BC * LD);
  static constexpr size_t q_off = v_off + align32(sizeof(__half) * BC * LD);
  static constexpr size_t do_off = q_off + align32(sizeof(__half) * BR * LD);
  static constexpr size_t p_off = do_off + align32(sizeof(__half) * BR * LD);
  static constexpr size_t ds_off = p_off + align32(sizeof(__half) * BR * LDP);
  static constexpr size_t scr_off = ds_off + align32(sizeof(__half) * BR * LDP);
  // SPLIT == 1 keeps S/dP in WMMA fragments, so the scratch only stages the dK/dV epilogue (256 floats/warp).
  // SPLIT > 1 stages the upper k-slice's partial S/dP in the scratch, so every warp needs its full 512-float slot.
  static constexpr int NB = (BR / 16) * (BC / 16);
  static constexpr int SPLIT = kWarps / NB;
  static constexpr int SCR_STEP = SPLIT > 1 ? 512 : 256;
  static constexpr size_t lse_off = scr_off + sizeof(float) * kWarps * SCR_STEP;
  static constexpr size_t di_off = lse_off + align32(sizeof(float) * BR);
  static constexpr size_t ex_off = di_off + align32(sizeof(float) * BR);
  static constexpr size_t bytes = ex_off + align32(sizeof(int) * 2 * kWarps);
};

// Dynamic shared memory layout of the dQ kernel.
template <int DPAD>
struct DqLayout {
  static constexpr int BR = Tiles<DPAD>::q_queries;
  static constexpr int BC = Tiles<DPAD>::q_keys;
  static constexpr int LD = DPAD + kPad;
  static constexpr int LDP = BC + kPad;
  static constexpr size_t q_off = 0;
  static constexpr size_t do_off = q_off + align32(sizeof(__half) * BR * LD);
  static constexpr size_t k_off = do_off + align32(sizeof(__half) * BR * LD);
  static constexpr size_t v_off = k_off + align32(sizeof(__half) * BC * LD);
  static constexpr size_t ds_off = v_off + align32(sizeof(__half) * BC * LD);
  static constexpr size_t scr_off = ds_off + align32(sizeof(__half) * BR * LDP);
  // SPLIT == 1 keeps S/dP in WMMA fragments, so the scratch only stages the dQ epilogue (256 floats/warp).
  // SPLIT > 1 stages the upper k-slice's partial S/dP in the scratch, so every warp needs its full 512-float slot.
  static constexpr int NB = (BR / 16) * (BC / 16);
  static constexpr int SPLIT = kWarps / NB;
  static constexpr int SCR_STEP = SPLIT > 1 ? 512 : 256;
  static constexpr size_t lse_off = scr_off + sizeof(float) * kWarps * SCR_STEP;
  static constexpr size_t di_off = lse_off + align32(sizeof(float) * BR);
  static constexpr size_t ex_off = di_off + align32(sizeof(float) * BR);
  static constexpr size_t bytes = ex_off + align32(sizeof(int) * 2 * kWarps);
};

// Copies rows [row0, row0 + ROWS) of a [seq, dim] half matrix (base pointer already offset to the current
// batch/head) into a [ROWS][DPAD + kPad] smem tile. Rows >= seq and columns >= dim are zero-filled, so every
// tile handed to the tensor cores is fully initialised for columns [0, DPAD).
template <int ROWS, int DPAD>
__device__ __forceinline__ void load_tile(__half* dst, const __half* src, int row0, int seq, int dim,
                                          bool vec, int tid) {
  constexpr int LD = DPAD + kPad;
  if (vec) {  // dim % 8 == 0 and src 16-byte aligned (host-checked)
    constexpr int kChunks = DPAD / 8;
    constexpr int kChunksTotal = ROWS * kChunks;
    constexpr int kIters = (kChunksTotal + kThreads - 1) / kThreads;
    // Issue every load before the first store: an interleaved LDG/STS sequence serialises the
    // cache latencies (the same pattern measured at ~40% of the forward tile time).
    uint4 vals[kIters];
#pragma unroll
    for (int i = 0; i < kIters; ++i) {
      const int idx = tid + i * kThreads;
      vals[i] = make_uint4(0u, 0u, 0u, 0u);
      if (idx < kChunksTotal) {
        const int r = idx / kChunks;
        const int c = (idx - r * kChunks) * 8;
        const int gr = row0 + r;
        if (gr < seq && c < dim) vals[i] = *reinterpret_cast<const uint4*>(src + static_cast<size_t>(gr) * dim + c);
      }
    }
#pragma unroll
    for (int i = 0; i < kIters; ++i) {
      const int idx = tid + i * kThreads;
      if (idx < kChunksTotal) {
        const int r = idx / kChunks;
        const int c = (idx - r * kChunks) * 8;
        *reinterpret_cast<uint4*>(dst + r * LD + c) = vals[i];
      }
    }
  } else {
    for (int idx = tid; idx < ROWS * DPAD; idx += kThreads) {
      const int r = idx / DPAD;
      const int c = idx - r * DPAD;
      const int gr = row0 + r;
      __half val = __float2half(0.f);
      if (gr < seq && c < dim) val = src[static_cast<size_t>(gr) * dim + c];
      dst[r * LD + c] = val;
    }
  }
}

// Writes a 16x16 FP32 tile (row-major in per-warp scratch) as half to rows [row0, row0 + 16), columns
// [col0, col0 + 16) of a [rows, dim] matrix, scaled by `mul`, with row/column bounds checks.
// Must be called by all 32 lanes of the warp.
__device__ __forceinline__ void store_tile(__half* dst, const float* scr, int row0, int col0, int rows, int dim,
                                           float mul, bool vec, int lane) {
  if (vec) {  // 16 rows x 2 chunks of 8 halves == one 16-byte store per lane
    const int r = lane >> 1;
    const int c = (lane & 1) * 8;
    const int gr = row0 + r;
    const int gc = col0 + c;
    if (gr < rows && gc < dim) {
      const float* s = scr + r * 16 + c;
      unsigned int w[4];
#pragma unroll
      for (int i = 0; i < 4; ++i) {
        const __half2 h = __floats2half2_rn(s[2 * i] * mul, s[2 * i + 1] * mul);
        memcpy(&w[i], &h, sizeof(unsigned int));
      }
      *reinterpret_cast<uint4*>(dst + static_cast<size_t>(gr) * dim + gc) = make_uint4(w[0], w[1], w[2], w[3]);
    }
  } else {
#pragma unroll
    for (int e = 0; e < 8; ++e) {
      const int idx = lane + 32 * e;
      const int r = idx >> 4;
      const int c = idx & 15;
      const int gr = row0 + r;
      const int gc = col0 + c;
      if (gr < rows && gc < dim) dst[static_cast<size_t>(gr) * dim + gc] = __float2half(scr[idx] * mul);
    }
  }
}

// D_i = sum_d dO[i,d] * O[i,d] in FP32 for the BR query rows starting at q0 (dO from smem, O from global).
// Rows >= seq_q get D = 0. Each warp owns rows warp, warp + kWarps, ...
template <int BR, int DPAD>
__device__ __forceinline__ void row_dots(const __half* dOs, const __half* o_bh, float* di_s, int q0, int seq_q,
                                         int dim, bool vec, int warp, int lane) {
  constexpr int LD = DPAD + kPad;
  for (int r = warp; r < BR; r += kWarps) {
    const int qi = q0 + r;
    float acc = 0.f;
    if (qi < seq_q) {
      const __half* orow = o_bh + static_cast<size_t>(qi) * dim;
      const __half* drow = dOs + r * LD;
      if (vec) {
        for (int c = lane * 8; c < dim; c += 32 * 8) {
          const uint4 ov = *reinterpret_cast<const uint4*>(orow + c);
          const uint4 dv = *reinterpret_cast<const uint4*>(drow + c);
          const __half2* oh = reinterpret_cast<const __half2*>(&ov);
          const __half2* dh = reinterpret_cast<const __half2*>(&dv);
#pragma unroll
          for (int i = 0; i < 4; ++i) {
            const float2 a = __half22float2(oh[i]);
            const float2 b = __half22float2(dh[i]);
            acc = fmaf(a.x, b.x, acc);
            acc = fmaf(a.y, b.y, acc);
          }
        }
      } else {
        for (int c = lane; c < dim; c += 32) acc = fmaf(__half2float(orow[c]), __half2float(drow[c]), acc);
      }
    }
#pragma unroll
    for (int d = 16; d > 0; d >>= 1) acc += __shfl_xor_sync(kFull, acc, d);
    if (lane == 0) di_s[r] = acc;
  }
}

// One BR x BC block of attention scores per CTA, one 16x16 sub-block per warp:
//   S = Q K^T and dP = dO V^T on tensor cores, then in FP32
//   P = exp(scale * S - LSE) (0 where masked or LSE == -inf), dS = P * (dP - D).
// P (optional) and dS are stored as half operands in [BR][BC + kPad] row-major smem tiles, each 16x16 block
// multiplied by its own exact power of two (see header "Operand range scaling"); the block exponents are
// published as ex_s[blk] (dS) and ex_s[kWarps + blk] (P), blk = sm * (BC / 16) + sn, kZeroBlock when the block is exactly zero.
// Masked / padded positions are written as exact zeros so downstream GEMMs need no further masking.
template <int BR, int BC, int DPAD, bool WRITE_P, bool DROP>
__device__ __forceinline__ void score_tile(const __half* Qs, const __half* Ks, const __half* dOs, const __half* Vs,
                                           const float* lse_s, const float* di_s, __half* Ps, __half* dSs,
                                           int* ex_s, float* scr, int q0, int k0, int seq_q, int seq_k,
                                           long long off, int causal, float scale, const DropoutArgs& drop, int warp,
                                           int lane) {
  constexpr int LD = DPAD + kPad;
  constexpr int LDP = BC + kPad;
  constexpr int TN = BC / 16;
  constexpr int NB = (BR / 16) * TN;  // 16x16 score blocks per tile
  constexpr int SPLIT = kWarps / NB;  // warps cooperating on one block: each takes a slice of the head dim
  constexpr int KT = DPAD / 16;
  static_assert(NB * SPLIT == kWarps && KT % SPLIT == 0, "score tile must map onto whole warps and k slices");
  const int blk = warp % NB;
  const int kslice = SPLIT == 1 ? 0 : warp / NB;  // k slice of the S / dP GEMMs; slice 0 owns the softmax stage
  const int sm = blk / TN;  // 16-row block of queries
  const int sn = blk % TN;  // 16-col block of keys
  const int qa = q0 + sm * 16;
  const int ka = k0 + sn * 16;
  const int qb = min(qa + 15, seq_q - 1);  // last valid query / key of this block
  const int kb = min(ka + 15, seq_k - 1);
  bool live = (qa <= qb) && (ka <= kb);
  if (live && causal) live = static_cast<long long>(ka) <= static_cast<long long>(qb) + off;  // warp-uniform

  float* s_scr = scr;
  float* dp_scr = scr + 256;
  FragAcc s_acc, dp_acc;  // SPLIT == 1 keeps S/dP here; SPLIT > 1 stages them through the scratch
  if (live) {
    wmma::fill_fragment(s_acc, 0.f);
    wmma::fill_fragment(dp_acc, 0.f);
#pragma unroll
    for (int kk = 0; kk < KT / SPLIT; ++kk) {
      const int kc = (kslice * (KT / SPLIT) + kk) * 16;
      FragARow a_q, a_do;
      FragBCol b_k, b_v;
      wmma::load_matrix_sync(a_q, Qs + sm * 16 * LD + kc, LD);
      wmma::load_matrix_sync(b_k, Ks + sn * 16 * LD + kc, LD);
      wmma::load_matrix_sync(a_do, dOs + sm * 16 * LD + kc, LD);
      wmma::load_matrix_sync(b_v, Vs + sn * 16 * LD + kc, LD);
      wmma::mma_sync(s_acc, a_q, b_k, s_acc);
      wmma::mma_sync(dp_acc, a_do, b_v, dp_acc);
    }
    if constexpr (SPLIT > 1) {
      // The upper k-slice's partials must cross warps; SPLIT == 1 reads the accumulator fragments directly.
      wmma::store_matrix_sync(s_scr, s_acc, 16, wmma::mem_row_major);
      wmma::store_matrix_sync(dp_scr, dp_acc, 16, wmma::mem_row_major);
      __syncwarp();
    }
  }
  if constexpr (SPLIT > 1) {
    // Every warp reaches this barrier (live is not a barrier condition). It publishes the partial S / dP of the
    // upper k slice (warp blk + NB scratch) to the slice-0 warp that finishes the block; that warp's scratch reads
    // complete before the CTA barrier that follows score_tile, which precedes any later scratch write.
    __syncthreads();
    if (kslice != 0) return;
  }

  // SPLIT == 1 reads the S/dP accumulator fragments directly: element e of lane 4*g+tg sits at row
  // rbase + 2*((e>>1)&1), column cbase + (e&1) + 4*(e>>2). SPLIT > 1 reads the row-major scratch staging.
  const int g = lane >> 2;
  const int tg = lane & 3;
  const int rbase = 8 * (g & 1) + 4 * ((g >> 2) & 1) + (tg & 1);
  const int cbase = 8 * ((g >> 1) & 1) + 2 * (tg >> 1);
  float pv[8];
  float dsv[8];
  float pmax = 0.f;
  float dmax = 0.f;
#pragma unroll
  for (int e = 0; e < 8; ++e) {
    int r, c;
    if constexpr (SPLIT == 1) {
      r = rbase + 2 * ((e >> 1) & 1);
      c = cbase + (e & 1) + 4 * (e >> 2);
    } else {
      const int idx = lane + 32 * e;
      r = idx >> 4;
      c = idx & 15;
    }
    float p = 0.f;
    float ds = 0.f;
    if (live) {
      const int qi = qa + r;
      const int kj = ka + c;
      const float row_lse = lse_s[sm * 16 + r];
      bool valid = (qi < seq_q) && (kj < seq_k) && (row_lse != -INFINITY);
      if (valid && causal) valid = static_cast<long long>(kj) <= static_cast<long long>(qi) + off;
      if (valid) {
        float sv, dpv;
        if constexpr (SPLIT == 1) {
          sv = s_acc.x[e];
          dpv = dp_acc.x[e];
        } else {
          const int idx = lane + 32 * e;
          sv = s_scr[idx];
          dpv = dp_scr[idx];
          sv += s_scr[idx + NB * 512];
          dpv += dp_scr[idx + NB * 512];
        }
        p = expf(sv * scale - row_lse);
        if constexpr (DROP) {
          // drop.offset is the stream index of (qi = 0, kj = 0) of this (batch, query head) slice.
          const unsigned long long n = drop.offset +
                                       static_cast<unsigned long long>(qi) * static_cast<unsigned long long>(seq_k) +
                                       static_cast<unsigned long long>(kj);
          const float mk = dropout_keep(drop, n) ? drop.scale : 0.f;
          ds = p * (dpv * mk - di_s[sm * 16 + r]);  // dS uses the undropped P
          p *= mk;                                  // P' = M s P is the dV operand
        } else {
          ds = p * (dpv - di_s[sm * 16 + r]);
        }
      }
    }
    pv[e] = p;
    dsv[e] = ds;
    pmax = fmaxf(pmax, p);
    dmax = fmaxf(dmax, fabsf(ds));
  }
#pragma unroll
  for (int d = 16; d > 0; d >>= 1) {
    if (WRITE_P) pmax = fmaxf(pmax, __shfl_xor_sync(kFull, pmax, d));
    dmax = fmaxf(dmax, __shfl_xor_sync(kFull, dmax, d));
  }
  const int ep = WRITE_P ? block_exponent(pmax) : kZeroBlock;
  const int ed = block_exponent(dmax);
  const float cp = pow2i(ep == kZeroBlock ? 0 : ep);
  const float cd = pow2i(ed == kZeroBlock ? 0 : ed);
  if (lane == 0) {
    ex_s[blk] = ed;
    if (WRITE_P) ex_s[kWarps + blk] = ep;
  }
#pragma unroll
  for (int e = 0; e < 8; ++e) {
    int r, c;
    if constexpr (SPLIT == 1) {
      r = rbase + 2 * ((e >> 1) & 1);
      c = cbase + (e & 1) + 4 * (e >> 2);
    } else {
      const int idx = lane + 32 * e;
      r = idx >> 4;
      c = idx & 15;
    }
    const int o = (sm * 16 + r) * LDP + sn * 16 + c;
    if (WRITE_P) Ps[o] = __float2half(pv[e] * cp);
    dSs[o] = __float2half(dsv[e] * cd);
  }
  __syncwarp();  // scratch reads done before the next block reuses it; P/dS/exponents visible across the CTA after __syncthreads
}

// dK / dV: grid = (ceil(seq_k / BC), min(batch * heads_k, 65535)); y strides over (batch, K/V head) slices.
template <int DPAD, bool DROP>
__global__ void __launch_bounds__(kThreads) xavier_fa_bwd_dkdv_kernel(const Params p) {
  using L = DkdvLayout<DPAD>;
  constexpr int BR = L::BR;
  constexpr int BC = L::BC;
  constexpr int LD = L::LD;
  constexpr int LDP = L::LDP;
  constexpr int NK = BC / 16;                   // 16-key blocks of the tile
  constexpr int NPART = kWarps / NK;            // warps sharing one key block (split over head-dim col blocks)
  constexpr int CB = DPAD / 16;                 // 16-col blocks of the head dim
  constexpr int TPW = (CB + NPART - 1) / NPART;  // col blocks per warp (dK and dV each), interleaved
  static_assert(NK * NPART == kWarps, "accumulator tiles must map onto whole warps");
  extern __shared__ __align__(128) unsigned char smem_raw[];
  __half* Ks = reinterpret_cast<__half*>(smem_raw + L::k_off);
  __half* Vs = reinterpret_cast<__half*>(smem_raw + L::v_off);
  __half* Qs = reinterpret_cast<__half*>(smem_raw + L::q_off);
  __half* dOs = reinterpret_cast<__half*>(smem_raw + L::do_off);
  __half* Ps = reinterpret_cast<__half*>(smem_raw + L::p_off);
  __half* dSs = reinterpret_cast<__half*>(smem_raw + L::ds_off);
  float* lse_s = reinterpret_cast<float*>(smem_raw + L::lse_off);
  float* di_s = reinterpret_cast<float*>(smem_raw + L::di_off);
  int* ex_s = reinterpret_cast<int*>(smem_raw + L::ex_off);

  const int tid = threadIdx.x;
  const int warp = tid >> 5;
  const int lane = tid & 31;
  float* scr = reinterpret_cast<float*>(smem_raw + L::scr_off) + warp * L::SCR_STEP;
  const int tm = warp / NPART;   // 16-key block owned by this warp for the dK/dV accumulators
  const int part = warp % NPART;  // col blocks part, part + NPART, ... of the head dim
  const bool vec = p.vec != 0;
  [[maybe_unused]] const DropoutArgs drop_base = resolve_dropout<DROP>(p);

  const int k0 = blockIdx.x * BC;
  const int nq_tiles = (p.seq_q + BR - 1) / BR;
  int qt_begin = 0;  // causal: only queries i >= k0 - off can see any key of this tile
  if (p.causal) {
    const long long qs = static_cast<long long>(k0) - p.off;
    if (qs > 0) qt_begin = (qs >= p.seq_q) ? nq_tiles : static_cast<int>(qs / BR);
  }
  const bool has_work = qt_begin < nq_tiles;
  const long long n_per = has_work ? nq_tiles - qt_begin : 0;  // query tiles per query head
  const long long total_iters = n_per * p.group;                // (query head, query tile) steps, head-major

  for (long long kvbh = blockIdx.y; kvbh < p.kv_count; kvbh += gridDim.y) {
    const size_t kv_base = static_cast<size_t>(kvbh) * p.seq_k * p.dim;
    const long long batch_idx = kvbh / p.heads_k;
    // first (batch, query head) slice of the group owned by this K/V head
    const long long q_bh0 = batch_idx * p.heads_q + (kvbh - batch_idx * p.heads_k) * p.group;

    __syncthreads();  // previous batch/head iteration finished with shared memory
    if (has_work) {
      load_tile<BC, DPAD>(Ks, p.k + kv_base, k0, p.seq_k, p.dim, vec, tid);
      load_tile<BC, DPAD>(Vs, p.v + kv_base, k0, p.seq_k, p.dim, vec, tid);
    }

    FragAcc dv_acc[TPW];
    FragAcc dk_acc[TPW];
#pragma unroll
    for (int j = 0; j < TPW; ++j) {
      wmma::fill_fragment(dv_acc[j], 0.f);
      wmma::fill_fragment(dk_acc[j], 0.f);
    }
    int cur_ep = 0;  // dv_acc holds (true dV) * 2^cur_ep
    int cur_ed = 0;  // dk_acc holds (true dK / scale) * 2^cur_ed

    for (long long it = 0; it < total_iters; ++it) {
      const long long g = it / n_per;
      const long long q_bh = q_bh0 + g;
      const int qt = qt_begin + static_cast<int>(it - g * n_per);
      const size_t q_base = static_cast<size_t>(q_bh) * p.seq_q * p.dim;
      const int q0 = qt * BR;
      __syncthreads();  // previous query tile fully consumed (K/V loads visible at the first iteration)
      load_tile<BR, DPAD>(Qs, p.q + q_base, q0, p.seq_q, p.dim, vec, tid);
      load_tile<BR, DPAD>(dOs, p.dout + q_base, q0, p.seq_q, p.dim, vec, tid);
      if (tid < BR) {
        const int qi = q0 + tid;
        lse_s[tid] = (qi < p.seq_q) ? p.lse[static_cast<size_t>(q_bh) * p.seq_q + qi] : -INFINITY;
      }
      __syncthreads();
      row_dots<BR, DPAD>(dOs, p.o + q_base, di_s, q0, p.seq_q, p.dim, vec, warp, lane);
      __syncthreads();
      const DropoutArgs drop = {drop_base.seed,
                                drop_base.offset + static_cast<unsigned long long>(q_bh) *
                                                       static_cast<unsigned long long>(p.seq_q) *
                                                       static_cast<unsigned long long>(p.seq_k),
                                drop_base.p, drop_base.scale};
      score_tile<BR, BC, DPAD, true, DROP>(Qs, Ks, dOs, Vs, lse_s, di_s, Ps, dSs, ex_s, scr, q0, k0, p.seq_q,
                                           p.seq_k, p.off, p.causal, p.scale, drop, warp, lane);
      __syncthreads();

      // dV += P^T dO and dK += dS^T Q (unscaled); A operands are the transposed views of the [BR][BC] tiles.
      // Block (kk, tm) of the score tile was scaled by 2^ex; bring the accumulators to that scale first.
#pragma unroll
      for (int kk = 0; kk < BR / 16; ++kk) {
        const int ed = ex_s[kk * (BC / 16) + tm];
        const int ep = ex_s[kWarps + kk * (BC / 16) + tm];
        if (ep != kZeroBlock && ep != cur_ep) {
          rescale_acc(dv_acc, ep - cur_ep);
          cur_ep = ep;
        }
        if (ed != kZeroBlock && ed != cur_ed) {
          rescale_acc(dk_acc, ed - cur_ed);
          cur_ed = ed;
        }
        FragACol a_p, a_ds;
        wmma::load_matrix_sync(a_p, Ps + kk * 16 * LDP + tm * 16, LDP);
        wmma::load_matrix_sync(a_ds, dSs + kk * 16 * LDP + tm * 16, LDP);
#pragma unroll
        for (int j = 0; j < TPW; ++j) {
          const int cb = part + NPART * j;
          if (CB % NPART != 0 && cb >= CB) continue;  // warp-uniform
          const int cn = cb * 16;
          FragBRow b_do, b_q;
          wmma::load_matrix_sync(b_do, dOs + kk * 16 * LD + cn, LD);
          wmma::load_matrix_sync(b_q, Qs + kk * 16 * LD + cn, LD);
          wmma::mma_sync(dv_acc[j], a_p, b_do, dv_acc[j]);
          wmma::mma_sync(dk_acc[j], a_ds, b_q, dk_acc[j]);
        }
      }
    }

    // Epilogue: return the accumulators to unit scale, then each warp stages them through private scratch
    // (no CTA barrier needed). Keys that no query can see keep zero accumulators and are written as exact zeros.
    if (cur_ep != 0) rescale_acc(dv_acc, -cur_ep);
    if (cur_ed != 0) rescale_acc(dk_acc, -cur_ed);
#pragma unroll
    for (int j = 0; j < TPW; ++j) {
      const int cb = part + NPART * j;
      if (CB % NPART != 0 && cb >= CB) continue;  // warp-uniform
      const int row0 = k0 + tm * 16;
      const int col0 = cb * 16;
      wmma::store_matrix_sync(scr, dv_acc[j], 16, wmma::mem_row_major);
      __syncwarp();
      store_tile(p.dv + kv_base, scr, row0, col0, p.seq_k, p.dim, 1.0f, vec, lane);
      __syncwarp();
      wmma::store_matrix_sync(scr, dk_acc[j], 16, wmma::mem_row_major);
      __syncwarp();
      store_tile(p.dk + kv_base, scr, row0, col0, p.seq_k, p.dim, p.scale, vec, lane);
      __syncwarp();
    }
  }
}

// dQ: grid = (ceil(seq_q / BR), min(batch * heads_q, 65535)); y strides over (batch, query head) slices; heaviest (last) causal query tiles first.
template <int DPAD, bool DROP>
__global__ void __launch_bounds__(kThreads) xavier_fa_bwd_dq_kernel(const Params p) {
  using L = DqLayout<DPAD>;
  constexpr int BR = L::BR;
  constexpr int BC = L::BC;
  constexpr int LD = L::LD;
  constexpr int LDP = L::LDP;
  constexpr int NQ = BR / 16;                   // 16-query blocks of the CTA tile
  constexpr int NPART = kWarps / NQ;            // warps sharing one query block (split over head-dim col blocks)
  constexpr int CB = DPAD / 16;
  constexpr int TPW = (CB + NPART - 1) / NPART;  // col blocks per warp, interleaved
  static_assert(NQ * NPART == kWarps, "accumulator tiles must map onto whole warps");
  extern __shared__ __align__(128) unsigned char smem_raw[];
  __half* Qs = reinterpret_cast<__half*>(smem_raw + L::q_off);
  __half* dOs = reinterpret_cast<__half*>(smem_raw + L::do_off);
  __half* Ks = reinterpret_cast<__half*>(smem_raw + L::k_off);
  __half* Vs = reinterpret_cast<__half*>(smem_raw + L::v_off);
  __half* dSs = reinterpret_cast<__half*>(smem_raw + L::ds_off);
  float* lse_s = reinterpret_cast<float*>(smem_raw + L::lse_off);
  float* di_s = reinterpret_cast<float*>(smem_raw + L::di_off);
  int* ex_s = reinterpret_cast<int*>(smem_raw + L::ex_off);

  const int tid = threadIdx.x;
  const int warp = tid >> 5;
  const int lane = tid & 31;
  float* scr = reinterpret_cast<float*>(smem_raw + L::scr_off) + warp * L::SCR_STEP;
  const int tm = warp / NPART;    // 16-query block owned by this warp for the dQ accumulators
  const int part = warp % NPART;  // col blocks part, part + NPART, ... of the head dim
  const bool vec = p.vec != 0;
  [[maybe_unused]] const DropoutArgs drop_base = resolve_dropout<DROP>(p);

  const int q_tile = static_cast<int>(gridDim.x) - 1 - static_cast<int>(blockIdx.x);
  const int q0 = q_tile * BR;
  int nk_tiles = (p.seq_k + BC - 1) / BC;
  if (p.causal) {  // keys j <= (last valid query of this tile) + off
    const long long qmax = min(static_cast<long long>(q0) + BR, static_cast<long long>(p.seq_q)) - 1;
    long long key_end = qmax + p.off + 1;
    key_end = key_end < 0 ? 0 : (key_end < p.seq_k ? key_end : static_cast<long long>(p.seq_k));
    nk_tiles = static_cast<int>((key_end + BC - 1) / BC);
  }

  for (long long bh = blockIdx.y; bh < p.bh_count; bh += gridDim.y) {
    const size_t q_base = static_cast<size_t>(bh) * p.seq_q * p.dim;
    const size_t kv_base =
        static_cast<size_t>((bh / p.heads_q) * p.heads_k + (bh % p.heads_q) / p.group) * p.seq_k * p.dim;

    __syncthreads();  // previous batch/head iteration finished with shared memory

    FragAcc dq_acc[TPW];
#pragma unroll
    for (int j = 0; j < TPW; ++j) wmma::fill_fragment(dq_acc[j], 0.f);
    int cur_ed = 0;  // dq_acc holds (true dQ / scale) * 2^cur_ed

    if (nk_tiles > 0) {
      load_tile<BR, DPAD>(Qs, p.q + q_base, q0, p.seq_q, p.dim, vec, tid);
      load_tile<BR, DPAD>(dOs, p.dout + q_base, q0, p.seq_q, p.dim, vec, tid);
      if (tid < BR) {
        const int qi = q0 + tid;
        lse_s[tid] = (qi < p.seq_q) ? p.lse[static_cast<size_t>(bh) * p.seq_q + qi] : -INFINITY;
      }
      __syncthreads();
      row_dots<BR, DPAD>(dOs, p.o + q_base, di_s, q0, p.seq_q, p.dim, vec, warp, lane);

      for (int kt = 0; kt < nk_tiles; ++kt) {
        const int k0 = kt * BC;
        __syncthreads();  // previous key tile consumed (Q/dO/LSE/D visible at the first iteration)
        load_tile<BC, DPAD>(Ks, p.k + kv_base, k0, p.seq_k, p.dim, vec, tid);
        load_tile<BC, DPAD>(Vs, p.v + kv_base, k0, p.seq_k, p.dim, vec, tid);
        __syncthreads();
        const DropoutArgs drop = {drop_base.seed,
                                  drop_base.offset + static_cast<unsigned long long>(bh) *
                                                         static_cast<unsigned long long>(p.seq_q) *
                                                         static_cast<unsigned long long>(p.seq_k),
                                  drop_base.p, drop_base.scale};
        score_tile<BR, BC, DPAD, false, DROP>(Qs, Ks, dOs, Vs, lse_s, di_s, nullptr, dSs, ex_s, scr, q0, k0, p.seq_q,
                                              p.seq_k, p.off, p.causal, p.scale, drop, warp, lane);
        __syncthreads();

        // dQ += dS K (unscaled); block (tm, kk) of the score tile was scaled by 2^ex.
#pragma unroll
        for (int kk = 0; kk < BC / 16; ++kk) {
          const int ed = ex_s[tm * (BC / 16) + kk];
          if (ed != kZeroBlock && ed != cur_ed) {
            rescale_acc(dq_acc, ed - cur_ed);
            cur_ed = ed;
          }
          FragARow a_ds;
          wmma::load_matrix_sync(a_ds, dSs + tm * 16 * LDP + kk * 16, LDP);
#pragma unroll
          for (int j = 0; j < TPW; ++j) {
            const int cb = part + NPART * j;
            if (CB % NPART != 0 && cb >= CB) continue;  // warp-uniform
            FragBRow b_k;
            wmma::load_matrix_sync(b_k, Ks + kk * 16 * LD + cb * 16, LD);
            wmma::mma_sync(dq_acc[j], a_ds, b_k, dq_acc[j]);
          }
        }
      }
    }

    // Epilogue: return the accumulator to unit scale; rows without any visible key keep a zero accumulator and
    // are written as exact zeros.
    if (cur_ed != 0) rescale_acc(dq_acc, -cur_ed);
#pragma unroll
    for (int j = 0; j < TPW; ++j) {
      const int cb = part + NPART * j;
      if (CB % NPART != 0 && cb >= CB) continue;  // warp-uniform
      wmma::store_matrix_sync(scr, dq_acc[j], 16, wmma::mem_row_major);
      __syncwarp();
      store_tile(p.dq + q_base, scr, q0 + tm * 16, cb * 16, p.seq_q, p.dim, p.scale, vec, lane);
      __syncwarp();
    }
  }
}

static_assert(sizeof(size_t) == 8 && sizeof(uintptr_t) == 8, "byte-range validation assumes 64-bit addressing");

struct Region {
  const void* ptr;
  size_t bytes;
  size_t align;  // natural alignment required of ptr when the region is nonempty
};

// A nonempty region needs a non-null, naturally aligned base, a byte count that fits INT64_MAX (the kernels
// form 64-bit element offsets within it) and an end address that does not wrap uintptr_t. An empty region
// (zero rows) is never dereferenced and its pointer is neither required nor inspected.
bool valid_region(const Region& r) {
  if (r.bytes == 0) return true;
  if (r.ptr == nullptr || r.bytes > static_cast<size_t>(INT64_MAX)) return false;
  const uintptr_t a = reinterpret_cast<uintptr_t>(r.ptr);
  return a % r.align == 0 && r.bytes <= UINTPTR_MAX - a;
}

// Wrap-free intersection test of [a, a + a.bytes) and [b, b + b.bytes); both must have passed valid_region().
bool overlaps(const Region& a, const Region& b) {
  if (a.bytes == 0 || b.bytes == 0) return false;
  const uintptr_t pa = reinterpret_cast<uintptr_t>(a.ptr);
  const uintptr_t pb = reinterpret_cast<uintptr_t>(b.ptr);
  return pa < pb ? (pb - pa) < a.bytes : (pa - pb) < b.bytes;
}

template <int DPAD, bool DROP>
cudaError_t launch(const Params& p, cudaStream_t stream) {
  int dev = 0;
  cudaError_t err = cudaGetDevice(&dev);
  if (err != cudaSuccess) return err;
  int optin = 0;
  err = cudaDeviceGetAttribute(&optin, cudaDevAttrMaxSharedMemoryPerBlockOptin, dev);
  if (err != cudaSuccess) return err;
  const unsigned gy_q = static_cast<unsigned>(p.bh_count < 65535 ? p.bh_count : 65535);
  const unsigned gy_kv = static_cast<unsigned>(p.kv_count < 65535 ? p.kv_count : 65535);

  if (p.seq_k > 0) {
    constexpr size_t smem = DkdvLayout<DPAD>::bytes;
    if (smem > static_cast<size_t>(optin)) return cudaErrorInvalidConfiguration;
    if (smem > kStaticSmemLimit) {
      err = cudaFuncSetAttribute(xavier_fa_bwd_dkdv_kernel<DPAD, DROP>, cudaFuncAttributeMaxDynamicSharedMemorySize,
                                 static_cast<int>(smem));
      if (err != cudaSuccess) return err;
    }
    const unsigned gx = static_cast<unsigned>((static_cast<long long>(p.seq_k) + DkdvLayout<DPAD>::BC - 1) /
                                              DkdvLayout<DPAD>::BC);
    xavier_fa_bwd_dkdv_kernel<DPAD, DROP><<<dim3(gx, gy_kv, 1), dim3(kThreads, 1, 1), smem, stream>>>(p);
    err = cudaGetLastError();
    if (err != cudaSuccess) return err;
  }
  if (p.seq_q > 0) {
    constexpr size_t smem = DqLayout<DPAD>::bytes;
    if (smem > static_cast<size_t>(optin)) return cudaErrorInvalidConfiguration;
    if (smem > kStaticSmemLimit) {
      err = cudaFuncSetAttribute(xavier_fa_bwd_dq_kernel<DPAD, DROP>, cudaFuncAttributeMaxDynamicSharedMemorySize,
                                 static_cast<int>(smem));
      if (err != cudaSuccess) return err;
    }
    const unsigned gx = static_cast<unsigned>((static_cast<long long>(p.seq_q) + DqLayout<DPAD>::BR - 1) /
                                              DqLayout<DPAD>::BR);
    xavier_fa_bwd_dq_kernel<DPAD, DROP><<<dim3(gx, gy_q, 1), dim3(kThreads, 1, 1), smem, stream>>>(p);
    err = cudaGetLastError();
    if (err != cudaSuccess) return err;
  }
  return cudaSuccess;
}

template <bool DROP>
cudaError_t dispatch(const Params& p, cudaStream_t stream) {
  if (p.dim <= 32) return launch<32, DROP>(p, stream);
  if (p.dim <= 64) return launch<64, DROP>(p, stream);
  if (p.dim <= 96) return launch<96, DROP>(p, stream);
  if (p.dim <= 128) return launch<128, DROP>(p, stream);
  if (p.dim <= 160) return launch<160, DROP>(p, stream);
  if (p.dim <= 192) return launch<192, DROP>(p, stream);
  if (p.dim <= 224) return launch<224, DROP>(p, stream);
  return launch<256, DROP>(p, stream);
}

bool mul_fits(size_t a, size_t b, size_t* out) { return !__builtin_mul_overflow(a, b, out); }

}  // namespace

// drop == nullptr is the unchanged no-dropout path (dev must then be nullptr); otherwise *drop is already range-checked
// (0 < p < 1). dev == nullptr: drop->seed / drop->offset are the by-value Philox state, the offset being the stream index
// of attention element (b = 0, h = 0, i = 0, j = 0); dev != nullptr: the state lives in the two device words of *dev
// (drop->seed / drop->offset are ignored) and is only read by the kernels.
static cudaError_t backward_impl(const __half* q, const __half* k, const __half* v, const __half* out, const float* lse,
                                 const __half* dout, __half* dq, __half* dk, __half* dv, int batch, int heads,
                                 int heads_k, int seq_q, int seq_k, int dim, float scale, int causal,
                                 cudaStream_t stream, const DropoutArgs* drop, const DropoutDeviceState* dev) {
  if (batch < 0 || heads < 0 || heads_k < 0 || seq_q < 0 || seq_k < 0 || dim < 1 || dim > kMaxDim)
    return cudaErrorInvalidValue;
  // heads == 0 needs heads_k == 0; otherwise heads must be a positive multiple of heads_k.
  if (heads == 0 ? heads_k != 0 : (heads_k == 0 || heads % heads_k != 0)) return cudaErrorInvalidValue;
  if (seq_q > kMaxSeq || seq_k > kMaxSeq) return cudaErrorInvalidValue;
  if (causal < 0 || causal > 2) return cudaErrorInvalidValue;
  if (!std::isfinite(scale)) return cudaErrorInvalidValue;
  const long long bh = static_cast<long long>(batch) * heads;
  const long long kv_bh = static_cast<long long>(batch) * heads_k;
  if (bh == 0 || (seq_q == 0 && seq_k == 0)) return cudaSuccess;  // nothing to produce

  // Byte sizes with overflow checks (a tensor with zero rows has zero bytes and may carry a null pointer).
  size_t q_elems = 0, kv_elems = 0, lse_elems = 0, q_bytes = 0, kv_bytes = 0, lse_bytes = 0;
  if (!mul_fits(static_cast<size_t>(bh), static_cast<size_t>(seq_q), &lse_elems) ||
      !mul_fits(lse_elems, static_cast<size_t>(dim), &q_elems) ||
      !mul_fits(q_elems, sizeof(__half), &q_bytes) || !mul_fits(lse_elems, sizeof(float), &lse_bytes))
    return cudaErrorInvalidValue;
  if (!mul_fits(static_cast<size_t>(kv_bh), static_cast<size_t>(seq_k), &kv_elems) ||
      !mul_fits(kv_elems, static_cast<size_t>(dim), &kv_elems) || !mul_fits(kv_elems, sizeof(__half), &kv_bytes))
    return cudaErrorInvalidValue;
  // Dropout stream indices offset + [0, bh * seq_q * seq_k) must fit in 64 bits. A by-value offset is checked here; a
  // device-resident offset cannot be read without a synchronisation, so only the count is checked (caller contract).
  if (drop != nullptr) {
    size_t total = 0;
    if (!mul_fits(lse_elems, static_cast<size_t>(seq_k), &total) ||
        (dev == nullptr && drop->offset > UINT64_MAX - total))
      return cudaErrorInvalidValue;
  }

  constexpr size_t kHalfAlign = alignof(__half);
  const Region inputs[] = {{q, q_bytes, kHalfAlign},  {k, kv_bytes, kHalfAlign}, {v, kv_bytes, kHalfAlign},
                           {out, q_bytes, kHalfAlign}, {dout, q_bytes, kHalfAlign}, {lse, lse_bytes, alignof(float)}};
  const Region outputs[] = {{dq, q_bytes, kHalfAlign}, {dk, kv_bytes, kHalfAlign}, {dv, kv_bytes, kHalfAlign}};
  for (const Region& r : inputs)
    if (!valid_region(r)) return cudaErrorInvalidValue;
  for (const Region& r : outputs)
    if (!valid_region(r)) return cudaErrorInvalidValue;
  // Outputs must not alias any input or each other (inputs are re-read while gradients are produced).
  for (int i = 0; i < 3; ++i) {
    for (const Region& r : inputs)
      if (overlaps(outputs[i], r)) return cudaErrorInvalidValue;
    for (int j = i + 1; j < 3; ++j)
      if (overlaps(outputs[i], outputs[j])) return cudaErrorInvalidValue;
  }
  // Device-resident state: two readable, 8-byte aligned words that no output of this call overlaps (the kernels read them
  // while gradients are written). That they are device-accessible memory cannot be checked.
  if (dev != nullptr) {
    const Region words[] = {{dev->seed, sizeof(unsigned long long), alignof(unsigned long long)},
                            {dev->offset, sizeof(unsigned long long), alignof(unsigned long long)}};
    for (const Region& w : words) {
      if (!valid_region(w)) return cudaErrorInvalidValue;
      for (const Region& r : outputs)
        if (overlaps(w, r)) return cudaErrorInvalidValue;
    }
  }

  // 16-byte vectorised global access path: same algorithm, wider loads/stores. Every nonempty half tensor
  // (all inputs except LSE, and all outputs) must be 16-byte aligned.
  auto a16 = [](const Region& r) { return r.bytes == 0 || reinterpret_cast<uintptr_t>(r.ptr) % 16 == 0; };
  bool vec16 = (dim % 8 == 0);
  for (int i = 0; i < 5; ++i) vec16 = vec16 && a16(inputs[i]);
  for (const Region& r : outputs) vec16 = vec16 && a16(r);
  const int vec = vec16 ? 1 : 0;

  Params p;
  p.q = q;
  p.k = k;
  p.v = v;
  p.o = out;
  p.dout = dout;
  p.lse = lse;
  p.dq = dq;
  p.dk = dk;
  p.dv = dv;
  p.bh_count = bh;
  p.kv_count = kv_bh;
  p.heads_q = heads;
  p.heads_k = heads_k;
  p.group = heads / heads_k;
  p.off = causal == 2 ? 0 : static_cast<long long>(seq_k) - seq_q;
  p.seq_q = seq_q;
  p.seq_k = seq_k;
  p.dim = dim;
  p.causal = causal;
  p.vec = vec;
  p.scale = scale;
  p.drop = drop != nullptr ? *drop : DropoutArgs{0ull, 0ull, 0.f, 1.f};
  p.drop_seed_dev = dev != nullptr ? dev->seed : nullptr;
  p.drop_offset_dev = dev != nullptr ? dev->offset : nullptr;

  return drop != nullptr ? dispatch<true>(p, stream) : dispatch<false>(p, stream);
}

extern "C" cudaError_t xavier_fa_backward_gqa(const __half* q, const __half* k, const __half* v, const __half* out,
                                              const float* lse, const __half* dout, __half* dq, __half* dk,
                                              __half* dv, int batch, int heads, int heads_k, int seq_q, int seq_k,
                                              int dim, float scale, int causal, cudaStream_t stream) {
  return backward_impl(q, k, v, out, lse, dout, dq, dk, dv, batch, heads, heads_k, seq_q, seq_k, dim, scale, causal,
                       stream, nullptr, nullptr);
}

extern "C" cudaError_t xavier_fa_backward_dropout_gqa(const __half* q, const __half* k, const __half* v,
                                                      const __half* out, const float* lse, const __half* dout,
                                                      __half* dq, __half* dk, __half* dv, int batch, int heads_q,
                                                      int heads_k, int seq_q, int seq_k, int dim, float scale,
                                                      int causal, float dropout_p, unsigned long long seed,
                                                      unsigned long long philox_offset, cudaStream_t stream) {
  if (!(dropout_p >= 0.f && dropout_p < 1.f)) return cudaErrorInvalidValue;  // also rejects NaN
  if (dropout_p == 0.f)  // exactly the no-dropout call
    return backward_impl(q, k, v, out, lse, dout, dq, dk, dv, batch, heads_q, heads_k, seq_q, seq_k, dim, scale, causal,
                         stream, nullptr, nullptr);
  const float keep_scale = static_cast<float>(1.0 / (1.0 - static_cast<double>(dropout_p)));
  const DropoutArgs drop = {seed, philox_offset, dropout_p, keep_scale};
  return backward_impl(q, k, v, out, lse, dout, dq, dk, dv, batch, heads_q, heads_k, seq_q, seq_k, dim, scale, causal,
                       stream, &drop, nullptr);
}

// Same as xavier_fa_backward_dropout_gqa, but seed and philox_offset are read on the GPU from *seed_device / *offset_device
// when each backward kernel executes (stream order). Never reads, copies or synchronises the words on the host. p == 0 is
// the plain no-dropout call and does not inspect the two pointers (they may be null). See xavier_flash.h for the contract.
extern "C" cudaError_t xavier_fa_backward_dropout_gqa_device(
    const __half* q, const __half* k, const __half* v, const __half* out, const float* lse, const __half* dout,
    __half* dq, __half* dk, __half* dv, int batch, int heads_q, int heads_k, int seq_q, int seq_k, int dim, float scale,
    int causal, float dropout_p, const unsigned long long* seed_device, const unsigned long long* offset_device,
    cudaStream_t stream) {
  if (!(dropout_p >= 0.f && dropout_p < 1.f)) return cudaErrorInvalidValue;  // also rejects NaN
  if (dropout_p == 0.f)  // exactly the no-dropout call
    return backward_impl(q, k, v, out, lse, dout, dq, dk, dv, batch, heads_q, heads_k, seq_q, seq_k, dim, scale, causal,
                         stream, nullptr, nullptr);
  const float keep_scale = static_cast<float>(1.0 / (1.0 - static_cast<double>(dropout_p)));
  const DropoutArgs drop = {0ull, 0ull, dropout_p, keep_scale};  // seed / offset come from the device words
  const DropoutDeviceState dev = {seed_device, offset_device};
  return backward_impl(q, k, v, out, lse, dout, dq, dk, dv, batch, heads_q, heads_k, seq_q, seq_k, dim, scale, causal,
                       stream, &drop, &dev);
}

extern "C" cudaError_t xavier_fa_backward(const __half* q, const __half* k, const __half* v, const __half* out,
                                          const float* lse, const __half* dout, __half* dq, __half* dk,
                                          __half* dv, int batch, int heads, int seq_q, int seq_k, int dim,
                                          float scale, int causal, cudaStream_t stream) {
  return xavier_fa_backward_gqa(q, k, v, out, lse, dout, dq, dk, dv, batch, heads, heads, seq_q, seq_k, dim, scale,
                                causal, stream);
}
