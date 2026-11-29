// Experimental native Xavier attention ABI. No PyTorch registration or complete FlashAttention compatibility is implied.
// Buffers reside on the selected CUDA device and must not overlap. Q/O/dO/dQ use contiguous [batch, heads, seq_q, dim];
// K/V/dK/dV use [batch, heads, seq_k, dim]. LSE is float32 [batch, heads, seq_q]. Values are FP16, accumulation is FP32.
// Scores are scale * dot(Q, K); causal = 0 (no mask), 1 (bottom-right: key j <= query i + seq_k - seq_q) or 2 (top-left:
// key j <= query i, SDPA is_causal for any seq_q/seq_k). Fully masked rows have zero O and -INFINITY LSE.
// Kernels accept 1 <= dim <= 256 (129..256 experimental); backward additionally limits each sequence length to 2^30.
// Launches are asynchronous on stream; cudaSuccess only confirms launch submission, not GPU completion.
//
// Grouped-query / multi-query attention (xavier_fa_forward_gqa / xavier_fa_backward_gqa): Q/O/dO/dQ/LSE carry heads_q
// heads, K/V/dK/dV carry heads_k heads ([batch, heads_k, seq_k, dim]). heads_q must be a positive multiple of heads_k
// (heads_k == 1 is MQA, heads_k == heads_q is plain multi-head attention); query head h attends with key/value head
// h / (heads_q / heads_k), i.e. torch.repeat_interleave on the K/V head dimension (the scaled_dot_product_attention
// enable_gqa convention). heads_q == 0 requires heads_k == 0 (nothing to compute, cudaSuccess); any other relation returns
// cudaErrorInvalidValue before any launch or write. LSE is per query head. dK and dV are the exact sums over the heads_q /
// heads_k query heads of each group, formed in one FP32 accumulator with a fixed order (no atomics, deterministic) and rounded
// to FP16 once; dQ is per query head. xavier_fa_forward / xavier_fa_backward are the heads_k == heads_q case and behave
// exactly as the corresponding _gqa call with heads_k == heads.
//
// Attention dropout (xavier_fa_forward_dropout_gqa / xavier_fa_backward_dropout_gqa; FP16 only). Same layouts, validation,
// stream semantics and GQA mapping as the corresponding _gqa call, plus dropout_p, seed and philox_offset (all by value;
// the *_device variants below read seed and offset from device memory instead):
//   O = (M * softmax(S) / (1 - dropout_p)) V with M in {0,1} drawn per attention-matrix element. The softmax and the saved LSE
//   are those of the undropped scores (LSE equals the no-dropout LSE); the 1/(1-p) factor is applied in the final FP32
//   normalisation, never to FP16 P operands. dropout_p must satisfy 0 <= p < 1 (NaN, negative, >= 1: cudaErrorInvalidValue
//   before any launch or write). p == 0 is exactly the no-dropout call (bitwise identical results; seed and offset are ignored).
//   Mask: Philox4x32-10 (Salmon et al., SC'11; Random123 constants/round count, the generator behind cuRAND's
//   curandStatePhilox4_32_10_t). For attention element (b, h, i, j) (h = query head, i/j absolute row/column, never
//   tile- or causal-relative) the stream index is n = philox_offset + ((b * heads_q + h) * seq_q + i) * seq_k + j; the 32-bit
//   word is output n % 4 of the Philox block with key = (low32(seed), high32(seed)) and counter = (low32(n / 4),
//   high32(n / 4), 0, 0). u = fmaf(float(word), 2^-32, 2^-33) (the curand_uniform formula); the element is kept iff u > p.
//   This is a pure function of (seed, philox_offset, p, b, h, i, j, heads_q, seq_q, seq_k): independent of dim, heads_k,
//   causal, tiling, launch geometry and call order, so backward recomputes the identical mask for every query head of a
//   GQA group without storing it. It is the curand_init(seed, 0, offset + (b * heads_q + h) * seq_q * seq_k) + skipahead(i * seq_k + j)
//   + curand_uniform4 convention of PyTorch's memory-efficient attention; selftest.cu checks that equivalence against the
//   cuRAND device API when run on a GPU (no claim until that run has been observed).
//   The caller owns the generator state: it must reserve batch * heads_q * seq_q * seq_k consecutive stream values starting at
//   philox_offset and pass the same (dropout_p, seed, philox_offset, shapes, causal) to forward and backward. The library
//   keeps no state and cannot detect a mismatch (gradients would silently use a different mask). philox_offset plus that
//   count must not overflow 2^64, otherwise cudaErrorInvalidValue. backward needs the dropout forward's out and lse.
//   dK/dV group sums, determinism and no-atomics behaviour are unchanged. A forward O element that overflows FP16 after the
//   1/(1-p) factor is +-INF exactly as it would be for the mathematically equal result. No mask tensor is produced.
//
// Device-resident dropout state (xavier_fa_forward_dropout_gqa_device / xavier_fa_backward_dropout_gqa_device; FP16 only).
// Identical to the by-value dropout calls above in every argument and in the dropout function, except that seed and
// philox_offset are not passed by value: seed_device and offset_device point to one unsigned long long each (the same two
// 64-bit quantities, same meaning, in memory the GPU can access, 8-byte aligned; both may refer to the same word or to
// separate allocations). The argument order is that of the by-value call with these two pointers in place of seed and
// philox_offset, then stream. For equal values the results are bitwise identical to the by-value call (checked by selftest.cu
// on a GPU; no claim until that run has been observed).
//   Timing and ordering: the words are read ON THE GPU, never on the host: each thread of each kernel of the call loads each
//   word once, at kernel entry (not inside the tile loops), when the kernel executes, i.e. after all work enqueued on stream
//   before the call (including a kernel or copy that writes the words) and before work enqueued after it. The call performs
//   no host read, host-to-device or device-to-host copy and no synchronisation of the state; returning only means the
//   launches were submitted. backward launches two kernels (dK/dV, dQ), each loading the words at its own start.
//   Caller obligations (none can be checked by the library):
//    1. Both pointers refer to live memory the GPU can access until all work submitted by the call has completed. Host-only
//       memory that the GPU cannot access is undefined behaviour (an asynchronous fault, not an error code from the call).
//    2. The words are not modified by anything that can run concurrently with the call's kernels (other streams, host stores
//       to mapped memory, kernels without a stream/event/graph dependency). Writes ordered before the call by stream order,
//       events or graph edges are the intended way to update them, and later writes must be ordered after the call's kernels.
//    3. forward and backward must see the same two values: they are separate calls, no snapshot is kept, and a mismatch is
//       not detectable (gradients would silently use a different mask), as for the by-value API.
//    4. Offset reservation is the caller's job exactly as for the by-value API (batch * heads_q * seq_q * seq_k consecutive
//       stream values starting at the offset word; advancing or re-seeding the generator state, if any, is not done here).
//    5. OVERFLOW IS NOT CHECKED: the by-value call rejects philox_offset + batch * heads_q * seq_q * seq_k > 2^64 with
//       cudaErrorInvalidValue before any launch, but the offset word cannot be inspected on the host without a
//       synchronisation, so the device-state calls cannot do that. The caller must guarantee offset + count <= 2^64. If it does
//       not, the call still returns cudaSuccess and the output is NOT a valid dropout mask for the reserved range (the stream
//       index arithmetic is modulo 2^64 in the current implementation, reusing stream positions; that is not a guarantee and
//       is not tested). Only the count itself (batch * heads_q * seq_q * seq_k <= 2^64) is validated, as in the by-value call.
//   Host-side validation before any launch or write (cudaErrorInvalidValue): everything the by-value call validates except
//   the offset overflow, plus, when dropout_p > 0 and the problem is nonempty: seed_device and offset_device non-null, 8-byte
//   aligned, address range not wrapping, and not overlapping any tensor the call writes (O / LSE; dQ / dK / dV). NOT validated:
//   that the pointers are GPU-accessible, and that their values are what the caller intends. dropout_p == 0 is exactly the
//   no-dropout call and does not inspect the two pointers (they may be null). Like every call here, an empty problem (nothing
//   to produce) returns cudaSuccess before any pointer is inspected.
//   CUDA graph capture: the calls are ordinary stream kernel launches; a captured kernel node stores the two POINTERS, so every
//   replay reads the then-current contents. The caller must keep the pointed-to memory alive for the lifetime of the graph
//   exec and update it for each replay (a captured kernel/memcpy node ahead of the attention nodes, or a copy between
//   replays), and must reserve the offset range per replay. The call's host side never touches the words; it issues the same
//   device queries and (backward, for tile shapes whose dynamic shared memory exceeds 48 KB) cudaFuncSetAttribute calls as
//   the by-value call, and whether the driver accepts those during capture is checked by running selftest.cu, not assumed.
//   selftest.cu exercises capture and replay with changing state on a GPU (no claim until that run has been observed). How a
//   framework materialises its generator state into the words (for example PyTorch's graph-safe Philox seed/offset) is
//   outside this library.
// No padding mask, variable-length batching or other dtypes are represented by this ABI; framework generator registration and
// per-replay offset advancement are not implemented here. Those features remain required work.
#ifndef XAVIER_FLASH_H
#define XAVIER_FLASH_H
#include <cuda_fp16.h>
#include <cuda_runtime_api.h>

