#!/usr/bin/env bash
# Purpose: observe the TensorRT 10.4 builder's hardware classification at its SRAM check without modifying the library.
# Why: distinguish the statically identified Xavier classification path from an unrelated runtime failure.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_tensorrt/trace_builder_gdb.sh
# Owner: Xavier CUDA workflow. Take before/after snapshots; no binary, driver, device or system configuration is modified.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
host=$(xos_need_cfg 'the board SSH alias or user@host' XAVIER_HOST XOS_BOARD_HOST)
work=$(ssh -o BatchMode=yes "$host" 'umask 077; mktemp -d /var/tmp/xavier-trt-gdb.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-trt-gdb\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary path' >&2; exit 2; }
cleanup() { ssh -o BatchMode=yes "$host" rm -rf -- "$work"; }
trap cleanup EXIT
tar -cf - -C "$HERE" trt_builder_config_probe.cpp -C "$HERE/.." guard_pytorch_build.sh |
  ssh -o BatchMode=yes "$host" "tar -xf - -C '$work'"
ssh -o BatchMode=yes "$host" bash -s -- "$work" <<'REMOTE'
set -euo pipefail
work=$1
base=/var/tmp/xavier-cuda126-stage/tensorrt/root/usr
inc=$base/include/aarch64-linux-gnu
lib=$base/lib/aarch64-linux-gnu
extra=$lib/nvidia
expected=bcddbe85b83fc8513014ccfa0a1610442356323eeab35ed4588c31cbcf892456
actual=$(sha256sum "$lib/libnvinfer.so.10.4.0"); actual=${actual%% *}
[[ $actual == "$expected" ]] || { echo 'unexpected TensorRT binary; refusing version-specific breakpoint' >&2; exit 2; }
exec 9</var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
flock -x -n 9 || { echo 'GPU/build lock is held' >&2; exit 2; }
bash "$work/guard_pytorch_build.sh" -- xavier-cuda-12.6-env nvcc --cudart shared -std=c++17 -I"$inc" -I/usr/local/cuda-12.6/include -x cu "$work/trt_builder_config_probe.cpp" -L"$lib" -L"$extra" -Xlinker -rpath-link,"$lib:$extra" -l:libnvinfer.so.10 -o "$work/probe"
cat >"$work/commands.gdb" <<'GDB'
set pagination off
set confirm off
start
python
import gdb
pid = gdb.selected_inferior().pid
with open('/proc/%d/maps' % pid) as f:
    maps = [line.split() for line in f if 'libnvinfer.so.10.4.0' in line]
base = next(int(x[0].split('-')[0], 16) for x in maps if int(x[2], 16) == 0)
gdb.write('TRT_LIBRARY_BASE=0x%x\n' % base)
gdb.execute('break *0x%x' % (base + 0xe31230)) # Ghidra 0xf31230 minus its 0x100000 image base
end
continue
printf "TRT_HARDWARE_CLASS=%u\n", $w0
bt 6
continue
GDB
set +e
LD_LIBRARY_PATH="$lib:$extra" bash "$work/guard_pytorch_build.sh" -- xavier-cuda-12.6-env timeout 180 gdb -nx -batch -x "$work/commands.gdb" --args "$work/probe" 1 0 >"$work/result.txt" 2>&1
rc=$?
set -e
cat "$work/result.txt"
((rc == 0)) && grep -q 'Breakpoint 2,' "$work/result.txt" && grep -q '^TRT_HARDWARE_CLASS=1$' "$work/result.txt" || { echo 'classification breakpoint was not verified' >&2; exit 1; }
echo 'PASS: observed t194 classification at TensorRT default SRAM check; no engine was built'
REMOTE
