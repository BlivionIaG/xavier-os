#!/usr/bin/env bash
# build.sh - build ONNX Runtime 1.22.0 with the CUDA execution provider for the Xavier (sm_72).
#
# Why: microsoft/onnxruntime was removed from GitHub on 2026-11-17 and the only aarch64 wheel on PyPI
# (onnxruntime-gpu 1.32.0) is built against CUDA 13, which dropped sm_72. The source tarball is fetched
# from Software Heritage instead (same tree, flat tarball cooked from the SWH vault), one patch moves the
# Eigen download hash to the value the current Eigen tarball hashes to, and the rest is a plain build.py run.
#
# Two Arch toolchain quirks: the system absl/re2 headers do not match the bundled sources, so the bundled copies
# are used (CMAKE_DISABLE_FIND_PACKAGE_*); and Arch's g++-12 driver does not pull the outline-atomics helpers out of
# libgcc.a for the shared libraries, so -lgcc is appended to every C++ and CUDA link (providers_cuda.so is linked by
# the CUDA rule). Without that, the libonnxruntime link fails on __aarch64_cas4_acq and
# libonnxruntime_providers_cuda.so loads with an undefined __aarch64_swp4_sync.
#
# Usage: build.sh [--prefix DIR] [--jobs N] [--clean] [--source DIR] [--work DIR] [--build-dir DIR] [--venv DIR]
#   --prefix    install prefix for libonnxruntime + headers + the wheel (default /opt/ort-1.22-cuda)
#   --jobs      parallel jobs (default 4; the board runs MODE_15W_DESKTOP)
#   --clean     remove the build directory first
#   --source    reuse an extracted source tree instead of downloading (patches are not applied then)
#   --work      work directory for the tarball and the extracted source (default /var/tmp/ort-src)
#   --build-dir CMake build directory (default /var/tmp/ort-build); a second run reuses it incrementally
#   --venv      a Python venv to pip-install the built wheel into (needs numpy and onnx; sympy + coloredlogs are added)
# A source tree whose patches already match is reused instead of re-extracted, so a rerun only rebuilds what
# changed. The build interpreter is the venv's python when --venv is given (the wheel must match its CPython).
# Owner: OrtCuda.
set -euo pipefail

PREFIX=/opt/ort-1.22-cuda
JOBS=4
CLEAN=0
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SRC=""
SWH_URL="https://archive.softwareheritage.org/api/1/vault/flat/swh:1:dir:edc8b6174f009f9919aed0a3920624688325275d/raw/"
TARBALL_SHA256=0ba3e50e32556b28009671ee1cc8779f9ab03e4801e13733cf859d3dc321e214
ORT_VERSION=1.22.0
CUDA_HOME=${CUDA_HOME:-/usr/local/cuda-12.6}
HOST_CXX=${HOST_CXX:-/usr/bin/g++-12}
WORK=${WORK:-/var/tmp/ort-src}
BUILD_DIR=${BUILD_DIR:-/var/tmp/ort-build}
VENV=""

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX=$2; shift 2 ;;
    --jobs) JOBS=$2; shift 2 ;;
    --clean) CLEAN=1; shift ;;
    --source) SRC=$2; shift 2 ;;
    --work) WORK=$2; shift 2 ;;
    --build-dir) BUILD_DIR=$2; shift 2 ;;
    --venv) VENV=$2; shift 2 ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

log() { printf '%s %s\n' "$(date -u +%H:%M:%SZ)" "$*"; }

# The install prefix must be writable by the invoking user: /opt is root-owned on Arch, so create the prefix once
# with sudo (e.g. sudo install -d -o "$(id -un)" -g "$(id -gn)" /opt/ort-1.22-cuda) or pass --prefix.
if [ "$(id -u)" -ne 0 ]; then
  if [ -e "$PREFIX" ]; then
    [ -w "$PREFIX" ] || { echo "build.sh: $PREFIX is not writable by $(id -un); create it with: sudo install -d -o $(id -un) -g $(id -gn) $PREFIX" >&2; exit 1; }
  else
    [ -w "$(dirname "$PREFIX")" ] || { echo "build.sh: cannot create $PREFIX (parent not writable); create it with: sudo install -d -o $(id -un) -g $(id -gn) $PREFIX" >&2; exit 1; }
  fi
fi

