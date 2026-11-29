#!/usr/bin/env bash
# Purpose: test cuFile reads and writes with compatibility mode explicitly requested against independent CPU data.
# Why: investigate API compatibility without claiming native GDS or an independently verified I/O path.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_gds/validate_cufile_compat.sh [--pytorch]
# Owner: Xavier OS. Creates and removes a private board directory; no system configuration is changed.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
mode=no
if [[ $# == 1 && $1 == --pytorch ]]; then mode=yes; elif [[ $# != 0 ]]; then echo 'usage: validate_cufile_compat.sh [--pytorch]' >&2; exit 2; fi
python=${XAVIER_TORCH_PYTHON:-/home/user/.local/venvs/xavier-torch-cuda126/bin/python}
[[ $python =~ ^/[A-Za-z0-9_./+-]+$ ]] || { echo 'invalid XAVIER_TORCH_PYTHON path' >&2; exit 2; }
work=$(ssh -o BatchMode=yes "$HOST" 'mktemp -d /var/tmp/xavier-cuda126-stage/cufile-compat.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-cuda126-stage/cufile-compat\.[A-Za-z0-9]{8}$ ]] || { echo 'unexpected work directory' >&2; exit 1; }
cleanup() { ssh -o BatchMode=yes "$HOST" rm -rf -- "$work"; }
trap cleanup EXIT
scp -q "$HERE/cufile_compat_probe.cu" "$HERE/pytorch_cufile_compat.py" "$HERE/../guard_pytorch_build.sh" "$HOST:$work/"
ssh -o BatchMode=yes "$HOST" bash -s -- "$work" "$mode" "$python" <<'REMOTE'
set -euo pipefail
work=$1 mode=$2 python=$3
root=/var/tmp/xavier-cuda126-stage/extra/root/usr/local/cuda-12.6/targets/aarch64-linux
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -xn 9 || { echo 'GPU/build lock held' >&2; exit 2; }
[[ $(sha256sum "$root/include/cufile.h" | cut -d' ' -f1) == 6c5450197d560568677fc4d927ce0ee470a62c5d6399fa120ba5d83d491a66d0 ]]
[[ $(sha256sum "$root/lib/libcufile.so" | cut -d' ' -f1) == 98ce18118307566b66d4a36abe7a1b3a40e1dad51e71c7fd1ae0227fad7ca4b7 ]]
printf '{"logging":{"dir":"%s","level":"TRACE"},"properties":{"allow_compat_mode":true}}\n' "$work" >"$work/cufile.json"
sha256sum "$work/cufile_compat_probe.cu"
bash "$work/guard_pytorch_build.sh" -- timeout 180 xavier-cuda-12.6-env nvcc --cudart shared -arch=sm_72 -I"$root/include" "$work/cufile_compat_probe.cu" -L"$root/lib" -lcufile -o "$work/probe"
rc=0
env -u CUFILE_ALLOW_COMPAT_MODE CUFILE_FORCE_COMPAT_MODE=1 CUFILE_ENV_PATH_JSON="$work/cufile.json" \
  CUFILE_LOGFILE_PATH="$work/cufile.log" LD_LIBRARY_PATH="$root/lib" \
  bash "$work/guard_pytorch_build.sh" -- timeout 180 xavier-cuda-12.6-env "$work/probe" "$work/data.bin" || rc=$?
echo "probe exit: $rc"
tail -n 30 "$work"/cufile*.log 2>/dev/null || true
if ((rc == 0)) && ! grep -qs 'POSIX pool buffer release complete' "$work"/cufile*.log; then
  echo 'FAIL: data matched but cuFile did not log POSIX pool initialization and teardown' >&2
  rc=1
fi
if ((rc == 0)) && [[ $mode == yes ]]; then
  [[ -x $python ]] || { echo "missing private PyTorch environment: $python" >&2; exit 2; }
  env -u CUFILE_ALLOW_COMPAT_MODE CUFILE_FORCE_COMPAT_MODE=1 CUFILE_ENV_PATH_JSON="$work/cufile.json" \
    CUFILE_LOGFILE_PATH="$work/pytorch-cufile.log" LD_LIBRARY_PATH="$root/lib" \
    bash "$work/guard_pytorch_build.sh" -- timeout 180 xavier-cuda-12.6-env "$python" "$work/pytorch_cufile_compat.py" "$work/torch.bin" || rc=$?
fi
exit "$rc"
REMOTE
