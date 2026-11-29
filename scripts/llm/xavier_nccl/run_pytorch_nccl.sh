#!/usr/bin/env bash
# Purpose: run the PyTorch NCCL two-rank same-GPU check with a board build lock and safety guard.
# Why: exercise PyTorch's real collectives without rebuilding PyTorch or claiming multi-device support.
# Usage: XAVIER_HOST=xavier XAVIER_TORCH_PYTHON=/absolute/python XAVIER_TORCH_PYTHONPATH=/absolute/package bash scripts/llm/xavier_nccl/run_pytorch_nccl.sh
# Owner: Xavier CUDA workflow. Snapshot the board before and after; this stages only temporary test files.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
host=$(xos_need_cfg 'the board SSH alias or user@host' XAVIER_HOST XOS_BOARD_HOST)
python=${XAVIER_TORCH_PYTHON:-}
package=${XAVIER_TORCH_PYTHONPATH:-}
path_re='^/[A-Za-z0-9_./+-]+$'
[[ $# == 0 && $python =~ $path_re && $package =~ $path_re ]] || { echo 'set absolute XAVIER_TORCH_PYTHON and XAVIER_TORCH_PYTHONPATH; no arguments' >&2; exit 2; }
work=$(ssh -o BatchMode=yes "$host" 'umask 077; mktemp -d /var/tmp/xavier-pytorch-nccl.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-pytorch-nccl\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary path' >&2; exit 2; }
cleanup() { ssh -o BatchMode=yes "$host" rm -rf -- "$work"; }
trap cleanup EXIT
tar -cf - -C "$HERE" test_pytorch_nccl.py -C "$HERE/.." guard_pytorch_build.sh |
  ssh -o BatchMode=yes "$host" "tar -xf - -C '$work'"
ssh -o BatchMode=yes "$host" "flock -n /var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock bash '$work/guard_pytorch_build.sh' -- env PYTHONPATH='$package' NCCL_MULTI_RANK_GPU_ENABLE=1 NCCL_MAX_CTAS=2 xavier-cuda-12.6-env timeout 240 '$python' -m torch.distributed.run --standalone --nproc-per-node=2 '$work/test_pytorch_nccl.py'"
