#!/usr/bin/env bash
# verify.sh - prove that the locally built ONNX Runtime runs the whole graph on the Xavier GPU (CUDA EP).
#
# Why: ONNX Runtime always appends the CPU EP, so a session that "works" may have run every node on the CPU. The
# check creates two sessions: CUDA-only (session.disable_cpu_ep_fallback=1, so session creation fails unless every
# node is assigned to CUDA) and CPU, then compares the outputs. Needs the install that build.sh produces.
#
# Usage: verify.sh [--prefix DIR] [--work DIR] [--python PY] [--model PATH]
#   --prefix  install prefix created by build.sh (default /opt/ort-1.22-cuda)
#   --work    model directory; the ONNX model is generated there when absent (default /var/tmp/ort-cuda-ep)
#   --python  interpreter whose venv has the wheel installed (default $PYTHON or /var/tmp/ort-venv/bin/python)
#   --model   also run this ONNX model with CUDA only vs the CPU EP (fixed shapes; freeze_shapes.py first)
# Checks: the C-API binary (t_ort_cuda), the Python bindings on the same graph when the interpreter has this
# build's wheel, and with --model an arbitrary full graph. Exit: 0 PASS, 1 FAIL. Nothing outside --work changes.
# Owner: OrtCuda.
set -euo pipefail

PREFIX=${PREFIX:-/opt/ort-1.22-cuda}
WORK=${WORK:-/var/tmp/ort-cuda-ep}
CUDA_HOME=${CUDA_HOME:-/usr/local/cuda-12.6}
PYTHON=${PYTHON:-/var/tmp/ort-venv/bin/python}
MODEL_CHECK=
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX=$2; shift 2 ;;
    --work) WORK=$2; shift 2 ;;
    --python) PYTHON=$2; shift 2 ;;
    --model) MODEL_CHECK=$2; shift 2 ;;
    -h|--help) sed -n '2,15p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

[ -x "$PREFIX/bin/t_ort_cuda" ] || { echo "no $PREFIX/bin/t_ort_cuda (run build.sh first)" >&2; exit 1; }
MODEL=$WORK/ort-cuda-ep.onnx
if [ ! -r "$MODEL" ]; then
  [ -x "$PYTHON" ] || { echo "no python ($PYTHON) to generate $MODEL; pass PYTHON= or --work DIR with an existing model" >&2; exit 1; }
  "$PYTHON" "$HERE/run_ort_cuda_ep.py" --work "$WORK" --model-only >/dev/null
fi

export LD_LIBRARY_PATH="$PREFIX/lib:$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
"$PREFIX/bin/t_ort_cuda" "$MODEL" || { echo "FAIL C-API check" >&2; exit 1; }

# The Python bindings: the wheel bundles its own libonnxruntime and providers, so only the CUDA runtime libs
# (cudnn/cublas) come from the environment. Only run when the interpreter has this build's version installed.
if [ -x "$PYTHON" ] && "$PYTHON" -c 'import onnxruntime' >/dev/null 2>&1; then
  VERSION=$("$PYTHON" -c 'import onnxruntime as o; print(o.__version__)' 2>/dev/null || echo unknown)
  if [ "$VERSION" = "1.22.0" ]; then
    echo "INFO python bindings: running the same graph through onnxruntime $VERSION in $PYTHON"
    LD_LIBRARY_PATH="$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
      "$PYTHON" "$HERE/run_ort_cuda_ep.py" --work "$WORK" || { echo "FAIL python bindings" >&2; exit 1; }
  else
    echo "SKIP python bindings: onnxruntime $VERSION is installed in $PYTHON (not this build)"
  fi
else
  echo "SKIP python bindings: no onnxruntime in $PYTHON"
fi
if [ -n "$MODEL_CHECK" ]; then
  [ -x "$PYTHON" ] || { echo "no python ($PYTHON) for --model" >&2; exit 1; }
  "$PYTHON" -c 'import onnxruntime' >/dev/null 2>&1 || { echo "no onnxruntime in $PYTHON for --model" >&2; exit 1; }
  echo "INFO model check: $MODEL_CHECK"
  LD_LIBRARY_PATH="$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
    "$PYTHON" "$HERE/run_ort_model.py" --model "$MODEL_CHECK" || { echo "FAIL model check" >&2; exit 1; }
fi
echo "PASS all checks"
