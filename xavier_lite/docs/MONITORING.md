# Monitoring xavier_lite

xavier_lite exposes a Prometheus-compatible `/metrics` endpoint. This guide
covers scraping, dashboards, alerts, and the healthcheck script.

---

## 1. Quick start (host-only, no Prometheus)

```bash
# 1. Start the server (foreground for testing)
python -m xavier_lite.server.run --model Qwen/Qwen2.5-7B-Instruct-AWQ --port 8000

# 2. In another terminal: see raw metrics
curl -fsS http://localhost:8000/metrics

# 3. Run the healthcheck script
bash xavier_lite/deploy/healthcheck.sh 127.0.0.1 8000
# Exits 0 if /health + /metrics + /v1/models all 200, Prometheus format detected.
```

---

## 2. Prometheus scraping

Add to your `prometheus.yml`:

```yaml
scrape_configs:
  - job_name: xavier_lite
    metrics_path: /metrics
    scrape_interval: 15s
    scrape_timeout: 10s
    static_configs:
      - targets: ['xavier.lan:8000']    # your Jetson hostname or IP
        labels:
          device: jetson-xavier
          model: Qwen2.5-7B-Instruct-AWQ
```

Reload Prometheus:
```bash
sudo systemctl reload prometheus
# or
curl -X POST http://prometheus:9090/-/reload
```

Test the scrape from Prometheus:
```
up{job="xavier_lite"}                              # 1 = reachable
xavier_lite_total_requests                          # counter
rate(xavier_lite_tokens_per_min[5m])                # throughput
```

---

## 3. Grafana dashboard

A pre-built dashboard is at `xavier_lite/deploy/grafana-dashboard.json`.

### Import

1. Grafana UI → **Dashboards** → **New** → **Import**
2. Upload `grafana-dashboard.json` (or paste the JSON)
3. Select your Prometheus datasource when prompted
4. **Import**

### Panels

| Panel | Type | Metric | What it shows |
|---|---|---|---|
| Uptime | stat | `xavier_lite_uptime_s` | Process uptime; red < 60s, yellow < 300s, green ≥ 300s |
| Total Requests | stat | `xavier_lite_total_requests` | Lifetime request count |
| Total Errors | stat | `xavier_lite_total_errors` | Lifetime error count (red ≥ 10) |
| Total Generated Tokens | stat | `xavier_lite_total_tokens_generated` | Lifetime token count |
| Throughput (tokens/min) | timeseries | `tokens_per_min`, `requests_per_min` | Current throughput trend |
| Token Latency (ms) | timeseries | `p50`, `p99`, `avg_request_duration_s` | Latency percentiles over time |
| Active Slots | gauge | `xavier_lite_active_slots` | Live concurrent slots (0-4) |
| KV Cache Usage | gauge | `kv_cache_usage_ratio * 100` | % of KV blocks in use; yellow > 70%, red > 90% |
| KV Cache Memory (MB) | stat | `kv_cache_memory_mb` | Live VRAM used by KV cache; yellow > 512 MB, red > 1 GB |
| Average Batch Size | timeseries | `avg_batch_size` | Mean batch size across recent steps (0-4) |
| Errors per Minute | timeseries | `rate(errors[5m]) * 60` | Error rate trend; red > 0.1/min |

Auto-refresh is 10s. Time range defaults to last 1 hour.

---

## 4. Alert rules

Pre-built rules are at `xavier_lite/deploy/prometheus-alerts.yml`.

### Install

```bash
sudo cp xavier_lite/deploy/prometheus-alerts.yml /etc/prometheus/rules.d/xavier_lite.yml
sudo chown prometheus:prometheus /etc/prometheus/rules.d/xavier_lite.yml
```

Add to `prometheus.yml`:
```yaml
rule_files:
  - /etc/prometheus/rules.d/xavier_lite.yml

alerting:
  alertmanagers:
    - static_configs:
        - targets: ['alertmanager:9093']
```

Reload Prometheus:
```bash
sudo systemctl reload prometheus
```

### Rules summary

| Alert | Severity | Condition | Onset |
|---|---|---|---|
| XavierLiteDown | critical | `up == 0` | 2 min |
| XavierLiteNoTraffic | warning | no requests for 10+ min while uptime > 10 min | 10 min |
| XavierLiteHighErrorRate | warning | error rate > 0.1/s over 5 min | 5 min |
| XavierLiteSlowDecoding | warning | p99 token latency > 200 ms | 10 min |
| XavierLiteKVCacheNearFull | warning | KV cache > 90% used | 5 min |
| XavierLiteKVCacheExhausted | critical | KV cache ≥ 99% used (new requests will fail) | 1 min |
| XavierLiteSlotsSaturated | info | all 4 slots busy | 5 min |
| XavierLiteLowThroughput | warning | < 1 tok/s sustained while requests flowing | 15 min |
| XavierLiteProcessRestarted | info | uptime < 60s | 1 min |
| XavierLiteUptimeAnomaly | warning | uptime decreasing over 1h (restart loop) | 5 min |

### Tuning for your environment

The default thresholds are calibrated for **Qwen2.5-7B-Instruct-AWQ on
Jetson AGX Xavier (MODE_15W → 0)**. For different models or power modes,
edit the thresholds:

