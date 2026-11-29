# Changelog

All notable changes to xavier_lite are documented here. The format is
based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- PagedAttention-lite W4A16 inference server
- Real forward pass: RMSNorm, RoPE, GQA expansion, SDPA, SwiGLU FFN
- Continuous-batching scheduler (4 slots, request queuing, slot recycling)
- Paged KV cache (block_size=16, allocation gated on layer_idx==0)
- AWQ model loader (dequantize fallback, mixed AWQ + Tensor entries)
- FastAPI server with OpenAI-compatible endpoints (`/v1/chat/completions`,
  `/v1/completions`, `/v1/models`, `/health`, `/metrics`)
- Prometheus metrics: 16 gauges (uptime, requests, tokens, latency p50/p99,
  active slots, KV cache usage, error rate)
- Deployment artifacts: `start.sh`, systemd unit with hardening,
  `healthcheck.sh`, Grafana dashboard (11 panels), Prometheus alerts (10 rules)
- Comprehensive documentation: README, ARCHITECTURE.md, DEPLOY.md, MONITORING.md
- Benchmark script: `bench_forward.py` with host baseline at
  `docs/research/benchmarks/forward-host-baseline-20260805.md`
- Test suite: 109 tests across 7 files (component, forward, server,
  stress, metrics, sampling, tokenizer/logging)
- CI workflow: Python 3.10-3.13 matrix, ruff lint + format, benchmark smoke
- Proper packaging: `pyproject.toml` with `[dev]` extras, console script
  entry point, Apache-2.0 license

### Fixed
- `_finish_slot` now resets slots to `EMPTY` (was `FINISHED`), enabling
  request queuing and slot recycling across batches
- AWQ dequantize: 8-nibble int4 unpack (was extracting 2 nibbles)
- PagedKVCache: block allocation gated on `layer_idx == 0` (was per-layer)
- Server: migrated from deprecated `@app.on_event("startup")` to modern
  `lifespan` context manager (fixes TestClient, enables clean shutdown)
- Server: `/v1/completions` now returns 503 when scheduler not ready,
  504 on generation timeout

### Changed
- AWQModel stores both `AWQLayer` (quantized linear) and `Tensor` (embedding,
  norms, lm_head) in a single `self.layers` dict; `has()`/`get()` by name
- Forward pass: `input_ids` is `[batch_size]` (one token per slot),
  `positions` is `[batch_size]`; supports both prefill and decode paths
- Metrics: new `attach(scheduler, kv_cache)` for live probes (no event-push)
- `scheduler._device` uses `self.model.device` property (works with mixed
  AWQ + Tensor entries)

## [0.1.0] - 2026-08-05

### Added
- Initial release: W4A16 inference server skeleton for Jetson AGX Xavier
- 20 component tests on host (CPU, PyTorch fallback)
- Docker build for `dustynv/l4t-pytorch:r35.6.1-cu124-22.04`
- `compile_1cat_vllm_for_sm_72` patch script (flag-only change)
- ADR: `docs/decisions/0002-xavier-modern-stack-upgrade.md`

### Notes
- Phase 1 (re-flash r35.6.5 → r35.6.1) **BLOCKED** on manual recovery mode.
  Board is still on r35.6.5.
- Phase 2.1 (1Cat-VLLM AWQ kernel build for sm_72) **READY** once Phase 1
  completes. Estimated 30 minutes on Xavier.
- Phase 3 (OE4T custom BSP) **BLOCKED** — OE4T does not support Xavier
  (T194 SoC). 4-6 month BSP port or buy Orin ($1500-2000).