#ifdef __cplusplus
extern "C" {
#endif
cudaError_t xavier_fa_forward(const __half* q, const __half* k, const __half* v, __half* out, float* lse,
                             int batch, int heads, int seq_q, int seq_k, int dim, float scale, int causal, cudaStream_t stream);
cudaError_t xavier_fa_backward(const __half* q, const __half* k, const __half* v, const __half* out, const float* lse,
                              const __half* dout, __half* dq, __half* dk, __half* dv, int batch, int heads,
                              int seq_q, int seq_k, int dim, float scale, int causal, cudaStream_t stream);
cudaError_t xavier_fa_forward_gqa(const __half* q, const __half* k, const __half* v, __half* out, float* lse,
                                  int batch, int heads_q, int heads_k, int seq_q, int seq_k, int dim, float scale,
                                  int causal, cudaStream_t stream);
cudaError_t xavier_fa_backward_gqa(const __half* q, const __half* k, const __half* v, const __half* out,
                                   const float* lse, const __half* dout, __half* dq, __half* dk, __half* dv, int batch,
                                   int heads_q, int heads_k, int seq_q, int seq_k, int dim, float scale, int causal,
                                   cudaStream_t stream);
cudaError_t xavier_fa_forward_dropout_gqa(const __half* q, const __half* k, const __half* v, __half* out, float* lse,
                                          int batch, int heads_q, int heads_k, int seq_q, int seq_k, int dim, float scale,
                                          int causal, float dropout_p, unsigned long long seed,
                                          unsigned long long philox_offset, cudaStream_t stream);
cudaError_t xavier_fa_backward_dropout_gqa(const __half* q, const __half* k, const __half* v, const __half* out,
                                           const float* lse, const __half* dout, __half* dq, __half* dk, __half* dv,
                                           int batch, int heads_q, int heads_k, int seq_q, int seq_k, int dim, float scale,
                                           int causal, float dropout_p, unsigned long long seed,
                                           unsigned long long philox_offset, cudaStream_t stream);
cudaError_t xavier_fa_forward_dropout_gqa_device(const __half* q, const __half* k, const __half* v, __half* out, float* lse,
                                                 int batch, int heads_q, int heads_k, int seq_q, int seq_k, int dim,
                                                 float scale, int causal, float dropout_p,
                                                 const unsigned long long* seed_device,
                                                 const unsigned long long* offset_device, cudaStream_t stream);
cudaError_t xavier_fa_backward_dropout_gqa_device(const __half* q, const __half* k, const __half* v, const __half* out,
                                                  const float* lse, const __half* dout, __half* dq, __half* dk,
                                                  __half* dv, int batch, int heads_q, int heads_k, int seq_q, int seq_k,
                                                  int dim, float scale, int causal, float dropout_p,
                                                  const unsigned long long* seed_device,
                                                  const unsigned long long* offset_device, cudaStream_t stream);
#ifdef __cplusplus
}
#endif
#endif
