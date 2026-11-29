# Changelog

All notable changes to xavier_lite are documented here. The format is
based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and
this project follows [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added
- `n` parameter for multiple completions per request (OpenAI API). All
  `n` completions run in parallel via `asyncio.gather`. `n=1` with
  `stream=true` only; `n>1` with `stream=true` returns 400.
- `seed` parameter for reproducible sampling (OpenAI API). Sets
  `torch.manual_seed` before sampling; same seed → same token from
  same logits. For `n>1`, each completion gets a distinct seed
  (`seed`, `seed+1`, ...).
- `presence_penalty` and `frequency_penalty` parameters (OpenAI API).
  Implemented via new `apply_repetition_penalty()` in `sampling.py`:
  subtracts `presence_penalty` from logits of any token that has
  appeared at least once, and `frequency_penalty * count` from logits
  of repeated tokens. Per-slot in `batched_sample`. Range -2.0 to 2.0.
- `logit_bias` parameter (OpenAI API). Maps `token_id -> additive bias`
  added to the matching logit before sampling. Range -100 to 100 (-100
  effectively bans the token, 100 forces it). Per-slot in `batched_sample`.
  Request model uses string keys (JSON convention); helper converts to
  int keys at the API boundary.
- `logprobs` parameter on `/v1/completions` (OpenAI API). Returns the
  top-k log probabilities for each generated token. `logprobs: 0` (default)
  disables; `logprobs: 1`..5 returns 1..5 most likely tokens per step.
  Response includes `choice.logprobs.top_logprobs` as a list of dicts
  mapping token_id (as string) to logprob.
- `best_of` parameter on `/v1/completions` (OpenAI API). Generates
  `best_of` completions server-side and returns the top `n` (where
  `n <= best_of`) ranked by total log probability. Validation:
  `best_of < n` returns 400. Total logprob is computed as the sum of
  the chosen token's logprobs across all generated tokens.
- `echo` parameter on `/v1/completions` (OpenAI API). When `true`, the
  decoded prompt is prepended to each choice's `text`. Defaults to
  `false` (prompt not included in output).
- `user` parameter on both completion endpoints (OpenAI API). A free-form
  string identifier for the end-user making the request. Pass-through
  only (stored on the request, logged for traceability); the server
  does not use it for auth or rate limiting.
- CORS middleware (configurable via `config.server.cors_origins`,
  default `["*"]`). Browser clients can call the API without a proxy.
- Optional Bearer-token auth on `/v1/*` endpoints (configurable via
  `config.server.api_key`). Returns 401 for missing or wrong tokens.
  `/health` and `/metrics` stay open for monitoring.
- Edge case test suite (`xavier_lite/tests/test_edge_cases.py`): 20 new
  tests covering PagedKVCache, scheduler, sampling, and AWQModel edge
  paths.
- 13 new sampling tests: 7 for repetition penalty (presence,
  frequency, combined, no-op cases, immutability, out-of-range),
  5 for seed reproducibility (same seed, different seeds, global RNG,
  consecutive calls, batched), 1 for per-slot penalties.
- 6 new sampling tests for `logit_bias`: ban token, force token, no-op
  when empty/None, out-of-range IDs silently skipped, per-slot bias.
- 2 new server tests: `/v1/completions` and `/v1/chat/completions`
  accept `seed`, `presence_penalty`, `frequency_penalty`.
- 2 new server tests: `/v1/completions` and `/v1/chat/completions`
  accept `logit_bias` (string keys per OpenAI JSON convention).
- 4 new server tests: echo prepends the prompt, echo default omits it,
  user parameter accepted on both completions and chat completions.
- 6 new sampling tests for logprobs: returns top-k, sorted descending,
  greedy token matches top logprob, top_logprobs_k=0 returns empty,
  batched_sample_with_logprobs (enabled + disabled).
- 2 new server tests: logprobs in response (top_logprobs per token),
  logprobs default omits the field.
- 2 new server tests: `best_of` accepted (returns n choices),
  `best_of < n` returns 400.
- `xavier_lite/Makefile` with `test`, `lint`, `format`, `run`, `bench`,
  `profile-memory`, `clean` targets.
- `xavier_lite/CHANGELOG.md` (this file).
- HTTP API section in `README.md` documenting chat template, stop
  sequences, streaming, CORS, and auth.

### Fixed
- `top_k` filtering in `sample_token()` used `torch.kthvalue` (k-th
  smallest) instead of `torch.topk` (k-th largest). For `top_k=3` this
  kept only the 3rd-smallest logit. Discovered by new edge-case test.
- `/v1/chat/completions` used only `messages[-1].content`, losing
  system prompt and earlier turns. Now applies the tokenizer's
  `apply_chat_template` to the full message history.
- `/v1/completions` and `/v1/chat/completions` returned a literal
  `"[N tokens generated]"` placeholder instead of decoded tokens. Now
  decodes via `tokenizer.decode()`.
- Streaming endpoint had `yield` inside an async callback (callbacks
  are not generators). Rewrote with an `asyncio.Queue` so the SSE
  generator awaits tokens from the scheduler.
- `stop=` parameter was accepted but ignored. Now truncates output at
  the first matching stop string and sets `finish_reason="stop"`.
- Streaming final event lacked `finish_reason`. Now emits a final event
  with `finish_reason` plus the `[DONE]` sentinel.
- Scheduler's `_step()` hardcoded `top_k=40` instead of reading
  `s.request.top_k`. Now uses per-request value.

## [0.1.0] - 2026-08-05

### Added
- Initial release of xavier_lite W4A16 inference server.
- PagedAttention-lite KV cache with block_size=16.
- Continuous batching scheduler with 4 concurrent slots.
- Forward pass pipeline: RMSNorm, RoPE, GQA, SDPA, SwiGLU.
- AWQ model loader (`AWQLayer`, `AWQModel`) with int4 packed weights.
- Sampling: greedy, top-k, top-p, temperature.
- FastAPI server with OpenAI-compatible endpoints.
- Prometheus metrics + Grafana dashboard (11 panels).
- Alert rules (10 alert rules).
- Deployment artifacts: systemd unit, `start.sh`, `healthcheck.sh`.
- Documentation: `ARCHITECTURE.md`, `DEPLOY.md`, `MONITORING.md`.
- 109 tests, 0 skipped (all run on host CPU using PyTorch fallback).
