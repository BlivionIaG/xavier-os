#!/bin/bash
# One-command orchestrator for the full Phase 1 → Phase 2.1 → Phase 2.2 pipeline.
# Run this on Xavier after the manual recovery + re-flash is complete.
#
# What it does (in order):
#   1. Verifies Phase 1 is complete (L4T R35.6.1, CUDA 12.x runtime)
#   2. Runs post-flash setup (grow_rootfs, CUDA 12.4, NOPASSWD sudo)
#   3. Builds PyTorch 2.7+ from source against CUDA 12.4 (4-8 hours)
#   4. Builds 1Cat-VLLM AWQ kernels for sm_72 (30-60 min)
#   5. Downloads the AWQ model (Qwen2.5-7B-Instruct-AWQ, ~5 GB)
#   6. Starts the xavier_lite server (background, systemd if available)
#   7. Runs the benchmark (xavier_lite W4A16 vs llama.cpp Q4_0)
#   8. Prints summary + next steps
#
# Every step is idempotent: re-running skips completed steps.
# Each step logs to /tmp/xavier_lite_setup_<step>.log so you can
# tail -f in another terminal.
#
# Usage:
#   bash scripts/run_all_on_xavier.sh                      # do everything
#   bash scripts/run_all_on_xavier.sh --skip pytorch,bench  # skip some steps
#   bash scripts/run_all_on_xavier.sh --only kernels,model  # only do these
#   bash scripts/run_all_on_xavier.sh --help
#
# Prerequisites:
#   - Phase 1 re-flash to r35.6.1 complete (board boots, SSH works)
#   - the login account has NOPASSWD sudo (post-flash script handles this)
#   - ~20 GB free disk on NVMe (PyTorch build + kernel build + model)
#   - Internet access (for pip wheels, HuggingFace download)
#
# Total wall-clock time: 5-10 hours (mostly PyTorch build + kernel build)
# Total disk usage: ~15 GB after completion

set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
LOG_DIR="/tmp/xavier_lite_setup_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$LOG_DIR"
SKIP_STEPS=""
ONLY_STEPS=""

# ─── arg parsing ───────────────────────────────────────────────────────────────

usage() {
    sed -n '2,28p' "$0"
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip) SKIP_STEPS="$2"; shift 2 ;;
        --skip=*) SKIP_STEPS="${1#*=}"; shift ;;
        --only) ONLY_STEPS="$2"; shift 2 ;;
        --only=*) ONLY_STEPS="${1#*=}"; shift ;;
        --repo-dir) REPO_DIR="$2"; shift 2 ;;
        --repo-dir=*) REPO_DIR="${1#*=}"; shift ;;
        -h|--help) usage 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage 1 ;;
    esac
done

cd "$REPO_DIR"

# ─── helpers ──────────────────────────────────────────────────────────────────

should_run() {
    local step="$1"
    if [[ -n "$SKIP_STEPS" ]] && [[ ",$SKIP_STEPS," == *",$step,"* ]]; then
        echo "SKIP: $step (in --skip list)"
        return 1
    fi
    if [[ -n "$ONLY_STEPS" ]] && [[ ",$ONLY_STEPS," != *",$step,"* ]]; then
        echo "SKIP: $step (not in --only list)"
        return 1
    fi
    return 0
}

run_step() {
    local step="$1"
    local desc="$2"
    shift 2
    local log="$LOG_DIR/${step}.log"
    echo
    echo "=========================================="
    echo "  Step: $step — $desc"
    echo "  Log:  $log"
    echo "=========================================="
    if "$@" 2>&1 | tee "$log"; then
        echo "PASS: $step"
    else
        echo "FAIL: $step (see $log)"
        echo "Re-run with: $REPO_DIR/scripts/run_all_on_xavier.sh --skip $(echo "${PREV_STEPS:-}" | tr ' ' ',')"
        exit 1
    fi
    PREV_STEPS="${PREV_STEPS:-} $step"
}

# ─── step 1: verify Phase 1 ────────────────────────────────────────────────────

