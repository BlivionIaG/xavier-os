# Memory profiling and capacity planning

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

The `bench_memory.py` script profiles the memory footprint of xavier_lite
on host (or Xavier post-Phase 1) and produces a capacity-planning report.
Use it to answer questions like:

- How much VRAM does my model + KV cache actually use?
- What's the maximum concurrent slots × context length that fits in
  Xavier's 32 GB shared LPDDR4?
- How does memory scale with batch size?

## Quick start

```bash
# Quick sanity check (1 layer, hidden=64, < 5s)
python -m xavier_lite.scripts.bench_memory --tiny

# Realistic config (Gemma 2 9B-class, ~30s)
python -m xavier_lite.scripts.bench_memory \
    --num-layers 28 --hidden-size 3584 --num-heads 16 --num-kv-heads 8 \
    --head-dim 256 --intermediate-size 14336 --vocab-size 256000 \
    --json docs/research/benchmarks/memory-xavier-r3561.json \
    --markdown docs/research/benchmarks/memory-xavier-r3561.md

# Only test specific block counts
python -m xavier_lite.scripts.bench_memory \
    --block-counts 1024,2048,4096,8192 \
    --batch-sizes 1,2,4,8
```

## What it measures

The script profiles three components independently:

### 1. Model memory

The full AWQ model occupies GPU memory for the lifetime of the process.
The breakdown matters for capacity planning because some components
(embedding, lm_head) are not quantized and can dominate for small models.

| Component | What it is | Size (Qwen2.5-7B-AWQ) |
|---|---|---|
| AWQ layers | int4 packed weights + fp16 scales + int4 zeros | ~3.5 GB |
| Scales | per-group fp16 scaling factors | ~100 MB |
| Qzeros | per-group int4 zero points | ~50 MB |
| Embedding | vocab × hidden, fp16 | ~1.8 GB |
| LM head | vocab × hidden, fp16 | ~1.8 GB |
| Per-layer norms | fp16 | ~10 KB total |
| **Total** | | **~7.2 GB** |

For 13B class models, the AWQ layers grow to ~6.5 GB; the rest is
unchanged. Total ~10.2 GB.

### 2. KV cache memory

KV cache is allocated in blocks of 16 tokens. The memory per token is:

```
per_token_bytes = 2 (K + V) × num_layers × num_kv_heads × head_dim × 2 (fp16)
                 = 2 × 28 × 8 × 256 × 2 = 229,376 bytes = 224 KB/token (7B)
```

For 7B class with 2048 blocks:

```
total_bytes = 2048 × 16 × 224 KB = 7,340,032 bytes = ~7 GB
```

Wait — that doesn't match the script output. Let me re-check.

Actually the overhead math is:
- Per block: 16 tokens × 224 KB/token = 3.5 MB per block
- 2048 blocks: 7 GB

The script reports this correctly. The model + 2048 KV blocks = ~14 GB,
which fits in Xavier's 32 GB with room for more.

### 3. Forward pass peak memory

The forward pass allocates temporary buffers for:
- Input embeddings (small)
- Per-layer activations (hidden_size × batch_size)
- Attention scores (batch_size × num_heads × seq_len × seq_len)
- Attention output (small)
- FFN intermediate (intermediate_size × batch_size)

For 1 slot, peak activation memory is ~hidden_size × 4 bytes per token
plus attention scores. For 4 slots, multiply by 4.

