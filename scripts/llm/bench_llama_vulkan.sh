#!/usr/bin/env bash
# bench_llama_vulkan.sh - E0 (report 11): llama.cpp Vulkan vs CUDA 12.2 on Jetson AGX Xavier.
# Run on the board (use nohup setsid; the build takes ~1 h):
#   ssh xavier 'bash -s' < scripts/llm/bench_llama_vulkan.sh
# Idempotent: skips steps whose outputs exist. Does NOT change nvpmodel/clocks, no reboot.
# Layout: ~/llama.cpp-vulkan/{src,vkhdr,shaderc,sdk,build,logs}. CUDA tree is only read.
# Stock NVIDIA Tegra Vulkan ICD (/etc/vulkan/icd.d/nvidia_icd.json, API 1.3.212) is used.
set -euo pipefail
ROOT=$HOME/llama.cpp-vulkan; SDK=$ROOT/sdk; LOGS=$ROOT/logs
CMAKE=$HOME/tools/cmake-3.30.5-linux-aarch64/bin/cmake
CUDA_BENCH=$HOME/llama.cpp-cuda122/build-default/bin
MODELS=/mnt/llm-models
mkdir -p "$ROOT" "$LOGS"; cd "$ROOT"

[ -d src/.git ] || git clone -q --no-hardlinks "$HOME/llama.cpp-cuda122/src" src   # commit aa75ff323
[ -d vkhdr/.git ] || git clone -q --depth 1 --branch v1.3.296 https://github.com/KhronosGroup/Vulkan-Headers.git vkhdr
if [ ! -x "$SDK/bin/glslc" ]; then   # apt glslang 8.13 is too old; build shaderc (glslc) from source
  rm -rf shaderc; git clone -q --depth 1 https://github.com/google/shaderc.git shaderc
  (cd shaderc && python3 utils/git-sync-deps >/dev/null)
  nice -n 10 "$CMAKE" -S shaderc -B shaderc/build -DCMAKE_BUILD_TYPE=Release -DSHADERC_SKIP_TESTS=ON \
    -DSHADERC_SKIP_EXAMPLES=ON -DCMAKE_INSTALL_PREFIX="$SDK"
  nice -n 10 "$CMAKE" --build shaderc/build -j4 --target glslc_exe
  mkdir -p "$SDK/bin"; cp shaderc/build/glslc/glslc "$SDK/bin/"
fi
if [ ! -d "$SDK/share/cmake/SPIRV-Headers" ] && [ ! -d "$SDK/lib/cmake/SPIRV-Headers" ]; then   # llama.cpp needs find_package(SPIRV-Headers)
  "$CMAKE" -S shaderc/third_party/spirv-headers -B shaderc/build-sh -DCMAKE_INSTALL_PREFIX="$SDK"
  "$CMAKE" --install shaderc/build-sh
fi
if [ ! -x build/bin/llama-bench ] || [ ! -x build/bin/llama-cli ]; then
  export CPLUS_INCLUDE_PATH="$SDK/include"   # ggml-vulkan includes <spirv/unified1/spirv.hpp>, not added by its CMake
  nice -n 10 "$CMAKE" -S src -B build -DCMAKE_BUILD_TYPE=Release -DGGML_VULKAN=ON \
    -DCMAKE_PREFIX_PATH="$SDK" -DVulkan_INCLUDE_DIR="$ROOT/vkhdr/include" -DVulkan_GLSLC_EXECUTABLE="$SDK/bin/glslc"
  nice -n 10 "$CMAKE" --build build -j4 --target llama-bench llama-cli
fi

{ date; nvpmodel -q 2>/dev/null | head -2; cat /sys/devices/gpu.0/devfreq/17000000.gv11b/cur_freq;
  cat /sys/devices/virtual/thermal/thermal_zone*/temp | tr '\n' ' '; echo; vulkaninfo 2>/dev/null; } > "$LOGS/env.txt" || true

MODELS_LIST="Qwen3-8B-Q4_K_M Qwen2.5-7B-Instruct-Q4_K_M Llama-3.2-3B-Instruct-Q4_K_M"  # gate model first
for m in $MODELS_LIST; do
  f=$(ls "$MODELS"/$m*.gguf | head -1)
  for fa in 0 1; do
    for be in cuda vulkan; do
      out=$LOGS/$m.$be.fa$fa.txt; [ -s "$out" ] && continue
      if [ $be = cuda ]; then
        bin=$CUDA_BENCH/llama-bench; pre="cuda12-env"
      else bin=$ROOT/build/bin/llama-bench; pre=""; fi
      $pre "$bin" -m "$f" -ngl 99 -fa $fa -p 512 -n 128 -r 3 -o md > "$out" 2>&1 || true
    done
  done
  # correctness: greedy 32 tokens, both backends
  for be in cuda vulkan; do
    [ $be = cuda ] && bin=$CUDA_BENCH/llama-cli || bin=$ROOT/build/bin/llama-cli
    [ $be = cuda ] && pre="cuda12-env" || pre=""
    $pre "$bin" -m "$f" -ngl 99 -st --simple-io --no-display-prompt -s 1 --temp 0 -n 32 -p "The capital of France is" \
      > "$LOGS/$m.$be.gen.txt" 2> "$LOGS/$m.$be.gen.err" < /dev/null || true
  done
done
echo "logs in $LOGS"
