# Deploying xavier_lite

Three deployment modes, in order of complexity:

1. **Foreground** (dev / one-off) — `python -m xavier_lite.server.run`
2. **systemd service** (production, persistent) — install the unit file
3. **Docker** (reproducible, isolated) — use the included `Dockerfile`

All modes share the same config surface (CLI flags + `XAVIER_LITE_*` env vars).

---

## 1. Foreground (development)

```bash
# Install the package (editable mode picks up local changes)
pip install -e <REPO>/xavier_lite/

# Run the server (Ctrl+C to stop)
python -m xavier_lite.server.run \
    --model Qwen/Qwen2.5-7B-Instruct-AWQ \
    --port 8000 --slots 4 --blocks 2048
```

Expected startup output:
```
[run] model=Qwen/Qwen2.5-7B-Instruct-AWQ host=0.0.0.0:8000 slots=4 blocks=2048
INFO  Loading tokenizer from Qwen/Qwen2.5-7B-Instruct-AWQ
INFO  Loading model from Qwen/Qwen2.5-7B-Instruct-AWQ
INFO  Engine initialized on cuda
INFO:     Uvicorn running on http://0.0.0.0:8000
```

First-request latency: 5-10 s (model load + first forward pass). Subsequent
requests: < 100 ms TTFT for 50-token prompts on Jetson AGX Xavier.

---

## 2. systemd service (production)

### Install

```bash
# 1. Copy the unit file
sudo cp <REPO>/xavier_lite/deploy/xavier-lite.service \
        /etc/systemd/system/xavier-lite.service

# 2. Create log dir
sudo mkdir -p /var/log/xavier_lite
sudo chown <USER>:<USER> /var/log/xavier_lite

# 3. Allow the unit to read the deploy/start.sh
sudo chmod +x <REPO>/xavier_lite/deploy/start.sh

# 4. Reload systemd, enable + start
sudo systemctl daemon-reload
sudo systemctl enable xavier-lite.service
sudo systemctl start xavier-lite.service
```

### Operate

```bash
# Status
sudo systemctl status xavier-lite

# Live logs (Ctrl+C to exit)
sudo journalctl -u xavier-lite -f

# Last 200 lines
sudo journalctl -u xavier-lite -n 200

# Restart (after editing the unit file or env vars)
sudo systemctl restart xavier-lite

# Stop
sudo systemctl stop xavier-lite

# Health check (does NOT need root)
bash <REPO>/xavier_lite/deploy/healthcheck.sh 127.0.0.1 8000
```

### Customize

Edit the `Environment=` lines in the unit file, then `systemctl restart xavier-lite`.
Common knobs:

| Variable | Default | Effect |
|---|---|---|
| `XAVIER_LITE_MODEL` | `Qwen/Qwen2.5-7B-Instruct-AWQ` | HF model id (gated models need `huggingface-cli login` first) |
| `XAVIER_LITE_PORT` | `8000` | HTTP port |
| `XAVIER_LITE_SLOTS` | `4` | Concurrent request slots (= max in-flight requests) |
| `XAVIER_LITE_BLOCKS` | `2048` | KV cache blocks; each block = 16 tokens × 2 (K+V) × num_kv_heads × head_dim × 2 bytes. For Gemma-2-9B-class: 2048 blocks ≈ 1 GB. |
| `XAVIER_LITE_API_KEY` | (unset) | Optional shared-secret for `/v1/*` auth |
| `CUDA_VISIBLE_DEVICES` | `0` | GPU index; AGX Xavier has 0 only |
| `HF_HOME` | `/home/<USER>/.cache/huggingface` | Where HF downloads land |

The `ExecStartPre=` line fails the start if the native `sm_72` kernels are not
built — run `make -C xavier_lite/kernels` first.

---

## 3. Docker (reproducible)

```bash
# Build
docker build -f xavier_lite/Dockerfile -t xavier-lite:latest .

# Run (host network so the server is reachable from your desktop)
docker run --rm --runtime nvidia --network host \
    -v /home/<USER>/.cache/huggingface:/home/<USER>/.cache/huggingface:ro \
    -e XAVIER_LITE_MODEL=Qwen/Qwen2.5-7B-Instruct-AWQ \
    xavier-lite:latest
```

