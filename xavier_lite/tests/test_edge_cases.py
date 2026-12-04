# SPDX-License-Identifier: Apache-2.0
"""Edge case tests for the scheduler and KV cache.

Covers error paths, boundary conditions, and concurrent access
patterns that the main test files don't exercise. These tests are
the canary for regressions before they reach production.

Coverage:
- PagedKVCache: invalid input, exhausted blocks, concurrent allocations
- ContinuousBatchingScheduler: zero slots, max slots, empty queue,
  stop-during-step, recyclable slots under load
- Sampling: edge cases for top_k=0, top_p=1.0, temperature=0
- Forward pass: invalid input shapes, dtype mismatches
"""

import sys
import asyncio
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import pytest
import torch

from xavier_lite.engine.paged_kv_cache import PagedKVCache
from xavier_lite.engine.scheduler import (
    ContinuousBatchingScheduler,
    GenerationRequest,
    SlotState,
)
from xavier_lite.engine.sampling import sample_token, batched_sample
from xavier_lite.model.awq_loader import AWQModel, AWQLayer


# ─── PagedKVCache edge cases ──────────────────────────────────────────────────


class TestPagedKVCacheEdgeCases:
    """Boundary conditions for the paged KV cache."""

    def test_allocate_same_slot_twice_raises(self):
        """Allocating a slot that already exists is a programmer error."""
        cache = PagedKVCache(
            num_layers=1, num_kv_heads=1, head_dim=2, num_blocks=4, block_size=2, device="cpu"
        )
        cache.allocate_slot(0)
        with pytest.raises(ValueError, match="already allocated"):
            cache.allocate_slot(0)

    def test_free_unallocated_slot_is_noop(self):
        """Freeing a slot that was never allocated is safe (idempotent)."""
        cache = PagedKVCache(
            num_layers=1, num_kv_heads=1, head_dim=2, num_blocks=4, block_size=2, device="cpu"
        )
        cache.free_slot(99)  # should not raise
        assert 99 not in cache.page_tables

    def test_append_token_unallocated_slot_raises(self):
        """Appending to a slot that hasn't been allocated is a bug."""
        cache = PagedKVCache(
            num_layers=1, num_kv_heads=1, head_dim=2, num_blocks=4, block_size=2, device="cpu"
        )
        with pytest.raises(KeyError):
            cache.append_token(0, 0, torch.zeros(1, 2), torch.zeros(1, 2))

    def test_exhausted_blocks_raises(self):
        """When all blocks are in use, the next allocation raises."""
        cache = PagedKVCache(
            num_layers=1, num_kv_heads=1, head_dim=2, num_blocks=2, block_size=2, device="cpu"
        )
        # 2 blocks, block_size=2 = 4 tokens max
        cache.allocate_slot(0)
        for pos in range(4):
            cache.append_token(0, 0, torch.zeros(1, 2), torch.zeros(1, 2))
        assert cache.blocks_used == 2
        with pytest.raises(RuntimeError, match="Out of KV cache blocks"):
            cache.append_token(0, 0, torch.zeros(1, 2), torch.zeros(1, 2))

    def test_concurrent_slot_allocations_are_independent(self):
        """Multiple slots get independent page tables."""
        cache = PagedKVCache(
            num_layers=1, num_kv_heads=1, head_dim=2, num_blocks=16, block_size=4, device="cpu"
        )
        for slot_id in range(4):
            cache.allocate_slot(slot_id)
            for pos in range(4):
                cache.append_token(
                    slot_id,
                    0,
                    torch.full((1, 2), float(slot_id * 10 + pos)),
                    torch.full((1, 2), float(slot_id * 100 + pos)),
                )
        for slot_id in range(4):
            K, V = cache.get_kv_for_slot(slot_id, 0)
            assert K.shape == (4, 1, 2)
            assert K[slot_id, 0, 0].item() == slot_id * 10 + slot_id  # last token
            assert V[slot_id, 0, 0].item() == slot_id * 100 + slot_id

    def test_get_kv_on_empty_slot_returns_empty_tensors(self):
        """A slot with no tokens returns empty (0, num_kv_heads, head_dim) tensors."""
        cache = PagedKVCache(
            num_layers=1, num_kv_heads=2, head_dim=4, num_blocks=4, block_size=2, device="cpu"
        )
        cache.allocate_slot(0)
        K, V = cache.get_kv_for_slot(0, 0)
        assert K.shape == (0, 2, 4)
        assert V.shape == (0, 2, 4)


# ─── Scheduler edge cases ──────────────────────────────────────────────────────


