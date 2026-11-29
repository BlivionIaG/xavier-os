// Xavier sm_72 experimental attention: ATen glue for PyTorch commit 5c4886908584029761b579af026dcfb627c84070.
// Staged to aten/src/ATen/native/transformers/cuda/xavier_flash/ by apply_pytorch_integration.sh; compiled only with USE_XAVIER_FLASH.
//
// What is selected (everything else returns false and runs the unmodified CUTLASS kernels; nothing is approximated):
//   * device compute capability exactly 7.2, runtime switch enabled (XAVIER_FA=1 or torch.ops.xavier_flash.set_enabled(True));
//   * query/key/value (and out/grad_out in backward) are float16, 4-D [B, S, H, D] as seen by _efficient_attention_*;
//   * Hq a positive multiple of Hkv (Hkv == Hq: plain MHA; 1 < Hkv < Hq: GQA; Hkv == 1: MQA), key and value with the same Hkv,
//     key/value head dim == query head dim, 1 <= D <= 256, 1 <= Sq, Sk <= 2^30, B, Hq, Hkv <= INT_MAX;
//   * no attn bias, no cu_seqlens (varlen), no seqlen_k tensor, no window_size; dropout only as described below;
//   * mask: custom_mask_type 0 (none), 1 (CausalFromTopLeft, j <= i, what SDPA is_causal=True means, any Sq/Sk), and 2
//     (CausalFromBottomRight, j <= i + Sk - Sq: the CausalBias ABI semantics);
//   * device sharedMemPerBlockOptin >= 78144 B for D <= 128 and >= 89408 B for D > 128 (the backward kernels' largest
//     dynamic shared memory, see backward.cu header), applied to forward too so that a selected forward can always be
//     followed by its backward.
// Backward additionally requires no bias gradient, no shared_storage_dqdkdv and no num_splits_key hint.
//
// GQA/MQA: the stock _efficient_attention_* ops accept Hq % Hkv == 0 themselves (query head h uses key/value head
// h / (Hq / Hkv), the repeat_interleave / SDPA enable_gqa convention) and SDPA reaches them with unexpanded K/V, both for
// enable_gqa=True and for an MQA key/value with a single head. That is exactly the layout of xavier_fa_{forward,backward}_gqa,
// so K/V are passed as [B, Hkv, S, D] without any expansion. dQ is [B, Hq, Sq, D]; dK/dV are [B, Hkv, Sk, D] and the sum over
// the Hq / Hkv query heads of a group is formed by the kernel in one FP32 accumulator in a fixed order (deterministic, no
// atomics, no expanded dK/dV allocation) and rounded to fp16 once -- stock instead rounds every query head's gradient to fp16
// and reduces afterwards. Head counts that violate the divisibility contract never reach this hook (the stock op raises first);
// the 'gqa' reject reason is a defensive guard for them and for key/value head-count mismatch.
//
// Dropout: 0 < dropout_p < 1 (as a float32) is selected for the same shapes through xavier_fa_{forward,backward}_dropout_gqa
// (eager, host seed/offset) or their _device variants (graph capture, device seed/offset); xavier_flash_torch.h documents how the
// stock op's Philox state is handed over. The mask is the Philox stream of the stock memory-efficient op (element (b, h, i, j) uses
// stream value offset + ((b * Hq + h) * Sq + i) * Sk + j, kept iff uniform > p, kept values scaled by 1 / (1 - p), LSE of the
// undropped scores; indexing documented in xavier_flash.h). The generator reservation and the saved seed_t / offset_t are the
// stock op's, untouched except that a captured forward has them filled here. dropout_p == 0 is the unchanged no-dropout call.
// Any other dropout_p (negative, >= 1, NaN, float32 underflow), RNG tensors the kernels cannot use ('rng_state') or a host-side
// offset overflow stay on the stock path.
//
// Forward and backward use the same predicate, so a forward/backward pair of one autograd graph takes the same path. Do not flip
// the runtime switch between a forward and its backward. (Mixing is numerically unsafe only for fully masked rows, whose
// logsumexp is -inf here and 0 in the stock kernel.)
//
// Layout: q/k/v/out/grad_out that are not already contiguous [B, H, S, D] views are copied once (counted in layout_copies);
// outputs and gradients are returned as [B, S, H, D] *views* of contiguous [B, H, S, D] buffers, so their strides differ from
// the stock kernel's. Eager mode only; torch.compile / inductor stride assertions are untested.
//
// Observability: torch.ops.xavier_flash.{stats,reset_stats,set_enabled,enabled,build_info}; stats count per direction how many
// selected calls were grouped (Hkv < Hq), used dropout, and read device-resident RNG state (graph capture / CUDA seed tensors);
// XAVIER_FA_TRACE=1 prints one stderr line per call on a 7.2 device.
#include <ATen/ATen.h>
#include <ATen/cuda/CUDAContext.h>
#include <ATen/native/transformers/cuda/xavier_flash/xavier_flash_torch.h>
#include <ATen/native/transformers/sdp_utils_cpp.h>
#include <c10/cuda/CUDAException.h>
#include <c10/cuda/CUDAGuard.h>
#include <c10/util/Exception.h>
#include <c10/util/safe_numerics.h>
#include <torch/library.h>

