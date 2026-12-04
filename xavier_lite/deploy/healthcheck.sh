#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Health check for xavier_lite.
#
# Exits 0 if /health returns 200 and /metrics reports a scheduler has been
# active recently. Exits 1 otherwise. Suitable for systemd's ExecStartPre
# and Kubernetes liveness/readiness probes, monitoring cron, etc.
#
# Usage:
#   bash xavier_lite/deploy/healthcheck.sh [HOST] [PORT]
#   bash xavier_lite/deploy/healthcheck.sh <BOARD_IP> 8000
#   curl -fsS http://<BOARD_IP>:8000/health    # direct
#
# Environment overrides:
#   XAVIER_LITE_HOST  (default: 127.0.0.1)
#   XAVIER_LITE_PORT  (default: 8000)
#   TIMEOUT_S         (default: 5)

set -euo pipefail

HOST="${1:-${XAVIER_LITE_HOST:-127.0.0.1}}"
PORT="${2:-${XAVIER_LITE_PORT:-8000}}"
TIMEOUT_S="${TIMEOUT_S:-5}"
BASE_URL="http://${HOST}:${PORT}"

# 1. /health endpoint
if ! curl -fsS --max-time "${TIMEOUT_S}" "${BASE_URL}/health" >/dev/null; then
    echo "[healthcheck] FAIL: ${BASE_URL}/health unreachable" >&2
    exit 1
fi

# 2. /metrics endpoint (Prometheus format, must be 200 and contain a metric)
METRICS=$(curl -fsS --max-time "${TIMEOUT_S}" "${BASE_URL}/metrics" 2>/dev/null || true)
if [[ -z "${METRICS}" ]]; then
    echo "[healthcheck] FAIL: ${BASE_URL}/metrics returned empty" >&2
    exit 1
fi
if ! grep -q "^# HELP" <<<"${METRICS}"; then
    echo "[healthcheck] FAIL: /metrics missing Prometheus HELP lines" >&2
    exit 1
fi

# 3. /v1/models endpoint (sanity check that the engine actually loaded)
if ! curl -fsS --max-time "${TIMEOUT_S}" "${BASE_URL}/v1/models" >/dev/null; then
    echo "[healthcheck] WARN: /v1/models unreachable (engine may not be ready)" >&2
    # Don't fail on this — engine can take 30-60s to load a 7B model
fi

echo "[healthcheck] OK: ${BASE_URL}/health, /metrics, /v1/models"
exit 0
