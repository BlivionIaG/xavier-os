#!/usr/bin/env bash
# Purpose: compile the experimental PyTorch attention glue against a pinned built wheel without modifying its source tree.
# Why: check real ATen/CUDA headers before attempting a full integration build; this does not link or test dispatch.
# Usage: bash check_glue_compile.sh WHEEL SHA256 [--wait]
# Owner: Xavier CUDA workflow. Run on Xavier; take before/after board snapshots.
set -euo pipefail
[[ ( $# == 2 || ( $# == 3 && $3 == --wait ) ) && $2 =~ ^[0-9a-f]{64}$ ]] || { echo "usage: $0 WHEEL SHA256 [--wait]" >&2; exit 2; }
wheel=$(realpath "$1")
[[ -f $wheel ]] || { echo 'wheel not found' >&2; exit 2; }
printf '%s  %s\n' "$2" "$wheel" | sha256sum -c -
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
if [[ ${3:-} == --wait ]]; then flock -x 9; else flock -x -n 9 || { echo 'build, archive or validation is active' >&2; exit 2; }; fi
work=$(mktemp -d /var/tmp/xavier-cuda126-stage/pytorch-glue-check.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
unzip -q "$wheel" 'torch/include/*' -d "$work"
inc=$work/torch/include
rel=ATen/native/transformers/cuda/xavier_flash
mkdir -p "$inc/$rel/kernels"
cp "$here/xavier_flash_torch.h" "$inc/$rel/"
cp "$here/../xavier_flash.h" "$inc/$rel/kernels/"
printf 'source hashes:\n'
sha256sum "$here/xavier_flash_torch.cu" "$here/xavier_flash_torch.h" "$here/../xavier_flash.h"
xavier-cuda-12.6-env nvcc --std=c++20 -O2 --cudart shared -gencode=arch=compute_72,code=sm_72 \
  -Xcompiler=-fPIC -I"$inc" -I"$inc/torch/csrc/api/include" -I"$inc/$rel" \
  -c "$here/xavier_flash_torch.cu" -o "$work/xavier_flash_torch.o"
printf '%s\n' 'PyTorch glue compiled; linking, dispatch and GPU correctness are not verified.'
