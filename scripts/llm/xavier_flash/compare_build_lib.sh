#!/usr/bin/env bash
# Purpose: build libxavier_flash.so, the native C ABI of forward.cu + backward.cu for sm_72 with the SHARED CUDA runtime, so that
#          compare_attention.py can dlopen it into a PyTorch process (same process, same libcudart, same stream).
# Why: the existing build produces only an executable self-test; a shared object is needed to call the ABI beside PyTorch.
# Usage: bash scripts/llm/xavier_flash/compare_build_lib.sh --out DIR      (DIR is created; an existing libxavier_flash.so is never replaced)
# Set XAVIER_FLASH_CCACHE=1 to use the installed isolated Xavier compiler-cache configuration (same as build_and_test.sh).
# Owner: Xavier OS. Compile and link only: the GPU, the PyTorch build lock and the active build tree are not used; temporary files are removed.
# Flags are those of build_and_test.sh (-O2, -gencode=arch=compute_72,code=sm_72, --cudart shared) plus -fPIC and -shared. NEVER use
# --cudart static here: the library would carry its own CUDA runtime instead of sharing torch's, and compare_attention.py refuses it.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
out=''
while (($#)); do
  case $1 in
    --out) [[ $# -ge 2 ]] || { echo '--out needs a directory' >&2; exit 2; }; out=$2; shift 2 ;;
    --help) echo "usage: ${0##*/} --out DIR"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n $out ]] || { echo "usage: ${0##*/} --out DIR" >&2; exit 2; }
[[ $(uname -m) == aarch64 ]] || { echo 'requires an aarch64 Linux CUDA build environment' >&2; exit 2; }
for tool in xavier-cuda-12.6-env nm readelf sha256sum; do command -v "$tool" >/dev/null || { echo "missing tool: $tool" >&2; exit 2; }; done
for f in xavier_flash.h forward.cu backward.cu; do [[ -r $HERE/$f ]] || { echo "missing source: $f" >&2; exit 2; }; done
mkdir -p -- "$out"
out=$(cd "$out" && pwd)
lib=$out/libxavier_flash.so
[[ ! -e $lib && ! -e $lib.build.txt ]] || { echo "refusing to overwrite $lib (or its build record); choose another --out" >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/xavier-flash-lib.XXXXXXXX")
cleanup() { trap '' INT TERM; rm -rf -- "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'source hashes:\n'
(cd "$HERE" && sha256sum xavier_flash.h forward.cu backward.cu) | tee "$work/sources.sha256"
xavier-cuda-12.6-env nvcc --version | tee "$work/nvcc.txt"
compiler=(nvcc)
if [[ ${XAVIER_FLASH_CCACHE:-0} == 1 ]]; then
  cache_env=${XAVIER_CCACHE_ENV:-$HOME/.local/share/xavier-ccache/env.sh}
  [[ -r $cache_env ]] || { echo "ccache configuration missing: $cache_env" >&2; exit 2; }
  # shellcheck source=/dev/null
  . "$cache_env"
  compiler=("$CMAKE_CUDA_COMPILER_LAUNCHER" nvcc)
fi
for source in forward backward; do
  xavier-cuda-12.6-env nice -n 10 "${compiler[@]}" --cudart shared -std=c++17 -O2 -gencode=arch=compute_72,code=sm_72 \
    -Xcompiler -fPIC -I"$HERE" -c "$HERE/$source.cu" -o "$work/$source.o"
done
xavier-cuda-12.6-env nice -n 10 nvcc --cudart shared -shared -gencode=arch=compute_72,code=sm_72 \
  -Xlinker -soname=libxavier_flash.so "$work/forward.o" "$work/backward.o" -o "$work/libxavier_flash.so"
# Verify what was built: both ABI symbols exported, dynamic dependency on the shared CUDA runtime, sm_72 device code embedded.
exports=$(nm -D --defined-only "$work/libxavier_flash.so")
for sym in xavier_fa_forward xavier_fa_backward; do
  grep -Eq " T $sym\$" <<<"$exports" || { echo "built library does not export $sym" >&2; exit 1; }
done
needed=$(readelf -d "$work/libxavier_flash.so" | grep NEEDED || true)
grep -Eq 'libcudart\.so\.12' <<<"$needed" || { echo "built library does not depend on libcudart.so.12 (static runtime?):" >&2; echo "$needed" >&2; exit 1; }
elfs=$(xavier-cuda-12.6-env cuobjdump -lelf "$work/libxavier_flash.so")
grep -q 'sm_72' <<<"$elfs" || { echo 'built library has no sm_72 device code:' >&2; echo "$elfs" >&2; exit 1; }
printf 'dynamic dependencies:\n%s\ndevice code:\n%s\n' "$needed" "$elfs"
{
  echo "built $(date -u +%Y-%m-%dT%H:%M:%SZ) by compare_build_lib.sh"
  cat "$work/sources.sha256" "$work/nvcc.txt"
  (cd "$work" && sha256sum libxavier_flash.so)
} >"$work/libxavier_flash.so.build.txt"
mv -- "$work/libxavier_flash.so" "$lib"
mv -- "$work/libxavier_flash.so.build.txt" "$lib.build.txt"
echo "built $lib"
echo 'GPU correctness was not tested here; run compare_attention.py --check-only first (see compare_README.md).'
