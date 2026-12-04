#!/usr/bin/env bash
# Purpose: on the board, compile and run the minimal TensorRT probe trt_builder_config_probe.cpp (createInferBuilder -> createBuilderConfig only) under strace,
#   capture a read-only platform-identity snapshot, and analyse the system calls made inside createBuilderConfig() with trt_trace_analyze.py.
# Why: docs/research/omarchy-port/37-cuda-126-native.md: TensorRT 10.4.0.26 (CUDA 12.6) and 10.3.0.26 fail createBuilderConfig() with "Add the maximum
#   per-core SRAM size for the new device." and the cause is unknown. scripts/llm/diagnose_tensorrt_cuda126.sh already reproduces the failure and
#   captures its stack; it cannot say what TensorRT looked at. This adds exactly that observation, without disassembly, patching, preloading or spoofing:
#     * which device-tree / sysfs / procfs / device-node files the process opens or probes between the markers around createBuilderConfig();
#     * the platform identity the userland can see (device-tree model/compatible, soc0 attributes, tegra_fuse parameters, nv_tegra_release, kernel,
#       userland selector, DLA nodes) so a capture from another boot (an approved stock-kernel boot, for instance) can be compared with
#       `trt_trace_analyze.py --compare A B`. The stated report 37 result was obtained on the mainline kernel; whether the stock kernel behaves the same
#       is an open question this tool can answer only when such a capture exists.
#   It never works around a failure: no retry, no reordering, no LD_PRELOAD, no environment tweak, no changed device properties. Exit 0 means only that
#   createBuilderConfig returned an object ("CONFIG-CREATED"); that is NOT a TensorRT pass because no network, engine or inference is run. Use
#   diagnose_tensorrt_cuda126.sh for the engine validation once createBuilderConfig works.
# What it changes on the board: nothing installed, no system file, module, loader or boot configuration, no daemon. It writes only a private temporary
#   directory under /var/tmp/xavier-cuda126-stage (removed on exit) and reads files (hashes libnvinfer, niced). strace only observes its own child.
# The evidence capture (everything the board printed, including the raw strace) is kept on THIS machine at $TRT_EVIDENCE_FILE (default: a new file in
#   ${TMPDIR:-/tmp}; the path is printed) so the analysis can be repeated or compared offline.
# Exit status: the probe's: 0 CONFIG-CREATED (not a pass), 10 builder, 12 createBuilderConfig (the known failure; the correct answer, not a harness
#   defect), 2 CUDA error or invalid usage / missing input, 19 TRT_TRACE=require but strace is unavailable, 255 ssh failure, 64 internal usage.
# Usage: XAVIER_HOST=xavier TRT_ROOT=/absolute/board/TensorRT-10.4.0.26 bash scripts/llm/xavier_tensorrt/trt_builder_config_probe.sh
#   TRT_ROOT             REQUIRED. Board directory with the staged TensorRT headers and libraries.
#   TRT_INCLUDE_DIR      default $TRT_ROOT/include          TRT_LIB_DIR  default $TRT_ROOT/lib
#   TRT_EXTRA_LIB_DIRS   colon-separated absolute dirs searched at link and run time (put the matching R36 DLA compiler libraries here)
#   TRT_TRACE            auto (default: strace if present, else say the trace was NOT collected), require, off
#   TRT_VERBOSE          1 (default) prints every TensorRT log severity, 0 warnings and errors only
#   TRT_GPU              CUDA device ordinal, default 0
#   TRT_EVIDENCE_FILE    local path for the capture (must not exist)
# Hazards: shared board; the probe allocates little GPU memory and runs for seconds. Compile and run are niced (CPU only).
# Takes the shared PyTorch/GPU lock exclusively; refuses to run while another cooperating workload holds it.
# Offline harness test: python3 scripts/llm/xavier_tensorrt/selftest_trt_probe.py. Owner: Xavier OS.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)

