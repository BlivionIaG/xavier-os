#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Memory profiling for xavier_lite capacity planning.

Measures the memory footprint of the 3 major components:
  1. Model (AWQ layers + embedding + norms + lm_head)
  2. KV cache (paged, block_size=16, at varying block counts)
  3. Forward pass (peak memory at varying batch sizes)

Run on Xavier (post-Phase 1) to get real numbers, or on host
to get a lower-bound estimate (PyTorch fallback is ~10x smaller than
the kernel path for activations, but AWQ weights are the same size).

Usage:
    python -m xavier_lite.scripts.bench_memory \
        --num-layers 28 --hidden-size 3584 --num-heads 16 --num-kv-heads 8 \
        --head-dim 256 --intermediate-size 14336 --vocab-size 256000 \
        --block-counts 512,1024,2048,4096 \
        --batch-sizes 1,2,4 \
        --json docs/research/benchmarks/memory-xavier-r3561.json

Defaults reproduce a Gemma 2 9B-class config.

Output:
- Console: per-component memory, peak forward pass, capacity table
- JSON: full results for later analysis
- Markdown summary (if --markdown PATH given)

The capacity table is the key deliverable: it tells you the maximum
concurrent slots × context length that fits within Xavier's 32 GB
shared LPDDR4 (after subtracting ~2 GB for the OS, driver, and PyTorch).
"""

import argparse
import json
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


def _awq_layer(out_features: int, in_features: int, num_groups: int = 8):
    assert in_features % 8 == 0
    return AWQLayer(
        qweight=torch.randint(0, 16, (out_features, in_features // 8), dtype=torch.int32),
        scales=torch.ones(out_features, max(1, in_features // 128), dtype=torch.float16),
        qzeros=torch.zeros(out_features, max(1, (in_features // 128) // 8), dtype=torch.int32),
    )


def build_model(config: ModelConfig) -> AWQModel:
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
        entries[f"{p}.self_attn.q_proj"] = _awq_layer(nh * hd, h, g)
        entries[f"{p}.self_attn.k_proj"] = _awq_layer(nkv * hd, h, g)
        entries[f"{p}.self_attn.v_proj"] = _awq_layer(nkv * hd, h, g)
        entries[f"{p}.self_attn.o_proj"] = _awq_layer(h, nh * hd, g)
        entries[f"{p}.mlp.gate_proj"] = _awq_layer(inter, h, g)
        entries[f"{p}.mlp.up_proj"] = _awq_layer(inter, h, g)
        entries[f"{p}.mlp.down_proj"] = _awq_layer(h, inter, g)
    return AWQModel(config, entries)


def profile_model(model: AWQModel) -> dict:
    """Break down model memory by component."""
    awq_bytes = 0
    for entry in model.layers.values():
        if isinstance(entry, AWQLayer):
            awq_bytes += entry.qweight.numel() * entry.qweight.element_size()
            awq_bytes += entry.scales.numel() * entry.scales.element_size()
            awq_bytes += entry.qzeros.numel() * entry.qzeros.element_size()
            if entry.bias is not None:
                awq_bytes += entry.bias.numel() * entry.bias.element_size()
    tensor_bytes = 0
    tensor_breakdown = {}
    for name, entry in model.layers.items():
        if not isinstance(entry, AWQLayer):
            b = entry.numel() * entry.element_size()
            tensor_bytes += b
            tensor_breakdown[name] = b
    return {
        "total_mb": (awq_bytes + tensor_bytes) / (1024 * 1024),
        "awq_layers_mb": awq_bytes / (1024 * 1024),
        "tensors_mb": tensor_bytes / (1024 * 1024),
        "tensors_breakdown": {k: v / (1024 * 1024) for k, v in tensor_breakdown.items()},
    }


def profile_kv_cache(config: ModelConfig, block_counts: list) -> list:
    """Memory per KV cache size (one PagedKVCache per block count)."""
    results = []
    for n_blocks in block_counts:
        # Memory per token (K + V, fp16)
        per_token_bytes = 2 * config.num_layers * config.num_kv_heads * config.head_dim * 2
        per_block_bytes = per_token_bytes * 16
        total_mb = (n_blocks * per_block_bytes) / (1024 * 1024)
        # Max context length (tokens) at this block count
        max_ctx_tokens = n_blocks * 16
        results.append(
            {
                "num_blocks": n_blocks,
                "total_mb": total_mb,
                "max_ctx_tokens": max_ctx_tokens,
                "per_block_kb": per_block_bytes / 1024,
                "per_token_bytes": per_token_bytes,
            }
        )
    return results


def measure_peak_memory(model, kv_cache, batch_size: int, tokens: int) -> dict:
    """Estimate peak memory for a forward pass with batch_size slots, each with `tokens` ctx."""
    # Warmup allocation
    for slot_id in range(batch_size):
        kv_cache.allocate_slot(slot_id)
    slots = [
        Slot(
            slot_id=i,
            state=SlotState.DECODE,
            seq_pos=tokens - 1,
        )
        for i in range(batch_size)
    ]
    for s in slots:
        s.request = GenerationRequest(
            request_id=f"bench-{s.slot_id}",
            prompt_tokens=list(range(tokens)),
            max_new_tokens=tokens,
        )
    input_ids = torch.tensor([s.request.prompt_tokens[-1] for s in slots], dtype=torch.long)
    positions = torch.tensor([s.seq_pos for s in slots], dtype=torch.long)

    pre_mb = model.memory_mb() + kv_cache.memory_mb()
    batched_forward(model, input_ids, positions, slots, kv_cache)
    post_mb = model.memory_mb() + kv_cache.memory_mb()

    delta_mb = post_mb - pre_mb
    return {
        "batch_size": batch_size,
        "tokens_per_slot": tokens,
        "pre_forward_mb": pre_mb,
        "post_forward_mb": post_mb,
        "delta_mb": delta_mb,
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
    parser.add_argument("--block-counts", type=str, default="512,1024,2048,4096")
    parser.add_argument("--batch-sizes", type=str, default="1,2,4")
    parser.add_argument("--json", type=str, default=None)
    parser.add_argument("--markdown", type=str, default=None)
    parser.add_argument(
        "--tiny",
        action="store_true",
        help="Use a tiny config (1 layer, hidden=64) for quick sanity check",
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
        args.block_counts = "16,32"
        args.batch_sizes = "1,2"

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
    block_counts = [int(b) for b in args.block_counts.split(",") if b.strip()]
    batch_sizes = [int(b) for b in args.batch_sizes.split(",") if b.strip()]

    print(
        f"=== Memory profile: {args.num_layers}L x {args.hidden_size}H x "
        f"{args.num_heads}Q/{args.num_kv_heads}KV x {args.head_dim}D, "
        f"inter={args.intermediate_size}, vocab={args.vocab_size} ===\n"
    )

    # 1. Model
    print("Building model...")
    t0 = time.perf_counter()
    model = build_model(config)
    print(f"  model build: {time.perf_counter() - t0:.2f}s")
    model_profile = profile_model(model)
    print("\n--- Model memory ---")
    print(f"  AWQ layers:  {model_profile['awq_layers_mb']:>8.1f} MB")
    print(f"  Tensors:      {model_profile['tensors_mb']:>8.1f} MB")
    print(f"  Total:        {model_profile['total_mb']:>8.1f} MB")
    for name, mb in model_profile["tensors_breakdown"].items():
        print(f"    {name:50s} {mb:>8.1f} MB")

    # 2. KV cache
    print("\n--- KV cache memory (per configuration) ---")
    kv_results = profile_kv_cache(config, block_counts)
    print(f"  {'blocks':>8} {'total_mb':>10} {'max_ctx':>10} {'per_block_kb':>12}")
    for r in kv_results:
        print(
            f"  {r['num_blocks']:>8} {r['total_mb']:>10.1f} "
            f"{r['max_ctx_tokens']:>10} {r['per_block_kb']:>12.1f}"
        )

    # 3. Forward pass
    print("\n--- Forward pass memory (per batch size, ctx=128) ---")
    fp_results = []
    for bs in batch_sizes:
        kv = PagedKVCache(
            num_layers=config.num_layers,
            num_kv_heads=config.num_kv_heads,
            head_dim=config.head_dim,
            num_blocks=2048,
            block_size=16,
            device="cpu",
        )
        fp = measure_peak_memory(model, kv, bs, tokens=128)
        fp_results.append(fp)
        print(
            f"  bs={bs}: pre={fp['pre_forward_mb']:>8.1f} MB, "
            f"post={fp['post_forward_mb']:>8.1f} MB, "
            f"delta={fp['delta_mb']:>8.1f} MB"
        )

    # 4. Capacity planning (Xavier: 32 GB shared LPDDR4)
    XAVIER_TOTAL_GB = 32.0
    OS_PYTORCH_OVERHEAD_GB = 3.0  # OS + drivers + PyTorch context
    available_for_inference_gb = XAVIER_TOTAL_GB - OS_PYTORCH_OVERHEAD_GB
    print("\n--- Capacity planning (Xavier 32 GB shared LPDDR4) ---")
    print(f"  Model:                  {model_profile['total_mb'] / 1024:>6.1f} GB")
    print(f"  OS + PyTorch overhead:  {OS_PYTORCH_OVERHEAD_GB:>6.1f} GB")
    print(
        f"  Available for KV+ctx:   "
        f"{available_for_inference_gb - model_profile['total_mb'] / 1024:>6.1f} GB"
    )
    print("\n  Max KV cache (all remaining memory):")
    remaining_mb = (available_for_inference_gb * 1024) - model_profile["total_mb"]
    if kv_results:
        per_block_kb = kv_results[0]["per_block_kb"]
        max_blocks = int(remaining_mb * 1024 / per_block_kb)
        max_ctx = max_blocks * 16
        print(f"    {max_blocks:>6} blocks = {max_ctx:>6} tokens of context (all 4 slots combined)")
        print(f"    per slot: {max_ctx // 4:>6} tokens (4 slots sharing context)")

    results = {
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
        "model_profile": model_profile,
        "kv_cache_results": kv_results,
        "forward_pass_results": fp_results,
        "xavier_total_gb": XAVIER_TOTAL_GB,
    }
    if args.json:
        Path(args.json).parent.mkdir(parents=True, exist_ok=True)
        Path(args.json).write_text(json.dumps(results, indent=2))
        print(f"\nResults written to {args.json}")
    if args.markdown:
        md = _format_markdown(results)
        Path(args.markdown).parent.mkdir(parents=True, exist_ok=True)
        Path(args.markdown).write_text(md)
        print(f"Markdown summary written to {args.markdown}")
    return 0


def _format_markdown(results: dict) -> str:
    cfg = results["config"]
    m = results["model_profile"]
    lines = [
        f"# Memory profile: {cfg['num_layers']}L x {cfg['hidden_size']}H",
        "",
        f"Generated on {results['device']} (PyTorch fallback path)",
        "",
        "## Model memory",
        "",
        f"- AWQ layers: {m['awq_layers_mb']:.1f} MB",
        f"- Tensors:    {m['tensors_mb']:.1f} MB",
        f"- **Total**:   **{m['total_mb']:.1f} MB** ({m['total_mb'] / 1024:.2f} GB)",
        "",
        "Tensors breakdown:",
        "",
    ]
    for name, mb in m["tensors_breakdown"].items():
        lines.append(f"- `{name}`: {mb:.1f} MB")
    lines += ["", "## KV cache memory", ""]
    lines += [
        "| blocks | total (MB) | max ctx (tokens) | per block (KB) |",
        "|---:|---:|---:|---:|",
    ]
    for r in results["kv_cache_results"]:
        lines.append(
            f"| {r['num_blocks']} | {r['total_mb']:.1f} | "
            f"{r['max_ctx_tokens']} | {r['per_block_kb']:.1f} |"
        )
    lines += ["", "## Forward pass memory (ctx=128)", ""]
    lines += ["| batch_size | pre (MB) | post (MB) | delta (MB) |", "|---:|---:|---:|---:|"]
    for fp in results["forward_pass_results"]:
        lines.append(
            f"| {fp['batch_size']} | {fp['pre_forward_mb']:.1f} | "
            f"{fp['post_forward_mb']:.1f} | {fp['delta_mb']:.1f} |"
        )
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    sys.exit(main())
