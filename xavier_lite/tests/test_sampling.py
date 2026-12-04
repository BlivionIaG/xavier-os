# SPDX-License-Identifier: Apache-2.0
"""Tests for sampling logic (pure PyTorch, runs on host)."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import torch
import pytest

from xavier_lite.engine.sampling import sample_token, batched_sample, apply_repetition_penalty


class TestSampleToken:
    """Single-token sampling."""

    def test_greedy_returns_argmax(self):
        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        assert sample_token(logits, greedy=True) == 1
        assert sample_token(logits, temperature=0.0) == 1

    def test_temperature_zero_is_greedy(self):
        logits = torch.tensor([1.0, 5.0, 2.0])
        assert sample_token(logits, temperature=0.0) == 1

    def test_reproducibility_with_greedy(self):
        logits = torch.randn(1000)
        for _ in range(10):
            assert sample_token(logits, greedy=True) == sample_token(logits, greedy=True)

    def test_output_in_range(self):
        torch.manual_seed(0)
        logits = torch.randn(100)
        for _ in range(50):
            token = sample_token(logits, temperature=1.0, top_k=10)
            assert 0 <= token < 100

    def test_top_k_one_is_greedy(self):
        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        assert sample_token(logits, top_k=1) == 1

    def test_high_temperature_increases_entropy(self):
        torch.manual_seed(42)
        logits = torch.zeros(100)
        counts_low = torch.zeros(100)
        counts_high = torch.zeros(100)
        for _ in range(1000):
            counts_low[sample_token(logits, temperature=0.1)] += 1
            counts_high[sample_token(logits, temperature=5.0)] += 1
        entropy_low = -(
            counts_low / counts_low.sum() * (counts_low / counts_low.sum() + 1e-9).log()
        ).sum()
        entropy_high = -(
            counts_high / counts_high.sum() * (counts_high / counts_high.sum() + 1e-9).log()
        ).sum()
        assert entropy_high > entropy_low

    def test_top_p_filters_distribution(self):
        """top_p=0.9 should restrict sampling to a subset of tokens."""
        torch.manual_seed(0)
        logits = torch.tensor([10.0, 5.0, 1.0, 0.0, -5.0])
        # With top_p=0.9, should mostly pick token 0 or 1 (highest probs)
        samples = [sample_token(logits, top_p=0.9, temperature=1.0) for _ in range(100)]
        unique = set(samples)
        assert unique.issubset({0, 1}), f"unexpected tokens: {unique}"


class TestBatchedSample:
    """Batched sampling (one token per slot)."""

    def test_batched_shape(self):
        logits = torch.randn(4, 100)
        temps = torch.tensor([1.0, 1.0, 1.0, 1.0])
        tops = torch.tensor([0, 0, 0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0, 1.0, 1.0])
        tokens = batched_sample(logits, temps, tops, ps)
        assert tokens.shape == (4,)
        assert tokens.dtype == torch.long

    def test_batched_per_slot_temperature(self):
        torch.manual_seed(0)
        logits = torch.randn(2, 50)
        temps = torch.tensor([0.001, 5.0])
        tops = torch.tensor([0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0])
        tokens = batched_sample(logits, temps, tops, ps)
        # Slot 0 (low temp) should be greedy; slot 1 (high temp) may vary
        assert 0 <= tokens[0] < 50
        assert 0 <= tokens[1] < 50

    def test_batched_per_slot_penalties(self):
        """Per-slot presence penalty is applied to that slot's logits only."""
        logits = torch.tensor([[5.0, 3.0, 1.0, 0.5], [5.0, 3.0, 1.0, 0.5]])
        temps = torch.tensor([0.0, 0.0])
        tops = torch.tensor([0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0])
        seeds = torch.tensor([-1, -1], dtype=torch.long)
        pps = torch.tensor([100.0, 0.0])
        fps = torch.tensor([0.0, 0.0])
        gen_tokens = [[0], []]
        tokens = batched_sample(
            logits,
            temps,
            tops,
            ps,
            seeds=seeds,
            presence_penalties=pps,
            frequency_penalties=fps,
            generated_tokens_per_slot=gen_tokens,
        )
        assert int(tokens[0].item()) == 1
        assert int(tokens[1].item()) == 0