die() { echo "${0##*/}: $*" >&2; exit 2; }
path_re='^/[A-Za-z0-9_./+-]+$'
TRT_ROOT=${TRT_ROOT:-}
[[ -n $TRT_ROOT ]] || die "set TRT_ROOT to the board's absolute TensorRT directory"
INC=${TRT_INCLUDE_DIR:-$TRT_ROOT/include}
LIB=${TRT_LIB_DIR:-$TRT_ROOT/lib}
EXTRA=${TRT_EXTRA_LIB_DIRS:-}
TRACE=${TRT_TRACE:-auto}
VERBOSE=${TRT_VERBOSE:-1}
GPU=${TRT_GPU:-0}
for p in "$TRT_ROOT" "$INC" "$LIB"; do [[ $p =~ $path_re ]] || die "unsupported path '$p' (absolute; letters, digits, _, ., /, + and - only)"; done
if [[ -n $EXTRA ]]; then
  IFS=: read -r -a extra_dirs <<<"$EXTRA"
  for p in "${extra_dirs[@]}"; do [[ $p =~ $path_re ]] || die "unsupported TRT_EXTRA_LIB_DIRS entry '$p'"; done
fi
[[ $TRACE = auto || $TRACE = require || $TRACE = off ]] || die 'TRT_TRACE must be auto, require or off'
[[ $VERBOSE = 0 || $VERBOSE = 1 ]] || die 'TRT_VERBOSE must be 0 or 1'
[[ $GPU =~ ^[0-9]+$ ]] || die 'TRT_GPU must be a CUDA device ordinal'
[[ -f $HERE/trt_builder_config_probe.cpp && -f $HERE/trt_trace_analyze.py ]] || die "probe source or analyzer missing next to this script"
if [[ -n ${TRT_EVIDENCE_FILE:-} ]]; then
  [[ ! -e $TRT_EVIDENCE_FILE ]] || die "TRT_EVIDENCE_FILE '$TRT_EVIDENCE_FILE' exists; evidence is never overwritten"
  EVIDENCE=$TRT_EVIDENCE_FILE
else
  EVIDENCE=$(mktemp "${TMPDIR:-/tmp}/trt-config-probe.XXXXXXXX")
fi
echo "evidence capture: $EVIDENCE"

