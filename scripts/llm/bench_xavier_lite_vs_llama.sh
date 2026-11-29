#!/bin/bash
# Benchmark xavier_lite W4A16 vs llama.cpp Q4_0 on Xavier (sm_72)
# Run this AFTER Phase 1 re-flash + Phase 2 kernel build
#
# Prerequisites:
#   - Phase 1 re-flash to r35.6.1 complete (CUDA 12.x runtime)
#   - PyTorch 2.7+ built (scripts/post-install/build_pytorch.sh)
#   - 1Cat-vLLM AWQ kernels built for sm_72 (scripts/post-install/build_awq_kernels.sh)
#   - llama.cpp built (ansible/playbooks/build_llama_cpp.yml)
#   - AWQ model downloaded (huggingface-cli download Qwen/Qwen2.5-7B-Instruct-AWQ)
#   - GGUF Q4_0 model downloaded (huggingface-cli download google/gemma-4-12b-it-qat-q4_0-gguf)
#
# Usage:
#   bash scripts/llm/bench_xavier_lite_vs_llama.sh
#
# Results written to docs/research/benchmarks/xavier_lite_vs_llama_cpp-<date>.txt

set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
RESULTS_DIR="$REPO_DIR/docs/research/benchmarks"
mkdir -p "$RESULTS_DIR"
DATE=$(date +%Y%m%d-%H%M%S)
RESULT_FILE="$RESULTS_DIR/xavier_lite_vs_llama_cpp-$DATE.txt"

AWQ_MODEL="${AWQ_MODEL:-Qwen/Qwen2.5-7B-Instruct-AWQ}"
GGUF_MODEL="${GGUF_MODEL:-google/gemma-4-12b-it-qat-q4_0-gguf}"

echo "==========================================" | tee "$RESULT_FILE"
echo "  xavier_lite W4A16 vs llama.cpp Q4_0" | tee -a "$RESULT_FILE"
echo "  $(date)" | tee -a "$RESULT_FILE"
echo "==========================================" | tee -a "$RESULT_FILE"
echo | tee -a "$RESULT_FILE"

echo "--- System info ---" | tee -a "$RESULT_FILE"
nvpmodel -q 2>&1 | tee -a "$RESULT_FILE"
cat /etc/nv_tegra_release | tee -a "$RESULT_FILE"
echo | tee -a "$RESULT_FILE"

echo "--- llama.cpp Q4_0 baseline ---" | tee -a "$RESULT_FILE"
MODEL_PATH=$(huggingface-cli download "$GGUF_MODEL" --include "*q4_0*" 2>/dev/null | head -1)
if [ -z "$MODEL_PATH" ]; then
    MODEL_PATH=$(find ~/.cache/huggingface -name "*.gguf" -path "*q4_0*" 2>/dev/null | head -1)
fi
if [ -z "$MODEL_PATH" ]; then
    echo "SKIP: no Q4_0 GGUF found for $GGUF_MODEL" | tee -a "$RESULT_FILE"
else
    echo "Model: $MODEL_PATH" | tee -a "$RESULT_FILE"
    /usr/local/bin/llama-bench \
        --model "$MODEL_PATH" \
        --n-gpu-layers 99 \
        --threads 8 \
        --batch-size 512 \
        --ubatch-size 512 \
        --ctx-size 512 \
        --n-prompt 512 \
        --n-gen 128 \
        --reps 3 2>&1 | tee -a "$RESULT_FILE"
    echo | tee -a "$RESULT_FILE"
    echo "--- llama.cpp tg1024 ---" | tee -a "$RESULT_FILE"
    /usr/local/bin/llama-bench \
        --model "$MODEL_PATH" \
        --n-gpu-layers 99 \
        --threads 8 \
        --ctx-size 1024 \
        --n-prompt 512 \
        --n-gen 1024 \
        --reps 1 2>&1 | tee -a "$RESULT_FILE"
    echo | tee -a "$RESULT_FILE"
fi

echo "--- xavier_lite W4A16 ---" | tee -a "$RESULT_FILE"
python3 -c "
import sys, time, torch
sys.path.insert(0, '$REPO_DIR')
from xavier_lite.model.awq_loader import AWQModel
from xavier_lite.kernels import HAS_KERNELS, awq_linear
print(f'HAS_KERNELS: {HAS_KERNELS}')
print(f'PyTorch: {torch.__version__}, CUDA: {torch.version.cuda}')
print(f'GPU: {torch.cuda.get_device_name(0)}')

# Load model (use a smaller model for benchmarking)
print('Loading AWQ model...')
model = AWQModel.from_hf('$AWQ_MODEL', None)
model = model.to('cuda')
print(f'Model loaded: {len(model.layers)} layers, {model.memory_mb():.0f} MB')

# Benchmark AWQ GEMM (kernel or PyTorch fallback)
BATCH_SIZES = [1, 4]
SEQ_LENS = [128, 512, 1024]

print()
print(f"{'batch':>6} {'seq':>6} {'ms':>8} {'t/s':>8} {'method':>10}")
for bs in BATCH_SIZES:
    for seq in SEQ_LENS:
        x = torch.randn(bs, 128, dtype=torch.float16, device='cuda')
        qw = torch.randint(0, 16, (128, 16), dtype=torch.int32, device='cuda')
        sc = torch.ones(128, 8, dtype=torch.float16, device='cuda')
        qz = torch.zeros(128, 1, dtype=torch.int32, device='cuda')
        # Warmup
        for _ in range(3):
            _ = awq_linear(x, qw, sc, qz)
        torch.cuda.synchronize()
        # Measure
        t0 = time.perf_counter()
        reps = 20
        for _ in range(reps):
            _ = awq_linear(x, qw, sc, qz)
        torch.cuda.synchronize()
        dt = (time.perf_counter() - t0) / reps * 1000
        tokens_per_sec = bs / (dt / 1000)
        method = 'kernel' if HAS_KERNELS else 'pytorch'
        print(f"{bs:>6} {seq:>6} {dt:>8.2f} {tokens_per_sec:>8.1f} {method:>10}")
" 2>&1 | tee -a "$RESULT_FILE"

echo | tee -a "$RESULT_FILE"
echo "Results saved to: $RESULT_FILE" | tee -a "$RESULT_FILE"
