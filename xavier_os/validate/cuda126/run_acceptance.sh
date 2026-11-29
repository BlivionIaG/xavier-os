#!/usr/bin/env bash
# Purpose: one-command CUDA 12.6 acceptance gate on the board. Runs the existing suites in order (extended,
#   portability, ONNX Runtime, OpenCV, and GDS when the 64 KiB kernel is booted) and writes one index.
# Why: "full support" needs a repeatable gate, not a list of past logs. Each suite keeps its own verdict; this
#   script only selects the toolkit, serializes the runs and records the exit code and log path.
# Usage (on the board, from the repo root or a copied tree):
#   xavier_os/validate/cuda126/run_acceptance.sh [--out DIR] [--only a,b] [--skip a,b] [--stress] [--session]
#   components: default, extended, portability, ort, opencv, gds (default: all; gds is skipped unless the kernel is a 64 KiB one)
# Environment: CUDX_CUDA_HOME (default /usr/local/cuda-12.6), CUDX_ENV_CMD (default xavier-cuda-12.6-env),
#   ORT_PREFIX (default /opt/ort-1.22-cuda), OPENCV_PREFIX (default /opt/opencv-cuda-4.11).
# Exit: 0 all selected components passed or skipped by design; 3 a component is incomplete (e.g. portability SKIP);
#   1 a component failed; 2 usage/setup.
# Safety: the suites keep their own thermal/RAM guards; this script never writes sysfs, never reboots and never
#   changes a clock or power mode. It runs one component at a time.
# Owner: Xavier OS validation.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VROOT=$(cd "$HERE/.." && pwd)
OUT=${OUT:-$HOME/cuda126-acceptance/$(date -u +%Y%m%dT%H%M%SZ)}
ONLY=
SKIP=
STRESS=0
SESSION=0

usage() {
  sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
}

while (($#)); do
  case "$1" in
    --out) OUT=$2; shift 2 ;;
    --only) ONLY=$2; shift 2 ;;
    --skip) SKIP=$2; shift 2 ;;
    --stress) STRESS=1; shift ;;
    --session) SESSION=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

[[ $OUT = /* ]] || { echo "cuda126: --out must be absolute" >&2; exit 2; }
mkdir -p "$OUT" || exit 2

CUDA_HOME=${CUDX_CUDA_HOME:-/usr/local/cuda-12.6}
ENV_CMD=${CUDX_ENV_CMD:-xavier-cuda-12.6-env}
export CUDX_CUDA_HOME=$CUDA_HOME CUDX_ENV_CMD=$ENV_CMD CUDX_EXPECT_NVCC_RELEASE=12.6

command -v "$ENV_CMD" >/dev/null 2>&1 || { echo "cuda126: $ENV_CMD not on PATH" >&2; exit 2; }
[[ -x $CUDA_HOME/bin/nvcc ]] || { echo "cuda126: no nvcc under $CUDA_HOME" >&2; exit 2; }
# The plain toolkit cuda-gdb cannot find its debugger backend; the packaged launcher supplies it.
if [[ -z ${CUDX_CUDA_GDB:-} ]] && GDB_BIN=$(command -v xavier-cuda-12.6-gdb 2>/dev/null); then
  export CUDX_CUDA_GDB=$GDB_BIN
fi

selected() {
  local c=$1
  [[ -z $ONLY || ,$ONLY, == *",$c,"* ]] || return 1
  [[ -z $SKIP || ,$SKIP, != *",$c,"* ]] || return 1
}

declare -a ROWS=()
RC_WORST=0

record() {
  local name=$1 status=$2 rc=$3 secs=$4 log=$5 note=${6:-}
  ROWS+=("$name	$status	$rc	$secs	$log	$note")
  case "$status" in
    PASS | SKIP) ;;
    INCOMPLETE) ((RC_WORST < 3)) && RC_WORST=3 ;;
    FAIL | ERROR) RC_WORST=1 ;;
  esac
}

run_component() {
  local name=$1
  shift
  local log=$OUT/$name.log
  echo "== $name"
  local t0 t1 rc
  t0=$(date +%s)
  ( "$@" ) >"$log" 2>&1
  rc=$?
  t1=$(date +%s)
  local secs=$((t1 - t0)) status
  case "$name:$rc" in
    default:0) status=PASS ;;
    default:1) status=FAIL ;;
    default:*) status=ERROR ;;
    extended:0) status=PASS ;;
    extended:1) status=FAIL ;;
    extended:*) status=ERROR ;;
    portability:0) status=PASS ;;
    portability:3) status=INCOMPLETE ;;
    portability:1) status=FAIL ;;
    portability:*) status=ERROR ;;
    ort:0 | opencv:0 | gds:0) status=PASS ;;
    gds:3) status=FAIL ;;
    *) status=FAIL ;;
  esac
  record "$name" "$status" "$rc" "$secs" "$log"
  echo "   $status (exit $rc, ${secs}s) -> $log"
}

run_default() {
  "$HERE/check_default.sh"
}

run_extended() {
  local args=(--out "$OUT/extended" --tag cuda126)
  ((STRESS)) || args+=(--no-stress)
  ((SESSION)) || args+=(--no-session)
  "$VROOT/cuda-extended/run.sh" "${args[@]}"
}

run_portability() {
  CUDX_CUDA_HOME=$CUDA_HOME CUDX_ENV_CMD=$ENV_CMD "$VROOT/cuda-portability/run.sh"
}

run_ort() {
  "$VROOT/ort/verify.sh" --prefix "${ORT_PREFIX:-/opt/ort-1.22-cuda}"
}

run_opencv() {
  CUDX_CUDA_HOME=$CUDA_HOME "$VROOT/opencv/run_opencv_cuda_check.sh"
}

run_gds() {
  "$VROOT/gds/run_gds_check.sh" --skip-bench
}

if selected default; then run_component default run_default; fi
if selected extended; then run_component extended run_extended; fi
if selected portability; then run_component portability run_portability; fi
if selected ort; then run_component ort run_ort; fi
if selected opencv; then run_component opencv run_opencv; fi
if selected gds; then
  if [[ $(uname -r) == *xavier4k* ]]; then
    run_component gds run_gds
  else
    record gds SKIP 0 0 "" "requires the 64 KiB L5 kernel (uname -r: $(uname -r))"
    echo "== gds SKIP: requires the 64 KiB L5 kernel"
  fi
fi

{
  printf 'component\tstatus\texit\tseconds\tlog\tnote\n'
  printf '%s\n' "${ROWS[@]}"
} >"$OUT/summary.tsv"

{
  echo "# CUDA 12.6 acceptance — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo
  echo "Kernel: $(uname -r). Toolkit: $CUDA_HOME ($("$CUDA_HOME/bin/nvcc" --version | tail -1))."
  echo
  echo "| component | status | exit | seconds | log | note |"
  echo "|---|---|---|---|---|---|"
  local_ifs=$IFS
  IFS='	'
  for row in "${ROWS[@]}"; do
    read -r n s r t l note <<<"$row"
    echo "| $n | $s | $r | $t | ${l:-} | ${note:-} |"
  done
  IFS=$local_ifs
  echo
  case "$RC_WORST" in
    0) echo "RESULT: PASS" ;;
    3) echo "RESULT: INCOMPLETE" ;;
    *) echo "RESULT: FAIL" ;;
  esac
} >"$OUT/summary.md"

echo
cat "$OUT/summary.md"
exit "$RC_WORST"
