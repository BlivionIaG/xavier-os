#!/usr/bin/env bash
# Purpose: build experimental native Xavier attention for CUDA 12.6 / sm_72 and run its independent GPU reference tests.
# Why: Xavier has no upstream FlashAttention-2 backend; this is not a complete FlashAttention or PyTorch integration claim.
# Usage: bash scripts/llm/xavier_flash/build_and_test.sh [--compile-only] [--wait] [--quick] [--sanitize memcheck|racecheck|initcheck|synccheck]...
# Repeat --sanitize to run multiple tools serially against the same compiled binary.
# Set XAVIER_FLASH_CCACHE=1 to use the installed isolated Xavier compiler-cache configuration. Run on Xavier under the R36 userland.
# Owner: Xavier OS. No system settings, modules, clocks or boot entries are changed; temporary files are removed on exit.
# GPU tests take the PyTorch build lock exclusively; --wait waits for its release. Build-only mode does not use the GPU or active build tree.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
compile_only=0 quick=0 wait_lock=0
sanitizers=()
while (($#)); do
  case $1 in
    --compile-only) compile_only=1; shift ;;
    --quick) quick=1; shift ;;
    --wait) wait_lock=1; shift ;;
    --sanitize) [[ $# -ge 2 && $2 =~ ^(memcheck|racecheck|initcheck|synccheck)$ ]] || { echo 'invalid sanitizer' >&2; exit 2; }; sanitizers+=("$2"); shift 2 ;;
    --help) echo "usage: ${0##*/} [--compile-only] [--wait] [--quick] [--sanitize memcheck|racecheck|initcheck|synccheck]"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ $compile_only == 0 || ${#sanitizers[@]} == 0 ]] || { echo '--compile-only cannot be combined with --sanitize' >&2; exit 2; }
[[ $(uname -m) == aarch64 ]] || { echo 'requires an aarch64 Linux CUDA build environment' >&2; exit 2; }
for f in xavier_flash.h forward.cu backward.cu selftest.cu; do [[ -r $HERE/$f ]] || { echo "missing source: $f" >&2; exit 2; }; done
if (( ! compile_only )); then
  lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
  [[ -f $lock && ! -L $lock ]] || { echo 'PyTorch build lock unavailable; refusing GPU execution' >&2; exit 2; }
  exec 9<"$lock"
  if ((wait_lock)); then flock -x 9; else flock -x -n 9 || { echo 'PyTorch build or archive active; refusing GPU execution' >&2; exit 2; }; fi
fi
work=$(mktemp -d "${TMPDIR:-/tmp}/xavier-flash.XXXXXXXX")
cleanup() { trap '' INT TERM; kill -TERM %% 2>/dev/null || true; wait 2>/dev/null || true; rm -rf -- "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'source hashes:\n'
(cd "$HERE" && sha256sum xavier_flash.h forward.cu backward.cu selftest.cu)
xavier-cuda-12.6-env nvcc --version
compiler=(nvcc)
if [[ ${XAVIER_FLASH_CCACHE:-0} == 1 ]]; then
  cache_env=${XAVIER_CCACHE_ENV:-$HOME/.local/share/xavier-ccache/env.sh}
  [[ -r $cache_env ]] || { echo "ccache configuration missing: $cache_env" >&2; exit 2; }
  # shellcheck source=/dev/null
  . "$cache_env"
  compiler=("$CMAKE_CUDA_COMPILER_LAUNCHER" nvcc)
fi
for source in forward backward selftest; do
  xavier-cuda-12.6-env nice -n 10 "${compiler[@]}" --cudart shared -std=c++17 -O2 -gencode=arch=compute_72,code=sm_72 \
    -I"$HERE" -c "$HERE/$source.cu" -o "$work/$source.o"
done
xavier-cuda-12.6-env nice -n 10 nvcc --cudart shared -gencode=arch=compute_72,code=sm_72 \
  "$work/forward.o" "$work/backward.o" "$work/selftest.o" -o "$work/selftest"
xavier-cuda-12.6-env cuobjdump -lelf "$work/selftest"
if ((compile_only)); then echo 'Compiled and linked; GPU correctness was not tested.'; exit 0; fi
# Fail closed if thermal or RAM data is unavailable. These match cuda-extended's safety thresholds.
sensors() {
  local f value max=0
  for f in /sys/class/thermal/thermal_zone*/temp; do
    [[ -r $f ]] || continue
    value=$(<"$f") || continue
    [[ $value =~ ^[0-9]+$ ]] && ((value > max)) && max=$value
  done
  TEMP_MC=$max
  RAM_PCT=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; h=1} END{if (t>0 && h) print int((t-a)*100/t); else print -1}' /proc/meminfo)
}
args=()
if ((quick || ${#sanitizers[@]})); then args+=(--quick); fi
if ((${#sanitizers[@]} == 0)); then sanitizers=(''); fi
for sanitizer in "${sanitizers[@]}"; do
  sensors
  ((TEMP_MC > 0 && TEMP_MC < 70000 && RAM_PCT >= 0 && RAM_PCT < 92)) || { echo "unsafe or unreadable sensors: temperature=${TEMP_MC}mC RAM=${RAM_PCT}%" >&2; exit 2; }
  cmd=(xavier-cuda-12.6-env "$work/selftest" "${args[@]}")
  if [[ -n $sanitizer ]]; then
    echo "=== compute-sanitizer $sanitizer ==="
    cmd=(xavier-cuda-12.6-env compute-sanitizer --tool "$sanitizer" --error-exitcode 9 "$work/selftest" "${args[@]}")
  fi
  timeout --kill-after=10 900 "${cmd[@]}" &
  child=$!
  aborted=0
  while [[ -n $(jobs -rp) ]]; do
    sensors
    if ((TEMP_MC <= 0 || TEMP_MC >= 75000 || RAM_PCT < 0 || RAM_PCT >= 92)); then
      echo "safety abort: temperature=${TEMP_MC}mC RAM=${RAM_PCT}%" >&2
      aborted=1
      kill -TERM %% 2>/dev/null || true
      break
    fi
    sleep 1
  done
  set +e
  wait "$child"
  rc=$?
  set -e
  ((aborted == 0)) || exit 1
  ((rc == 0)) || exit "$rc"
done
