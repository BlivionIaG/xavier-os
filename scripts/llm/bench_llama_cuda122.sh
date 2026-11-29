#!/usr/bin/env bash
# scripts/llm/bench_llama_cuda122.sh
#
# Purpose: Reproduce the llama.cpp CUDA 12.2 vs CUDA 11.4 (container) benchmark on
#          the Jetson AGX Xavier: build llama.cpp natively with the opt-in CUDA 12.2
#          toolkit (default + GGML_CUDA_FORCE_MMQ builds), fetch GGUFs, run
#          llama-bench for both builds and for the stock dustynv/llama_cpp container,
#          and sample tegrastats around each run.
#
# Why: ADR 0004 installed CUDA 12.2 beside the stock stack; we need measured evidence
#      that a modern llama.cpp builds with gcc 9.4 + nvcc 12.2 at sm_72 and what it
#      does to tok/s vs the CUDA 11.4 / llama.cpp b3642 container. Report:
#      docs/research/benchmarks/llama-cpp-cuda122-20261111.md.
#
# Usage:
#   XAVIER_HOST=xavier ./scripts/llm/bench_llama_cuda122.sh            # build + download + bench
#   XAVIER_HOST=xavier ./scripts/llm/bench_llama_cuda122.sh build      # only build
#   XAVIER_HOST=xavier ./scripts/llm/bench_llama_cuda122.sh models     # only download GGUFs
#   XAVIER_HOST=xavier ./scripts/llm/bench_llama_cuda122.sh bench      # only benchmarks
#   XAVIER_HOST=xavier ./scripts/llm/bench_llama_cuda122.sh server     # llama-server -np 4 -c 16384 smoke test
#   LLAMA_REF=aa75ff323 BENCH_REPS=3 ./scripts/llm/bench_llama_cuda122.sh bench
#
# Idempotent: existing clone/builds/models are reused (delete
# ~/llama.cpp-cuda122/build-* to force a rebuild). Results land on the board in
# ~/llama.cpp-cuda122/results/<UTC-stamp>/ (llama-bench md output, tegrastats logs,
# env.txt with nvpmodel -q / jetson_clocks --show). Copy them off with scp if wanted.
#
# Safety: does NOT change nvpmodel, jetson_clocks, boot chain or kernel modules; it
# only records them. No reboot. Builds use -j${BUILD_JOBS} (default 4; the 32 GB RAM is
# shared with the GPU). Needs `cuda12-env` / /usr/local/cuda-12.2 from the xavier_cuda
# Ansible role.
#
# Env: XAVIER_HOST or XOS_BOARD_HOST (no default; an ssh alias or user@host),
#      LLAMA_REF (default aa75ff323 = master 2026-11-10, b12270-12),
#      BUILD_JOBS (4), BENCH_REPS (3), MODEL_DIR (/mnt/llm-models),
#      BASELINE_IMAGE (dustynv/llama_cpp:r35.4.1), BENCH_MODELS (space separated file
#      names inside MODEL_DIR; default = all models this script downloads).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
STEP="${1:-all}"
export LLAMA_REF="${LLAMA_REF:-aa75ff323}"
export BUILD_JOBS="${BUILD_JOBS:-4}"
export BENCH_REPS="${BENCH_REPS:-3}"
export MODEL_DIR="${MODEL_DIR:-/mnt/llm-models}"
export BASELINE_IMAGE="${BASELINE_IMAGE:-dustynv/llama_cpp:r35.4.1}"
export BENCH_MODELS="${BENCH_MODELS:-}"
export STEP

case "$STEP" in all|build|models|bench|server) ;; *) echo "usage: $0 [all|build|models|bench|server]" >&2; exit 2;; esac

# Everything below runs on the board. Variables above are forwarded explicitly.
ssh "$HOST" \
  "LLAMA_REF='$LLAMA_REF' BUILD_JOBS='$BUILD_JOBS' BENCH_REPS='$BENCH_REPS' MODEL_DIR='$MODEL_DIR' BASELINE_IMAGE='$BASELINE_IMAGE' BENCH_MODELS='$BENCH_MODELS' STEP='$STEP' bash -s" <<'REMOTE'
set -euo pipefail

ROOT="$HOME/llama.cpp-cuda122"
SRC="$ROOT/src"
CMAKE_VER=3.30.5
CMAKE_DIR="$HOME/tools/cmake-${CMAKE_VER}-linux-aarch64"
CUDA=/usr/local/cuda-12.2

