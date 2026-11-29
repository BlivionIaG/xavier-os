#!/usr/bin/env bash
# Purpose: apply the opt-in Xavier sm_72 attention integration to a PyTorch source checkout pinned at one exact commit.
# Why: upstream has no sm_72 FlashAttention backend; this wires the experimental kernels into the stock memory-efficient SDPA ops
#      (docs: PYTORCH_INTEGRATION.md). Nothing changes at runtime unless PyTorch is then built with USE_XAVIER_FLASH=1.
# Usage: bash apply_pytorch_integration.sh --pytorch-src DIR [--check]
#   --check   verify inputs and report the state (unpatched | patched) without writing anything.
# Safe to repeat: already staged sources must match; conflicting files are never overwritten.
# This script only edits DIR; it never builds, runs CUDA, or touches any other path. Run it on a source tree that is NOT being compiled.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
KERNELS=$(cd "$HERE/.." && pwd)
inputs=$HERE/pytorch_integration.inputs
patch=$HERE/0001-xavier-flash-sdpa-integration.patch
rel=aten/src/ATen/native/transformers/cuda/xavier_flash

src='' check=0
while (($#)); do
  case $1 in
    --pytorch-src) [[ $# -ge 2 ]] || { echo 'missing value for --pytorch-src' >&2; exit 2; }; src=$2; shift 2 ;;
    --check) check=1; shift ;;
    --help) echo "usage: ${0##*/} --pytorch-src DIR [--check]"; exit 0 ;;
    *) echo "unknown option: $1" >&2; exit 2 ;;
  esac
done
[[ -n $src && -d $src ]] || { echo 'need --pytorch-src DIR (an existing directory)' >&2; exit 2; }
die() { echo "ERROR: $*" >&2; exit 1; }
input() { sed -n "s/^$1=//p" "$inputs" | head -n1; }
sha() { sha256sum "$1" | cut -d' ' -f1; }

[[ -r $inputs && -r $patch ]] || die 'pytorch_integration.inputs or the patch is missing'
pt_rev=$(input pytorch_commit)
[[ $(git -C "$src" rev-parse HEAD) == "$pt_rev" ]] || die "$src is not at PyTorch commit $pt_rev"
[[ $(sha "$patch") == "$(input patch_sha256)" ]] || die 'patch does not match the sha256 pinned in pytorch_integration.inputs'

glue=(xavier_flash_torch.h xavier_flash_torch.cu xavier_flash_forward_tu.cu xavier_flash_backward_tu.cu)
kern=(xavier_flash.h forward.cu backward.cu)
for f in "${glue[@]}"; do [[ -r $HERE/$f ]] || die "missing glue source: $f"; done
for f in "${kern[@]}"; do [[ -r $KERNELS/$f ]] || die "missing kernel source: $f"; done
grep -q 'extern "C" cudaError_t xavier_fa_forward_gqa' "$KERNELS/forward.cu" || die 'forward.cu does not define xavier_fa_forward_gqa'
grep -q 'extern "C" cudaError_t xavier_fa_backward_gqa' "$KERNELS/backward.cu" || die 'backward.cu does not define xavier_fa_backward_gqa'
grep -q 'xavier_fa_forward_gqa' "$KERNELS/xavier_flash.h" && grep -q 'xavier_fa_backward_gqa' "$KERNELS/xavier_flash.h" || die 'xavier_flash.h does not declare the _gqa entry points'
for fn in xavier_fa_forward_dropout_gqa xavier_fa_forward_dropout_gqa_device; do
  grep -q "extern \"C\" cudaError_t $fn(" "$KERNELS/forward.cu" && grep -q "$fn(" "$KERNELS/xavier_flash.h" ||
    die "forward.cu or xavier_flash.h does not define/declare $fn"
done
for fn in xavier_fa_backward_dropout_gqa xavier_fa_backward_dropout_gqa_device; do
  grep -q "extern \"C\" cudaError_t $fn(" "$KERNELS/backward.cu" && grep -q "$fn(" "$KERNELS/xavier_flash.h" ||
    die "backward.cu or xavier_flash.h does not define/declare $fn"
done

# Patch state: pinned upstream blobs are unpatched; otherwise require the patch to reverse-apply.
unpatched=1
while read -r hash path; do
  [[ -f $src/$path ]] || die "missing in PyTorch tree: $path"
  [[ $(sha "$src/$path") == "$hash" ]] || unpatched=0
done < <(sed -n 's/^upstream_sha256 \([0-9a-f]\{64\}\)  \(.*\)$/\1 \2/p' "$inputs")
if ((unpatched)); then
  git -C "$src" apply --check "$patch" || die 'patch does not apply cleanly'
  state=unpatched
else
  git -C "$src" apply --reverse --check "$patch" || die 'tree is neither pristine nor reverse-applicable; refusing to touch it'
  state=patched
fi
echo "PyTorch tree $src at $pt_rev: $state"
((check)) && exit 0
for f in "${glue[@]}"; do
  [[ ! -L $src/$rel/$f ]] || die "symlinked staged source: $rel/$f"
  [[ ! -e $src/$rel/$f ]] || cmp -s "$HERE/$f" "$src/$rel/$f" || die "conflicting staged source: $rel/$f"
done
for f in "${kern[@]}"; do
  [[ ! -L $src/$rel/kernels/$f ]] || die "symlinked staged source: $rel/kernels/$f"
  [[ ! -e $src/$rel/kernels/$f ]] || cmp -s "$KERNELS/$f" "$src/$rel/kernels/$f" || die "conflicting staged source: $rel/kernels/$f"
done


[[ $state == unpatched ]] && git -C "$src" apply "$patch"
mkdir -p "$src/$rel/kernels"
for f in "${glue[@]}"; do install -m 0644 "$HERE/$f" "$src/$rel/$f"; done
for f in "${kern[@]}"; do install -m 0644 "$KERNELS/$f" "$src/$rel/kernels/$f"; done

echo "staged sources (sha256):"
kernel_paths=()
for f in "${kern[@]}"; do kernel_paths+=("kernels/$f"); done
(cd "$src/$rel" && sha256sum "${glue[@]}" "${kernel_paths[@]}")
echo "patch sha256: $(sha "$patch")"
echo 'Build with USE_XAVIER_FLASH=1 (or -DUSE_XAVIER_FLASH=ON) and TORCH_CUDA_ARCH_LIST=7.2; see PYTORCH_INTEGRATION.md.'
