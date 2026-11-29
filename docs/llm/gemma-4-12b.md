# Gemma 4 12B (QAT Q4_0 GGUF) — model card

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

> Default model for the Jetson AGX Xavier reproducible LLM stack.
> Pinned in `ansible/inventory/group_vars/all.yml` as
> `llm_default_hf_repo` / `llm_default_gguf` / `llm_default_mmproj`.

## Source

- **HuggingFace repo:** `google/gemma-4-12B-it-qat-q4_0-gguf`
- **Instruction-tuned (it), Quantization-Aware Training (QAT), 4-bit (Q4_0)**
- Verified 2026-08-05 via `huggingface.co/api/models/google/gemma-4-12B-it-qat-q4_0-gguf`

## Files

| File | Size | Purpose |
|---|---|---|
| `gemma-4-12b-it-qat-q4_0.gguf` | **6.97 GB** | Main model weights (Q4_0, QAT-trained) |
| `mmproj-gemma-4-12b-it-qat-q4_0.gguf` | **175 MB** | Multimodal projector (image → text embedding) |

Both files are downloaded by `scripts/llm/setup_default_model.sh` into
`/mnt/llm-models/` on the Jetson. Once cached, subsequent `./run_llama_cpp.sh`
and `./bench.sh` invocations skip the download.

## Why QAT Q4_0 and not Q4_K_M

Google ships the QAT-trained variants, not generic post-training Q4_K_M.
Quantization-Aware Training means the model weights were fine-tuned with
fake-quantization in the forward pass, so the 4-bit version retains
near-FP16 quality. Plain Q4_K_M of the same model would be ~7.5 GB with
worse perplexity. The trade-off: Q4_0 uses a simpler 4-bit format (32-element
groups) than Q4_K_M (mixed-precision per-group), so it's slightly less
flexible on outlier weights but fine for a 12B model.

## Memory budget on the AGX Xavier (32 GB shared CPU+GPU)

| Component | Size | Notes |
|---|---|---|
| OS + system | ~3 GB | Ubuntu 20.04 + Docker + running processes |
| Model weights (Q4_0) | ~7.0 GB | Loaded once, resident in RAM |
| Multimodal projector (if used) | ~175 MB | Only when `--mmproj` is passed |
| KV cache (ctx=4096, bs=1) | ~1.5 GB | Linear in ctx length |
| Inference scratch / headroom | ~20 GB | Plenty of room; could push ctx to 8K+ |

At `MODE_15W` (baseline, user-requested): expect **~3-5 tok/s** generation,
**~20-30 tok/s** prompt-eval. At `MAXN` (30W): roughly **2x** those numbers.

For the reasoning behind these defaults and per-flag tuning, see
[`docs/research/llm-params-xavier.md`](../research/llm-params-xavier.md).

## Usage

```bash
# One-time download (~7.2 GB total, idempotent)
./scripts/llm/setup_default_model.sh

# Text-only inference (uses the optimized sm_72 defaults from group_vars)
./scripts/llm/run_llama_cpp.sh --prompt "Explain sm_72 vs sm_89 in 2 sentences."

# Benchmark (prompt-eval + generation tok/s, 5 reps)
./scripts/llm/bench.sh
```

## Multimodal — NOT recommended on Xavier at 15W

Image chat on AGX Xavier at MODE_15W is **unusable for interactive UX**:

| Config | Generation tok/s | Image encode | UX verdict |
|---|---|---|---|
| 12B + mmproj, 15W | ~2–4 | **5–15 s/frame** | Unusable |
| 12B + mmproj, 30W MAXN | ~4–7 | **3–8 s/frame** | Barely tolerable |
| 12B text-only, 15W | ~3–5 | n/a | Functional but slow |

**Why:** Flash Attention is unavailable for the vision projector on
Volta (the `f32` ops fall back to CPU), and Gemma 4 12B has a
[known vision bug](https://github.com/ggml-org/llama.cpp/issues/24146)
(token-budget miscount + F16 overflow → NaN on high-contrast patches).

**For interactive image chat on Xavier:** use **E4B** or **Gemma 3 4B**
instead. They fit the same memory budget and run multimodal at ~8–12
tok/s with ~3–5 s/frame encode.

**If you still want 12B multimodal:**

```bash
# 1. Switch to MAXN (30W) — at 15W the encode latency is too painful
ssh <USER>@<BOARD_IP> 'sudo nvpmodel -m 0 && sudo jetson_clocks'

# 2. Pre-resize images to 448x448 BEFORE passing to --image
python3 -c "from PIL import Image; \
  img = Image.open('in.jpg'); \
  img.thumbnail((448, 448)); \
  img.save('in_448.jpg')"

# 3. Run with the image
./scripts/llm/run_llama_cpp.sh \
  --image in_448.jpg \
  --prompt "What's in this image?"
```

## Server mode

```bash
./scripts/llm/run_llama_cpp.sh --server --port 8080
# Then: curl http://<BOARD_IP>:8080/v1/chat/completions \
#   -H 'Content-Type: application/json' \
#   -d '{"messages":[{"role":"user","content":"hi"}]}'
```

The `llama-server` binary in the container speaks the OpenAI-compatible
`/v1/chat/completions` and `/v1/completions` endpoints, so any OpenAI client
works by pointing at `http://<BOARD_IP>:8080/v1`. `--cont-batching`
and `--cache-prompt` are enabled by default for prompt-prefix caching.

## License

Gemma 4 is released under the [Gemma Terms of Use](https://ai.google.dev/gemma/terms).
The QAT Q4_0 GGUF is a derivative under those same terms — research and
commercial use permitted with the standard Gemma restrictions (no harm,
attribution, etc.).