# A source tree with the current patch set is reused; only a missing tree or a changed patch set re-extracts.
PATCH_HASH=$(cat "$HERE"/patches/*.patch | sha256sum | cut -d' ' -f1)
if [ -z "$SRC" ]; then
  SRC=$WORK/src
  mkdir -p "$WORK"
  STAMP=$SRC/.xavier-ort-patches
  if [ -f "$STAMP" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$PATCH_HASH" ]; then
    log "reusing the patched source tree at $SRC"
  else
    if [ ! -f "$WORK/ort-$ORT_VERSION.tar.gz" ]; then
      log "downloading the Software Heritage flat tarball"
      curl -fLsS -o "$WORK/ort-$ORT_VERSION.tar.gz" "$SWH_URL"
    fi
    echo "$TARBALL_SHA256  $WORK/ort-$ORT_VERSION.tar.gz" | sha256sum -c -
    rm -rf "$SRC"
    mkdir -p "$SRC"
    tar -xzf "$WORK/ort-$ORT_VERSION.tar.gz" -C "$SRC" --strip-components=1
    log "applying the patches (Eigen archive hash, pybind11 3 for CPython 3.14, CUDA int32 DequantizeLinear, DynamicQuantizeLinear + uint8 MatMulInteger, QLinearMatMul)"
    for p in "$HERE"/patches/*.patch; do patch -p1 -d "$SRC" < "$p"; done
    echo "$PATCH_HASH" > "$STAMP"
  fi
fi

[ "$CLEAN" = 1 ] && rm -rf "$BUILD_DIR"
BUILD=$BUILD_DIR

BUILD_PYTHON=$VENV/bin/python
[ -x "$BUILD_PYTHON" ] || BUILD_PYTHON=python3

export CC=/usr/bin/gcc-12
export CXX=$HOST_CXX
export CUDAHOSTCXX=$HOST_CXX
export CUDACXX=$CUDA_HOME/bin/nvcc

log "configuring and building with $JOBS jobs ($BUILD_PYTHON)"
cd "$SRC"
build_ort() {
  "$BUILD_PYTHON" tools/ci_build/build.py \
    --build_dir "$BUILD" \
    --config Release \
    --parallel "$JOBS" \
    --build_shared_lib \
    --skip_submodule_sync \
    --cuda_home "$CUDA_HOME" \
    --cudnn_home "$CUDA_HOME" \
    --cmake_extra_defines CMAKE_DISABLE_FIND_PACKAGE_absl=TRUE CMAKE_DISABLE_FIND_PACKAGE_re2=TRUE \
                          CMAKE_CXX_STANDARD_LIBRARIES=-lgcc CMAKE_CUDA_STANDARD_LIBRARIES=-lgcc \
                          CMAKE_POLICY_VERSION_MINIMUM=3.5 \
    --enable_pybind --build_wheel --skip_tests \
    --update --build
}
build_ort

# The wheel is packaged from $BUILD/Release/onnxruntime/capi, which only the onnxruntime_pybind11_state
# POST_BUILD copy (onnxruntime_python.cmake) refreshes. When a provider library relinks but pybind11_state does
# not, that copy keeps the previous build, and both the installed CUDA provider and the wheel ship stale code
# (the int32 DequantizeLinear and int8 kernel work hit this). Sync the fresh artifacts, then repackage; the
# second pass is an incremental no-op build plus the wheel step.
CAPI_DIR=$BUILD/Release/onnxruntime/capi
for l in libonnxruntime.so.1.22.0 libonnxruntime_providers_cuda.so libonnxruntime_providers_shared.so; do
  if [ -d "$CAPI_DIR" ] && [ -f "$BUILD/Release/$l" ]; then
    install -m 0755 "$BUILD/Release/$l" "$CAPI_DIR/$l"
  fi
done
build_ort

LIB=$BUILD/Release/libonnxruntime.so.1.22.0
[ -f "$LIB" ] || LIB=$(find "$BUILD" -name 'libonnxruntime.so.1.22.0' | head -1)
[ -n "$LIB" ] || { echo "build finished but libonnxruntime.so.1.22.0 was not found" >&2; exit 1; }

log "installing to $PREFIX"
install -d "$PREFIX/lib" "$PREFIX/include" "$PREFIX/bin"
install -m 0644 "$LIB" "$PREFIX/lib/"
ln -sf libonnxruntime.so.1.22.0 "$PREFIX/lib/libonnxruntime.so.1"
ln -sf libonnxruntime.so.1 "$PREFIX/lib/libonnxruntime.so"
install -m 0644 "$SRC/include/onnxruntime/core/session/onnxruntime_c_api.h" "$PREFIX/include/"
install -m 0644 "$SRC/include/onnxruntime/core/session/onnxruntime_cxx_api.h" "$PREFIX/include/"
install -m 0644 "$SRC/include/onnxruntime/core/session/onnxruntime_float16.h" "$PREFIX/include/"
install -m 0644 "$SRC/include/onnxruntime/core/session/onnxruntime_cxx_inline.h" "$PREFIX/include/"
install -m 0644 "$SRC/include/onnxruntime/core/session/onnxruntime_session_options_config_keys.h" "$PREFIX/include/"
install -m 0644 "$SRC/include/onnxruntime/core/providers/cuda/cuda_provider_options.h" "$PREFIX/include/"
# CUDA is a shared provider: libonnxruntime_providers_cuda.so is dlopen()ed at session creation and needs
# libonnxruntime_providers_shared.so beside it. Both must be installed with the library.
for l in libonnxruntime_providers_cuda.so libonnxruntime_providers_shared.so; do
  f=$BUILD/Release/$l
  [ -f "$f" ] || f=$(find "$BUILD" -name "$l" | head -1)
  [ -n "$f" ] || { echo "build finished without $l" >&2; exit 1; }
  install -m 0755 "$f" "$PREFIX/lib/"
done

# The C-API checks, built against the install with the same flags: t_ort_cuda.cpp proves the built-in graph runs
# entirely on the CUDA provider, t_ort_model.cpp does the same for any fixed-shape model (argv[1]) against the CPU EP.
for t in t_ort_cuda t_ort_model; do
  log "building the C-API check into $PREFIX/bin/$t"
  "$HOST_CXX" -O2 -std=c++17 -I"$PREFIX/include" -I"$CUDA_HOME/include" "$HERE/$t.cpp" \
    "$PREFIX/lib/libonnxruntime.so.1.22.0" -L"$CUDA_HOME/lib64" -lcudart -lgcc \
    -Wl,-rpath,"$PREFIX/lib" -o "$PREFIX/bin/$t"
done

# The Python wheel (built with pybind11 3.1.0 so CPython 3.14 is supported) and, optionally, its installation.
WHEEL=$(ls "$BUILD"/Release/dist/*.whl 2>/dev/null | head -1)
[ -n "$WHEEL" ] || { echo "no wheel in $BUILD/Release/dist (the pybind build failed?)" >&2; exit 1; }
install -d "$PREFIX/wheels"
install -m 0644 "$WHEEL" "$PREFIX/wheels/"
if [ -n "$VENV" ]; then
  # onnxruntime and onnxruntime-gpu install the same `onnxruntime` package: remove both before the local wheel,
  # otherwise pip leaves a mix of two builds (the PyPI aarch64 wheels are CUDA 13 and cannot work here anyway).
  log "installing $(basename "$WHEEL") into $VENV"
  "$VENV/bin/pip" uninstall -y onnxruntime onnxruntime-gpu >/dev/null 2>&1 || true
  "$VENV/bin/pip" install --force-reinstall --no-deps "$PREFIX/wheels/$(basename "$WHEEL")"
  # The wheel is installed with --no-deps so a PyPI onnxruntime-gpu cannot sneak back in; add the two runtime
  # dependencies the board's venv lacked (sympy also backs the transformers/quantization tools).
  "$VENV/bin/pip" install --quiet sympy coloredlogs
  # Run the import from a neutral directory: the source tree's own onnxruntime/__init__.py would shadow the installed
  # package when the cwd is the source root (python -c puts the cwd on sys.path).
  ( cd /tmp && "$VENV/bin/python" -c "import onnxruntime as o; print('onnxruntime', o.__version__, o.get_available_providers())" )
fi

log "done: $PREFIX/lib/libonnxruntime.so.1.22.0, $PREFIX/bin/{t_ort_cuda,t_ort_model}, $PREFIX/wheels/$(basename "$WHEEL")"
log "verify with: $HERE/verify.sh"