class TestRepetitionPenalty:
    """OpenAI-style repetition penalty (presence + frequency)."""

    def test_presence_penalty_subtracts_from_seen_tokens(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        out = apply_repetition_penalty(logits, [0], presence_penalty=2.0)
        assert torch.allclose(out[0], torch.tensor(3.0))
        assert torch.allclose(out[1:], torch.tensor(1.0))

    def test_frequency_penalty_proportional_to_count(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        out = apply_repetition_penalty(logits, [0, 0, 0], frequency_penalty=1.0)
        assert torch.allclose(out[0], torch.tensor(2.0))
        assert torch.allclose(out[1:], torch.tensor(1.0))

    def test_combined_presence_and_frequency(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        out = apply_repetition_penalty(logits, [0, 0], presence_penalty=0.5, frequency_penalty=1.0)
        assert torch.allclose(out[0], torch.tensor(2.5))
        assert torch.allclose(out[1:], torch.tensor(1.0))

    def test_no_op_when_penalties_zero(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        out = apply_repetition_penalty(logits, [0, 0, 0])
        assert torch.equal(out, logits)

    def test_no_op_when_generated_tokens_empty(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        out = apply_repetition_penalty(logits, [], presence_penalty=2.0, frequency_penalty=2.0)
        assert torch.equal(out, logits)

    def test_does_not_mutate_input(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        original = logits.clone()
        apply_repetition_penalty(logits, [0], presence_penalty=10.0)
        assert torch.equal(logits, original)

    def test_ignores_out_of_range_token_ids(self):
        logits = torch.tensor([5.0, 1.0, 1.0, 1.0])
        out = apply_repetition_penalty(logits, [999], presence_penalty=2.0)
        assert torch.equal(out, logits)


class TestSeedReproducibility:
    """Seed parameter produces reproducible sampling."""

    def test_same_seed_same_output(self):
        logits = torch.randn(100)
        a = sample_token(logits, temperature=1.0, seed=42)
        b = sample_token(logits, temperature=1.0, seed=42)
        assert a == b

    def test_different_seeds_likely_differ(self):
        logits = torch.randn(100)
        a = sample_token(logits, temperature=1.0, seed=42)
        b = sample_token(logits, temperature=1.0, seed=43)
        assert a != b

    def test_no_seed_uses_global_rng(self):
        """Without seed, sample_token is influenced by the global RNG state."""
        torch.manual_seed(7)
        logits = torch.randn(100)
        a = sample_token(logits, temperature=1.0)
        torch.manual_seed(7)
        logits2 = torch.randn(100)
        assert torch.equal(logits, logits2)
        b = sample_token(logits2, temperature=1.0)
        assert a == b

    def test_no_seed_consecutive_calls_differ(self):
        """Two consecutive calls without seed differ (RNG advances)."""
        torch.manual_seed(7)
        logits = torch.randn(100)
        a = sample_token(logits, temperature=1.0)
        b = sample_token(logits, temperature=1.0)
        assert a != b

    def test_batched_same_seed_same_output(self):
        """Same seed on two slots of batched_sample produces the same token."""
        logits = torch.softmax(torch.randn(2, 100), dim=-1)
        temps = torch.tensor([1.0, 1.0])
        tops = torch.tensor([0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0])
        seeds = torch.tensor([42, 42], dtype=torch.long)
        tokens = batched_sample(logits, temps, tops, ps, seeds=seeds)
        assert int(tokens[0].item()) == int(tokens[1].item())


class TestLogitBias:
    """OpenAI-style logit_bias: dict mapping token_id -> additive bias."""

    def test_ban_token(self):
        """A large negative bias should effectively ban the token (argmax moves)."""
        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        token = sample_token(logits, temperature=0.0, logit_bias={1: -100.0})
        assert token != 1

    def test_force_token(self):
        """A large positive bias should force the token (argmax shifts to it)."""
        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        token = sample_token(logits, temperature=0.0, logit_bias={0: 100.0})
        assert token == 0

    def test_no_op_when_empty(self):
        """Empty logit_bias dict is a no-op."""
        logits = torch.tensor([1.0, 5.0, 2.0])
        token = sample_token(logits, temperature=0.0, logit_bias={})
        assert token == 1

    def test_no_op_when_none(self):
        """None logit_bias is a no-op."""
        logits = torch.tensor([1.0, 5.0, 2.0])
        token = sample_token(logits, temperature=0.0, logit_bias=None)
        assert token == 1

    def test_ignores_out_of_range_token_ids(self):
        """Token IDs outside the vocab are silently skipped."""
        logits = torch.tensor([1.0, 5.0, 2.0])
        token = sample_token(logits, temperature=0.0, logit_bias={999: -100.0})
        assert token == 1

    def test_batched_per_slot_logit_bias(self):
        """Per-slot logit_bias only affects that slot's logits."""
        logits = torch.tensor([[1.0, 5.0, 2.0], [1.0, 5.0, 2.0]])
        temps = torch.tensor([0.0, 0.0])
        tops = torch.tensor([0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0])
        tokens = batched_sample(
            logits,
            temps,
            tops,
            ps,
            logit_biases_per_slot=[{1: -100.0}, None],
        )
        assert int(tokens[0].item()) != 1
        assert int(tokens[1].item()) == 1


class TestLogprobs:
    """sample_token_with_logprobs returns top-k log probabilities per token."""

    def test_returns_top_k_logprobs(self):
        """top_logprobs_k=3 returns 3 (token_id, logprob) tuples."""
        from xavier_lite.engine.sampling import sample_token_with_logprobs

        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        token, top_logprobs = sample_token_with_logprobs(logits, temperature=0.0, top_logprobs_k=3)
        assert len(top_logprobs) == 3
        for tid, logprob in top_logprobs:
            assert isinstance(tid, int)
            assert isinstance(logprob, float)

    def test_logprobs_sorted_descending(self):
        """Top-k logprobs are sorted by logprob (highest first)."""
        from xavier_lite.engine.sampling import sample_token_with_logprobs

        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        _, top_logprobs = sample_token_with_logprobs(logits, temperature=0.0, top_logprobs_k=3)
        logprobs = [lp for _, lp in top_logprobs]
        assert logprobs == sorted(logprobs, reverse=True)

    def test_greedy_token_matches_top_logprob(self):
        """With temp=0, the greedy token should be the one with logprob closest to 0."""
        from xavier_lite.engine.sampling import sample_token_with_logprobs

        logits = torch.tensor([1.0, 5.0, 2.0, 3.0])
        token, top_logprobs = sample_token_with_logprobs(logits, temperature=0.0, top_logprobs_k=4)
        assert token == 1
        assert top_logprobs[0][0] == 1

    def test_top_logprobs_k_zero_returns_empty(self):
        """top_logprobs_k=0 returns an empty list (no logprobs)."""
        from xavier_lite.engine.sampling import sample_token_with_logprobs

        logits = torch.tensor([1.0, 5.0, 2.0])
        _, top_logprobs = sample_token_with_logprobs(logits, temperature=0.0, top_logprobs_k=0)
        assert top_logprobs == []

    def test_batched_sample_with_logprobs(self):
        """batched_sample_with_logprobs returns (tokens, top_logprobs_per_slot)."""
        from xavier_lite.engine.sampling import batched_sample_with_logprobs

        logits = torch.softmax(torch.tensor([[1.0, 5.0, 2.0], [1.0, 5.0, 2.0]]), dim=-1)
        temps = torch.tensor([0.0, 0.0])
        tops = torch.tensor([0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0])
        top_logprobs_ks = torch.tensor([2, 2], dtype=torch.long)
        tokens, top_logprobs_per_slot = batched_sample_with_logprobs(
            logits, temps, tops, ps, top_logprobs_ks=top_logprobs_ks
        )
        assert tokens.shape == (2,)
        assert len(top_logprobs_per_slot) == 2
        for per_slot in top_logprobs_per_slot:
            assert len(per_slot) == 2

    def test_batched_sample_with_logprobs_disabled(self):
        """top_logprobs_ks=None (or all zeros) returns empty per-slot lists."""
        from xavier_lite.engine.sampling import batched_sample_with_logprobs

        logits = torch.softmax(torch.tensor([[1.0, 5.0, 2.0], [1.0, 5.0, 2.0]]), dim=-1)
        temps = torch.tensor([0.0, 0.0])
        tops = torch.tensor([0, 0], dtype=torch.long)
        ps = torch.tensor([1.0, 1.0])
        tokens, top_logprobs_per_slot = batched_sample_with_logprobs(logits, temps, tops, ps)
        assert all(per_slot == [] for per_slot in top_logprobs_per_slot)


if __name__ == "__main__":
    sys.exit(pytest.main([__file__, "-v", "-W", "ignore"]))
