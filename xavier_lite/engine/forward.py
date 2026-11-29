"""Batched forward pass for continuous batching.

Runs a single forward pass over all active slots, using the AWQ GEMM kernel
for linear layers and FlashAttention-2 V100 for attention.

Architecture assumed: LLaMA-style decoder block (used by Qwen2, LLaMA-2/3,
Mistral, etc.):
    1. Token embedding lookup
    2. For each layer (pre-norm + residual):
        a. Input RMSNorm
        b. QKV projection (q_proj, k_proj, v_proj)
        c. RoPE on Q, K
        d. Append K, V to paged KV cache
        e. Scaled dot-product attention with GQA expansion
        f. Output projection (o_proj)
        g. Residual add
        h. Post-attention RMSNorm
        i. FFN: gate_proj, up_proj, silu(gate)*up, down_proj (SwiGLU)
        j. Residual add
    3. Final RMSNorm
    4. LM head -> logits

GQA (Grouped Query Attention): if num_kv_heads < num_heads, K and V are
shared across multiple Q heads (repeat_interleave).

Quantization: linear projections are AWQ W4A16. The forward pass uses
xavier_lite.kernels.awq_linear() which dispatches to:
    - 1Cat-vLLM AWQ GEMM kernel (when HAS_KERNELS is True, post Phase 2.1)
    - PyTorch dequantize + matmul fallback (always available)

RoPE, RMSNorm, attention, FFN, and LM head are pure PyTorch on host.
On Jetson these can be replaced with fused kernels in a later phase
(rms_norm and rope are also in xavier_lite.kernels when built).
"""

import math
import torch
import torch.nn.functional as F
from typing import Tuple


# ---------------------------------------------------------------------------
# Building blocks
# ---------------------------------------------------------------------------


def rms_norm(x: torch.Tensor, weight: torch.Tensor, eps: float = 1e-6) -> torch.Tensor:
    """Root-mean-square layer norm.

    Args:
        x: [..., hidden_size] fp16/fp32
        weight: [hidden_size] fp16/fp32
        eps: numerical stability epsilon

    Returns:
        [..., hidden_size] same dtype as x
    """
    # Compute in fp32 for numerical stability, cast back at the end
    in_dtype = x.dtype
    x_fp32 = x.to(torch.float32)
    variance = x_fp32.pow(2).mean(-1, keepdim=True)
    x_normed = x_fp32 * torch.rsqrt(variance + eps)
    out = (x_normed * weight.to(torch.float32)).to(in_dtype)
    return out


def _rope_freqs(head_dim: int, theta: float, device: torch.device) -> torch.Tensor:
    """Precompute RoPE inverse frequencies [head_dim/2]."""
    # Frequencies for half-rotation pairs (even/odd dim pairs)
    inv_freq = 1.0 / (theta ** (torch.arange(0, head_dim, 2, device=device).float() / head_dim))
    return inv_freq


