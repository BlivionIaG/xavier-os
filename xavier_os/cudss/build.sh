#!/usr/bin/env bash
# build.sh - build and test the cuDSS-compatible library (xavier_os/cudss) on the board.
#
# What it does: compiles the xavier_sparse core (sm_72 Cholesky + LDL^T) and the shim into libcudss.so.0,
# builds tests/t_cudss_abi against that shared library, checks that the shared object contains sm_72 SASS only,
# and runs the test. Nothing is installed; everything lands in ./build.
#
# Why: the vendor cuDSS ships no Xavier kernels (every launch fails with NO_KERNEL_IMAGE_FOR_DEVICE), so the
# board needs a locally built, API-compatible library. See docs/decisions/0023-cudss-compatible-shim.md.
#
# Usage: ./build.sh [--no-test]        (needs the board's CUDA 12.6 and g++-12; run as the board user)
# Exit: 0 built (and the test passed unless --no-test), 1 build or test failure, 2 usage/environment.
# Owner: CudaExtended.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
CORE="$ROOT/scripts/llm/xavier_sparse"
CUDA_HOME=${CUDA_HOME:-/usr/local/cuda-12.6}
HOST_CXX=${HOST_CXX:-/usr/bin/g++-12}
NVCC="$CUDA_HOME/bin/nvcc"
CUOBJDUMP="$CUDA_HOME/bin/cuobjdump"
BUILD="$HERE/build"
RUN_TEST=1
[[ "${1:-}" == "--no-test" ]] && RUN_TEST=0

[[ -x $NVCC ]] || { echo "no nvcc at $NVCC (set CUDA_HOME)" >&2; exit 2; }
# nvcc 12.6 refuses the board's default gcc 15; g++-12 is the supported host compiler and what CUDA 12.6 was
# validated with here.
[[ -x $HOST_CXX ]] || { echo "no host compiler at $HOST_CXX (set HOST_CXX)" >&2; exit 2; }
[[ -f $CORE/xavier_sparse.hpp && -f $CORE/xavier_sparse_cholesky.cu && -f $CORE/xavier_sparse_symbolic.cpp ]] || {
  echo "xavier_sparse sources not found under $CORE" >&2; exit 2; }
mkdir -p "$BUILD"

# shellcheck disable=SC2054  # -Wall,-Wextra is one -Xcompiler argument, the comma is intentional
FLAGS=(-std=c++17 -O2 -x cu -gencode=arch=compute_72,code=sm_72 --cudart shared -ccbin "$HOST_CXX"
       -Xcompiler -Wall,-Wextra -Xcompiler -fPIC
       -I"$HERE/include" -I"$CORE")

echo "== sha256 of the inputs"
sha256sum "$HERE/include/cudss.h" "$HERE/src/cudss.cpp" "$HERE/tests/t_cudss_abi.cpp" \
          "$CORE/xavier_sparse.hpp" "$CORE/xavier_sparse_cholesky.cu" "$CORE/xavier_sparse_symbolic.cpp"

echo "== building libcudss.so.0"
"$NVCC" "${FLAGS[@]}" -shared \
  "$CORE/xavier_sparse_symbolic.cpp" "$CORE/xavier_sparse_cholesky.cu" "$HERE/src/cudss.cpp" \
  -lcusolver -lcusparse \
  -o "$BUILD/libcudss.so.0"
ln -sf libcudss.so.0 "$BUILD/libcudss.so"

echo "== SASS in the shared object (must be sm_72 only)"
"$CUOBJDUMP" -lelf "$BUILD/libcudss.so.0" | grep -o 'sm_[0-9]*' | sort -u

echo "== exported cuDSS entry points"
nm -D --defined-only "$BUILD/libcudss.so.0" | grep -cE ' T cudss[A-Z]' | sed 's/^/symbols: /'

[[ $RUN_TEST -eq 1 ]] || { echo "built only (--no-test)"; exit 0; }

echo "== building and running the ABI test"
"$NVCC" "${FLAGS[@]}" "$HERE/tests/t_cudss_abi.cpp" -o "$BUILD/t_cudss_abi" \
  -L"$BUILD" -lcudss -Xlinker -rpath -Xlinker "\$ORIGIN" 
"$BUILD/t_cudss_abi"
