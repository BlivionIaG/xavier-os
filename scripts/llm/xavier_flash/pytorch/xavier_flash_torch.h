// Xavier sm_72 experimental attention: ATen glue for PyTorch commit 5c4886908584029761b579af026dcfb627c84070.
// Staged to aten/src/ATen/native/transformers/cuda/xavier_flash/ by apply_pytorch_integration.sh; compiled only with USE_XAVIER_FLASH.
//
// Both functions return false (touching no output) when the call is not exactly covered by the xavier kernels, so the caller
// continues into the unmodified CUTLASS dispatch. They return true only after a real kernel launch on the current CUDA stream.
// Tensor arguments use the layouts of _efficient_attention_forward/_efficient_attention_backward: [batch, seq, heads, dim].
// custom_mask_type 0 = no mask, 1 = top-left causal (j <= i, SDPA is_causal for any Sq/Sk), 2 = bottom-right causal
// (j <= i + Sk - Sq, CausalBias LOWER_RIGHT). FP16 only, head dim 1..256, sm_72 only.
//
// Dropout (0 < dropout_p < 1 as a float32; fp16 only): the Philox stream of the stock memory-efficient op. The stock op has
// ALREADY taken its generator reservation (B * Hq * Sq * Sk values) and allocated seed_t / offset_t when try_forward runs; neither
// function ever touches a generator, so the reservation is identical whether or not the xavier kernels are selected.
//   * Eager forward (philox_state.captured_ == false): seed/offset are the host values of philox_state, passed by value to
//     xavier_fa_forward_dropout_gqa; seed_t / offset_t (CPU int64 scalars written by the stock op) are not touched.
//   * Graph-capture forward (philox_state.captured_ == true): the state is device memory refreshed at every replay. A single-thread
//     kernel on the current stream writes (seed, offset + offset_intragraph) -- exactly what the stock kernel stores -- into the
//     CUDA int64 scalars seed_t / offset_t, then xavier_fa_forward_dropout_gqa_device reads them in stream order. There is no host
//     read of device memory and no synchronisation, so capture stays legal; every replay re-materialises fresh state.
//   * Backward selects by the actual device of the saved philox_seed / philox_offset: CPU scalars are read on the host and passed
//     by value; CUDA scalars (saved by a captured forward) are passed as device pointers to xavier_fa_backward_dropout_gqa_device.
//     Both must be one-element int64 tensors on the same device (CPU, or the query's CUDA device); anything else is routed to the
//     stock op.
// With device state the caller owns pointer validity, stream ordering of the writes, state consistency between forward and
// backward, and that offset + B * Hq * Sq * Sk does not overflow 2^64: that sum is undetectable on the host without a
// synchronisation, so it is NOT checked and NOT assumed safe here. With host state an overflowing reservation is detected and
// the call is routed to the stock op (which wraps modulo 2^64).
// dropout_p == 0 never reads or writes RNG state and is the unchanged no-dropout call; dropout_p outside (0, 1) (negative, >= 1,
// NaN, or underflowing float32) is routed to the stock op.
#pragma once

#include <ATen/core/Tensor.h>
#include <ATen/cuda/PhiloxCudaState.h>

#include <cstdint>
#include <optional>

namespace at::native::xavier_flash {

// query [B, M, Hq, K]; key/value [B, N, Hkv, K] with Hq a positive multiple of Hkv (GQA/MQA; Hkv == Hq is plain MHA).
// res: [B, M, Hq, Kv] view over a contiguous [B, Hq, M, Kv] allocation. logsumexp: [B, Hq, ceil32(M)] (padding = +inf) when
// compute_logsumexp, else [B, Hq, 0] -- the shape contract of the stock kernel. With dropout, logsumexp is that of the undropped
// scores. philox_state / seed_t / offset_t are the values the stock op prepared for this call (see above); seed_t / offset_t are
// written only in graph capture.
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
    at::Tensor& logsumexp);

// grad_q is a view [B, M, Hq, D] over a contiguous [B, Hq, M, D] allocation; grad_k/grad_v are views [B, N, Hkv, D] over
// contiguous [B, Hkv, N, D] allocations holding the per-group sums over the Hq / Hkv query heads of each group.
// philox_seed / philox_offset are the tensors saved by the forward (read only; used when dropout_p != 0).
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
    at::Tensor& grad_v);

} // namespace at::native::xavier_flash