def apply_rope(
    q: torch.Tensor, k: torch.Tensor, positions: torch.Tensor, theta: float = 10000.0
) -> Tuple[torch.Tensor, torch.Tensor]:
    """Rotary position embedding (RotaryEmbedding-style, non-interleaved).

    Args:
        q: [batch, num_heads, head_dim] - queries
        k: [batch, num_kv_heads, head_dim] - keys
        positions: [batch] - position of each sequence element in its sequence
        theta: RoPE base (default 10000.0)

    Returns:
        (q_rot, k_rot) with the same shapes and dtypes as inputs
    """
    batch_size, num_q_heads, head_dim = q.shape
    _, num_kv_heads, _ = k.shape
    device = q.device

    inv_freq = _rope_freqs(head_dim, theta, device)  # [head_dim/2]
    # angles: [batch, head_dim/2]
    angles = positions.to(torch.float32).unsqueeze(-1) * inv_freq.unsqueeze(0)
    cos = angles.cos()  # [batch, head_dim/2]
    sin = angles.sin()  # [batch, head_dim/2]

    def rotate(x: torch.Tensor) -> torch.Tensor:
        # x: [batch, num_heads, head_dim]
        b, h, d = x.shape
        # Pair adjacent (even, odd) dims -> [batch, num_heads, head_dim/2, 2]
        x_pairs = x.to(torch.float32).view(b, h, d // 2, 2)
        x_real = x_pairs[..., 0]  # [batch, num_heads, head_dim/2]
        x_imag = x_pairs[..., 1]  # [batch, num_heads, head_dim/2]
        # Broadcast cos/sin over heads
        cos_b = cos.unsqueeze(1)  # [batch, 1, head_dim/2]
        sin_b = sin.unsqueeze(1)  # [batch, 1, head_dim/2]
        out_real = x_real * cos_b - x_imag * sin_b
        out_imag = x_real * sin_b + x_imag * cos_b
        out = torch.stack([out_real, out_imag], dim=-1).view(b, h, d)
        return out.to(x.dtype)

    return rotate(q), rotate(k)


def _expand_kv_for_gqa(
    k: torch.Tensor, v: torch.Tensor, num_q_heads: int
) -> Tuple[torch.Tensor, torch.Tensor]:
    """Expand K, V from num_kv_heads to num_q_heads for Grouped Query Attention.

    Args:
        k: [..., num_kv_heads, head_dim]
        v: [..., num_kv_heads, head_dim]
        num_q_heads: target number of heads (multiple of num_kv_heads)

    Returns:
        (k_expanded, v_expanded) with last-but-one dim == num_q_heads
    """
    num_kv_heads = k.shape[-2]
    if num_kv_heads == num_q_heads:
        return k, v
    assert num_q_heads % num_kv_heads == 0, (
        f"num_q_heads ({num_q_heads}) must be a multiple of num_kv_heads ({num_kv_heads})"
    )
    repeat = num_q_heads // num_kv_heads
    # repeat_interleave along the heads dim
    k = k.repeat_interleave(repeat, dim=-2)
    v = v.repeat_interleave(repeat, dim=-2)
    return k, v


def scaled_dot_product_attention(
    q: torch.Tensor,  # [num_heads, head_dim]
    k: torch.Tensor,  # [seq_len, num_kv_heads, head_dim]
    v: torch.Tensor,  # [seq_len, num_kv_heads, head_dim]
    num_q_heads: int,
) -> torch.Tensor:
    """Standard scaled dot-product attention for a single slot.

    Used as the host-side fallback when the FlashAttention-2 kernel is not
    built. Numerically equivalent to:
        attn = softmax(Q @ K^T / sqrt(d_k)) @ V
    with GQA expansion of K, V to match Q's head count.

    Args:
        q: [num_heads, head_dim] for the current (single) query token
        k: [seq_len, num_kv_heads, head_dim] - all cached K for this slot
        v: [seq_len, num_kv_heads, head_dim] - all cached V for this slot
        num_q_heads: number of Q heads (after GQA)

    Returns:
        attn_out: [num_heads, head_dim]
    """
    # GQA expansion
    k, v = _expand_kv_for_gqa(k, v, num_q_heads)  # each [seq_len, num_q_heads, head_dim]

    # [num_heads, seq_len, head_dim]
    k = k.permute(1, 0, 2).to(torch.float32)
    v = v.permute(1, 0, 2).to(torch.float32)
    q32 = q.to(torch.float32)

    head_dim = q.shape[-1]
    scale = 1.0 / math.sqrt(head_dim)

    # scores: [num_heads, 1, seq_len]
    scores = torch.matmul(q32.unsqueeze(1), k.transpose(-2, -1)) * scale
    probs = F.softmax(scores, dim=-1)  # [num_heads, 1, seq_len]

    # out: [num_heads, 1, head_dim] -> [num_heads, head_dim]
    out = torch.matmul(probs, v).squeeze(1)
    return out.to(q.dtype)


# ---------------------------------------------------------------------------
# Top-level forward
# ---------------------------------------------------------------------------


def batched_forward(
    model,
    input_ids: torch.Tensor,
    positions: torch.Tensor,
    active_slots: list,
    kv_cache,
) -> torch.Tensor:
    """Run forward pass on a batch of active slots (one token per slot).

    Args:
        model: AWQModel
        input_ids: [batch_size] int64 - one token per active slot
        positions: [batch_size] int64 - position in sequence (for RoPE)
        active_slots: list of Slot objects (length == batch_size)
        kv_cache: PagedKVCache (per-layer, paged)

    Returns:
        logits: [batch_size, vocab_size] float32
    """
    # Local imports to avoid circular dependency at module load time
    from xavier_lite.kernels import awq_linear
    from xavier_lite.model.awq_loader import AWQLayer

    batch_size = input_ids.shape[0]
    cfg = model.config
    hidden_size = cfg.hidden_size
    num_heads = cfg.num_heads
    num_kv_heads = cfg.num_kv_heads
    head_dim = cfg.head_dim
    rope_theta = cfg.rope_theta
    eps = cfg.rms_norm_eps
    num_layers = cfg.num_layers

    # ----- 1. Token embedding -----
    if model.has("model.embed_tokens.weight"):
        embed_w = model.get("model.embed_tokens.weight")  # [vocab, hidden]
        x = F.embedding(input_ids, embed_w)  # [batch, hidden]
    elif model.has("model.embed_tokens"):
        # Some AWQ packs also store embed as an AWQLayer
        embed_layer = model.get("model.embed_tokens")
        if isinstance(embed_layer, AWQLayer):
            embed_w = embed_layer.dequantize()
            x = F.embedding(input_ids, embed_w)
        else:
            x = F.embedding(input_ids, embed_layer)
    else:
        raise RuntimeError("Model missing 'model.embed_tokens' (or '.weight')")

    x = x.to(torch.float16)

    # ----- 2. Transformer layers -----
    for layer_idx in range(num_layers):
        prefix = f"model.layers.{layer_idx}"

        # 2a. Input RMSNorm
        in_ln_w = model.get(f"{prefix}.input_layernorm.weight")
        x_norm = rms_norm(x, in_ln_w, eps)

        # 2b. QKV projection (3x AWQ linear)
        q_proj: AWQLayer = model.get(f"{prefix}.self_attn.q_proj")
        k_proj: AWQLayer = model.get(f"{prefix}.self_attn.k_proj")
        v_proj: AWQLayer = model.get(f"{prefix}.self_attn.v_proj")
        q = awq_linear(x_norm, q_proj.qweight, q_proj.scales, q_proj.qzeros, q_proj.bias)
        k = awq_linear(x_norm, k_proj.qweight, k_proj.scales, k_proj.qzeros, k_proj.bias)
        v = awq_linear(x_norm, v_proj.qweight, v_proj.scales, v_proj.qzeros, v_proj.bias)

        # 2c. Reshape for multi-head attention
        # [batch, num_heads, head_dim] for Q; [batch, num_kv_heads, head_dim] for K, V
        q = q.view(batch_size, num_heads, head_dim)
        k = k.view(batch_size, num_kv_heads, head_dim)
        v = v.view(batch_size, num_kv_heads, head_dim)

        # 2d. RoPE
        q, k = apply_rope(q, k, positions, rope_theta)

        # 2e. Append K, V to paged cache (one token per slot, layer-by-layer)
        for i, slot in enumerate(active_slots):
            kv_cache.append_token(slot.slot_id, layer_idx, k[i], v[i])

        # 2f. Scaled dot-product attention per slot
        attn_outs = []
        for i, slot in enumerate(active_slots):
            K_slot, V_slot = kv_cache.get_kv_for_slot(slot.slot_id, layer_idx)
            # K_slot, V_slot: [seq_len, num_kv_heads, head_dim]
            attn_outs.append(scaled_dot_product_attention(q[i], K_slot, V_slot, num_heads))
        attn_out = torch.stack(attn_outs, dim=0)  # [batch, num_heads, head_dim]
        attn_out = attn_out.reshape(batch_size, hidden_size)

        # 2g. Output projection
        o_proj: AWQLayer = model.get(f"{prefix}.self_attn.o_proj")
        o = awq_linear(attn_out, o_proj.qweight, o_proj.scales, o_proj.qzeros, o_proj.bias)

        # 2h. Residual
        x = x + o

        # 2i. Post-attention RMSNorm
        post_ln_w = model.get(f"{prefix}.post_attention_layernorm.weight")
        x_norm = rms_norm(x, post_ln_w, eps)

        # 2j. FFN (SwiGLU)
        gate_proj: AWQLayer = model.get(f"{prefix}.mlp.gate_proj")
        up_proj: AWQLayer = model.get(f"{prefix}.mlp.up_proj")
        down_proj: AWQLayer = model.get(f"{prefix}.mlp.down_proj")
        gate = awq_linear(
            x_norm,
            gate_proj.qweight,
            gate_proj.scales,
            gate_proj.qzeros,
            gate_proj.bias,
        )
        up = awq_linear(x_norm, up_proj.qweight, up_proj.scales, up_proj.qzeros, up_proj.bias)
        ffn_in = F.silu(gate) * up
        ffn_out = awq_linear(
            ffn_in,
            down_proj.qweight,
            down_proj.scales,
            down_proj.qzeros,
            down_proj.bias,
        )

        # 2k. Residual
        x = x + ffn_out

    # ----- 3. Final norm -----
    norm_w = model.get("model.norm.weight")
    x = rms_norm(x, norm_w, eps)

    # ----- 4. LM head -----
    if model.has("lm_head"):
        head = model.get("lm_head")
        if isinstance(head, AWQLayer):
            logits = awq_linear(x, head.qweight, head.scales, head.qzeros, head.bias)
        else:
            # Unquantized LM head: x @ head.T
            logits = F.linear(x, head)
    elif model.has("lm_head.weight"):
        head = model.get("lm_head.weight")
        logits = F.linear(x, head)
    else:
        # Weight tying: reuse the embedding
        embed_w = model.get("model.embed_tokens.weight")
        logits = F.linear(x, embed_w)

    return logits.float()


# TODO: After 1Cat-vLLM kernel build (Phase 2.1), wire awq_linear() to the
# 1Cat-vLLM sm_72 AWQ GEMM kernel (currently it falls back to dequantize +
# PyTorch matmul). The dequantize path is correct but ~10x slower than the
# fused kernel for linear projections.
#
# TODO: After FlashAttention-2 build (Phase 2.1), replace the per-slot
# scaled_dot_product_attention loop with a single paged flash_attn_v100
# call that handles the page table directly. For now we gather K, V from
# the paged cache and run the standard attention.
#
# TODO: Add chunked prefill: process all prompt tokens in a single forward
# pass (instead of one token per step) with an attention mask. The current
# implementation only handles 1 token per slot per step.