if should_run "verify"; then
    run_step "verify" "Confirm Phase 1 re-flash to r35.6.1 is complete" bash -c '
        set -euo pipefail
        if [[ ! -f /etc/nv_tegra_release ]]; then
            echo "FAIL: /etc/nv_tegra_release not found" >&2
            exit 1
        fi
        if ! grep -q "R35 (release), REVISION: 6.1" /etc/nv_tegra_release; then
            echo "FAIL: L4T is not R35.6.1. Current:" >&2
            cat /etc/nv_tegra_release >&2
            echo "Re-flash with: bash scripts/flash/reflash_r3561.sh" >&2
            exit 1
        fi
        echo "PASS: L4T R35.6.1 detected"
        /usr/local/cuda/bin/nvcc --version 2>&1 | grep -E "release|version" || true
    '
fi

# ─── step 2: post-flash setup ──────────────────────────────────────────────────

if should_run "post-flash"; then
    run_step "post-flash" "run scripts/post-install/post_flash_r3561.sh" \
        bash scripts/post-install/post_flash_r3561.sh
fi

# ─── step 3: build PyTorch ─────────────────────────────────────────────────────

if should_run "pytorch"; then
    if python3 -c "import torch; assert torch.cuda.is_available() and torch.version.cuda.split('.')[0] >= '12'" 2>/dev/null; then
        echo "SKIP: pytorch (already built with CUDA 12.x)"
    else
        run_step "pytorch" "build PyTorch 2.7.1 from source (4-8 hours)" \
            bash scripts/post-install/build_pytorch.sh
    fi
fi

# ─── step 4: build AWQ kernels ────────────────────────────────────────────────

if should_run "kernels"; then
    if python3 -c "from xavier_lite.kernels import HAS_KERNELS; assert HAS_KERNELS" 2>/dev/null; then
        echo "SKIP: kernels (already built)"
    else
        run_step "kernels" "build 1Cat-VLLM AWQ + FlashAttention-2 for sm_72" \
            bash scripts/post-install/build_awq_kernels.sh
    fi
fi

# ─── step 5: download model ────────────────────────────────────────────────────

if should_run "model"; then
    if find ~/.cache/huggingface -name "*qwen*" -type d 2>/dev/null | grep -q .; then
        echo "SKIP: model (Qwen2.5 already in HF cache)"
    else
        run_step "model" "download Qwen/Qwen2.5-7B-Instruct-AWQ from HF" \
            bash -c 'huggingface-cli download Qwen/Qwen2.5-7B-Instruct-AWQ'
    fi
fi

# ─── step 6: start server ──────────────────────────────────────────────────────

if should_run "server"; then
    if systemctl is-active --quiet xavier-lite 2>/dev/null; then
        echo "SKIP: server (systemd xavier-lite already active)"
    elif curl -fsS --max-time 2 http://localhost:8000/health >/dev/null 2>&1; then
        echo "SKIP: server (already responding on :8000)"
    else
        run_step "server" "start xavier_lite server (foreground, Ctrl+C to stop)" \
            timeout 60 bash xavier_lite/deploy/start.sh
    fi
fi

# ─── step 7: benchmark ────────────────────────────────────────────────────────

if should_run "bench"; then
    run_step "bench" "benchmark xavier_lite W4A16 vs llama.cpp Q4_0" \
        bash scripts/llm/bench_xavier_lite_vs_llama.sh
fi

# ─── summary ──────────────────────────────────────────────────────────────────

echo
echo "=========================================="
echo "  xavier_lite setup complete"
echo "=========================================="
echo "Logs:        $LOG_DIR"
echo "Repo:        $REPO_DIR"
echo "Model:       ~/.cache/huggingface/hub/  (Qwen2.5-7B-Instruct-AWQ)"
echo "Server:      bash $REPO_DIR/xavier_lite/deploy/start.sh"
echo "Systemd:     sudo systemctl enable --now xavier-lite"
echo "Monitor:     http://localhost:8000/metrics"
echo "Benchmark:   $REPO_DIR/docs/research/benchmarks/xavier_lite_vs_llama_cpp-*.txt"
echo "Runbook:     $REPO_DIR/docs/projects/post-recovery-runbook.md (now complete)"