# name|HF repo|file  (Qwen3 / Gemma 3 are newer than the b3642 container; they are
# attempted on the container too and the failure is recorded.)
MODELS=(
  "bartowski/Llama-3.2-3B-Instruct-GGUF|Llama-3.2-3B-Instruct-Q4_K_M.gguf"
  "Qwen/Qwen3-8B-GGUF|Qwen3-8B-Q4_K_M.gguf"
  "bartowski/Qwen2.5-7B-Instruct-GGUF|Qwen2.5-7B-Instruct-Q4_K_M.gguf"
  "Qwen/Qwen2.5-Coder-3B-Instruct-GGUF|qwen2.5-coder-3b-instruct-q4_k_m.gguf"
  "bartowski/Qwen2.5-14B-Instruct-GGUF|Qwen2.5-14B-Instruct-Q4_K_M.gguf"
  "ggml-org/gemma-3-12b-it-GGUF|gemma-3-12b-it-Q4_K_M.gguf"
)

cuda_env() {
  export PATH="$CMAKE_DIR/bin:$CUDA/bin:$PATH"
  export LD_LIBRARY_PATH="$CUDA/compat:$CUDA/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export CUDA_PATH="$CUDA"
}

do_build() {
  mkdir -p "$ROOT" "$HOME/tools"
  if [ ! -x "$CMAKE_DIR/bin/cmake" ]; then
    # Ubuntu 20.04's apt cmake is 3.16 (assumed too old for CUDA 12; not tried). Use the upstream
    # aarch64 tarball in ~/tools: no system change.
    curl -fsSL -o "$HOME/tools/cmake.tgz" \
      "https://github.com/Kitware/CMake/releases/download/v${CMAKE_VER}/cmake-${CMAKE_VER}-linux-aarch64.tar.gz"
    tar -C "$HOME/tools" -xzf "$HOME/tools/cmake.tgz"
  fi
  [ -d "$SRC/.git" ] || git clone https://github.com/ggml-org/llama.cpp "$SRC"
  git -C "$SRC" cat-file -e "${LLAMA_REF}^{commit}" 2>/dev/null || git -C "$SRC" fetch origin
  git -C "$SRC" checkout -q "$LLAMA_REF"
  echo "llama.cpp: $(git -C "$SRC" log -1 --format='%H %cd') $(git -C "$SRC" describe --tags 2>/dev/null)"
  cuda_env
  for variant in default mmq; do
    bdir="$ROOT/build-$variant"
    if [ -x "$bdir/bin/llama-bench" ] && [ -x "$bdir/bin/llama-server" ]; then
      echo "build-$variant: present, skipping"; continue
    fi
    extra=()
    [ "$variant" = mmq ] && extra+=(-DGGML_CUDA_FORCE_MMQ=ON)
    cmake -S "$SRC" -B "$bdir" -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON \
      -DCMAKE_CUDA_ARCHITECTURES=72 -DGGML_NATIVE=OFF -DLLAMA_CURL=OFF \
      -DCMAKE_CUDA_COMPILER="$CUDA/bin/nvcc" "${extra[@]}"
    ( time cmake --build "$bdir" -j"$BUILD_JOBS" --target llama-bench llama-server llama-cli ) \
      2>&1 | tee "$ROOT/build-$variant.log" | tail -n 5
  done
}

do_models() {
  mkdir -p "$MODEL_DIR"
  for m in "${MODELS[@]}"; do
    repo="${m%%|*}"; f="${m##*|}"
    # -C - resumes, so a partial file from an interrupted run is completed.
    curl -fL -C - --retry 5 -o "$MODEL_DIR/$f" "https://huggingface.co/$repo/resolve/main/$f"
  done
  ls -l "$MODEL_DIR"
}

# run "$@" with output tee'd to $1 and tegrastats sampled (1 s) into ${1%.md}.tegrastats
run_sampled() {
  local out="$1"; shift
  sudo tegrastats --interval 1000 --logfile "${out%.md}.tegrastats" >/dev/null 2>&1 &
  local tpid=$!
  sleep 2
  # llama.cpp logs (ggml_cuda_init, load errors) go to stderr; keep them in the same file
  "$@" 2>&1 | tee "$out" || true
  sudo pkill -x tegrastats || true
  wait "$tpid" 2>/dev/null || true
  sleep 1
}