The `Dockerfile` is based on `dustynv/l4t-pytorch:r35.6.1-cu124-22.04` (the
Jetson-specific PyTorch container) and compiles the native `sm_72` CUDA
kernels (`make -C xavier_lite/kernels`). The container reads models from the host's HF cache (read-only mount
is safe — the server only loads, doesn't write).

---

## Monitoring

### Metrics

The server exposes Prometheus metrics at `GET /metrics`. The most useful
counters for capacity planning:

| Metric | Type | Meaning |
|---|---|---|
| `xavier_lite_requests_total` | counter | Total completion requests since process start |
| `xavier_lite_prompt_tokens_total` | counter | Sum of prompt tokens across all requests |
| `xavier_lite_generated_tokens_total` | counter | Sum of generated tokens across all requests |
| `xavier_lite_request_duration_seconds_sum` | counter | Sum of end-to-end request durations (seconds) |
| `xavier_lite_request_duration_seconds_count` | counter | Same as `requests_total` (for histogram conversion) |

Compute TTFT and throughput in PromQL:
```promql
# Average tokens/sec across all requests (since process start)
rate(xavier_lite_generated_tokens_total[5m]) / rate(xavier_lite_requests_total[5m])

# p50 request duration
histogram_quantile(0.5, rate(xavier_lite_request_duration_seconds_bucket[5m]))
```

### Health check

`bash deploy/healthcheck.sh` exits 0 when `/health` and `/metrics` are
200, and `/v1/models` is reachable. Wire it into cron, monitoring, or
Kubernetes probes:

```yaml
# k8s liveness probe
livenessProbe:
  exec:
    command: ["bash", "/app/xavier_lite/deploy/healthcheck.sh"]
  initialDelaySeconds: 60
  periodSeconds: 30
  failureThreshold: 3
```

### Logs

The systemd unit logs to journald. To persist logs to disk, add
`-o /var/log/xavier-lite.log` to a tee'd command, or run a
journald-to-file forwarder. For Docker, `docker logs -f <container>`.

---

## Capacity planning cheat sheet

| Model | Size | KV cache (2048 blocks) | Max concurrent (slots=4) |
|---|---|---|---|
| Qwen2.5-7B-Instruct-AWQ (W4A16) | ~5 GB | ~1 GB | 4 × 2048 ctx |
| Gemma 2 9B AWQ (W4A16) | ~6 GB | ~1 GB | 4 × 2048 ctx |
| Llama-3.1-8B-Instruct-AWQ (W4A16) | ~5 GB | ~1 GB | 4 × 2048 ctx |

Xavier has 32 GB shared LPDDR4. After OS + driver + PyTorch (≈ 2 GB), you
have ~24 GB for model + KV cache. A 7-9B AWQ model leaves ~18 GB for KV
cache (≈ 32,000 blocks at 16-token blocks — far more than 2048).

Expected throughput (post Phase 2.1 kernel build, on Xavier with `nvpmodel -m 0`):
- **Decoding (1 slot)**: ~25-30 t/s for Qwen2.5-7B
- **Decoding (4 slots)**: ~15-20 t/s per slot (memory-bandwidth limited at this scale)
- **Prefill (512 tokens)**: ~150-200 t/s (compute-bound)

Compare against llama.cpp Q4_0 (no concurrency, single slot): 5-6 t/s
decode, 80-85 t/s prefill. xavier_lite's W4A16 + 4-slot concurrent
batching should give **2-3× effective throughput per user** at 4-slot load.

---

## Troubleshooting

| Symptom | Fix |
|---|---|
| `Failed to import transformers` | `pip install transformers safetensors` |
| `No module named xavier_lite` | `pip install -e xavier_lite/` |
| Server hangs on startup | Check `journalctl -u xavier-lite`; usually CUDA OOM or missing AWQ kernels |
| `RuntimeError: CUDA driver version is insufficient` | You skipped Phase 1 re-flash. Driver must be r535+ (CUDA 12.x). |
| `Out of KV cache blocks` at high concurrency | Increase `XAVIER_LITE_BLOCKS` (each block = 16 tokens) |
| Slow first request, fast subsequent | Normal — first request loads the model into VRAM. ~5-10 s for 7B AWQ. |
| `RuntimeError: HAS_KERNELS is False` | Run `make -C xavier_lite/kernels` to build native `libxavier_lite_kernels.so` for `sm_72` |
