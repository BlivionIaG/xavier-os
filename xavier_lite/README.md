# xavier_lite

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

PagedAttention-lite W4A16 inference server for **Jetson AGX Xavier**
(sm_72, Volta, 32 GB shared LPDDR4). Built on top of
[1CatAI/1Cat-vLLM](https://github.com/1CatAI/1Cat-vLLM)'s arch-agnostic
Volta kernels (TurboMind SM70 AWQ GEMM + FlashAttention-2 V100).

Targets **2-4× [llama.cpp](https://github.com/ggerganov/llama.cpp) Q4_0
per-user throughput** at 4-slot concurrent batching, with full OpenAI API
compatibility, Prometheus monitoring, and a systemd-deployable production
surface.

> **For the full story**: see [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md)
> (how it works), [`docs/DEPLOY.md`](docs/DEPLOY.md) (how to run it in
> production), and [`docs/MONITORING.md`](docs/MONITORING.md) (how to
> observe it).

---

## Current status (2026-11-28)

| Phase | Goal | Status |
|---|---|---|
| 1 | R36.5.2 GPU stack + CUDA 12.6 on mainline `7.3.6-xavier1-gpu` | **DONE** — DEFAULT boot entry `arch-mainline-L4`, CUDA 12.6 + cuDNN 9.10.2 + open-source NVML active. |
| 2 | Native `sm_72` CUDA kernels + `xavier_lite` W4A16 server | **WORKING (`HAS_KERNELS=True`)** — native `libxavier_lite_kernels.so` (`sm_72` AWQ GEMM + paged GQA FlashAttention) compiled cleanly on Xavier (`19.03x` decode speedup over PyTorch fallback, `0` CMA leak). |

See [`docs/projects/xavier-modern-stack.md`](../../docs/projects/xavier-modern-stack.md)
for the full roadmap and
[`docs/projects/phase2-paged-attention-lite.md`](../../docs/projects/phase2-paged-attention-lite.md)
for the Phase 2 design.

---

## Quick start

### Run the test suite (host, no GPU needed)

```bash
cd <REPO>
pip install -e xavier_lite/
pip install pytest

# 141 tests, ~10 s on a modern CPU
pytest xavier_lite/tests/ -v -W ignore
```

The tests run on host CPU using the **PyTorch fallback path** (dequantize
+ matmul). The same code path runs on Jetson with the 1Cat-VLLM kernel
for ~10× speedup — no code changes needed.

### Run the server (foreground, dev)

```bash
python -m xavier_lite.server.run --model Qwen/Qwen2.5-7B-Instruct-AWQ --port 8000
```

Then:

```bash
curl -fsS http://localhost:8000/health
curl -fsS http://localhost:8000/metrics
curl -fsS -X POST http://localhost:8000/v1/completions \
    -H 'Content-Type: application/json' \
    -d '{"prompt": "Hello, my name is", "max_tokens": 20, "temperature": 0.7}'
```

### Run the server in production (Jetson, after Phase 1 re-flash)

```bash
# One-time: install as a systemd service
sudo cp xavier_lite/deploy/xavier-lite.service /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now xavier-lite

# Operate
sudo systemctl status xavier-lite
sudo journalctl -u xavier-lite -f
bash xavier_lite/deploy/healthcheck.sh
```

See [`docs/DEPLOY.md`](docs/DEPLOY.md) for the full deployment guide
(foreground, systemd, Docker, capacity planning, troubleshooting).

### Run the benchmark (host baseline)

```bash
# Quick sanity check (1 layer, < 1 s)
python -m xavier_lite.scripts.bench_forward --tiny --slots 1,2,4

# Realistic (4-layer, hidden=1024, ~30 s on host CPU)
python -m xavier_lite.scripts.bench_forward \
    --num-layers 4 --hidden-size 1024 --num-heads 8 --num-kv-heads 2 \
    --head-dim 128 --intermediate-size 4096 --vocab-size 32000 \
    --slots 1,2,4 --warmup 1 --runs 3 --tokens-per-slot 8 \
    --json /tmp/bench.json
```

See [`../../docs/research/benchmarks/forward-host-baseline-20260805.md`](../../docs/research/benchmarks/forward-host-baseline-20260805.md)
for the recorded host baseline.

---

## What's included

```
xavier_lite/
├── __init__.py            # Version, public exports
├── config.py              # ModelConfig, EngineConfig, ServerConfig
├── metrics.py             # InferenceMetrics + Prometheus renderer
├── logging_config.py      # Namespaced logger setup
├── tokenizer.py           # HF AutoTokenizer + byte-level fallback
│
├── model/awq_loader.py    # AWQLayer (int4 packed) + AWQModel (mixed AWQ + Tensor)
├── engine/
│   ├── paged_kv_cache.py  # Block-based KV cache, block_size=16
│   ├── scheduler.py       # ContinuousBatchingScheduler (4 slots)
│   ├── sampling.py        # Greedy, top-k, top-p, temperature
│   └── forward.py         # RMSNorm, RoPE, GQA, SDPA, SwiGLU, batched_forward
├── server/
│   ├── app.py             # FastAPI app (lifespan-based startup)
│   └── run.py             # CLI entry point (python -m xavier_lite.server.run)
├── kernels/__init__.py    # AWQ linear + FlashAttention-2 dispatch (HAS_KERNELS)
│
├── scripts/bench_forward.py  # Forward-pass benchmark
│
├── deploy/                # Production deployment artifacts
│   ├── start.sh              # Startup script (env setup + exec)
│   ├── xavier-lite.service   # systemd unit (hardened, journald)
│   ├── healthcheck.sh        # 3-step health probe
│   ├── prometheus-alerts.yml # 10 alert rules
│   └── grafana-dashboard.json # 11-panel dashboard
│
├── docs/                  # Documentation
│   ├── DEPLOY.md          # Deployment guide (3 modes, capacity, troubleshooting)
│   ├── MONITORING.md      # Monitoring guide (Prometheus, Grafana, runbook)
│   └── ARCHITECTURE.md    # Architecture deep-dive (data flow, design, perf)
│
└── tests/                 # 141 tests, 0 skipped
    ├── test_xavier_lite.py    # 20 component tests
    ├── test_tokenizer_logging.py  # 14
    ├── test_sampling.py       # 9
    ├── test_metrics.py        # 12 (incl. live scheduler/KV probes)
    ├── test_forward.py        # 34 (rms_norm, RoPE, GQA, SDPA, batched_forward)
    ├── test_server.py         # 20 HTTP integration (lifespan, chat, CORS, auth)
    ├── test_edge_cases.py     # 20 edge cases (extracted from review)
    └── test_stress.py         # 6 concurrent scheduler load
```

---

## Key insight: arch-agnostic kernels for Volta

The 1Cat-vLLM kernels are **arch-agnostic for Volta** (sm_70 / sm_72):

- `arch.h` dispatch: `Sm70: Arch<700, 750>` includes sm_72 (720)
- `common.h` auto-defines `TURBOMIND_ARCH_SM70` when `__CUDA_ARCH__ >= 700`
- Volta WMMA PTX `mma.sync.aligned.m8n8k4.row.col.f32.f16.f16.f32` works
  identically on both
- **Only build flag change needed**: `-gencode arch=compute_70,code=sm_70`
  → `arch=compute_72,code=sm_72`

This was verified by reading the kernel source
(`1Cat-vLLM/csrc/sm70_turbomind/`, `flash-attention-v100/kernel/`). No
source changes required, no Volta-specific fork. Phase 2.1 build is
flag-only (5 minutes to patch, 30-60 minutes to compile).

See [`../../docs/projects/phase2-paged-attention-lite.md`](../../docs/projects/phase2-paged-attention-lite.md)
for the full design rationale.

---

## How the forward pass works

```
input_ids [batch] → embedding [batch, hidden]
  for each layer:
    x = x + attn(rms_norm(x))        # input layernorm → QKV → RoPE
                                    # → paged attention → O proj
    x = x + ffn(rms_norm(x))         # post-attn layernorm → gate/up
                                    # → silu(gate)*up → down proj
  x = rms_norm(x)                    # final norm
  logits = lm_head(x)                # AWQ linear (or weight-tied embed)
```

Building blocks (all in `engine/forward.py`):
- `rms_norm` — fp32 accumulation, dtype-preserving
- `apply_rope` — non-interleaved pair rotation
- `_expand_kv_for_gqa` — `repeat_interleave` for grouped query attention
- `scaled_dot_product_attention` — host-side SDPA fallback
- `batched_forward` — the LLaMA-style decoder block

All linear projections go through `xavier_lite.kernels.awq_linear()`,
which dispatches to the 1Cat-VLLM AWQ GEMM kernel when `HAS_KERNELS=True`
(post Phase 2.1 build) and falls back to PyTorch dequantize+matmul
otherwise.

---

## Performance

| | llama.cpp Q4_0 (1 slot) | xavier_lite W4A16 (4 slots) | Win |
|---|---|---|---|
| Decode (7B AWQ) | 5-6 tok/s | 18-22 tok/s/slot | **3-4× per-user at 4-slot load** |
| Prefill (512 tok) | 80-85 tok/s | 150-200 tok/s | **2×** |
| Per-user at 1-slot load | 5-6 tok/s | 25-30 tok/s | **4-5×** |

Sources:
- llama.cpp numbers: measured on Xavier with `nvpmodel -m 0` (see
  [`../../docs/research/llm-inference.md`](../../docs/research/llm-inference.md))
- xavier_lite projections: based on
  [1CatAI/1Cat-vLLM benchmarks](https://github.com/1CatAI/1Cat-vLLM) on
  V100 + Volta arch-agnostic kernel equivalence

Wins come from two sources:
1. **W4A16 vs Q4_0**: AWQ preserves activations in fp16, better quality
   (especially on instruction following) and higher compute intensity
2. **Continuous batching**: 4-slot occupancy means 4× aggregate
   throughput at the same per-slot latency vs single-slot serving

The on-host baseline (PyTorch fallback, ~10× slower than the kernel) is
documented in
[`../../docs/research/benchmarks/forward-host-baseline-20260805.md`](../../docs/research/benchmarks/forward-host-baseline-20260805.md).

---

## HTTP API

OpenAI-compatible REST endpoints. Both completions and chat-completions
are supported, with streaming, stop sequences, CORS, and optional
Bearer-token auth.

| Endpoint | Method | Auth | Purpose |
|---|---|---|---|
| `/v1/completions` | POST | yes (if `api_key` set) | Text completions |
| `/v1/chat/completions` | POST | yes (if `api_key` set) | Chat completions (full chat template) |
| `/v1/models` | GET | yes (if `api_key` set) | List available models |
| `/health` | GET | **no** | Liveness probe |
| `/metrics` | GET | **no** | Prometheus metrics |

### Chat template

`/v1/chat/completions` applies the tokenizer's `apply_chat_template`
to the full `messages` array — system, user, and assistant turns are
formatted per the model's expectations. The `add_generation_prompt=True`
flag is set so the model knows where to start generating.

```bash
curl -fsS -X POST http://localhost:8000/v1/chat/completions \
    -H 'Content-Type: application/json' \
    -d '{"messages":[
        {"role":"system","content":"You are concise."},
        {"role":"user","content":"hi"}],
        "max_tokens": 20}'
```

### Stop sequences

Pass `stop=["..."]` to truncate output at the first matching string.
When matched, `finish_reason` is set to `"stop"`.

```json
{"prompt": "...", "stop": ["</answer>", "###"]}
```

### Streaming

Set `"stream": true` to receive SSE events. Each token is one event
with its decoded text, followed by a final event with `finish_reason`
and the `[DONE]` sentinel:

```
data: {"id":"cmpl-...","choices":[{"text":"Hello","index":0}]}\n\n
data: {"id":"cmpl-...","choices":[{"text":" world","index":0}]}\n\n
data: {"id":"cmpl-...","choices":[{"text":"","finish_reason":"length"}]}\n\n
data: [DONE]\n\n
```

### Multiple completions (n)

Pass `"n": 2` to generate 2 independent completions from the same prompt
in a single request. They run in parallel via `asyncio.gather` (capped
by the scheduler's slot count). The response carries `n` choices in
the `choices` array, each with its own `index`, `text`, and
`finish_reason`. `n>1` with `stream=true` returns 400 (OpenAI rule).

```json
{"prompt": "hi", "n": 2, "max_tokens": 20}
```

### Reproducibility (seed)

Pass `"seed": 42` to make the output deterministic. Same seed + same
prompt + same parameters → same tokens. For `n>1`, each completion
gets a distinct seed (`seed`, `seed+1`, ...) so they diverge.

```json
{"prompt": "hi", "seed": 42, "max_tokens": 20}
```

### Repetition control (presence + frequency penalty)

`presence_penalty` (range -2.0 to 2.0) subtracts from the logit of any
token that has already appeared at least once. `frequency_penalty`
subtracts `count * penalty` from each repeated token's logit. Both
default to 0.0 (disabled). Positive values suppress repetition.

```json
{"prompt": "hi", "presence_penalty": 0.5, "frequency_penalty": 0.5, "max_tokens": 20}
```

### Logit bias

`logit_bias` maps `token_id -> additive bias` added to the matching
logit before sampling. Range -100 to 100; -100 effectively bans the
token, 100 forces it. Keys are strings (JSON object key convention).

```json
{"prompt": "hi", "logit_bias": {"99": -100, "100": 50}, "max_tokens": 20}
```

### Echo (include prompt in output)

`echo=true` on `/v1/completions` prepends the decoded prompt to each
choice's `text`. Useful for inspecting what the model sees or for
debugging prompt-template issues. Default is `false`.

```json
{"prompt": "Hello", "echo": true, "max_tokens": 20}
```

### Logprobs (top-k token probabilities)

`logprobs` on `/v1/completions` returns the top-k most likely tokens
and their log probabilities for each generated step. Set to 0 (default)
to disable, or 1-5 to return that many top tokens. The response
includes `choice.logprobs.top_logprobs` as a list of dicts mapping
token_id (as string) to logprob.

```json
{"prompt": "hi", "logprobs": 3, "max_tokens": 20}
```

```json
{
  "choices": [{
    "text": "hello",
    "logprobs": {
      "top_logprobs": [
        {"5": -0.2, "8": -1.5, "12": -2.1},
        {"8": -0.1, "5": -1.8, "15": -2.3}
      ]
    }
  }]
}
```

### Best of (`best_of` — server-side reranking)

`best_of` on `/v1/completions` generates `best_of` completions
server-side and returns the top `n` ranked by total log probability.
Tokens are drawn with the same sampling parameters; the server tracks
each generated token's logprob and picks the completions with the
highest sum. Validation: `best_of < n` returns 400; `best_of==n`
behaves like `n` alone (no reranking); `best_of > n` returns the
top `n` completions.

```json
{"prompt": "hi", "n": 1, "best_of": 3, "max_tokens": 20}
```

### User identifier (tracking)

`user` is a free-form string on both endpoints for client-side
identification (analytics, abuse detection). The server stores it
on the request and logs it but does not enforce auth or rate limiting
based on it.

```json
{"prompt": "hi", "user": "user-abc-123", "max_tokens": 20}
```

### CORS

`config.server.cors_origins` (default `["*"]`) controls which origins
can call the API. Browser clients work without a proxy.

### Authentication

If `config.server.api_key` is set, requests to `/v1/*` must carry
`Authorization: Bearer <key>`. `/health` and `/metrics` stay open
for monitoring. Disabled by default — safe for internal networks.

```bash
curl -fsS http://localhost:8000/v1/models \
    -H 'Authorization: Bearer my-secret-key'
```

---

## Monitoring

The server exposes Prometheus metrics at `GET /metrics`:

| Metric | Type | Use |
|---|---|---|
| `xavier_lite_total_requests` | counter | Lifetime request count |
| `xavier_lite_total_errors` | counter | Lifetime error count |
| `xavier_lite_total_tokens_generated` | counter | Lifetime token count |
| `xavier_lite_p50_token_latency_ms` | gauge | p50 per-token latency |
| `xavier_lite_p99_token_latency_ms` | gauge | p99 per-token latency |
| `xavier_lite_tokens_per_min` | gauge | Current throughput |
| `xavier_lite_active_slots` | gauge | Live concurrent slots (0-4) |
| `xavier_lite_kv_cache_usage_ratio` | gauge | KV cache % used |
| `xavier_lite_kv_cache_memory_mb` | gauge | KV cache VRAM (MB) |

A complete Grafana dashboard is at `deploy/grafana-dashboard.json`
(11 panels, auto-refresh 10s). Alert rules are at
`deploy/prometheus-alerts.yml` (10 rules: downtime, no-traffic, errors,
latency, KV cache exhaustion, slot saturation, throughput, restart loop).

See [`docs/MONITORING.md`](docs/MONITORING.md) for the full guide
(scrape config, alert tuning, operational playbook for the 4 most
common alert scenarios).

---

## Phase 1: what's blocking

The board is flashed to JetPack 5.1.7 (L4T r35.6.5) which ships the
**R525 driver (CUDA 11.4)**. The 1Cat-vLLM AWQ kernel requires
**CUDA 12.x** (R535+), available in **L4T r35.6.1** (JetPack 5.1.5).

The re-flash to r35.6.1 is ready to run but **requires physical access
to the board** (hold the recovery button during power-on). Every remote
recovery approach failed:

- `reboot --force forced-recovery` (systemctl ignores)
- `reboot()` syscall with `LINUX_REBOOT_CMD_RESTART2`
- MAX77620 PMIC GPIO504 output-low before reboot (PMIC doesn't retain
  config across power cycles)
- I2C read at PMIC 0x3C (no response)
- BPMP bus 4 (busy)
- efibootmgr (no recovery entry)
- `nv-l4t-usb-device-mode` (just configures USB)

When you're ready, the full runbook is at
[`../../docs/projects/post-recovery-runbook.md`](../../docs/projects/post-recovery-runbook.md):

1. Power off the board (`sudo shutdown -h now` from SSH, or hold power
   for 10 s)
2. Unplug USB-C from the host
3. Hold the **middle button** (recovery), press power, hold 2 s, release
4. Plug USB-C back into the host
5. Verify APX: `lsusb | grep NVIDIA`
6. From the host: `bash scripts/flash/reflash_r3561.sh` (15-30 min)
7. After reboot: `bash scripts/post-install/post_flash_r3561.sh` (20-30 min)
8. Continue with PyTorch build, AWQ kernel build, model download

The BSP (`~/l4t-r3561/Linux_for_Tegra/`) and all post-flash scripts are
ready. Phase 1 is one physical action away from starting.

---

## License

Apache-2.0