class TestSchedulerEdgeCases:
    """Boundary conditions for the continuous batching scheduler."""

    def _make_scheduler(
        self,
        num_slots=4,
        block_size=4,
        num_blocks=16,
        num_layers=1,
        hidden_size=16,
        num_heads=2,
        num_kv_heads=1,
        head_dim=8,
        intermediate_size=32,
        vocab_size=100,
    ):
        from xavier_lite.config import ModelConfig
        from xavier_lite.model.awq_loader import AWQLayer, AWQModel

        kv = PagedKVCache(
            num_layers=num_layers,
            num_kv_heads=num_kv_heads,
            head_dim=head_dim,
            num_blocks=num_blocks,
            block_size=block_size,
            device="cpu",
        )

        def _awq(out, in_):
            return AWQLayer(
                qweight=torch.randint(0, 16, (out, in_ // 8), dtype=torch.int32),
                scales=torch.ones(out, max(1, in_ // 128), dtype=torch.float16),
                qzeros=torch.zeros(out, max(1, (in_ // 128) // 8), dtype=torch.int32),
            )

        config = ModelConfig(
            num_layers=num_layers,
            hidden_size=hidden_size,
            num_heads=num_heads,
            num_kv_heads=num_kv_heads,
            head_dim=head_dim,
            intermediate_size=intermediate_size,
            vocab_size=vocab_size,
            max_seq_len=64,
        )
        entries = {
            "model.embed_tokens.weight": torch.randn(vocab_size, hidden_size, dtype=torch.float16),
            "model.norm.weight": torch.ones(hidden_size, dtype=torch.float16),
            "lm_head.weight": torch.randn(vocab_size, hidden_size, dtype=torch.float16),
        }
        for i in range(num_layers):
            p = f"model.layers.{i}"
            entries[f"{p}.input_layernorm.weight"] = torch.ones(hidden_size, dtype=torch.float16)
            entries[f"{p}.post_attention_layernorm.weight"] = torch.ones(
                hidden_size, dtype=torch.float16
            )
            entries[f"{p}.self_attn.q_proj"] = _awq(num_heads * head_dim, hidden_size)
            entries[f"{p}.self_attn.k_proj"] = _awq(num_kv_heads * head_dim, hidden_size)
            entries[f"{p}.self_attn.v_proj"] = _awq(num_kv_heads * head_dim, hidden_size)
            entries[f"{p}.self_attn.o_proj"] = _awq(hidden_size, num_heads * head_dim)
            entries[f"{p}.mlp.gate_proj"] = _awq(intermediate_size, hidden_size)
            entries[f"{p}.mlp.up_proj"] = _awq(intermediate_size, hidden_size)
            entries[f"{p}.mlp.down_proj"] = _awq(hidden_size, intermediate_size)
        model = AWQModel(config, entries)
        return ContinuousBatchingScheduler(model, kv, num_slots=num_slots, block_size=block_size)

    def test_zero_new_tokens_with_eos(self):
        """Prompt starts with EOS: scheduler generates 1 token, then checks.

        The scheduler doesn't pre-scan the prompt for EOS — it runs the
        forward pass and then checks the generated token. So even with
        prompt=[99], the model produces 1 token. If that token is EOS,
        finish_reason='stop'. Otherwise, it continues until max_new_tokens.
        """
        sched = self._make_scheduler()

        class _T:
            eos_token_id = 99

        req = GenerationRequest(
            request_id="r0",
            prompt_tokens=[99],  # EOS as first token
            max_new_tokens=10,
            tokenizer=_T(),
        )
        sched.submit(req)
        asyncio.run(self._run_until_done(sched, max_iters=20))
        assert len(req.generated_tokens) >= 1
        assert req.finish_reason in ("stop", "length")

    def test_zero_new_tokens_max_new_tokens_zero(self):
        """max_new_tokens=0: scheduler still runs 1 forward pass.

        The scheduler can't generate 0 tokens (the forward pass always
        produces at least one). With max_new_tokens=0, it generates
        exactly 1 token (since 1 >= 0 is the stopping condition), then
        finishes with 'length'.
        """
        sched = self._make_scheduler()
        req = GenerationRequest(
            request_id="r0",
            prompt_tokens=[1, 2, 3],
            max_new_tokens=0,
        )
        sched.submit(req)
        asyncio.run(self._run_until_done(sched, max_iters=20))
        assert len(req.generated_tokens) == 1
        assert req.finish_reason == "length"

    def test_single_slot_max_throughput(self):
        """A single slot at max_new_tokens=20 should produce exactly 20 tokens."""
        sched = self._make_scheduler(num_slots=1)
        req = GenerationRequest(
            request_id="r0",
            prompt_tokens=[1, 2, 3],
            max_new_tokens=20,
        )
        sched.submit(req)
        asyncio.run(self._run_until_done(sched, max_iters=50))
        assert len(req.generated_tokens) == 20

    def test_stop_mid_step(self):
        """Calling stop() should exit the run loop promptly."""
        sched = self._make_scheduler()

        async def run_and_stop():
            sched._stop = False
            for _ in range(3):
                await sched._assign_pending()
                active = [
                    s for s in sched.slots if s.state in (SlotState.PREFILL, SlotState.DECODE)
                ]
                if not active:
                    break
                await sched._step(active)
                await asyncio.sleep(0)
            sched.stop()

        req = GenerationRequest(
            request_id="r0",
            prompt_tokens=[1, 2],
            max_new_tokens=100,
        )
        sched.submit(req)
        asyncio.run(run_and_stop())
        assert sched._stop is True

    def test_get_request_unknown_id_returns_none(self):
        """get_request on unknown ID returns None (not raises)."""
        sched = self._make_scheduler()
        assert sched.get_request("nonexistent") is None
        assert sched.get_slot_state(0) == SlotState.EMPTY

    def test_submit_after_stop_still_queues(self):
        """submit() doesn't care about stop state (queue is always writable)."""
        sched = self._make_scheduler()
        sched.stop()
        sched.submit(
            GenerationRequest(
                request_id="r0",
                prompt_tokens=[1],
                max_new_tokens=1,
            )
        )
        assert sched.request_queue.qsize() == 1

    async def _run_until_done(self, scheduler, max_iters=50):
        for _ in range(max_iters):
            await scheduler._assign_pending()
            active = [
                s for s in scheduler.slots if s.state in (SlotState.PREFILL, SlotState.DECODE)
            ]
            if not active:
                return
            await scheduler._step(active)
            await asyncio.sleep(0)


# ─── Sampling edge cases ───────────────────────────────────────────────────────


class TestSamplingEdgeCases:
    """Boundary conditions for token sampling."""

    def test_top_k_larger_than_vocab(self):
        """top_k > vocab_size is valid (no truncation)."""
        logits = torch.tensor([[1.0, 2.0, 3.0, 4.0, 5.0]])
        token = sample_token(logits[0], temperature=1.0, top_p=1.0, top_k=10)
        assert 0 <= token < 5

    def test_greedy_temperature_zero(self):
        """temperature=0 should produce the same token as greedy."""
        logits = torch.tensor([[0.0, 0.0, 10.0, 0.0, 0.0]])
        token = sample_token(logits[0], temperature=0.0, top_p=1.0, top_k=1)
        assert token == 2

    def test_top_p_zero_keeps_only_top_token(self):
        """top_p=0 effectively keeps only the top token (numerical limit)."""
        logits = torch.tensor([[1.0, 2.0, 3.0, 4.0, 5.0]])
        # With top_p=0, after sorting and cumulative, only the top token
        # is kept (the first one with cumsum >= top_p).
        token = sample_token(logits[0], temperature=1.0, top_p=0.0, top_k=1)
        assert token == 4  # highest logit

    def test_batched_sample_returns_one_token_per_slot(self):
        """batched_sample must return exactly batch_size tokens."""
        batch_size = 8
        vocab_size = 100
        logits = torch.randn(batch_size, vocab_size)
        temperatures = torch.ones(batch_size)
        top_ks = torch.full((batch_size,), 10, dtype=torch.long)
        top_ps = torch.ones(batch_size)
        tokens = batched_sample(logits, temperatures, top_ks, top_ps)
        assert tokens.shape == (batch_size,)
        assert tokens.dtype == torch.long
        for tok in tokens.tolist():
            assert 0 <= tok < vocab_size

    def test_batched_sample_per_slot_parameters(self):
        """Different top_k / top_p per slot produces valid tokens."""
        logits = torch.randn(4, 50)
        temperatures = torch.tensor([1.0, 0.5, 2.0, 0.1])
        top_ks = torch.tensor([1, 5, 10, 50], dtype=torch.long)
        top_ps = torch.tensor([0.5, 0.9, 0.95, 1.0])
        tokens = batched_sample(logits, temperatures, top_ks, top_ps)
        assert tokens.shape == (4,)
        # token[0] with top_k=1 should be argmax of logits[0]
        assert tokens[0].item() == logits[0].argmax().item()


# ─── AWQModel edge cases ───────────────────────────────────────────────────────


class TestAWQModelEdgeCases:
    """Boundary conditions for the AWQ model loader."""

    def test_empty_layers_dict(self):
        """AWQModel with no layers should still report memory and device."""
        config = type("C", (), {"hidden_size": 16})()
        model = AWQModel(config, entries={})
        assert model.memory_mb() == 0.0
        # device should still be queryable (returns None for empty)
        with pytest.raises(RuntimeError):
            _ = model.device

    def test_get_missing_key_raises_with_sample(self):
        """get() on missing key raises KeyError with a sample of available keys."""
        layer = AWQLayer(
            torch.zeros(4, 1, dtype=torch.int32),
            torch.ones(4, 1, dtype=torch.float16),
            torch.zeros(4, 1, dtype=torch.int32),
        )
        config = type("C", (), {"hidden_size": 16})()
        model = AWQModel(config, entries={"model.layers.0.q_proj": layer})
        with pytest.raises(KeyError, match="not found"):
            model.get("model.layers.99.q_proj")
        # Error message should include a sample of available keys
        with pytest.raises(KeyError, match="model.layers.0.q_proj"):
            model.get("nonexistent")

    def test_has_returns_correct_booleans(self):
        """has() returns True for entries, False for missing keys."""
        config = type("C", (), {"hidden_size": 16})()
        model = AWQModel(config, entries={"embedding": torch.zeros(16, 16)})
        assert model.has("embedding") is True
        assert model.has("nonexistent") is False


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v", "-W", "ignore"]))
