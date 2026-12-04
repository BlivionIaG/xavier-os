# SPDX-License-Identifier: Apache-2.0
"""Test suite for xavier_lite skeleton (runnable on host without Jetson).

Tests the non-GPU logic: AWQ dequantize, paged KV cache, scheduler,
awq_linear fallback, config defaults. Runs with pytest or as a script.

Usage:
    cd <REPO>
    pytest xavier_lite/tests/test_xavier_lite.py -v
    # or
    python3 xavier_lite/tests/test_xavier_lite.py
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import torch
import pytest
import asyncio

from xavier_lite.config import Config
from xavier_lite.model.awq_loader import AWQLayer
from xavier_lite.engine.paged_kv_cache import PagedKVCache
from xavier_lite.engine.scheduler import (
    ContinuousBatchingScheduler,
    GenerationRequest,
    SlotState,
)
from xavier_lite.kernels import awq_linear, flash_attn_paged, HAS_KERNELS


# ─── AWQ dequantize ──────────────────────────────────────────────────────


class TestAWQDeuantize:
    """AWQ W4A16 dequantization (PyTorch fallback, used when kernel not built)."""

    def test_basic_round_trip_uniform(self):
        """All nibbles equal → all weights equal after offset + scale."""
        qweight = torch.full((1, 8), 0x11, dtype=torch.int32)  # nibbles 1,1,0,0,...
        scales = torch.full((1, 8), 0.1, dtype=torch.float16)
        qzeros = torch.zeros(1, 1, dtype=torch.int32)
        layer = AWQLayer(qweight, scales, qzeros)
        w = layer.dequantize()
        assert w.shape == (1, 64)
        assert w.dtype == torch.float16
        assert abs(w[0, 0].item() - 0.1) < 1e-2
        assert abs(w[0, 1].item() - 0.1) < 1e-2
        assert abs(w[0, 2].item() - 0.0) < 1e-2

    def test_out_features_in_features(self):
        """Property accessors return correct dimensions."""
        qweight = torch.zeros(128, 16, dtype=torch.int32)
        scales = torch.ones(128, 8, dtype=torch.float16)
        qzeros = torch.zeros(128, 1, dtype=torch.int32)
        layer = AWQLayer(qweight, scales, qzeros)
        assert layer.out_features == 128
        assert layer.in_features == 128  # 16 * 8 nibbles per int32

    def test_to_device(self):
        """to(device) moves all tensors."""
        layer = AWQLayer(
            torch.zeros(4, 2, dtype=torch.int32),
            torch.ones(4, 4, dtype=torch.float16),
            torch.zeros(4, 1, dtype=torch.int32),
        )
        layer_cpu = layer.to(torch.device("cpu"))
        assert layer_cpu.qweight.device.type == "cpu"

    def test_bias_preserved(self):
        """Bias is stored and moved with to()."""
        layer = AWQLayer(
            torch.zeros(4, 2, dtype=torch.int32),
            torch.ones(4, 4, dtype=torch.float16),
            torch.zeros(4, 1, dtype=torch.int32),
            bias=torch.ones(4, dtype=torch.float16),
        )
        assert layer.bias is not None
        assert torch.equal(layer.bias, torch.ones(4, dtype=torch.float16))


# ─── Paged KV cache ─────────────────────────────────────────────────────


class TestPagedKVCache:
    """Paged KV cache: block allocation, round-trip, exhaustion, free."""

    def test_initialization(self):
        cache = PagedKVCache(
            num_layers=2,
            num_kv_heads=4,
            head_dim=8,
            num_blocks=16,
            block_size=4,
            device="cpu",
        )
        assert cache.blocks_free == 16
        assert cache.blocks_used == 0
        assert cache.memory_mb() > 0

    def test_allocate_and_free_slot(self):
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=1,
            head_dim=2,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        assert cache.seq_lens[0] == 0
        assert cache.page_tables[0] == []
        cache.free_slot(0)
        assert 0 not in cache.seq_lens
        assert cache.blocks_free == 8

    def test_append_token_single_layer(self):
        """Single-layer append: 1 block per block_size tokens."""
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=2,
            head_dim=4,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        for pos in range(4):
            cache.append_token(
                0,
                0,
                torch.full((2, 4), float(pos), dtype=torch.float16),
                torch.full((2, 4), float(pos), dtype=torch.float16),
            )
        assert cache.seq_lens[0] == 4
        assert cache.blocks_used == 1

    def test_append_token_multi_layer_only_allocates_once_per_token(self):
        """Multi-layer append: block allocation gated on layer_idx == 0.

        Regression test: previously allocated 3 blocks for 7 tokens with
        block_size=4 (one per layer at block boundary). Should be 2.
        """
        cache = PagedKVCache(
            num_layers=2,
            num_kv_heads=2,
            head_dim=4,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        for pos in range(7):
            for li in range(2):
                cache.append_token(
                    0,
                    li,
                    torch.full((2, 4), float(pos * 10 + li), dtype=torch.float16),
                    torch.full((2, 4), float(pos * 100 + li), dtype=torch.float16),
                )
        assert cache.seq_lens[0] == 7
        assert cache.blocks_used == 2

    def test_get_kv_round_trip(self):
        cache = PagedKVCache(
            num_layers=2,
            num_kv_heads=2,
            head_dim=4,
            num_blocks=8,
            block_size=4,
            device="cpu",
        )
        cache.allocate_slot(0)
        for pos in range(7):
            for li in range(2):
                cache.append_token(
                    0,
                    li,
                    torch.full((2, 4), float(pos * 10 + li), dtype=torch.float16),
                    torch.full((2, 4), float(pos * 100 + li), dtype=torch.float16),
                )
        K, V = cache.get_kv_for_slot(0, 0)
        assert K.shape == (7, 2, 4)
        assert K[3, 0, 0].item() == 30.0
        assert V[5, 0, 0].item() == 500.0

    def test_exhaustion_raises(self):
        """3 blocks × block_size 2 = 6 tokens; 7th token must raise."""
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=1,
            head_dim=2,
            num_blocks=3,
            block_size=2,
            device="cpu",
        )
        cache.allocate_slot(0)
        for pos in range(6):
            cache.append_token(0, 0, torch.zeros(1, 2), torch.zeros(1, 2))
        assert cache.blocks_used == 3
        with pytest.raises(RuntimeError, match="Out of KV cache blocks"):
            cache.append_token(0, 0, torch.zeros(1, 2), torch.zeros(1, 2))

    def test_free_returns_blocks(self):
        cache = PagedKVCache(
            num_layers=1,
            num_kv_heads=1,
            head_dim=2,
            num_blocks=4,
            block_size=2,
            device="cpu",
        )
        cache.allocate_slot(0)
        cache.allocate_slot(1)
        for pos in range(3):
            cache.append_token(0, 0, torch.zeros(1, 2), torch.zeros(1, 2))
        assert cache.blocks_used == 2
        cache.free_slot(0)
        assert cache.blocks_free == 4


# ─── Scheduler ───────────────────────────────────────────────────────────


class MockModel:
    """Minimal mock for scheduler tests (needs .config.vocab_size)."""

    class config:
        vocab_size = 100


class TestScheduler:
    """Continuous batching scheduler."""

    def test_initial_state(self):
        cache = PagedKVCache(1, 1, 2, num_blocks=4, block_size=2, device="cpu")
        sched = ContinuousBatchingScheduler(MockModel(), cache, num_slots=4, block_size=2)
        assert len(sched.slots) == 4
        assert all(s.state == SlotState.EMPTY for s in sched.slots)

    def test_assign_pending(self):
        cache = PagedKVCache(1, 1, 2, num_blocks=8, block_size=4, device="cpu")
        sched = ContinuousBatchingScheduler(MockModel(), cache, num_slots=4, block_size=4)
        for i in range(3):
            sched.submit(
                GenerationRequest(request_id=f"r{i}", prompt_tokens=[1, 2], max_new_tokens=5)
            )
        asyncio.run(sched._assign_pending())
        n_active = sum(1 for s in sched.slots if s.state == SlotState.PREFILL)
        assert n_active == 3

    def test_overflow_requests_queued(self):
        """Submitting more than num_slots leaves extras in the queue."""
        cache = PagedKVCache(1, 1, 2, num_blocks=16, block_size=4, device="cpu")
        sched = ContinuousBatchingScheduler(MockModel(), cache, num_slots=2, block_size=4)
        for i in range(5):
            sched.submit(GenerationRequest(request_id=f"r{i}", prompt_tokens=[1], max_new_tokens=2))
        asyncio.run(sched._assign_pending())
        n_active = sum(1 for s in sched.slots if s.state == SlotState.PREFILL)
        assert n_active == 2
        assert sched.request_queue.qsize() == 3


# ─── Kernel fallback (PyTorch path) ─────────────────────────────────────


class TestKernelFallback:
    """awq_linear and flash_attn_paged when native CUDA kernels are not built."""

    def test_awq_linear_fallback_shape(self):
        x = torch.randn(2, 64, dtype=torch.float16)
        qw = torch.randint(0, 16, (128, 8), dtype=torch.int32)
        sc = torch.ones(128, 8, dtype=torch.float16)
        qz = torch.zeros(128, 1, dtype=torch.int32)
        y = awq_linear(x, qw, sc, qz)
        assert y.shape == (2, 128)

    def test_awq_linear_with_bias(self):
        x = torch.randn(1, 32, dtype=torch.float16)
        qw = torch.randint(0, 16, (64, 4), dtype=torch.int32)
        sc = torch.ones(64, 4, dtype=torch.float16)
        qz = torch.zeros(64, 1, dtype=torch.int32)
        bias = torch.ones(64, dtype=torch.float16)
        y_no_bias = awq_linear(x, qw, sc, qz, None)
        y_bias = awq_linear(x, qw, sc, qz, bias)
        assert torch.allclose(
            (y_bias - y_no_bias).to(torch.float32),
            bias.to(torch.float32),
            atol=0.05,
            rtol=0.02,
        )

    def test_flash_attn_paged_not_implemented(self):
        """Paged attention either runs compiled kernels or raises NotImplementedError cleanly."""
        q = torch.randn(1, 2, 4, dtype=torch.float16)
        k = torch.randn(4, 4, 2, 4, dtype=torch.float16)
        v = torch.randn(4, 4, 2, 4, dtype=torch.float16)
        page_table = torch.tensor([[0, 1, -1, -1]], dtype=torch.int32)
        if HAS_KERNELS:
            out = flash_attn_paged(q, k, v, page_table, block_size=4)
            assert out.shape == (1, 2, 4)
        else:
            with pytest.raises(NotImplementedError):
                flash_attn_paged(q, k, v, page_table, block_size=4)

    def test_has_kernels_flag_type(self):
        """HAS_KERNELS reflects whether libxavier_lite_kernels.so is built."""
        assert isinstance(HAS_KERNELS, bool)


# ─── Config ──────────────────────────────────────────────────────────────


class TestConfig:
    """Default config values are sensible."""

    def test_defaults(self):
        c = Config()
        assert c.model.num_layers > 0
        assert c.model.hidden_size > 0
        assert c.engine.num_slots == 4
        assert c.engine.block_size == 16
        assert c.engine.max_blocks == 2048
        assert c.server.host == "0.0.0.0"
        assert c.server.port == 8000

    def test_from_dict(self):
        c = Config.from_dict(
            {
                "model": {"num_layers": 12},
                "engine": {"num_slots": 8},
                "server": {"port": 9000},
            }
        )
        assert c.model.num_layers == 12
        assert c.engine.num_slots == 8
        assert c.server.port == 9000


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v"]))