do_bench() {
  cuda_env
  OUT="$ROOT/results/$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$OUT"
  { echo "# nvpmodel -q"; nvpmodel -q 2>&1; echo; echo "# jetson_clocks --show (read-only)"; sudo jetson_clocks --show 2>&1
    echo; echo "# GPU devfreq cur/max (Hz)"; sudo cat /sys/devices/17000000.gv11b/devfreq/17000000.gv11b/{cur_freq,max_freq}
    echo; echo "# llama.cpp"; git -C "$SRC" log -1 --format='%H %cd'; echo; free -m
    echo; echo "# nvcc"; "$CUDA/bin/nvcc" --version | tail -n 2; } > "$OUT/env.txt"
  read -r -a files <<<"${BENCH_MODELS:-}"
  if [ ${#files[@]} -eq 0 ]; then for m in "${MODELS[@]}"; do files+=("${m##*|}"); done; fi
  for f in "${files[@]}"; do
    [ -f "$MODEL_DIR/$f" ] || { echo "skip $f (not downloaded)"; continue; }
    base="${f%.gguf}"
    # variants: default build | same binary with GGML_CUDA_DISABLE_FUSION=1 | FORCE_MMQ build
    for variant in default default-nofusion mmq; do
      bdir="$ROOT/build-${variant%-nofusion}"
      [ -x "$bdir/bin/llama-bench" ] || { echo "skip $variant (not built)"; continue; }
      envs=(A=1); [ "$variant" = default-nofusion ] && envs=(GGML_CUDA_DISABLE_FUSION=1)
      # Drop the page cache (model download/previous run) so unified memory is not double-counted.
      sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
      # This vintage has -lm (load mode) instead of --mmap 0|1; -lm none == no mmap.
      # NB: GGML_CUDA_NO_VMM is a compile-time option (-DGGML_CUDA_NO_VMM=ON), not an env var; the
      # env var some third-party READMEs use is a no-op, so it is not set here.
      run_sampled "$OUT/$base.$variant.md" \
        env "${envs[@]}" "$bdir/bin/llama-bench" -m "$MODEL_DIR/$f" -ngl 99 -fa 0,1 -p 512 -n 128 \
          -r "$BENCH_REPS" -t 4 -lm none -o md
    done
    # Baseline: container llama.cpp b3642 / CUDA 11.4; it still has -mmp 0|1.
    sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
    run_sampled "$OUT/$base.container114.md" \
      docker run --rm --runtime nvidia -v "$MODEL_DIR:/models:ro" "$BASELINE_IMAGE" \
        llama-bench -m "/models/$f" -ngl 99 -fa 0,1 -p 512 -n 128 -r "$BENCH_REPS" -t 4 -mmp 0 -o md
  done
  echo "results: $OUT (on $HOSTNAME)"
}

# llama-server smoke test: -np 4 -c 16384, then 1 and 4 concurrent /completion requests.
do_server() {
  cuda_env
  local model="$MODEL_DIR/Qwen3-8B-Q4_K_M.gguf" out="$ROOT/results/server-$(date -u +%Y%m%dT%H%M%SZ)"
  mkdir -p "$out"
  cat > "$ROOT/server_test.py" <<'PY'
import json, time, threading, urllib.request
URL = "http://127.0.0.1:8099/completion"
def req(i, out):
    body = json.dumps({"prompt": "Write a short story about robot number %d who learns to paint. Begin:" % i,
                       "n_predict": 96, "temperature": 0.7, "cache_prompt": False}).encode()
    t = time.time()
    r = json.load(urllib.request.urlopen(urllib.request.Request(URL, body, {"Content-Type": "application/json"}), timeout=300))
    out[i] = (time.time() - t, r["timings"]["predicted_n"], r["timings"]["predicted_per_second"])
def run(n):
    out = {}
    ths = [threading.Thread(target=req, args=(i, out)) for i in range(n)]
    t = time.time(); [x.start() for x in ths]; [x.join() for x in ths]; wall = time.time() - t
    tok = sum(v[1] for v in out.values())
    print("concurrent=%d wall=%.1fs gen_tokens=%d aggregate=%.2f tok/s per-request tg=%s"
          % (n, wall, tok, tok / wall, [round(v[2], 2) for v in out.values()]))
run(1); run(4)
PY
  sync; echo 3 | sudo tee /proc/sys/vm/drop_caches >/dev/null
  sudo tegrastats --interval 1000 --logfile "$out/server.tegrastats" >/dev/null 2>&1 &
  local tpid=$!
  "$ROOT/build-default/bin/llama-server" -m "$model" -ngl 99 -np 4 -c 16384 -lm none -t 4 \
    --host 127.0.0.1 --port 8099 > "$out/server.log" 2>&1 &
  local spid=$!
  for _ in $(seq 1 90); do curl -sf http://127.0.0.1:8099/health >/dev/null && break; sleep 2; done
  python3 "$ROOT/server_test.py" | tee "$out/server.result"
  free -m | tee -a "$out/server.result"
  kill "$spid" || true; sudo pkill -x tegrastats || true
  wait "$spid" "$tpid" 2>/dev/null || true
  echo "results: $out"
}

case "$STEP" in
  build)  do_build ;;
  models) do_models ;;
  bench)  do_bench ;;
  server) do_server ;;
  all)    do_build; do_models; do_bench; do_server ;;
esac
REMOTE
