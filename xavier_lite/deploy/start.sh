#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Start the xavier_lite inference server.
#
# Handles environment setup (HF cache, CUDA device order), picks the model
# from $XAVIER_LITE_MODEL (default: Qwen2.5-7B-Instruct-AWQ), and launches
# uvicorn against the FastAPI app.
#
# Usage:
#   XAVIER_LITE_MODEL=Qwen/Qwen2.5-7B-Instruct-AWQ \
#   XAVIER_LITE_PORT=8000 \
#   bash xavier_lite/deploy/start.sh
#
# Environment variables:
#   XAVIER_LITE_MODEL   HF model id (default: Qwen/Qwen2.5-7B-Instruct-AWQ)
#   XAVIER_LITE_PORT    HTTP port (default: 8000)
#   XAVIER_LITE_HOST    Bind address (default: 0.0.0.0)
#   XAVIER_LITE_SLOTS   Concurrent request slots (default: 4)
#   XAVIER_LITE_BLOCKS  KV cache blocks (default: 2048, ~1 GB at fp16)
#   HF_HOME             HF cache root (default: ~/.cache/huggingface)
#   CUDA_VISIBLE_DEVICES GPU ids (default: 0)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

export XAVIER_LITE_MODEL="${XAVIER_LITE_MODEL:-Qwen/Qwen2.5-7B-Instruct-AWQ}"
export XAVIER_LITE_PORT="${XAVIER_LITE_PORT:-8000}"
export XAVIER_LITE_HOST="${XAVIER_LITE_HOST:-0.0.0.0}"
export XAVIER_LITE_SLOTS="${XAVIER_LITE_SLOTS:-4}"
export XAVIER_LITE_BLOCKS="${XAVIER_LITE_BLOCKS:-2048}"
export HF_HOME="${HF_HOME:-${HOME}/.cache/huggingface}"
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}"

mkdir -p "${HF_HOME}"

echo "[start.sh] Model:    ${XAVIER_LITE_MODEL}"
echo "[start.sh] Host:     ${XAVIER_LITE_HOST}:${XAVIER_LITE_PORT}"
echo "[start.sh] Slots:    ${XAVIER_LITE_SLOTS}"
echo "[start.sh] Blocks:   ${XAVIER_LITE_BLOCKS} (~$((${XAVIER_LITE_BLOCKS} * 16 * 2 * 8 * 256 * 2 / 1024 / 1024)) MB at fp16 for Gemma-2-9B-class config)"
echo "[start.sh] HF cache: ${HF_HOME}"
echo "[start.sh] CUDA:     ${CUDA_VISIBLE_DEVICES}"

cd "${REPO_ROOT}"

# Ensure package is installed (editable mode picks up local changes)
if ! python3 -c "import xavier_lite" 2>/dev/null; then
    echo "[start.sh] Installing xavier_lite (editable)..."
    pip install -e "${REPO_ROOT}/xavier_lite/" 1>&2
fi

exec python3 -m xavier_lite.server.run \
    --model "${XAVIER_LITE_MODEL}" \
    --host "${XAVIER_LITE_HOST}" \
    --port "${XAVIER_LITE_PORT}" \
    --slots "${XAVIER_LITE_SLOTS}" \
    --blocks "${XAVIER_LITE_BLOCKS}"
