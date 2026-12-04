# SPDX-License-Identifier: Apache-2.0
"""End-to-end stress tests for the xavier_lite scheduler.

Exercises the scheduler + forward + sampling pipeline under concurrent
load directly (no HTTP server, no TestClient — those add event-loop
complexity that can deadlock in the test runner). Verifies:

- 4 simultaneous requests (max slot count) all complete successfully
- No KV cache block leak after requests finish
- No slot leak (all slots return to EMPTY)
- Requests queued beyond num_slots are handled correctly
- A second batch of requests after the first completes also works
- Throughput is measured and reported

Runs on host (CPU, PyTorch fallback path). The same code path runs
on Jetson with the native sm_72 CUDA kernels (`libxavier_lite_kernels.so`).
"""

import sys
import asyncio
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import pytest
import torch

from xavier_lite.config import ModelConfig
from xavier_lite.model.awq_loader import AWQLayer, AWQModel
from xavier_lite.engine.paged_kv_cache import PagedKVCache
from xavier_lite.engine.scheduler import (
    ContinuousBatchingScheduler,
    GenerationRequest,
    SlotState,
)


def _awq_layer(out_features, in_features, num_groups=None):
    if num_groups is None:
        num_groups = max(1, in_features // 128)
    return AWQLayer(
        qweight=torch.randint(0, 16, (out_features, in_features // 8), dtype=torch.int32),
        scales=torch.ones(out_features, num_groups, dtype=torch.float16),
        qzeros=torch.zeros(out_features, max(1, num_groups // 8), dtype=torch.int32),
    )


def _make_stress_model(
    num_layers=1,
    hidden_size=16,
    num_heads=2,
    num_kv_heads=1,
    head_dim=8,
    intermediate_size=32,
    vocab_size=100,
):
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
        entries[f"{p}.self_attn.q_proj"] = _awq_layer(num_heads * head_dim, hidden_size)
        entries[f"{p}.self_attn.k_proj"] = _awq_layer(num_kv_heads * head_dim, hidden_size)
        entries[f"{p}.self_attn.v_proj"] = _awq_layer(num_kv_heads * head_dim, hidden_size)
        entries[f"{p}.self_attn.o_proj"] = _awq_layer(hidden_size, num_heads * head_dim)
        entries[f"{p}.mlp.gate_proj"] = _awq_layer(intermediate_size, hidden_size)
        entries[f"{p}.mlp.up_proj"] = _awq_layer(intermediate_size, hidden_size)
        entries[f"{p}.mlp.down_proj"] = _awq_layer(hidden_size, intermediate_size)
    return AWQModel(config, entries)


def _make_scheduler(model, num_slots=4, block_size=4, num_blocks=32):
    kv_cache = PagedKVCache(
        num_layers=model.config.num_layers,
        num_kv_heads=model.config.num_kv_heads,
        head_dim=model.config.head_dim,
        num_blocks=num_blocks,
        block_size=block_size,
        device="cpu",
    )
    return ContinuousBatchingScheduler(model, kv_cache, num_slots=num_slots, block_size=block_size)


async def _run_until_done(scheduler, max_iters=200):
    """Run the scheduler until all slots are empty or max_iters is reached."""
    for _ in range(max_iters):
        await scheduler._assign_pending()
        active = [s for s in scheduler.slots if s.state in (SlotState.PREFILL, SlotState.DECODE)]
        if not active:
            return
        await scheduler._step(active)
        await asyncio.sleep(0)


class TestConcurrentRequests:
    """4 simultaneous requests through the scheduler + forward + sampling stack."""

    def test_4_concurrent_complete_successfully(self):
        model = _make_stress_model()
        sched = _make_scheduler(model, num_slots=4)

        max_new_tokens = 5
        for i in range(4):
            sched.submit(
                GenerationRequest(
                    request_id=f"r{i}",
                    prompt_tokens=[1, 2, 3, 4],
                    max_new_tokens=max_new_tokens,
                    temperature=1.0,
                )
            )

        asyncio.run(_run_until_done(sched, max_iters=50))

        for i in range(4):
            req = sched.get_request(f"r{i}")
            assert req is not None, f"Request r{i} not found"
            assert 0 < len(req.generated_tokens) <= max_new_tokens, (
                f"r{i}: got {len(req.generated_tokens)} tokens, expected 1-{max_new_tokens}"
            )

    def test_no_kv_cache_leak_after_completion(self):
        model = _make_stress_model()
        sched = _make_scheduler(model, num_slots=4, num_blocks=32)

        for i in range(4):
            sched.submit(
                GenerationRequest(
                    request_id=f"r{i}",
                    prompt_tokens=[1, 2, 3],
                    max_new_tokens=3,
                    temperature=1.0,
                )
            )
        asyncio.run(_run_until_done(sched, max_iters=50))

        assert sched.kv_cache.blocks_used == 0, (
            f"KV cache leak: {sched.kv_cache.blocks_used} blocks still allocated"
        )

    def test_all_slots_return_to_empty(self):
        model = _make_stress_model()
        sched = _make_scheduler(model, num_slots=4)

        for i in range(4):
            sched.submit(
                GenerationRequest(
                    request_id=f"r{i}",
                    prompt_tokens=[1, 2],
                    max_new_tokens=3,
                    temperature=1.0,
                )
            )
        asyncio.run(_run_until_done(sched, max_iters=50))

        for s in sched.slots:
            assert s.state == SlotState.EMPTY, f"Slot {s.slot_id} stuck in {s.state.name}"

    def test_excess_requests_queue_dont_fail(self):
        model = _make_stress_model()
        sched = _make_scheduler(model, num_slots=2)

        for i in range(6):
            sched.submit(
                GenerationRequest(
                    request_id=f"r{i}",
                    prompt_tokens=[1, 2],
                    max_new_tokens=2,
                    temperature=1.0,
                )
            )

        asyncio.run(_run_until_done(sched, max_iters=80))

        for i in range(6):
            req = sched.get_request(f"r{i}")
            assert req is not None
            assert 0 < len(req.generated_tokens) <= 2

    def test_throughput_under_concurrent_load(self):
        model = _make_stress_model()
        sched = _make_scheduler(model, num_slots=4)

        max_new_tokens = 10
        for i in range(4):
            sched.submit(
                GenerationRequest(
                    request_id=f"r{i}",
                    prompt_tokens=[1, 2, 3, 4],
                    max_new_tokens=max_new_tokens,
                    temperature=1.0,
                )
            )

        t0 = time.perf_counter()
        asyncio.run(_run_until_done(sched, max_iters=100))
        elapsed = time.perf_counter() - t0

        total_tokens = sum(len(sched.get_request(f"r{i}").generated_tokens) for i in range(4))
        assert total_tokens > 0
        assert elapsed > 0
        assert elapsed < 10.0, f"Stress run too slow: {elapsed:.2f}s for {total_tokens} tokens"


class TestSchedulerLifecycle:
    """Scheduler state stays consistent across request boundaries."""

    def test_rerun_after_completion(self):
        model = _make_stress_model()
        sched = _make_scheduler(model, num_slots=4)

        for i in range(4):
            sched.submit(
                GenerationRequest(
                    request_id=f"batch1-{i}",
                    prompt_tokens=[1, 2],
                    max_new_tokens=2,
                    temperature=1.0,
                )
            )
        asyncio.run(_run_until_done(sched, max_iters=50))

        for i in range(4):
            req = sched.get_request(f"batch1-{i}")
            assert len(req.generated_tokens) > 0

        for i in range(4):
            sched.submit(
                GenerationRequest(
                    request_id=f"batch2-{i}",
                    prompt_tokens=[5, 6],
                    max_new_tokens=2,
                    temperature=1.0,
                )
            )
        asyncio.run(_run_until_done(sched, max_iters=50))

        for i in range(4):
            req = sched.get_request(f"batch2-{i}")
            assert len(req.generated_tokens) > 0

        for s in sched.slots:
            assert s.state == SlotState.EMPTY


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v", "-W", "ignore"]))
