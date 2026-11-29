#!/usr/bin/env bash
# scripts/post-install/bootstrap_llm.sh
#
# Purpose: Post-flash, first-boot setup for running LLMs on the Jetson AGX Xavier.
#          Installs Docker + nvidia runtime, clones dusty-nv/jetson-containers,
#          pulls the llama.cpp (and optionally ollama) container.
#
# Why: This is the "app layer" reproducibility step. Once the flash is done
#      (see scripts/flash/), this script makes the LLM reproducible to any
#      future agent that re-runs it.
#
# Usage:
#   ./scripts/post-install/bootstrap_llm.sh
#   OLLAMA=1 ./scripts/post-install/bootstrap_llm.sh   # also pull Ollama
#
# Env: XAVIER_HOST or XOS_BOARD_HOST (no default), JETPACK_TAG (default r35.4.1)

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
JP_TAG="${JETPACK_TAG:-r35.4.1}"
WITH_OLLAMA="${OLLAMA:-0}"

echo "=== LLM bootstrap on ${HOST} (L4T ${JP_TAG}) ==="

ssh "$HOST" "set -euo pipefail; \
  echo '[1/6] installing Docker + nvidia-container-runtime...'; \
  if ! command -v docker >/dev/null 2>&1; then \
    curl -fsSL https://get.docker.com -o /tmp/get-docker.sh; \
    sudo sh /tmp/get-docker.sh; \
    sudo usermod -aG docker \"\$(whoami)\"; \
  fi; \
  if ! dpkg -l nvidia-container-toolkit >/dev/null 2>&1; then \
    sudo apt-get update -y; \
    sudo apt-get install -y nvidia-container-toolkit; \
  fi; \
  \
  echo '[2/6] configuring Docker default runtime = nvidia...'; \
  if [ ! -f /etc/docker/daemon.json ]; then \
    sudo tee /etc/docker/daemon.json > /dev/null <<'EOF'
{
    \"runtimes\": {
        \"nvidia\": {
            \"path\": \"nvidia-container-runtime\",
            \"runtimeArgs\": []
        }
    },
    \"default-runtime\": \"nvidia\"
}
EOF
    sudo systemctl restart docker; \
  fi; \
  \
  echo '[3/6] cloning dusty-nv/jetson-containers...'; \
  if [ ! -d \$HOME/jetson-containers ]; then \
    git clone https://github.com/dusty-nv/jetson-containers.git \$HOME/jetson-containers; \
  fi; \
  cd \$HOME/jetson-containers; \
  \
  echo '[4/6] pulling llama.cpp container (sm_72 compatible)...'; \
  docker pull dustynv/llama_cpp:${JP_TAG}-cu126 || echo 'WARN: dustynv/llama_cpp pull failed; will retry on first run'; \
  \
  echo '[5/6] verifying GPU access in container...'; \
  docker run --runtime nvidia --rm dustynv/llama_cpp:${JP_TAG}-cu126 \
    bash -lc 'echo \"compute_cap=\$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader)\"' || \
    echo 'WARN: GPU smoke test failed; check nvidia-container-toolkit install'; \
  \
  echo '[6/6] final state:'; \
  echo \"  L4T: \$(cat /etc/nvidia/version 2>/dev/null || cat /proc/version)\"; \
  echo \"  CUDA: \$(nvcc --version 2>/dev/null | tail -1 || echo 'no nvcc in PATH')\"; \
  echo \"  Docker: \$(docker --version)\"; \
  echo \"  Default runtime: \$(docker info 2>/dev/null | grep 'Default Runtime' || echo 'unknown')\"; \
"

if [ "$WITH_OLLAMA" = "1" ]; then
  echo
  echo "=== Pulling Ollama (UX wrapper over llama.cpp) ==="
  ssh "$HOST" "docker pull dustynv/ollama:${JP_TAG} || echo 'WARN: dustynv/ollama pull failed'"
fi

echo
echo "=== LLM bootstrap complete. ==="
echo "Next:"
echo "  ./scripts/llm/run_llama_cpp.sh --help"
echo "  ./scripts/llm/run_llama_cpp.sh --hf <huggingface-gguf-repo> --gguf <file.gguf>"