# The board-side script is sent on stdin in three parts: head (setup, identity), the C++ source as a quoted heredoc, tail (compile, run, strace).
# An empty argument does not survive ssh, so optional TRT_EXTRA_LIB_DIRS travels as the sentinel NONE.
send_script() {
  cat <<'REMOTE_HEAD'
set -euo pipefail
inc=$1 lib=$2 extra=$3 gpu=$4 verbose=$5 trace=$6
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'GPU/build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'GPU/build lock is held' >&2; exit 2; }
if [[ $extra = NONE ]]; then extra=''; fi
mkdir -p /var/tmp/xavier-cuda126-stage
work=$(mktemp -d /var/tmp/xavier-cuda126-stage/trt-config-probe.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
[[ -f $inc/NvInfer.h && -f $inc/NvInferVersion.h ]] || { echo "NvInfer.h / NvInferVersion.h not found in $inc" >&2; exit 2; }
[[ -e $lib/libnvinfer.so.10 ]] || { echo "libnvinfer.so.10 not found in $lib" >&2; exit 2; }
command -v xavier-cuda-12.6-env >/dev/null || { echo "xavier-cuda-12.6-env not found: the native CUDA 12.6 userland is not selected on this board" >&2; exit 2; }
libpath=$lib${extra:+:$extra}
IFS=: read -r -a link_dirs <<<"$libpath"
link_flags=()
for d in "${link_dirs[@]}"; do link_flags+=("-L$d"); done

have_strace=no
if command -v strace >/dev/null 2>&1; then have_strace=yes; fi
if [[ $trace = require && $have_strace = no ]]; then echo "TRT_TRACE=require but strace is not installed on the board (nothing was installed)" >&2; exit 19; fi
use_strace=no
if [[ $trace != off && $have_strace = yes ]]; then use_strace=yes; fi

echo "== identity (read-only)"
echo "kernel: $(uname -r)"
echo "userland: $(cat /run/xavier/userland 2>/dev/null || echo unknown)"
for f in /proc/device-tree/model /proc/device-tree/compatible /sys/devices/soc0/family /sys/devices/soc0/machine /sys/devices/soc0/revision \
         /sys/devices/soc0/soc_id /sys/module/tegra_fuse/parameters/tegra_chip_id /sys/module/tegra_fuse/parameters/tegra_chip_rev \
         /sys/module/tegra_fuse/parameters/tegra_platform /etc/nv_tegra_release; do
  if [[ -r $f ]]; then printf '%s: %s\n' "$f" "$(head -c 300 "$f" | tr '\0\n' '  ')"; else echo "$f: <absent or unreadable>"; fi
done
echo "DLA device nodes: $(find /dev -maxdepth 1 \( -name 'nvhost-nvdla*' -o -name 'nvhost-ctrl-nvdla*' \) 2>/dev/null | sort | paste -sd' ' -)"
if [[ -d /sys/module/nvhost_nvdla ]]; then echo '/sys/module/nvhost_nvdla: present'; else echo '/sys/module/nvhost_nvdla: absent'; fi
echo "strace: $have_strace (used: $use_strace)"
real=$(readlink -f "$lib/libnvinfer.so.10")
echo "libnvinfer: $real sha256 $(nice -n 19 sha256sum "$real" | cut -d' ' -f1)"
xavier-cuda-12.6-env nvcc --version | tail -n 2

cat >"$work/probe.cpp" <<'XAVIER_PROBE_CPP_EOF'
REMOTE_HEAD
  cat "$HERE/trt_builder_config_probe.cpp"
  echo XAVIER_PROBE_CPP_EOF
  cat <<'REMOTE_TAIL'
echo "== compile"
xavier-cuda-12.6-env nice -n 19 nvcc --cudart shared -std=c++17 -I"$inc" -I/usr/local/cuda-12.6/include -x cu "$work/probe.cpp" \
  "${link_flags[@]}" -Xlinker -rpath-link,"$libpath" -l:libnvinfer.so.10 -o "$work/probe"

run() { xavier-cuda-12.6-env sh -c 'LD_LIBRARY_PATH="$1:$LD_LIBRARY_PATH"; export LD_LIBRARY_PATH; shift; exec "$@"' sh "$libpath" "$@" </dev/null; }
echo "== resolved libraries"
run ldd "$work/probe" | sed 's/^/  /'

echo "== probe output"
set +e
if [[ $use_strace = yes ]]; then
  run nice -n 19 strace -f -y -ttt -s 160 -o "$work/strace.txt" -e trace=file,ioctl "$work/probe" "$verbose" "$gpu" 2>&1
else
  run nice -n 19 "$work/probe" "$verbose" "$gpu" 2>&1
fi
rc=$?
set -e
if [[ $use_strace = yes ]]; then
  echo "== strace begin"
  if [[ -s $work/strace.txt ]]; then cat "$work/strace.txt"; else echo "# strace produced no output"; fi
  echo "== strace end"
fi
echo "== exit status $rc"
exit "$rc"
REMOTE_TAIL
}

set +e
send_script | ssh -o BatchMode=yes "$HOST" bash -s -- "$INC" "$LIB" "${EXTRA:-NONE}" "$GPU" "$VERBOSE" "$TRACE" 2>&1 | tee "$EVIDENCE"
statuses=("${PIPESTATUS[@]}")
set -e
rc=${statuses[1]}

echo
echo "== analysis of $EVIDENCE (observations only; the cause of a failure is not identified by this report)"
if ! python3 "$HERE/trt_trace_analyze.py" "$EVIDENCE"; then
  echo "(analysis unavailable for this capture; see the message above)"
fi
exit "$rc"
