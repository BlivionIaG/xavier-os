# Contributing to xavier_lite

Thank you for your interest in xavier_lite. This document covers how to
set up a development environment, run the test suite, and submit changes.

## Quick start

```bash
# Install from the repo root with dev extras (pytest, ruff, mypy)
cd <REPO>
pip install -e "xavier_lite/[dev]"

# Run the full test suite (109 tests, ~9s on host)
pytest xavier_lite/tests/ -W ignore

# Run with coverage (≥50% required by CI)
pytest xavier_lite/tests/ --cov=xavier_lite -W ignore

# Lint and format check
ruff check xavier_lite/
ruff format xavier_lite/ --check

# Auto-fix lint + format
ruff check xavier_lite/ --fix
ruff format xavier_lite/
```

## Development workflow

1. **Create a feature branch** from `main`:
   ```bash
   git checkout -b feat/my-change
   ```

2. **Make your changes** in small, atomic commits. One logical change per
   commit. Subject line ≤ 72 chars, imperative mood:
   ```
   feat(xavier-lite): add chunked prefill for 10x prefill speedup
   fix(xavier-lite): reset finished slots to EMPTY so they can be reused
   docs(xavier-lite): add ARCHITECTURE.md
   ```

3. **Verify locally before pushing**:
   ```bash
   ruff check xavier_lite/ && ruff format xavier_lite/ --check
   pytest xavier_lite/tests/ -W ignore
   ```

4. **Push and open a PR**. CI runs the full matrix:
   - Tests on Python 3.10, 3.11, 3.12, 3.13
   - `ruff check` + `ruff format --check`
   - Forward-pass benchmark smoke test
   - Coverage report (≥50%)

## Code style

- **Python 3.10+** (the `pyproject.toml` requires it). Use modern type hints
  (`dict[str, int]`, `str | None`, `match` statements)
- **Line length 100** (set in `pyproject.toml`)
- **No `as any`, no `@ts-ignore`-style suppressions** — fix the type error
- **No empty `except:` or `catch(e){}`** — be explicit about what you handle
- **pytest for tests**, `pytest.mark.{slow,integration,gpu}` for categorization
- **All public APIs have docstrings** (module, class, function)
- **No new dependencies without discussion** — prefer stdlib when possible

## Testing guidelines

- **All tests run on host** (no GPU required). The server uses PyTorch
  fallback for AWQ linear projections and standard SDPA for attention.
- **One test file per module** in `xavier_lite/tests/test_<module>.py`
- **Test classes** for logical grouping: `TestRMSNorm`, `TestScheduler`, etc.
- **One assertion per test** when possible (easier to debug on failure)
- **Test names describe the behavior**, not the implementation:
  - Good: `test_apply_rope_position_zero_is_identity`
  - Bad: `test_apply_rope_loop`

## Architecture

Before making changes, read [`xavier_lite/docs/ARCHITECTURE.md`](xavier_lite/docs/ARCHITECTURE.md).
Key invariants:

- **Forward pass is one token per slot per step** (decode path). Chunked
  prefill is a TODO — see `forward.py` for the integration points.
- **Linear projections go through `xavier_lite.kernels.awq_linear()`** —
  never dequantize AWQ weights inline. The dispatch is transparent so
  host tests use the PyTorch fallback and Jetson uses the 1Cat-VLLM kernel.
- **Scheduler slots are reset to EMPTY on finish** (not FINISHED).
  `_finish_slot()` is the single source of truth.
- **KV cache block allocation is gated on `layer_idx == 0`** so all layers
  share the same page table. See `paged_kv_cache.py:append_token()`.

## Reporting bugs

Please include:
- Hardware (Xavier SKU, L4T version, kernel)
- Python version (`python3 --version`)
- xavier_lite version (`pip show xavier_lite`)
- Repro steps (the prompt, the endpoint, the error)
- `journalctl -u xavier-lite -n 50` if it's a production issue
- `tegrastats` output if it's a thermal/perf issue

## Security

See [`AGENTS.md`](AGENTS.md) §3.4 — **never commit API keys, OAuth tokens,
model download tokens, or SSH private keys**. Use environment variables
or `.env.local` (gitignored).

## License

By contributing, you agree that your contributions will be licensed under
the Apache License 2.0. See [`LICENSE`](LICENSE).
