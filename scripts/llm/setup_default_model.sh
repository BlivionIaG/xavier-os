#!/usr/bin/env bash
# scripts/llm/setup_default_model.sh
#
# Purpose: Pre-populate the HF cache on the Jetson with the default model
#          and its multimodal projector. Idempotent — re-runs are no-ops
#          if files are already cached.
#
# Why: llama.cpp reads models from any path; the HF cache is the
#      canonical, deduplicated, version-managed location. Files live
#      under ~/.cache/huggingface/hub/ of the login account and are shared across
#      every model consumer on the box. No /mnt/llm-models/ folder.
#
# Usage:
#   ./scripts/llm/setup_default_model.sh

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
JP_TAG="${JETPACK_TAG:-r35.4.1}"
IMAGE="dustynv/llama_cpp:${JP_TAG}"
HF_REPO="${LLM_HF_REPO:-google/gemma-4-12B-it-qat-q4_0-gguf}"
GGUF_FILE="${LLM_GGUF:-gemma-4-12b-it-qat-q4_0.gguf}"
MMPROJ_FILE="${LLM_MMPROJ:-mmproj-gemma-4-12b-it-qat-q4_0.gguf}"

FILES=("$GGUF_FILE")
[ -n "$MMPROJ_FILE" ] && FILES+=("$MMPROJ_FILE")

echo "=== Setup default model in HF cache on ${HOST} ==="
echo "  HF repo:  ${HF_REPO}"
echo "  files:    ${FILES[*]}"
echo "  dest:     ~/.cache/huggingface/hub/ on the board  (no /mnt/llm-models)"
echo

ssh "$HOST" "set -euo pipefail; \
  docker run --rm \
    --user \$(id -u):\$(id -g) \
    -v \$HOME/.cache/huggingface:\$HOME/.cache/huggingface \
    -e HOME=\$HOME \
    -e HF_HOME=\$HOME/.cache/huggingface \
    -e HF_HUB_CACHE=\$HOME/.cache/huggingface/hub \
    -w \$HOME \
    ${IMAGE} \
    bash -lc 'huggingface-cli download ${HF_REPO} ${FILES[*]}'"

echo
echo "=== HF cache contents ==="
ssh "$HOST" "find \$HOME/.cache/huggingface/hub -name '*.gguf' -exec ls -lh {} \;" 2>&1
echo
echo "=== Done ==="
echo "Next:"
echo "  ./scripts/llm/bench.sh"
