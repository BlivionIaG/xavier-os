#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Forward-pass performance benchmark for xavier_lite.

Measures tokens/sec and latency for the batched_forward path with
different concurrent slot counts. Run on host to establish a baseline
for comparison against the Xavier build (after Phase 1 re-flash +
Phase 2.1 kernel build).

Usage:
    python -m xavier_lite.scripts.bench_forward \\
        --num-layers 28 \\
        --hidden-size 3584 \\
        --num-heads 16 \\
        --num-kv-heads 8 \\
        --head-dim 256 \\
        --intermediate-size 14336 \\
        --vocab-size 256000 \\
        --slots 1,2,4 \\
        --tokens-per-slot 50 \\
        --warmup 3 \\
        --runs 5

Defaults reproduce a Gemma 2 9B-class config. Use --tiny for a
fast sanity check (1 layer, hidden=64, runs in <1 s per slot count).

Output is a markdown table suitable for pasting into docs/ or a PR
description. End-of-run summary is also written to stdout as plain
text for CI parsing.

NOTE: On host, the AWQ linear projections go through the PyTorch
dequantize+matmul fallback (slow). On Xavier with `HAS_KERNELS=True` they go
through the native sm_72 AWQ GEMM kernel (~10-19x faster). So the
host numbers here are a LOWER BOUND, not a prediction of Xavier
performance.
"""

import argparse
import json
import statistics
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent.parent))

import torch

from xavier_lite.config import ModelConfig
from xavier_lite.model.awq_loader import AWQLayer, AWQModel
from xavier_lite.engine.paged_kv_cache import PagedKVCache
from xavier_lite.engine.scheduler import Slot, SlotState, GenerationRequest
from xavier_lite.engine.forward import batched_forward


def _make_awq_layer(out_features: int, in_features: int, num_groups: int = 8):
    assert in_features % 8 == 0
    return AWQLayer(
        qweight=torch.randint(0, 16, (out_features, in_features // 8), dtype=torch.int32),
        scales=torch.ones(out_features, max(1, in_features // 128), dtype=torch.float16),
        qzeros=torch.zeros(out_features, max(1, (in_features // 128) // 8), dtype=torch.int32),
    )


def make_bench_model(config: ModelConfig) -> AWQModel:
    """Build an AWQModel on CPU with random weights sized per config.

    The weights are random — we're measuring forward-pass throughput,
    not model quality. Use --seed for reproducibility.
    """
    h = config.hidden_size
    nh = config.num_heads
    nkv = config.num_kv_heads
    hd = config.head_dim
    inter = config.intermediate_size
    vocab = config.vocab_size
    nl = config.num_layers
    g = max(1, h // 128)

    entries = {
        "model.embed_tokens.weight": torch.randn(vocab, h, dtype=torch.float16),
        "model.norm.weight": torch.ones(h, dtype=torch.float16),
        "lm_head.weight": torch.randn(vocab, h, dtype=torch.float16),
    }
    for i in range(nl):
        p = f"model.layers.{i}"
        entries[f"{p}.input_layernorm.weight"] = torch.ones(h, dtype=torch.float16)
        entries[f"{p}.post_attention_layernorm.weight"] = torch.ones(h, dtype=torch.float16)
        entries[f"{p}.self_attn.q_proj"] = _make_awq_layer(nh * hd, h, g)
        entries[f"{p}.self_attn.k_proj"] = _make_awq_layer(nkv * hd, h, g)
        entries[f"{p}.self_attn.v_proj"] = _make_awq_layer(nkv * hd, h, g)
        entries[f"{p}.self_attn.o_proj"] = _make_awq_layer(h, nh * hd, g)
        entries[f"{p}.mlp.gate_proj"] = _make_awq_layer(inter, h, g)
        entries[f"{p}.mlp.up_proj"] = _make_awq_layer(inter, h, g)
        entries[f"{p}.mlp.down_proj"] = _make_awq_layer(h, inter, g)
    return AWQModel(config, entries)


def bench_one_config(model, kv_cache, num_slots, tokens_per_slot, warmup, runs, seed):
    """Run batched_forward num_runs times; return per-slot tokens/sec stats."""
    torch.manual_seed(seed)
    timings = []

    for run_idx in range(warmup + runs):
        for slot_id in range(num_slots):
            kv_cache.allocate_slot(slot_id)
        slots = [
            Slot(slot_id=i, state=SlotState.DECODE, seq_pos=tokens_per_slot - 1)
            for i in range(num_slots)
        ]
        for s in slots:
            s.request = GenerationRequest(
                request_id=f"bench-{s.slot_id}",
                prompt_tokens=list(range(tokens_per_slot)),
                max_new_tokens=tokens_per_slot,
            )
        input_ids = torch.tensor([s.request.prompt_tokens[-1] for s in slots], dtype=torch.long)
        positions = torch.tensor([s.seq_pos for s in slots], dtype=torch.long)

        t0 = time.perf_counter()
        logits = batched_forward(model, input_ids, positions, slots, kv_cache)
        if torch.cuda.is_available():
            torch.cuda.synchronize()
        elapsed_s = time.perf_counter() - t0

        if run_idx >= warmup:
            timings.append(elapsed_s)

        for slot_id in range(num_slots):
            kv_cache.free_slot(slot_id)

    mean_s = statistics.mean(timings)
    std_s = statistics.stdev(timings) if len(timings) > 1 else 0.0
    total_tokens = num_slots * tokens_per_slot
    tokens_per_sec = total_tokens / mean_s
    return {
        "num_slots": num_slots,
        "tokens_per_slot": tokens_per_slot,
        "total_tokens": total_tokens,
        "mean_s": mean_s,
        "std_s": std_s,
        "tokens_per_sec": tokens_per_sec,
        "tokens_per_sec_per_slot": tokens_per_sec / num_slots,
        "ms_per_token": (mean_s / total_tokens) * 1000.0,
        "logits_shape": list(logits.shape),
    }


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--num-layers", type=int, default=28)
    parser.add_argument("--hidden-size", type=int, default=3584)
    parser.add_argument("--num-heads", type=int, default=16)
    parser.add_argument("--num-kv-heads", type=int, default=8)
    parser.add_argument("--head-dim", type=int, default=256)
    parser.add_argument("--intermediate-size", type=int, default=14336)
    parser.add_argument("--vocab-size", type=int, default=256000)
    parser.add_argument("--max-seq-len", type=int, default=4096)
    parser.add_argument(
        "--slots",
        type=str,
        default="1,2,4",
        help="Comma-separated slot counts to test (default: 1,2,4)",
    )
    parser.add_argument("--tokens-per-slot", type=int, default=50)
    parser.add_argument("--warmup", type=int, default=3)
    parser.add_argument("--runs", type=int, default=5)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument(
        "--tiny",
        action="store_true",
        help="Use a tiny config (1 layer, hidden=64) for quick sanity check",
    )
    parser.add_argument(
        "--json",
        type=str,
        default=None,
        help="Write results to this JSON file (in addition to stdout)",
    )
    args = parser.parse_args()

    if args.tiny:
        args.num_layers = 1
        args.hidden_size = 64
        args.num_heads = 4
        args.num_kv_heads = 2
        args.head_dim = 16
        args.intermediate_size = 128
        args.vocab_size = 1024
        args.max_seq_len = 128
        args.tokens_per_slot = min(args.tokens_per_slot, 16)

    config = ModelConfig(
        num_layers=args.num_layers,
        hidden_size=args.hidden_size,
        num_heads=args.num_heads,
        num_kv_heads=args.num_kv_heads,
        head_dim=args.head_dim,
        intermediate_size=args.intermediate_size,
        vocab_size=args.vocab_size,
        max_seq_len=args.max_seq_len,
    )
    slot_counts = [int(s) for s in args.slots.split(",") if s.strip()]

    print(
        f"Building model: {args.num_layers}L x {args.hidden_size}H x "
        f"{args.num_heads}Q/{args.num_kv_heads}KV x {args.head_dim}D, "
        f"inter={args.intermediate_size}, vocab={args.vocab_size}"
    )
    t0 = time.perf_counter()
    model = make_bench_model(config)
    print(
        f"  model build: {time.perf_counter() - t0:.2f}s, "
        f"~{model.memory_mb():.1f} MB (random int4 weights on CPU)"
    )

    results = []
    print(
        f"\nBenchmarking forward pass: {args.warmup} warmup + {args.runs} timed runs, "
        f"{args.tokens_per_slot} tokens/slot"
    )
    print(
        f"{'slots':>6} {'total_tok':>9} {'mean_s':>8} {'std_s':>7} "
        f"{'tok/s':>8} {'tok/s/slot':>10} {'ms/tok':>8}"
    )
    for n_slots in slot_counts:
        kv_cache = PagedKVCache(
            num_layers=config.num_layers,
            num_kv_heads=config.num_kv_heads,
            head_dim=config.head_dim,
            num_blocks=2048,
            block_size=16,
            device="cpu",
        )
        result = bench_one_config(
            model,
            kv_cache,
            n_slots,
            args.tokens_per_slot,
            args.warmup,
            args.runs,
            args.seed,
        )
        results.append(result)
        print(
            f"{result['num_slots']:>6} {result['total_tokens']:>9} "
            f"{result['mean_s']:>8.3f} {result['std_s']:>7.3f} "
            f"{result['tokens_per_sec']:>8.2f} {result['tokens_per_sec_per_slot']:>10.2f} "
            f"{result['ms_per_token']:>8.2f}"
        )

    print(f"\nLogits shape at end: {results[-1]['logits_shape']}")
    print(f"Device: {'cuda' if torch.cuda.is_available() else 'cpu'}")
    if not torch.cuda.is_available():
        print("WARNING: running on CPU with PyTorch fallback (dequantize+matmul).")
        print("         On Xavier with native sm_72 AWQ kernel, expect ~10-19x speedup.")
    if args.json:
        Path(args.json).write_text(
            json.dumps(
                {
                    "config": {
                        "num_layers": config.num_layers,
                        "hidden_size": config.hidden_size,
                        "num_heads": config.num_heads,
                        "num_kv_heads": config.num_kv_heads,
                        "head_dim": config.head_dim,
                        "intermediate_size": config.intermediate_size,
                        "vocab_size": config.vocab_size,
                    },
                    "device": "cuda" if torch.cuda.is_available() else "cpu",
                    "warmup": args.warmup,
                    "runs": args.runs,
                    "tokens_per_slot": args.tokens_per_slot,
                    "results": results,
                },
                indent=2,
            )
        )
        print(f"Results written to {args.json}")

    return 0


if __name__ == "__main__":
    sys.exit(main())