#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#include <limits>
#include <sstream>
#include <string>

#include "kernels/xavier_flash.h"

namespace at::native::xavier_flash {
namespace {

constexpr int64_t kMaxSeq = int64_t{1} << 30; // backward.cu limit (forward has none)
constexpr int64_t kMaxDim = 256;
// Mirrors the dynamic shared memory of backward.cu's largest kernels (documented in its header); re-sync if backward.cu changes.
constexpr size_t kMinOptinSharedMemory = 78144;         // D <= 128
constexpr size_t kMinOptinSharedMemoryLargeDim = 89408; // D > 128, dim 256 dK/dV

enum Reject : int {
  kDisabled = 0,
  kDtype,
  kBias,
  kDropout,
  kVarlen,
  kSeqlenK,
  kWindow,
  kGqa,
  kHeadDim,
  kSeqLen,
  kBatchHeads,
  kMaskType,
  kSharedMemory,
  kBackwardOption,
  kRngState,
  kRejectCount
};
constexpr const char* kRejectNames[kRejectCount] = {
    "disabled", "dtype", "bias", "dropout", "varlen", "seqlen_k", "window", "gqa",
    "head_dim", "seq_len", "batch_heads", "mask_type", "shared_memory", "backward_option", "rng_state"};

constexpr int kNotApplicable = -2; // not a 7.2 device: stock path, nothing counted
constexpr int kOk = -1;

struct Plan {
  int64_t B = 0, Hq = 0, Hk = 0, M = 0, N = 0, D = 0;
  int causal = 0;
  // Dropout: dropout_p in (0, 1) when active. Exactly one of {host seed/offset, device pointers} is meaningful when active.
  bool dropout = false;
  float dropout_p = 0.f;
  bool device_rng = false;
  unsigned long long seed = 0, offset = 0; // !device_rng
  const unsigned long long* seed_ptr = nullptr; // device_rng: CUDA int64 scalars on the query device
  const unsigned long long* offset_ptr = nullptr;
  bool grouped() const { return Hk != Hq; }
};

std::atomic<int64_t> g_selected[2];
std::atomic<int64_t> g_grouped[2]; // subset of g_selected with Hkv < Hq
std::atomic<int64_t> g_dropout[2]; // subset of g_selected with dropout
std::atomic<int64_t> g_device_rng[2]; // subset of g_selected with dropout whose seed/offset live in device memory
std::atomic<int64_t> g_rejected[2][kRejectCount];
std::atomic<int64_t> g_layout_copies;

bool env_flag(const char* name) {
  const char* v = std::getenv(name);
  return v != nullptr && std::strcmp(v, "1") == 0;
}
std::atomic<bool> g_enabled{env_flag("XAVIER_FA")};
const bool g_trace = env_flag("XAVIER_FA_TRACE");

int classify(
    const at::Tensor& query,
    const at::Tensor& key,
    const at::Tensor& value,
    std::initializer_list<const at::Tensor*> other_half,
    bool has_bias,
    bool has_varlen,
    bool has_seqlen_k,
    bool has_window,
    double dropout_p,
    int64_t mask_type,
    Plan& plan) {
  const cudaDeviceProp* props = at::cuda::getDeviceProperties(query.device().index());
  if (props->major != 7 || props->minor != 2) return kNotApplicable;
  if (!g_enabled.load(std::memory_order_relaxed)) return kDisabled;
  if (query.scalar_type() != at::kHalf || key.scalar_type() != at::kHalf || value.scalar_type() != at::kHalf) return kDtype;
  for (const at::Tensor* t : other_half) {
    if (t->scalar_type() != at::kHalf) return kDtype;
  }
  if (has_bias) return kBias;
  if (dropout_p != 0.0) {
    // The ABI takes a float32 p in (0, 1); p >= 1, negative, NaN and float32 underflow keep the stock semantics.
    const float p = static_cast<float>(dropout_p);
    if (!(p > 0.f && p < 1.f)) return kDropout;
    plan.dropout = true;
    plan.dropout_p = p;
  }
  if (has_varlen) return kVarlen;
  if (has_seqlen_k) return kSeqlenK;
  if (has_window) return kWindow;

  plan.B = query.size(0);
  plan.M = query.size(1);
  plan.Hq = query.size(2);
  plan.Hk = key.size(2);
  plan.D = query.size(3);
  plan.N = key.size(1);
  if (value.size(2) != plan.Hk || plan.Hk < 1 || plan.Hq < plan.Hk || plan.Hq % plan.Hk != 0) return kGqa;
  if (key.size(3) != plan.D || value.size(3) != plan.D || plan.D < 1 || plan.D > kMaxDim) return kHeadDim;
  if (plan.M < 1 || plan.N < 1 || plan.M > kMaxSeq || plan.N > kMaxSeq) return kSeqLen;
  constexpr int64_t kIntMax = std::numeric_limits<int>::max();
  if (plan.B < 1 || plan.B > kIntMax || plan.Hq > kIntMax) return kBatchHeads;

  if (mask_type == 0) {
    plan.causal = 0;
  } else if (mask_type == 1) { // SDPA is_causal: top-left, j <= i for any Sq/Sk
    plan.causal = 2;
  } else if (mask_type == 2) { // CausalBias.LOWER_RIGHT: j <= i + N - M, the ABI semantics
    plan.causal = 1;
  } else {
    return kMaskType;
  }
  const size_t min_shared = plan.D > 128 ? kMinOptinSharedMemoryLargeDim : kMinOptinSharedMemory;
  if (props->sharedMemPerBlockOptin < min_shared) return kSharedMemory;
  return kOk;
}

void note(bool backward, int verdict, const Plan& plan) {
  if (verdict == kNotApplicable) return;
  if (verdict == kOk) {
    g_selected[backward].fetch_add(1, std::memory_order_relaxed);
    if (plan.grouped()) g_grouped[backward].fetch_add(1, std::memory_order_relaxed);
    if (plan.dropout) g_dropout[backward].fetch_add(1, std::memory_order_relaxed);
    if (plan.device_rng) g_device_rng[backward].fetch_add(1, std::memory_order_relaxed);
  } else {
    g_rejected[backward][verdict].fetch_add(1, std::memory_order_relaxed);
  }
  if (g_trace) {
    std::fprintf(
        stderr, "xavier_flash: %s %s", backward ? "backward" : "forward", verdict == kOk ? "selected" : "stock");
    if (verdict == kOk) {
      std::fprintf(
          stderr, " B=%lld Hq=%lld Hk=%lld Sq=%lld Sk=%lld D=%lld causal=%d", (long long)plan.B, (long long)plan.Hq,
          (long long)plan.Hk, (long long)plan.M, (long long)plan.N, (long long)plan.D, plan.causal);
      if (plan.dropout) {
        std::fprintf(stderr, " dropout_p=%g rng=%s", (double)plan.dropout_p, plan.device_rng ? "device" : "host");
      }
      std::fprintf(stderr, "\n");
    } else {
      std::fprintf(stderr, " reason=%s\n", kRejectNames[verdict]);
    }
  }
}

// [B, S, H, D] -> contiguous [B, H, S, D]; copies (and counts) only when the view is not already contiguous.
at::Tensor as_bhsd(const at::Tensor& t) {
  at::Tensor v = t.permute({0, 2, 1, 3});
  if (v.is_contiguous()) return v;
  g_layout_copies.fetch_add(1, std::memory_order_relaxed);
  return v.contiguous();
}

const __half* hptr(const at::Tensor& t) {
  return reinterpret_cast<const __half*>(t.const_data_ptr());
}
__half* hptr_mut(at::Tensor& t) {
  return reinterpret_cast<__half*>(t.mutable_data_ptr());
}

float resolve_scale(const at::Tensor& query, std::optional<double> scale) {
  return static_cast<float>(::sdp::calculate_scale(query, scale).expect_float());
}

// ---- Philox state hand-over (see xavier_flash_torch.h). The stock op passes seed/offset as one-element int64 tensors: CPU
// scalars in eager mode, CUDA scalars when the forward ran under graph capture (filled by the forward, refreshed by every replay).
bool is_rng_scalar(const at::Tensor& t) {
  return t.defined() && t.scalar_type() == at::kLong && t.numel() == 1;
}

// True iff offset + B * Hq * Sq * Sk (the Philox stream values this call consumes) stays below 2^64: the ABI contract for host
// state. Conservative by one value at the boundary; the stock kernels wrap modulo 2^64 and keep serving such a state.
bool stream_fits(const Plan& plan, uint64_t offset) {
  uint64_t count = static_cast<uint64_t>(plan.B) * static_cast<uint64_t>(plan.Hq); // both <= INT_MAX
  uint64_t with_rows = 0, with_cols = 0, end = 0;
  return !c10::mul_overflows(count, static_cast<uint64_t>(plan.M), &with_rows) &&
      !c10::mul_overflows(with_rows, static_cast<uint64_t>(plan.N), &with_cols) &&
      !c10::add_overflows(offset, with_cols, &end);
}

// Forward: kOk with plan.{seed, offset} (eager) or plan.{seed_ptr, offset_ptr} (capture) set, else kRngState.
int resolve_forward_rng(
    const at::PhiloxCudaState& state, const at::Tensor& seed_t, const at::Tensor& offset_t, const at::Tensor& query, Plan& plan) {
  if (state.captured_) {
    // Captured state: the stock op allocated seed_t / offset_t as CUDA int64 scalars (Note [Seed and Offset Device]).
    for (const at::Tensor* t : {&seed_t, &offset_t}) {
      if (!is_rng_scalar(*t) || t->device() != query.device()) return kRngState;
    }
    plan.device_rng = true;
    plan.seed_ptr = reinterpret_cast<const unsigned long long*>(seed_t.const_data_ptr());
    plan.offset_ptr = reinterpret_cast<const unsigned long long*>(offset_t.const_data_ptr());
    return kOk;
  }
  if (!stream_fits(plan, state.offset_.val)) return kRngState;
  plan.seed = state.seed_.val;
  plan.offset = state.offset_.val;
  return kOk;
}

// Backward: selects by the actual device of the saved tensors, not by the current capture status.
int resolve_backward_rng(const at::Tensor& seed, const at::Tensor& offset, const at::Tensor& query, Plan& plan) {
  if (!is_rng_scalar(seed) || !is_rng_scalar(offset)) return kRngState;
  if (seed.is_cuda() || offset.is_cuda()) { // saved by a captured forward (or copied to the device by the caller)
    if (seed.device() != query.device() || offset.device() != query.device()) return kRngState;
    plan.device_rng = true;
    plan.seed_ptr = reinterpret_cast<const unsigned long long*>(seed.const_data_ptr());
    plan.offset_ptr = reinterpret_cast<const unsigned long long*>(offset.const_data_ptr());
    return kOk;
  }
  if (!seed.is_cpu() || !offset.is_cpu()) return kRngState;
  const uint64_t host_offset = static_cast<uint64_t>(*offset.const_data_ptr<int64_t>());
  if (!stream_fits(plan, host_offset)) return kRngState;
  plan.seed = static_cast<uint64_t>(*seed.const_data_ptr<int64_t>());
  plan.offset = host_offset;
  return kOk;
}

// Graph capture only (state.captured_): writes the replay-time Philox state into the saved seed_t / offset_t with the arithmetic of
// the stock kernels (offset + intragraph offset). Single thread, current stream, no host access to device memory.
__global__ void materialize_captured_philox(at::PhiloxCudaState state, int64_t* seed_out, int64_t* offset_out) {
  *seed_out = *state.seed_.ptr;
  *offset_out = *state.offset_.ptr + static_cast<int64_t>(state.offset_intragraph_);
}

} // namespace

bool try_forward(
    const at::Tensor& query,
    const at::Tensor& key,
    const at::Tensor& value,
    const std::optional<at::Tensor>& bias,
    const std::optional<at::Tensor>& seqstart_q,
    const std::optional<at::Tensor>& seqstart_k,
    double dropout_p,
    const at::PhiloxCudaState& philox_state,
    const at::Tensor& seed_t,
    const at::Tensor& offset_t,
    int64_t custom_mask_type,
    bool compute_logsumexp,
    std::optional<double> scale,
    const std::optional<at::Tensor>& seqlen_k,
    std::optional<int64_t> window_size,
    at::Tensor& res,
    at::Tensor& logsumexp) {
  Plan plan;
  int verdict = classify(
      query, key, value, {}, bias.has_value(), seqstart_q.has_value() || seqstart_k.has_value(), seqlen_k.has_value(),
      window_size.has_value(), dropout_p, custom_mask_type, plan);
  if (verdict == kOk && plan.dropout) verdict = resolve_forward_rng(philox_state, seed_t, offset_t, query, plan);
  note(false, verdict, plan);
  if (verdict != kOk) return false;

  c10::cuda::CUDAGuard guard(query.device());
  const int64_t B = plan.B, Hq = plan.Hq, Hk = plan.Hk, M = plan.M, N = plan.N, D = plan.D;
  const int64_t padded_m = ((M + 31) / 32) * 32; // stock LSE row padding (kAlignLSE = 32)
  const auto float_opts = query.options().dtype(at::kFloat);

  at::Tensor q = as_bhsd(query);
  at::Tensor k = as_bhsd(key);
  at::Tensor v = as_bhsd(value);
  at::Tensor out = at::empty({B, Hq, M, D}, query.options());

  // The kernel writes a packed [B, Hq, M] LSE. When no padding is needed that buffer is the returned tensor itself.
  at::Tensor lse_returned = at::empty({B, Hq, compute_logsumexp ? padded_m : 0}, float_opts);
  at::Tensor lse_packed = (compute_logsumexp && padded_m == M) ? lse_returned : at::empty({B, Hq, M}, float_opts);

  const int ib = static_cast<int>(B), ihq = static_cast<int>(Hq), ihk = static_cast<int>(Hk), im = static_cast<int>(M),
            in = static_cast<int>(N), id = static_cast<int>(D);
  const float softmax_scale = resolve_scale(query, scale);
  const cudaStream_t stream = at::cuda::getCurrentCUDAStream().stream();
  cudaError_t err = cudaSuccess;
  const char* api = "xavier_fa_forward_gqa";
  if (!plan.dropout) {
    err = xavier_fa_forward_gqa(
        hptr(q), hptr(k), hptr(v), hptr_mut(out), lse_packed.mutable_data_ptr<float>(), ib, ihq, ihk, im, in, id,
        softmax_scale, plan.causal, stream);
  } else if (plan.device_rng) {
    api = "xavier_fa_forward_dropout_gqa_device";
    // Graph capture: fill the saved seed_t / offset_t from the replay-time state on the stream, then let the kernel read the
    // very same device scalars in stream order (no host read, no synchronisation).
    materialize_captured_philox<<<1, 1, 0, stream>>>(
        philox_state, seed_t.mutable_data_ptr<int64_t>(), offset_t.mutable_data_ptr<int64_t>());
    C10_CUDA_KERNEL_LAUNCH_CHECK();
    err = xavier_fa_forward_dropout_gqa_device(
        hptr(q), hptr(k), hptr(v), hptr_mut(out), lse_packed.mutable_data_ptr<float>(), ib, ihq, ihk, im, in, id,
        softmax_scale, plan.causal, plan.dropout_p, plan.seed_ptr, plan.offset_ptr, stream);
  } else {
    api = "xavier_fa_forward_dropout_gqa";
    err = xavier_fa_forward_dropout_gqa(
        hptr(q), hptr(k), hptr(v), hptr_mut(out), lse_packed.mutable_data_ptr<float>(), ib, ihq, ihk, im, in, id,
        softmax_scale, plan.causal, plan.dropout_p, plan.seed, plan.offset, stream);
  }
  TORCH_CHECK(err == cudaSuccess, api, " failed: ", cudaGetErrorString(err));
  C10_CUDA_KERNEL_LAUNCH_CHECK();

  if (compute_logsumexp && padded_m != M) {
    lse_returned.slice(2, 0, M).copy_(lse_packed);
    lse_returned.slice(2, M, padded_m).fill_(std::numeric_limits<float>::infinity());
  }
  res = out.permute({0, 2, 1, 3});
  logsumexp = std::move(lse_returned);
  return true;
}

bool try_backward(
    const at::Tensor& grad_out,
    const at::Tensor& query,
    const at::Tensor& key,
    const at::Tensor& value,
    const std::optional<at::Tensor>& bias,
    const at::Tensor& out,
    const std::optional<at::Tensor>& cu_seqlens_q,
    const std::optional<at::Tensor>& cu_seqlens_k,
    const at::Tensor& logsumexp,
    double dropout_p,
    const at::Tensor& philox_seed,
    const at::Tensor& philox_offset,
    int64_t custom_mask_type,
    bool bias_requires_grad,
    std::optional<double> scale,
    std::optional<int64_t> num_splits_key,
    std::optional<int64_t> window_size,
    bool shared_storage_dqdkdv,
    at::Tensor& grad_q,
    at::Tensor& grad_k,
    at::Tensor& grad_v) {
  Plan plan;
  int verdict = classify(
      query, key, value, {&grad_out, &out}, bias.has_value(),
      cu_seqlens_q.has_value() || cu_seqlens_k.has_value(), /*has_seqlen_k=*/false, window_size.has_value(), dropout_p,
      custom_mask_type, plan);
  if (verdict == kOk && (bias_requires_grad || shared_storage_dqdkdv || num_splits_key.has_value())) {
    verdict = kBackwardOption;
  }
  if (verdict == kOk && plan.dropout) verdict = resolve_backward_rng(philox_seed, philox_offset, query, plan);
  note(true, verdict, plan);
  if (verdict != kOk) return false;

  const int64_t B = plan.B, Hq = plan.Hq, Hk = plan.Hk, M = plan.M, N = plan.N, D = plan.D;
  TORCH_CHECK(
      out.sizes() == query.sizes() && grad_out.sizes() == query.sizes(),
      "xavier_flash backward: out/grad_out must have the query shape [B, Sq, Hq, D]");
  TORCH_CHECK(
      logsumexp.scalar_type() == at::kFloat && logsumexp.dim() == 3 && logsumexp.size(0) == B &&
          logsumexp.size(1) == Hq && logsumexp.size(2) >= M,
      "xavier_flash backward: logsumexp must be float [B, Hq, >= Sq] as written by the forward pass; got sizes ",
      logsumexp.sizes());

  c10::cuda::CUDAGuard guard(query.device());
  at::Tensor q = as_bhsd(query);
  at::Tensor k = as_bhsd(key);
  at::Tensor v = as_bhsd(value);
  at::Tensor o = as_bhsd(out);
  at::Tensor go = as_bhsd(grad_out);
  at::Tensor lse = logsumexp.slice(2, 0, M);
  if (!lse.is_contiguous()) {
    g_layout_copies.fetch_add(1, std::memory_order_relaxed);
    lse = lse.contiguous();
  }

  at::Tensor dq = at::empty({B, Hq, M, D}, query.options());
  at::Tensor dk = at::empty({B, Hk, N, D}, query.options());
  at::Tensor dv = at::empty({B, Hk, N, D}, query.options());

  const int ib = static_cast<int>(B), ihq = static_cast<int>(Hq), ihk = static_cast<int>(Hk), im = static_cast<int>(M),
            in = static_cast<int>(N), id = static_cast<int>(D);
  const float softmax_scale = resolve_scale(query, scale);
  const cudaStream_t stream = at::cuda::getCurrentCUDAStream().stream();
  cudaError_t err = cudaSuccess;
  const char* api = "xavier_fa_backward_gqa";
  if (!plan.dropout) {
    err = xavier_fa_backward_gqa(
        hptr(q), hptr(k), hptr(v), hptr(o), lse.const_data_ptr<float>(), hptr(go), hptr_mut(dq), hptr_mut(dk),
        hptr_mut(dv), ib, ihq, ihk, im, in, id, softmax_scale, plan.causal, stream);
  } else if (plan.device_rng) {
    api = "xavier_fa_backward_dropout_gqa_device";
    err = xavier_fa_backward_dropout_gqa_device(
        hptr(q), hptr(k), hptr(v), hptr(o), lse.const_data_ptr<float>(), hptr(go), hptr_mut(dq), hptr_mut(dk),
        hptr_mut(dv), ib, ihq, ihk, im, in, id, softmax_scale, plan.causal, plan.dropout_p, plan.seed_ptr,
        plan.offset_ptr, stream);
  } else {
    api = "xavier_fa_backward_dropout_gqa";
    err = xavier_fa_backward_dropout_gqa(
        hptr(q), hptr(k), hptr(v), hptr(o), lse.const_data_ptr<float>(), hptr(go), hptr_mut(dq), hptr_mut(dk),
        hptr_mut(dv), ib, ihq, ihk, im, in, id, softmax_scale, plan.causal, plan.dropout_p, plan.seed, plan.offset,
        stream);
  }
  TORCH_CHECK(err == cudaSuccess, api, " failed: ", cudaGetErrorString(err));
  C10_CUDA_KERNEL_LAUNCH_CHECK();

  grad_q = dq.permute({0, 2, 1, 3});
  grad_k = dk.permute({0, 2, 1, 3});
  grad_v = dv.permute({0, 2, 1, 3});
  return true;
}

namespace {

std::string stats_json() {
  std::ostringstream s;
  s << "{\"enabled\":" << (g_enabled.load() ? "true" : "false") << ",\"layout_copies\":" << g_layout_copies.load();
  const char* dirs[2] = {"forward", "backward"};
  for (int d = 0; d < 2; ++d) {
    s << ",\"" << dirs[d] << "\":{\"selected\":" << g_selected[d].load() << ",\"grouped\":" << g_grouped[d].load()
      << ",\"dropout\":" << g_dropout[d].load() << ",\"device_rng\":" << g_device_rng[d].load()
      << ",\"rejected\":{";
    for (int r = 0; r < kRejectCount; ++r) {
      s << (r ? "," : "") << "\"" << kRejectNames[r] << "\":" << g_rejected[d][r].load();
    }
    s << "}}";
  }
  s << "}";
  return s.str();
}

void reset_stats() {
  for (int d = 0; d < 2; ++d) {
    g_selected[d].store(0);
    g_grouped[d].store(0);
    g_dropout[d].store(0);
    g_device_rng[d].store(0);
    for (int r = 0; r < kRejectCount; ++r) g_rejected[d][r].store(0);
  }
  g_layout_copies.store(0);
}

void set_enabled(bool enabled) {
  g_enabled.store(enabled);
}

bool enabled() {
  return g_enabled.load();
}

std::string build_info() {
  return "xavier_flash pytorch integration 4; pytorch=5c4886908584029761b579af026dcfb627c84070; "
         "abi=xavier_fa_forward_gqa/xavier_fa_backward_gqa fp16 BHSD, gqa_routing=1 (Hq % Hkv == 0, includes MQA), "
         "dropout_rng=1 (xavier_fa_{forward,backward}_dropout_gqa host seed/offset in eager, _device variants for graph capture), "
         "dim<=256, top_left_nonsquare=1, no bias/varlen; sm=7.2 only";
}

} // namespace

} // namespace at::native::xavier_flash

TORCH_LIBRARY_FRAGMENT(xavier_flash, m) {
  namespace xf = at::native::xavier_flash;
  m.def("stats() -> str", &xf::stats_json);
  m.def("reset_stats() -> ()", &xf::reset_stats);
  m.def("set_enabled(bool enabled) -> ()", &xf::set_enabled);
  m.def("enabled() -> bool", &xf::enabled);
  m.def("build_info() -> str", &xf::build_info);
}
