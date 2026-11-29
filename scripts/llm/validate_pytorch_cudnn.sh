#!/usr/bin/env bash
# Purpose: verify PyTorch CUDA 12.6 cuDNN training on a running R36 Xavier.
# Why: CUDA convolution correctness alone does not prove that PyTorch used cuDNN.
# Usage: XAVIER_HOST=xavier bash scripts/llm/validate_pytorch_cudnn.sh
# Owner: Xavier OS. Take board snapshots before/after. Uses the installed private wheel; builds nothing.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
[[ $# == 0 ]] || { echo "usage: $0" >&2; exit 2; }
HOST=$(xos_need_cfg 'the board SSH host' XAVIER_HOST XOS_BOARD_HOST)
work=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$HOST" 'umask 077; mktemp -d /var/tmp/xavier-cudnn-training.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-cudnn-training\.[[:alnum:]]{8}$ ]] || exit 2
trap 'ssh -o BatchMode=yes "$HOST" rm -rf -- "$work"' EXIT
scp -q -o BatchMode=yes "$HERE/pytorch_cuda126_cudnn.py" "$HERE/guard_pytorch_build.sh" "$HOST:$work/"
ssh -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$HOST" bash -s -- "$work" <<'REMOTE'
set -euo pipefail
work=$1
cd "$work"
[[ $(</run/xavier/userland) == r36 ]]
python=$HOME/.local/venvs/xavier-torch-cuda126/bin/python
[[ -x $python ]] || { echo "missing private CUDA 12.6 PyTorch venv: $python" >&2; exit 2; }
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]]
exec 9<"$lock"
flock -xn 9
sha256sum pytorch_cuda126_cudnn.py
pacman -Q cudnn-9-cuda-12-6
for mode in fp32 fp16 control; do
  bash guard_pytorch_build.sh -- timeout -k 5 90 xavier-cuda-12.6-env env -u PYTHONPATH \
    CUDNN_LOGLEVEL_DBG=3 CUDNN_LOGDEST_DBG="$work/$mode.log" "$python" -I pytorch_cuda126_cudnn.py "$mode"
done
REMOTE