| Scenario | Adjustments |
|---|---|
| **Heavier model (13B+)** | Raise p99 latency threshold to 500 ms |
| **MAXN power mode** | Lower p99 threshold to 150 ms (faster hardware) |
| **Higher concurrency (slots=8)** | Raise slot-saturation alert threshold; KV cache alert earlier (75%) |
| **Production w/ SLA** | Drop no-traffic alert to 5 min, increase severity to critical |

---

## 5. Healthcheck (standalone, no Prometheus)

`xavier_lite/deploy/healthcheck.sh` does 3 checks in < 5 s:

1. `GET /health` returns 200
2. `GET /metrics` returns 200 with Prometheus text format (contains `# HELP`)
3. `GET /v1/models` is reachable (engine loaded; 30-60 s after startup is normal)

Use it for:
- **systemd `ExecStartPre=`** — block dependent services until xavier_lite is ready
- **cron monitoring** — log + alert on failures
- **k8s liveness/readiness probes**
- **smoke tests after deploy**

Example cron entry (every 5 min):
```cron
*/5 * * * * bash <REPO>/xavier_lite/deploy/healthcheck.sh <BOARD_IP> 8000 || echo "xavier_lite unhealthy" | mail -s "xavier_lite alert" alerts@example.com
```

Example k8s probe:
```yaml
livenessProbe:
  exec:
    command: ["bash", "/app/xavier_lite/deploy/healthcheck.sh"]
  initialDelaySeconds: 90
  periodSeconds: 30
  timeoutSeconds: 10
  failureThreshold: 3
```

---

## 6. Metric reference (all gauges)

Every metric is rendered as a Prometheus gauge (Prometheus's `rate()` and
`increase()` work on any time series, regardless of type, so this avoids
counter-reset on process restart).

| Metric | Unit | Meaning |
|---|---|---|
| `xavier_lite_uptime_s` | seconds | Process uptime |
| `xavier_lite_total_requests` | count | Lifetime completion requests |
| `xavier_lite_total_errors` | count | Lifetime errors (500s, timeouts, exceptions) |
| `xavier_lite_total_prefill_tokens` | count | Lifetime prompt tokens processed |
| `xavier_lite_total_tokens_generated` | count | Lifetime generated tokens |
| `xavier_lite_avg_request_duration_s` | seconds | Mean end-to-end request duration (last 100) |
| `xavier_lite_p50_token_latency_ms` | ms | p50 per-token latency (last 1000) |
| `xavier_lite_p99_token_latency_ms` | ms | p99 per-token latency (last 1000) |
| `xavier_lite_avg_batch_size` | slots | Mean batch size across recent scheduler steps (last 1000) |
| `xavier_lite_requests_per_min` | req/min | Lifetime average request rate |
| `xavier_lite_tokens_per_min` | tok/min | Lifetime average token throughput |
| `xavier_lite_active_slots` | slots | Currently active (PREFILL + DECODE) |
| `xavier_lite_kv_cache_blocks_used` | blocks | KV cache blocks in use |
| `xavier_lite_kv_cache_blocks_total` | blocks | KV cache total blocks |
| `xavier_lite_kv_cache_usage_ratio` | 0.0-1.0 | `blocks_used / blocks_total` (rounded 3 dp) |
| `xavier_lite_kv_cache_memory_mb` | MB | Live VRAM used by KV cache (K + V) |

The last 4 are populated only after the server's lifespan startup binds
the metrics object to the scheduler and KV cache. If you see them stuck
at 0, the engine isn't fully loaded yet (wait 30-60 s after `start.sh`).

---

## 7. Operational playbook

**"p99 latency is high"** (XavierLiteSlowDecoding fired)

1. `nvpmodel -q` → if not 0, run `sudo nvpmodel -m 0 && sudo jetson_clocks`
2. Check `xavier_lite_active_slots` — if 4/4, latency is contention-bound; reduce slots or scale out
3. Check `xavier_lite_kv_cache_usage_ratio` — if > 90%, fragmentation is hurting the paged attention
4. `tegrastats` to check throttling: `RAM` near 100% or `VIC` thermal throttle?
5. If persistent: check `journalctl -u xavier-lite` for OOM or kernel scheduler warnings

**"KV cache exhausted"** (XavierLiteKVCacheExhausted fired)

1. Immediate: `systemctl restart xavier-lite` to free blocks held by stale slots
2. Increase `XAVIER_LITE_BLOCKS` (each block = 16 tokens, 2 MB at fp16 for 7B-class). 4096 blocks ≈ 2 GB.
3. Long-term: reduce concurrent slots or max context length; or add a second xavier_lite instance behind a load balancer

**"Process restart loop"** (XavierLiteUptimeAnomaly fired)

1. `sudo journalctl -u xavier-lite -n 200` — look for OOM (`oom-kill`), CUDA error, or model load failure
2. `dmesg | tail -50` — kernel-side OOM, GPU reset
3. If OOM: reduce `XAVIER_LITE_BLOCKS` (KV cache) or use a smaller AWQ model
4. If CUDA error: check `nvidia-smi`, possibly re-flash

**"Server reachable but no requests"** (XavierLiteNoTraffic fired)

1. Test manually: `curl -fsS http://<BOARD_IP>:8000/v1/completions -d '{"prompt":"hi","max_tokens":2}'`
2. If that works: check upstream (gateway, LLM client, DNS)
3. If that fails: the model is loaded but the scheduler is stuck. `systemctl restart xavier-lite`.
