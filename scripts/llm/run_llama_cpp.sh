#!/usr/bin/env bash
# scripts/llm/run_llama_cpp.sh
#
# Purpose: Run llama.cpp on the Jetson AGX Xavier using the binaries
#          built from source by ansible/playbooks/build_llama_cpp.yml
#          (installed at /usr/local/bin/). The dustynv/llama_cpp:r35.4.1
#          container still ships llama.cpp b4835 (Sep 2024) which lacks
#          Gemma 4 support — the source build replaces it. Supports
#          text-only, multimodal, and OpenAI-compatible server modes.
#
# Why: The dustynv container is a convenient build environment (has
#      cmake 3.30 + nvcc 11.4) but its pre-built binaries are too old.
#      The host binaries at /usr/local/bin/ are built from a current
#      llama.cpp and support Gemma 4, latest architectures, etc.
#      The HF cache is canonical — no /mnt/llm-models/ folder.
#
# Usage:
#   # Text-only with the pinned default model (Gemma 4 12B QAT Q4_0):
#   ./scripts/llm/run_llama_cpp.sh --prompt "Explain sm_72 in 2 sentences."
#
#   # Multimodal — describe an image:
#   ./scripts/llm/run_llama_cpp.sh --image /path/to/photo.jpg \
#                                   --prompt "What's in this image?"
#
#   # Override model:
#   ./scripts/llm/run_llama_cpp.sh --hf TheBloke/Llama-2-7B-Chat-GGUF \
#                                   --gguf llama-2-7b-chat.Q4_K_M.gguf \
#                                   --prompt "Hello"
#
#   # OpenAI-compatible server on port 8080:
#   ./scripts/llm/run_llama_cpp.sh --server --port 8080
#
# Env: XAVIER_HOST or XOS_BOARD_HOST (no default)
# Models live in the HF cache on the Jetson
# (~/.cache/huggingface/hub/ of the login account), not in a custom folder.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
JP_TAG="${JETPACK_TAG:-r35.4.1}"
IMAGE="dustynv/llama_cpp:${JP_TAG}"

# ---- defaults (mirror ansible/inventory/group_vars/all.yml llm_*) ----
HF_REPO="${LLM_HF_REPO:-google/gemma-4-12B-it-qat-q4_0-gguf}"
GGUF_FILE="${LLM_GGUF:-gemma-4-12b-it-qat-q4_0.gguf}"
MMPROJ_FILE="${LLM_MMPROJ:-mmproj-gemma-4-12b-it-qat-q4_0.gguf}"

# ---- argparse ----
PROMPT="Hello"
CTX=4096
GPU_LAYERS=99
SERVER=0
PORT=8080
THREADS=8
THREADS_BATCH=8
BATCH=512
UBATCH=512
TEMP=0.7
IMAGE_FILE=""
FLASH_ATTN="on"
CTK="q4_0"
CTV="q4_0"
MLOCK="on"
SPLIT_MODE="none"
PARALLEL=1
CONT_BATCHING="on"
CACHE_PROMPT="on"

while [ $# -gt 0 ]; do
  case "$1" in
    --hf)             HF_REPO="$2"; shift 2;;
    --gguf)           GGUF_FILE="$2"; shift 2;;
    --mmproj)         MMPROJ_FILE="$2"; shift 2;;
    --image)          IMAGE_FILE="$2"; shift 2;;
    --prompt)         PROMPT="$2"; shift 2;;
    --ctx)            CTX="$2"; shift 2;;
    --gpu-layers)     GPU_LAYERS="$2"; shift 2;;
    --threads)        THREADS="$2"; shift 2;;
    --threads-batch)  THREADS_BATCH="$2"; shift 2;;
    --batch)          BATCH="$2"; shift 2;;
    --ubatch)         UBATCH="$2"; shift 2;;
    --temp)           TEMP="$2"; shift 2;;
    --flash-attn)     FLASH_ATTN="$2"; shift 2;;
    --cache-type-k)   CTK="$2"; shift 2;;
    --cache-type-v)   CTV="$2"; shift 2;;
    --mlock)          MLOCK="$2"; shift 2;;
    --split-mode)     SPLIT_MODE="$2"; shift 2;;
    --parallel)       PARALLEL="$2"; shift 2;;
    --server)         SERVER=1; shift;;
    --port)           PORT="$2"; shift 2;;
    --help|-h)
      sed -n '2,40p' "$0"; exit 0;;
    *) echo "Unknown arg: $1" >&2; exit 2;;
  esac
