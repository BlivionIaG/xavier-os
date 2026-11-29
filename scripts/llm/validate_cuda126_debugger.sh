#!/usr/bin/env bash
# Purpose: test CUDA-GDB on Xavier with the installed private backend or a vendor DEB staged for one run.
# Why: the native R36 driver lacks libcudadebugger; keep the backend off the system library search path.
# Usage: XAVIER_HOST=xavier bash scripts/llm/validate_cuda126_debugger.sh --installed|VENDOR_DEB
# Owner: Xavier CUDA workflow. Obtain and review NVIDIA's licence separately; take before/after board snapshots.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
[[ $# == 1 && ( $1 == --installed || -f $1 ) ]] || { echo 'usage: validate_cuda126_debugger.sh --installed|VENDOR_DEB' >&2; exit 2; }
host=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
deb=$1
mode=installed
if [[ $deb != --installed ]]; then
  mode=staged
  expected=72c11a87ce3f741d2218957eb842d8a6061ca650ae0defc367ed322fffc45c46
  actual=$(shasum -a 256 "$deb"); actual=${actual%% *}
  [[ $actual == "$expected" ]] || { echo 'debugger package SHA-256 mismatch' >&2; exit 2; }
fi
work=$(ssh -o BatchMode=yes "$host" 'umask 077; mktemp -d /var/tmp/xavier-gdb.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-gdb\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary path' >&2; exit 2; }
cleanup() { ssh -o BatchMode=yes "$host" rm -rf -- "$work"; }
trap cleanup EXIT
if [[ $mode == staged ]]; then
  ar -p "$deb" data.tar.zst | zstd -dc | tar -xOf - ./usr/lib/aarch64-linux-gnu/tegra/libcudadebugger.so.1 |
    ssh -o BatchMode=yes "$host" "cat > '$work/libcudadebugger.so.1'"
fi
tar -cf - -C "$HERE" guard_pytorch_build.sh -C "$HERE/../../xavier_os/validate/cuda-portability" check_tools.sh |
  ssh -o BatchMode=yes "$host" "tar -xf - -C '$work'"
ssh -o BatchMode=yes "$host" bash -s -- "$work" "$mode" <<'REMOTE'
set -euo pipefail
work=$1
args=()
if [[ $2 == installed ]]; then
  pacman -Qkk cuda-debugger-12-6
  args+=(--cuda-gdb /usr/bin/xavier-cuda-12.6-gdb)
else
  export LD_LIBRARY_PATH="$work"
fi
flock -n /var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock bash "$work/guard_pytorch_build.sh" -- \
  bash "$work/check_tools.sh" --cuda-home /usr/local/cuda-12.6 --env-cmd xavier-cuda-12.6-env \
  --expect-release 12.6 --only TOOL-14 --require cuda-gdb "${args[@]}"
REMOTE
