#!/usr/bin/env bash
# Reproducible real-world LLM inference build & head-to-head benchmark
# comparing native CUDA 12.6 vs opt-in CUDA 13.0.2 (volta-forever) on Xavier.
#
# Run on the Xavier board.
set -euo pipefail

LLAMA_SRC="${LLAMA_SRC:-$HOME/llama.cpp-cuda126}"
BUILD_DIR="${BUILD_DIR:-/var/tmp/llama-cuda13-build}"
MODEL="${MODEL:-/mnt/llm-models/Llama-3.2-3B-Instruct-Q4_K_M.gguf}"
CUDA12_BENCH="${CUDA12_BENCH:-$LLAMA_SRC/build/bin/llama-bench}"
FORCE_CUBLAS="${FORCE_CUBLAS:-ON}"
KEEP_BUILD="${KEEP_BUILD:-0}"

if [[ ! -f "$LLAMA_SRC/CMakeLists.txt" ]]; then
    echo "ERROR: llama.cpp source tree not found at $LLAMA_SRC" >&2
    exit 1
fi
if [[ ! -r "$MODEL" ]]; then
    echo "ERROR: GGUF model not readable at $MODEL" >&2
    exit 1
fi

# Binaries compiled with -arch=sm_75 bake __launch_bounds__ for Turing warps/block;
# advertise 7.5 to the host runtime so host launch heuristics match the compiled cubin.
export VF_CAPABILITY="${VF_CAPABILITY:-7.5}"

cma_kb() {
    awk '/^CmaFree:/ { print $2; exit }' /proc/meminfo 2>/dev/null || echo 0
}

echo "=== [1/4] Configuring & building llama-bench + llama-cli with xavier-nvcc-13 (CUDA 13.0.2) ==="
rm -rf "$BUILD_DIR"
cmake -S "$LLAMA_SRC" -B "$BUILD_DIR" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER=/usr/bin/cc \
    -DCMAKE_CXX_COMPILER=/usr/bin/c++ \
    -DCMAKE_CUDA_COMPILER=/usr/local/bin/xavier-nvcc-13 \
    -DCUDAToolkit_ROOT=/opt/cuda-13.0 \
    -DCMAKE_CUDA_ARCHITECTURES=75 \
    -DCMAKE_CUDA_RUNTIME_LIBRARY=Shared \
    -DCMAKE_CUDA_FLAGS="-Xcompiler=-mno-outline-atomics" \
    -DGGML_NATIVE=OFF \
    -DGGML_CPU_ARM_ARCH=armv8.2-a+fp16 \
    -DGGML_CUDA=ON \
    -DGGML_CUDA_FORCE_CUBLAS="$FORCE_CUBLAS" \
    -DGGML_CUDA_FA=ON \
    -DGGML_CUDA_FA_ALL_QUANTS=OFF \
    -DGGML_CUDA_FA_QUANTS="q4_0-q4_0;q8_0-q8_0;f16-f16;bf16-bf16" \
    -DGGML_CUDA_GRAPHS=ON \
    -DGGML_CUDA_NCCL=OFF \
    -DCMAKE_EXE_LINKER_FLAGS="-Wl,-rpath-link,/opt/cuda-13.0/lib64:/opt/volta-forever/forward" \
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-rpath-link,/opt/cuda-13.0/lib64:/opt/volta-forever/forward" \
    -DLLAMA_BUILD_TESTS=OFF \
    -DLLAMA_BUILD_EXAMPLES=OFF
cmake --build "$BUILD_DIR" --target llama-bench llama-cli -j"$(nproc)"

echo "=== [2/4] Verifying CUDA 13 dynamic linkage on libggml-cuda.so ==="
readelf -d "$BUILD_DIR/bin/libggml-cuda.so" | grep NEEDED

echo "=== [3/4] Real-world llama-cli generation under xavier-cuda-13-env ==="
cma_before="$(cma_kb)"
LD_LIBRARY_PATH="$BUILD_DIR/bin${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    /usr/local/bin/xavier-cuda-13-env "$BUILD_DIR/bin/llama-cli" \
    -m "$MODEL" -ngl 99 -n 64 --temp 0 --seed 42 --no-display-prompt \
    -p "Explain how NVIDIA Volta Tensor Cores accelerate FP16 matrix multiplication in two sentences." \
    </dev/null

echo "=== [4/4] Head-to-head llama-bench (CUDA 12.6 vs CUDA 13.0.2) ==="
if [[ -x "$CUDA12_BENCH" ]]; then
    echo "--- Native CUDA 12.6.85 ($CUDA12_BENCH) ---"
    LD_LIBRARY_PATH="$(dirname "$CUDA12_BENCH"):/usr/local/cuda-12.6/lib64:${LD_LIBRARY_PATH:-}" \
        "$CUDA12_BENCH" -m "$MODEL" -ngl 99 -fa 1 -p 512 -n 128 -r 2
fi

echo "--- Opt-in CUDA 13.0.2 via volta-forever ($BUILD_DIR/bin/llama-bench) ---"
LD_LIBRARY_PATH="$BUILD_DIR/bin${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    /usr/local/bin/xavier-cuda-13-env "$BUILD_DIR/bin/llama-bench" \
    -m "$MODEL" -ngl 99 -fa 1 -p 512 -n 128 -r 2

cma_after="$(cma_kb)"
echo "CmaFree: before=${cma_before} KiB after=${cma_after} KiB delta=$((cma_after - cma_before)) KiB"

if [[ "$KEEP_BUILD" != "1" ]]; then
    rm -rf "$BUILD_DIR"
fi