done

echo "=== llama.cpp launch on ${HOST} ==="
echo "  image:      ${IMAGE}"
echo "  model:      ${HF_REPO}/${GGUF_FILE}"
echo "  mmproj:     ${MMPROJ_FILE:-<none, text-only>}"
echo "  image:      ${IMAGE_FILE:-<none>}"
echo "  ctx:        ${CTX}    ngl: ${GPU_LAYERS}    t: ${THREADS}    tb: ${THREADS_BATCH}"
echo "  batch:      b=${BATCH}  ub=${UBATCH}    flash-attn: ${FLASH_ATTN}"
echo "  kv-cache:   k=${CTK}  v=${CTV}    mlock: ${MLOCK}    split: ${SPLIT_MODE}"
echo "  parallel:   ${PARALLEL}    mode: $([ "$SERVER" = "1" ] && echo "server (port ${PORT}, cont-batching=${CONT_BATCHING}, cache-prompt=${CACHE_PROMPT})" || echo "interactive")"
echo

ssh "$HOST" "set -euo pipefail; \
  echo 'Resolving model paths in HF cache...'; \
  echo '  (run setup_default_model.sh if the download below errors)'; \
  GGUF_DL=\$(docker run --rm \
    --user \$(id -u):\$(id -g) \
    -v \$HOME/.cache/huggingface:\$HOME/.cache/huggingface \
    -e HOME=\$HOME \
    -e HF_HOME=\$HOME/.cache/huggingface \
    -e HF_HUB_CACHE=\$HOME/.cache/huggingface/hub \
    -w \$HOME \
    ${IMAGE} \
    huggingface-cli download ${HF_REPO} ${GGUF_FILE}); \
  echo \"  gguf:  \$GGUF_DL\"; \
  $([ -n "${MMPROJ_FILE}" ] && echo "MMPROJ_DL=\$(docker run --rm --user \$(id -u):\$(id -g) -v \$HOME/.cache/huggingface:\$HOME/.cache/huggingface -e HOME=\$HOME -e HF_HOME=\$HOME/.cache/huggingface -e HF_HUB_CACHE=\$HOME/.cache/huggingface/hub -w \$HOME ${IMAGE} huggingface-cli download ${HF_REPO} ${MMPROJ_FILE}); echo \"  mmproj: \$MMPROJ_DL\""); \
  echo; echo 'Run this on the Jetson (SSH in first, or run as-is from here):'; \
  $(if [ "$SERVER" = "1" ]; then
    MMPROJ_FLAG=$([ -n "${MMPROJ_FILE}" ] && echo '--mmproj \"\$MMPROJ_DL\"' || echo "")
    echo "/usr/local/bin/llama-server -m \"\$GGUF_DL\" -c ${CTX} -ngl ${GPU_LAYERS} -t ${THREADS} -tb ${THREADS_BATCH} -b ${BATCH} -ub ${UBATCH} --flash-attn ${FLASH_ATTN} --cache-type-k ${CTK} --cache-type-v ${CTV} --mlock --split-mode ${SPLIT_MODE} --parallel ${PARALLEL} --cont-batching --cache-prompt --port ${PORT} --host 0.0.0.0 ${MMPROJ_FLAG}"
  else
    MMPROJ_FLAG=$([ -n "${MMPROJ_FILE}" ] && echo '--mmproj \"\$MMPROJ_DL\"' || echo "")
    IMAGE_FLAG=$([ -n "${IMAGE_FILE}" ] && echo "--image ${IMAGE_FILE}" || echo "")
    echo "/usr/local/bin/llama-cli -m \"\$GGUF_DL\" -c ${CTX} -ngl ${GPU_LAYERS} -t ${THREADS} -tb ${THREADS_BATCH} -b ${BATCH} -ub ${UBATCH} --flash-attn ${FLASH_ATTN} --cache-type-k ${CTK} --cache-type-v ${CTV} --mlock --split-mode ${SPLIT_MODE} --temp ${TEMP} ${MMPROJ_FLAG} ${IMAGE_FLAG} -p \"${PROMPT}\""
  fi)"

echo
echo "=== Done ==="
