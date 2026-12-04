# SPDX-License-Identifier: Apache-2.0
"""Lightweight metrics for xavier_lite.

Tracks inference throughput, latency, scheduler state, and KV cache
usage in-process. Exposed via the /metrics endpoint when run with the
HTTP server (Prometheus text format).

All numeric metrics are gauges. Counters (total_requests, total_tokens_*)
are stored as monotonic counters and rendered as gauges for Prometheus
(textfile exporter convention — Prometheus's `rate()` and `increase()`
work on any time series regardless of whether the type is counter or
gauge; this avoids the need for a real counter reset on process restart
since the process restart itself shows as a drop in uptime).
"""

import time
import threading
from collections import deque
from dataclasses import dataclass, field
from typing import Dict, List, Optional


@dataclass
class InferenceMetrics:
    """Aggregate metrics for the inference server."""

    total_requests: int = 0
    total_errors: int = 0
    total_tokens_generated: int = 0
    total_prefill_tokens: int = 0
    request_durations: deque = field(default_factory=lambda: deque(maxlen=100))
    per_token_latencies: deque = field(default_factory=lambda: deque(maxlen=1000))
    batch_sizes: deque = field(default_factory=lambda: deque(maxlen=1000))
    start_time: float = field(default_factory=time.time)
    _lock: threading.Lock = field(default_factory=threading.Lock)
    _scheduler_ref: Optional[object] = field(default=None, repr=False)
    _kv_cache_ref: Optional[object] = field(default=None, repr=False)

    def attach(self, scheduler=None, kv_cache=None) -> None:
        """Attach live references to scheduler and KV cache for on-demand probes.

        Used by snapshot() to report active slot count and KV cache usage
        without the scheduler needing to push updates for every event.
        """
        if scheduler is not None:
            self._scheduler_ref = scheduler
        if kv_cache is not None:
            self._kv_cache_ref = kv_cache

    def record_request(self, prompt_tokens: int, generated_tokens: int, duration_s: float) -> None:
        with self._lock:
            self.total_requests += 1
            self.total_prefill_tokens += prompt_tokens
            self.total_tokens_generated += generated_tokens
            self.request_durations.append(duration_s)

    def record_error(self) -> None:
        with self._lock:
            self.total_errors += 1

    def record_token_latency(self, latency_ms: float) -> None:
        with self._lock:
            self.per_token_latencies.append(latency_ms)

    def record_batch_size(self, size: int) -> None:
        with self._lock:
            self.batch_sizes.append(size)

    def snapshot(self) -> Dict:
        with self._lock:
            uptime_s = time.time() - self.start_time
            durations = list(self.request_durations)
            latencies = list(self.per_token_latencies)
            batches = list(self.batch_sizes)
            avg_duration = sum(durations) / len(durations) if durations else 0.0
            p50_latency = _percentile(latencies, 50) if latencies else 0.0
            p99_latency = _percentile(latencies, 99) if latencies else 0.0
            avg_batch = sum(batches) / len(batches) if batches else 0.0

            # On-demand probes of live scheduler / KV cache state
            active_slots = 0
            kv_blocks_used = 0
            kv_blocks_total = 0
            kv_memory_mb = 0.0
            if self._scheduler_ref is not None:
                try:
                    active_slots = sum(
                        1
                        for s in self._scheduler_ref.slots
                        if s.state.name in ("PREFILL", "DECODE")
                    )
                except Exception:
                    pass
            if self._kv_cache_ref is not None:
                try:
                    kv_blocks_used = self._kv_cache_ref.blocks_used
                    kv_blocks_total = self._kv_cache_ref.num_blocks
                    kv_memory_mb = self._kv_cache_ref.memory_mb()
                except Exception:
                    pass
            kv_usage_ratio = kv_blocks_used / kv_blocks_total if kv_blocks_total > 0 else 0.0

            return {
                # Process
                "uptime_s": round(uptime_s, 1),
                # Counters (rendered as gauges; Prometheus rate() works on both)
                "total_requests": self.total_requests,
                "total_errors": self.total_errors,
                "total_prefill_tokens": self.total_prefill_tokens,
                "total_tokens_generated": self.total_tokens_generated,
                # Latency
                "avg_request_duration_s": round(avg_duration, 3),
                "p50_token_latency_ms": round(p50_latency, 2),
                "p99_token_latency_ms": round(p99_latency, 2),
                # Throughput
                "avg_batch_size": round(avg_batch, 2),
                "requests_per_min": round(self.total_requests / max(uptime_s / 60, 1e-6), 2),
                "tokens_per_min": round(self.total_tokens_generated / max(uptime_s / 60, 1e-6), 2),
                # Scheduler state
                "active_slots": active_slots,
                # KV cache state
                "kv_cache_blocks_used": kv_blocks_used,
                "kv_cache_blocks_total": kv_blocks_total,
                "kv_cache_usage_ratio": round(kv_usage_ratio, 3),
                "kv_cache_memory_mb": round(kv_memory_mb, 1),
            }


def _percentile(values: List[float], p: int) -> float:
    """Simple percentile (no numpy dependency)."""
    if not values:
        return 0.0
    sorted_vals = sorted(values)
    k = (len(sorted_vals) - 1) * (p / 100.0)
    f = int(k)
    c = min(f + 1, len(sorted_vals) - 1)
    if f == c:
        return sorted_vals[f]
    return sorted_vals[f] + (sorted_vals[c] - sorted_vals[f]) * (k - f)


def render_prometheus(metrics: Dict) -> str:
    """Render metrics in Prometheus text format (for /metrics endpoint)."""
    lines = []
    for key, value in metrics.items():
        metric_name = f"xavier_lite_{key}"
        # Gauges for everything; Prometheus rate() works on both
        lines.append(f"# TYPE {metric_name} gauge")
        lines.append(f"# UNIT {metric_name} _")
        lines.append(f"{metric_name} {value}")
    return "\n".join(lines) + "\n"
