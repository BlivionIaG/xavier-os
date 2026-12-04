# SPDX-License-Identifier: Apache-2.0
"""Tests for the batched forward pass and its building blocks.

Covers:
    - rms_norm: shape, dtype, numerical stability
    - apply_rope: rotation correctness, position independence, dtype preservation
    - _expand_kv_for_gqa: MHA vs GQA expansion
    - scaled_dot_product_attention: single-token causal self-attention, GQA
    - batched_forward: end-to-end with a tiny mock AWQ model
    - AWQModel: device property, has/get with mixed entries, memory_mb
    - 1-token-per-slot prefill path returns the right shape

Runs on host (no CUDA, no Jetson). Uses the PyTorch fallback path inside
xavier_lite.kernels.awq_linear (dequantize + matmul).
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import asyncio
import torch
import pytest

from xavier_lite.config import ModelConfig
from xavier_lite.model.awq_loader import AWQLayer, AWQModel
from xavier_lite.engine.paged_kv_cache import PagedKVCache
from xavier_lite.engine.scheduler import Slot, SlotState, GenerationRequest
from xavier_lite.engine.forward import (
    batched_forward,
    rms_norm,
    apply_rope,
    scaled_dot_product_attention,
    _expand_kv_for_gqa,
    _rope_freqs,
)


# ---------------------------------------------------------------------------
# rms_norm
# ---------------------------------------------------------------------------


class TestRMSNorm:
    """Root-mean-square layer norm."""

    def test_shape_preserved(self):
        x = torch.randn(2, 4, 8, dtype=torch.float32)
        w = torch.ones(8, dtype=torch.float32)
        y = rms_norm(x, w)
        assert y.shape == x.shape

    def test_unit_norm_after_norm_unit_weight(self):
        """With weight=1, output has approximately unit RMS per row."""
        x = torch.randn(4, 16, dtype=torch.float32) * 5.0
        w = torch.ones(16, dtype=torch.float32)
        y = rms_norm(x, w)
        rms = y.pow(2).mean(-1).sqrt()
        # All rows should be ~1.0 (within float32 tolerance)
        assert torch.allclose(rms, torch.ones(4), atol=1e-3)

    def test_weight_scaling(self):
        """Output scales with weight (when x is normalized)."""
        x = torch.ones(2, 8, dtype=torch.float32)  # all ones
        w = torch.full((8,), 3.0, dtype=torch.float32)
        y = rms_norm(x, w)
        # After RMSNorm (var=1, so x*rsqrt(1+eps) ~ 1), then * 3.0 = 3.0
        assert torch.allclose(y, torch.full((2, 8), 3.0, dtype=torch.float32), atol=1e-2)

    def test_dtype_preserved(self):
        x = torch.randn(2, 8, dtype=torch.float16)
        w = torch.ones(8, dtype=torch.float16)
        y = rms_norm(x, w)
        assert y.dtype == torch.float16

    def test_eps_prevents_div_by_zero(self):
        """eps prevents NaN when input is all zeros."""
        x = torch.zeros(2, 8, dtype=torch.float32)
        w = torch.ones(8, dtype=torch.float32)
        y = rms_norm(x, w)
        assert not torch.isnan(y).any()
        # Output = 0 * rsqrt(0 + eps) * 1 = 0
        assert torch.allclose(y, torch.zeros_like(y), atol=1e-3)


# ---------------------------------------------------------------------------
# RoPE
# ---------------------------------------------------------------------------


class TestRoPE:
    """Rotary position embedding."""

    def test_shape_preserved(self):
        q = torch.randn(2, 4, 8, dtype=torch.float16)
        k = torch.randn(2, 2, 8, dtype=torch.float16)
        positions = torch.tensor([0, 1], dtype=torch.long)
        q_out, k_out = apply_rope(q, k, positions, theta=10000.0)
        assert q_out.shape == q.shape
        assert k_out.shape == k.shape

    def test_dtype_preserved(self):
        q = torch.randn(1, 2, 8, dtype=torch.float16)
        k = torch.randn(1, 1, 8, dtype=torch.float16)
        q_out, k_out = apply_rope(q, k, torch.tensor([0]), theta=10000.0)
        assert q_out.dtype == torch.float16
        assert k_out.dtype == torch.float16

    def test_position_zero_is_identity(self):
        """At position 0, cos=1, sin=0, so rotation is identity."""
        torch.manual_seed(0)
        q = torch.randn(1, 2, 8, dtype=torch.float32)
        k = torch.randn(1, 1, 8, dtype=torch.float32)
        q_out, k_out = apply_rope(q, k, torch.tensor([0]), theta=10000.0)
        assert torch.allclose(q_out, q, atol=1e-5)
        assert torch.allclose(k_out, k, atol=1e-5)

    def test_different_positions_produce_different_outputs(self):
        """Different positions must give different Q/K outputs (injective)."""
        torch.manual_seed(1)
        q = torch.randn(1, 2, 8, dtype=torch.float32)
        k = torch.randn(1, 1, 8, dtype=torch.float32)
        q0, k0 = apply_rope(q, k, torch.tensor([0]), theta=10000.0)
        q5, k5 = apply_rope(q, k, torch.tensor([5]), theta=10000.0)
        assert not torch.allclose(q0, q5)
        assert not torch.allclose(k0, k5)

    def test_norm_preserved(self):
        """RoPE is a pure rotation, so per-pair L2 norm is preserved."""
        torch.manual_seed(2)
        q = torch.randn(2, 4, 8, dtype=torch.float32)
        k = torch.randn(2, 2, 8, dtype=torch.float32)
        q_out, k_out = apply_rope(q, k, torch.tensor([3, 7]), theta=10000.0)
        # Reshape to [batch, heads, head_dim/2, 2] for pair-norm
        q_pairs_in = q.view(2, 4, 4, 2)
        q_pairs_out = q_out.view(2, 4, 4, 2)
        norm_in = q_pairs_in.pow(2).sum(-1).sqrt()
        norm_out = q_pairs_out.pow(2).sum(-1).sqrt()
        assert torch.allclose(norm_in, norm_out, atol=1e-4)

    def test_theta_affects_frequencies(self):
        """Higher theta -> slower rotation at the same position."""
        torch.manual_seed(3)
        q = torch.randn(1, 2, 8, dtype=torch.float32)
        k = torch.randn(1, 1, 8, dtype=torch.float32)
        q_low, _ = apply_rope(q, k, torch.tensor([10]), theta=10000.0)
        q_high, _ = apply_rope(q, k, torch.tensor([10]), theta=50000.0)
        # Different thetas should give different outputs at pos 10
        assert not torch.allclose(q_low, q_high)

    def test_freqs_shape(self):
        inv_freq = _rope_freqs(head_dim=8, theta=10000.0, device=torch.device("cpu"))
        assert inv_freq.shape == (4,)


# ---------------------------------------------------------------------------
# GQA expansion
# ---------------------------------------------------------------------------


class TestGQAExpand:
    """_expand_kv_for_gqa: MHA passthrough vs GQA repeat_interleave."""

    def test_mha_passthrough(self):
        k = torch.randn(2, 4, 8, dtype=torch.float16)  # [seq, heads, dim]
        v = torch.randn(2, 4, 8, dtype=torch.float16)
        k_out, v_out = _expand_kv_for_gqa(k, v, num_q_heads=4)
        # num_kv_heads == num_q_heads: no expansion
        assert torch.equal(k_out, k)
        assert torch.equal(v_out, v)

    def test_gqa_2x_expansion(self):
        k = torch.randn(2, 2, 8, dtype=torch.float16)  # num_kv_heads=2
        v = torch.randn(2, 2, 8, dtype=torch.float16)
        k_out, v_out = _expand_kv_for_gqa(k, v, num_q_heads=4)  # 2x expansion
        assert k_out.shape == (2, 4, 8)
        # Each head repeated twice
        assert torch.equal(k_out[:, 0], k[:, 0])
        assert torch.equal(k_out[:, 1], k[:, 0])
        assert torch.equal(k_out[:, 2], k[:, 1])
        assert torch.equal(k_out[:, 3], k[:, 1])

    def test_gqa_4x_expansion(self):
        k = torch.randn(1, 1, 4, dtype=torch.float16)  # 1 KV head
        v = torch.randn(1, 1, 4, dtype=torch.float16)
        k_out, v_out = _expand_kv_for_gqa(k, v, num_q_heads=4)  # 4x
        assert k_out.shape == (1, 4, 4)
        for h in range(4):
            assert torch.equal(k_out[:, h], k[:, 0])

    def test_gqa_invalid_raises(self):
        k = torch.randn(1, 3, 4, dtype=torch.float16)
        v = torch.randn(1, 3, 4, dtype=torch.float16)
        with pytest.raises(AssertionError):
            _expand_kv_for_gqa(k, v, num_q_heads=4)  # 4 not divisible by 3


# ---------------------------------------------------------------------------
# Scaled dot-product attention
# ---------------------------------------------------------------------------


class TestScaledDotProductAttention:
    """Standard SDPA for a single query token (used as fallback)."""

    def test_shape(self):
        # MHA: num_heads == num_kv_heads
        q = torch.randn(4, 8, dtype=torch.float16)  # [heads, head_dim]
        k = torch.randn(5, 4, 8, dtype=torch.float16)  # [seq, heads, dim]
        v = torch.randn(5, 4, 8, dtype=torch.float16)
        out = scaled_dot_product_attention(q, k, v, num_q_heads=4)
        assert out.shape == (4, 8)
        assert out.dtype == torch.float16

    def test_gqa_shape(self):
        q = torch.randn(8, 8, dtype=torch.float16)  # 8 Q heads
        k = torch.randn(5, 2, 8, dtype=torch.float16)  # 2 KV heads (4x GQA)
        v = torch.randn(5, 2, 8, dtype=torch.float16)
        out = scaled_dot_product_attention(q, k, v, num_q_heads=8)
        assert out.shape == (8, 8)

    def test_first_token_attends_only_to_itself(self):
        """At seq_len=1, the output should be just V[0] (after softmax=1)."""
        torch.manual_seed(7)
        q = torch.randn(2, 4, dtype=torch.float32)
        v = torch.randn(1, 2, 4, dtype=torch.float32)  # only 1 token
        k = torch.randn(1, 2, 4, dtype=torch.float32)
        out = scaled_dot_product_attention(q, k, v, num_q_heads=2)
        # softmax of single element is 1, so out = V[0]
        assert torch.allclose(out, v[0], atol=1e-4)

    def test_attention_weights_sum_to_one(self):
        """Implicit: when V is fixed and Q varies, the outputs reflect attention weights."""
        # Set V[:, h, :] = h+1, then output[t, h] = sum_t(attn[t, t'] * (h+1)) = h+1
        # (since attn sums to 1)
        num_q_heads = 2
        num_kv_heads = 2
        head_dim = 4
        q = torch.randn(1, num_q_heads, head_dim, dtype=torch.float32)
        v = torch.zeros(3, num_kv_heads, head_dim, dtype=torch.float32)
        v[:, 0, :] = 1.0
        v[:, 1, :] = 2.0
        k = torch.randn(3, num_kv_heads, head_dim, dtype=torch.float32)
        out = scaled_dot_product_attention(q[0], k, v, num_q_heads=num_q_heads)
        # All values for head 0 should be ~1.0, for head 1 should be ~2.0
        assert torch.allclose(out[0], torch.tensor(1.0), atol=1e-3)
        assert torch.allclose(out[1], torch.tensor(2.0), atol=1e-3)


# ---------------------------------------------------------------------------
# AWQModel: device, has/get with mixed entries
# ---------------------------------------------------------------------------


def _make_awq_layer(out_features: int, in_features: int, num_groups: int = 8):
    """Build a minimal AWQLayer on CPU."""
    assert in_features % 8 == 0
    qweight = torch.randint(0, 16, (out_features, in_features // 8), dtype=torch.int32)
    scales = torch.ones(out_features, num_groups, dtype=torch.float16)
    qzeros = torch.zeros(out_features, max(1, num_groups // 8), dtype=torch.int32)
    return AWQLayer(qweight, scales, qzeros)


def _make_tiny_awq_model(
    num_layers: int = 1,
    hidden_size: int = 16,
    num_heads: int = 2,
    num_kv_heads: int = 1,
    head_dim: int = 8,
    intermediate_size: int = 32,
    vocab_size: int = 32,
) -> AWQModel:
    """Build a tiny AWQModel with embedding + norms + AWQ layers.

    All tensors on CPU. Small enough to run forward pass in <1s.
    """
    config = ModelConfig(
        num_layers=num_layers,
        hidden_size=hidden_size,
        num_heads=num_heads,
        num_kv_heads=num_kv_heads,
        head_dim=head_dim,
        intermediate_size=intermediate_size,
        vocab_size=vocab_size,
        rope_theta=10000.0,
        rms_norm_eps=1e-6,
    )
    entries = {}
    # Embedding
    entries["model.embed_tokens.weight"] = torch.randn(vocab_size, hidden_size, dtype=torch.float16)
    # Final norm
    entries["model.norm.weight"] = torch.ones(hidden_size, dtype=torch.float16)
    # LM head (unquantized, tied to embedding)
    entries["lm_head.weight"] = entries["model.embed_tokens.weight"]
    # Per-layer
    for i in range(num_layers):
        prefix = f"model.layers.{i}"
        entries[f"{prefix}.input_layernorm.weight"] = torch.ones(hidden_size, dtype=torch.float16)
        entries[f"{prefix}.post_attention_layernorm.weight"] = torch.ones(
            hidden_size, dtype=torch.float16
        )
        # Q, K, V, O projections
        entries[f"{prefix}.self_attn.q_proj"] = _make_awq_layer(
            num_heads * head_dim, hidden_size, num_groups=4
        )
        entries[f"{prefix}.self_attn.k_proj"] = _make_awq_layer(
            num_kv_heads * head_dim, hidden_size, num_groups=4
        )
        entries[f"{prefix}.self_attn.v_proj"] = _make_awq_layer(
            num_kv_heads * head_dim, hidden_size, num_groups=4
        )
        entries[f"{prefix}.self_attn.o_proj"] = _make_awq_layer(
            hidden_size, num_heads * head_dim, num_groups=4
        )
        # MLP: gate, up, down
        entries[f"{prefix}.mlp.gate_proj"] = _make_awq_layer(
            intermediate_size, hidden_size, num_groups=4
        )
        entries[f"{prefix}.mlp.up_proj"] = _make_awq_layer(
            intermediate_size, hidden_size, num_groups=4
        )
        entries[f"{prefix}.mlp.down_proj"] = _make_awq_layer(
            hidden_size, intermediate_size, num_groups=4
        )
    return AWQModel(config, entries)


class TestAWQModelMixed:
    """AWQModel with both AWQLayer and Tensor entries."""

    def test_device_property_with_awq_first(self):
        model = _make_tiny_awq_model()
        # First entry is embed_tokens (Tensor) since dict insertion order is preserved
        assert model.device.type == "cpu"

    def test_has_returns_true_for_known(self):
        model = _make_tiny_awq_model()
        assert model.has("model.embed_tokens.weight")
        assert model.has("model.layers.0.self_attn.q_proj")
        assert model.has("model.norm.weight")
        assert model.has("lm_head.weight")

    def test_has_returns_false_for_unknown(self):
        model = _make_tiny_awq_model()
        assert not model.has("model.layers.99.self_attn.q_proj")
        assert not model.has("nonexistent_key")

    def test_get_returns_correct_types(self):
        model = _make_tiny_awq_model()
        assert isinstance(model.get("model.embed_tokens.weight"), torch.Tensor)
        assert isinstance(model.get("model.layers.0.self_attn.q_proj"), AWQLayer)
        assert isinstance(model.get("model.norm.weight"), torch.Tensor)

    def test_get_missing_raises_with_sample(self):
        model = _make_tiny_awq_model()
        with pytest.raises(KeyError, match="not found"):
            model.get("missing_key")

    def test_memory_mb_includes_tensors(self):
        model = _make_tiny_awq_model(num_layers=1, hidden_size=16, vocab_size=32)
        mb = model.memory_mb()
        assert mb > 0
        # The model has both AWQ layers and tensors; memory must include both
        # Sanity check: a model with vocab=32, hidden=16, ~30K params should be tiny
        assert mb < 1.0  # well under 1 MB for a toy model


# ---------------------------------------------------------------------------
# batched_forward end-to-end
# ---------------------------------------------------------------------------


class TestBatchedForward:
    """End-to-end forward pass with a tiny mock model on host (CPU, PyTorch fallback)."""

    def test_single_slot_single_token_shape(self):
        """1 slot, 1 token -> logits [1, vocab_size]."""
        model = _make_tiny_awq_model(num_layers=1, vocab_size=32)
        cache = PagedKVCache(
            num_layers=model.config.num_layers,
            num_kv_heads=model.config.num_kv_heads,
            head_dim=model.config.head_dim,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        slot = Slot(slot_id=0, state=SlotState.PREFILL, seq_pos=0)
        slot.request = GenerationRequest(request_id="r0", prompt_tokens=[5])
        input_ids = torch.tensor([5], dtype=torch.long)
        positions = torch.tensor([0], dtype=torch.long)
        logits = batched_forward(model, input_ids, positions, [slot], cache)
        assert logits.shape == (1, 32)
        assert logits.dtype == torch.float32

    def test_multi_slot_shape(self):
        """N slots, 1 token each -> logits [N, vocab_size]."""
        model = _make_tiny_awq_model(num_layers=1, vocab_size=32)
        cache = PagedKVCache(
            num_layers=model.config.num_layers,
            num_kv_heads=model.config.num_kv_heads,
            head_dim=model.config.head_dim,
            num_blocks=16,
            block_size=4,
            device="cpu",
        )
        slots = []
        for i in range(3):
            cache.allocate_slot(i)
            s = Slot(slot_id=i, state=SlotState.PREFILL, seq_pos=0)
            s.request = GenerationRequest(request_id=f"r{i}", prompt_tokens=[i + 1])
            slots.append(s)
        input_ids = torch.tensor([1, 2, 3], dtype=torch.long)
        positions = torch.tensor([0, 0, 0], dtype=torch.long)
        logits = batched_forward(model, input_ids, positions, slots, cache)
        assert logits.shape == (3, 32)

    def test_forward_writes_kv_cache(self):
        """Running forward should populate the KV cache (seq_len increments)."""
        model = _make_tiny_awq_model(num_layers=1, vocab_size=32)
        cache = PagedKVCache(
            num_layers=model.config.num_layers,
            num_kv_heads=model.config.num_kv_heads,
            head_dim=model.config.head_dim,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        slot = Slot(slot_id=0, state=SlotState.PREFILL, seq_pos=0)
        slot.request = GenerationRequest(request_id="r0", prompt_tokens=[7])
        input_ids = torch.tensor([7], dtype=torch.long)
        positions = torch.tensor([0], dtype=torch.long)
        batched_forward(model, input_ids, positions, [slot], cache)
        # After one forward pass, seq_len should be 1
        assert cache.seq_lens[0] == 1

    def test_forward_with_gqa(self):
        """GQA: num_kv_heads < num_heads. Forward must handle expansion correctly."""
        model = _make_tiny_awq_model(
            num_layers=1,
            hidden_size=16,
            num_heads=4,
            num_kv_heads=2,
            head_dim=4,
            intermediate_size=32,
            vocab_size=32,
        )
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=2,
            head_dim=4,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        slot = Slot(slot_id=0, state=SlotState.PREFILL, seq_pos=0)
        slot.request = GenerationRequest(request_id="r0", prompt_tokens=[3])
        input_ids = torch.tensor([3], dtype=torch.long)
        positions = torch.tensor([0], dtype=torch.long)
        logits = batched_forward(model, input_ids, positions, [slot], cache)
        assert logits.shape == (1, 32)
        assert not torch.isnan(logits).any()

    def test_forward_uses_lm_head(self):
        """Without lm_head, fall back to weight tying with embedding."""
        model = _make_tiny_awq_model(num_layers=1, vocab_size=32)
        # Remove lm_head to test weight tying fallback
        del model.layers["lm_head.weight"]
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=model.config.num_kv_heads,
            head_dim=model.config.head_dim,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        slot = Slot(slot_id=0, state=SlotState.PREFILL, seq_pos=0)
        slot.request = GenerationRequest(request_id="r0", prompt_tokens=[5])
        input_ids = torch.tensor([5], dtype=torch.long)
        positions = torch.tensor([0], dtype=torch.long)
        logits = batched_forward(model, input_ids, positions, [slot], cache)
        assert logits.shape == (1, 32)

    def test_forward_with_realistic_config(self):
        """Smoke test with Qwen2.5-7B-ish config (GQA, larger head_dim).

        Uses very small hidden/intermediate sizes to keep the test fast.
        """
        model = _make_tiny_awq_model(
            num_layers=2,
            hidden_size=64,
            num_heads=8,
            num_kv_heads=2,
            head_dim=8,
            intermediate_size=128,
            vocab_size=100,
        )
        cache = PagedKVCache(
            num_layers=2,
            num_kv_heads=2,
            head_dim=8,
            num_blocks=16,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        slot = Slot(slot_id=0, state=SlotState.PREFILL, seq_pos=0)
        slot.request = GenerationRequest(request_id="r0", prompt_tokens=[42])
        input_ids = torch.tensor([42], dtype=torch.long)
        positions = torch.tensor([0], dtype=torch.long)
        logits = batched_forward(model, input_ids, positions, [slot], cache)
        assert logits.shape == (1, 100)
        # After 2 layers and 1 token, KV cache should have 1 entry per layer
        assert cache.seq_lens[0] == 1

    def test_forward_dtype_and_finiteness(self):
        """Logits are float32 and contain no NaN/Inf."""
        model = _make_tiny_awq_model(num_layers=1, vocab_size=32)
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=model.config.num_kv_heads,
            head_dim=model.config.head_dim,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        slot = Slot(slot_id=0, state=SlotState.PREFILL, seq_pos=0)
        slot.request = GenerationRequest(request_id="r0", prompt_tokens=[5])
        input_ids = torch.tensor([5], dtype=torch.long)
        positions = torch.tensor([0], dtype=torch.long)
        logits = batched_forward(model, input_ids, positions, [slot], cache)
        assert logits.dtype == torch.float32
        assert torch.isfinite(logits).all()


# ---------------------------------------------------------------------------
# Integration: forward + scheduler + sampling (host, no GPU)
# ---------------------------------------------------------------------------


class TestForwardSchedulerIntegration:
    """End-to-end: forward + scheduler + sampling on host (PyTorch fallback)."""

    def test_scheduler_step_runs_with_real_forward(self):
        """The scheduler's _step must work with the real forward pass.

        Replaces the previous random-logits fallback path.
        """

        # Tiny model: 1 layer, 4 Q heads / 1 KV head, head_dim=4
        model = _make_tiny_awq_model(
            num_layers=1,
            hidden_size=16,
            num_heads=4,
            num_kv_heads=1,
            head_dim=4,
            intermediate_size=32,
            vocab_size=32,
        )
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=1,
            head_dim=4,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        from xavier_lite.engine.scheduler import ContinuousBatchingScheduler

        sched = ContinuousBatchingScheduler(model, cache, num_slots=2, block_size=4)
        sched.submit(
            GenerationRequest(
                request_id="r0",
                prompt_tokens=[5],
                max_new_tokens=2,
                temperature=1.0,
                top_p=1.0,
                top_k=32,
            )
        )

        # Run the scheduler for a few steps
        async def run():
            await sched._assign_pending()
            active = [s for s in sched.slots if s.state in (SlotState.PREFILL, SlotState.DECODE)]
            assert len(active) == 1
            await sched._step(active)
            return active[0]

        slot = asyncio.run(run())
        # The slot should have generated exactly 1 token
        assert len(slot.request.generated_tokens) == 1


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v"]))