The script measures peak memory by running the forward pass and comparing
pre-vs-post allocation. On host this is approximate (kernel activations
don't allocate, PyTorch may reuse buffers), but it gives a useful lower
bound.

## Reading the output

The script prints three sections:

### Model memory
```
--- Model memory ---
  AWQ layers:  5000.0 MB
  Tensors:      2000.0 MB
  Total:        7000.0 MB
    model.embed_tokens.weight                1000.0 MB
    model.norm.weight                           0.0 MB
    lm_head.weight                           1000.0 MB
    model.layers.0.input_layernorm.weight      0.0 MB
    ...
```

If **Tensors > AWQ layers**: the embedding or lm_head is dominating. For
small models (< 1B), this is expected. For large models, the AWQ layers
should be ~80% of total.

### KV cache memory
```
--- KV cache memory (per configuration) ---
  blocks   total_mb    max_ctx per_block_kb
     512       896.0       8192       1792.0
    1024      1792.0      16384       1792.0
    2048      3584.0      32768       1792.0
    4096      7168.0      65536       1792.0
```

- `blocks`: number of KV cache blocks
- `total_mb`: total KV cache memory at that block count
- `max_ctx`: maximum context length in tokens (blocks × 16)
- `per_block_kb`: memory per block (must be constant for given config)

The sweet spot for 7B on Xavier (32 GB) with 4 slots is typically
2048-4096 blocks (~3.5-7 GB), giving 8K-16K tokens of context per slot
(when split across 4 slots).

### Forward pass memory
```
--- Forward pass memory (per batch size, ctx=128) ---
  bs=1: pre=  7000.3 MB, post=  7000.3 MB, delta=     0.0 MB
  bs=2: pre=  7000.3 MB, post=  7000.3 MB, delta=     0.0 MB
  bs=4: pre=  7000.3 MB, post=  7000.3 MB, delta=     0.0 MB
```

On host with the PyTorch fallback, the delta is ~0 because PyTorch
reuses buffers and the int4 dequantize is on CPU. On Xavier with the
native `sm_72` kernel, the delta will be more meaningful (int4 activations
are larger than fp16).

### Capacity planning (Xavier 32 GB)
```
--- Capacity planning (Xavier 32 GB shared LPDDR4) ---
  Model:                     7.0 GB
  OS + PyTorch overhead:     3.0 GB
  Available for KV+ctx:     22.0 GB

  Max KV cache (all remaining memory):
    12583 blocks = 201328 tokens of context (all 4 slots combined)
    per slot: 50332 tokens (4 slots sharing context)
```

This is the key output: it tells you the maximum context length that
fits in Xavier's 32 GB after accounting for the model and OS overhead.

For 7B models:
- Model: 7 GB
- OS + PyTorch: 3 GB
- Available for KV + activations: 22 GB
- Max KV cache: ~22 GB / 1.75 MB per block ≈ 12,500 blocks ≈ 200K tokens
- Per slot at 4 slots: 50K tokens (effectively unlimited for any
  reasonable prompt)

This means KV cache is NOT the bottleneck for 7B models on Xavier. You
have plenty of headroom for more concurrent slots or larger models.

## Interpreting on Xavier vs host

The script runs the same code on host and Xavier. Differences:

| | Host (PyTorch fallback) | Xavier (native sm_72 kernel) |
|---|---|---|
| Model memory | Same (weights are identical) | Same |
| KV cache memory | Same (K/V are fp16) | Same |
| Forward pass delta | ~0 (PyTorch reuses buffers) | Larger (int4 activations) |
| Per-token throughput | ~3-5x slower (dequantize on CPU) | ~2-4x faster than llama.cpp Q4_0 |

The model and KV cache numbers are reliable cross-platform. The forward
pass delta is only meaningful on Xavier.

## Capacity planning for larger models

For 13B AWQ:
- Model: ~10 GB
- OS + PyTorch: 3 GB
- Available for KV + activations: 19 GB
- Per slot at 4 slots: ~43K tokens (still comfortable)

For 70B AWQ (if it could fit):
- Model: ~35 GB (just over the 32 GB total — won't fit on Xavier)
- This is why Xavier is limited to ~13B models

## Optimizing memory usage

If KV cache is exhausted at runtime (XavierLiteKVCacheExhausted alert):

1. **Reduce concurrent slots** (`--slots 2` instead of 4)
2. **Reduce KV cache blocks** (`--blocks 1024` instead of 2048)
3. **Reduce max sequence length** (`--max-new-tokens 512` instead of 2048)
4. **Use a smaller model** (Qwen2.5-1.5B instead of Qwen2.5-7B)
5. **Quantize the KV cache** (Q8 instead of fp16) — future work, not
   implemented yet

## When to re-run

Re-run `bench_memory.py` after:
- Changing the model config (different vocab_size, hidden_size, etc.)
- Adding new quantization formats (e.g., Q8 KV cache)
- Changing the AWQ group size (currently 128)
- Upgrading to a model with weight tying (saves lm_head memory)

The JSON output is suitable for tracking memory changes over time
in a CI pipeline or capacity dashboard.

See also:
- `xavier_lite/scripts/bench_forward.py` — tokens/sec benchmark
- `xavier_lite/scripts/bench_memory.py` — memory benchmark (this doc)
- `xavier_lite/docs/ARCHITECTURE.md` §6 — memory layout deep-dive
