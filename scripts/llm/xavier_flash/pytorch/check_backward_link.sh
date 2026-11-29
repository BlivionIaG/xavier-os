#!/usr/bin/env bash
# Purpose: compile changed PyTorch attention sources in isolation, link existing objects, and run the GPU integration suite.
# Why: validate the integration without another full PyTorch build or modifying either preserved build tree.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_flash/pytorch/check_backward_link.sh ORIGINAL SHADOW [--keep]
# Owner: Xavier CUDA workflow. Take before/after board snapshots; this produces a diagnostic library, not a wheel.
# --keep retains the private work directory, including compiled objects and library, for subsequent validation.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ ( $# == 2 || ( $# == 3 && $3 == --keep ) ) && $1 =~ ^/var/tmp/xavier-cuda126-stage/pytorch-sm72\.[[:alnum:]]{8}$ && $2 =~ ^/var/tmp/xavier-cuda126-stage/pytorch-shadow\.[[:alnum:]]{8}$ ]] || { echo 'usage: check_backward_link.sh ORIGINAL SHADOW [--keep]' >&2; exit 2; }
original=$1 shadow=$2 keep=${3:-}
work=$(ssh -o BatchMode=yes "$HOST" 'mktemp -d /var/tmp/xavier-pytorch-link.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-pytorch-link\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary path' >&2; exit 2; }
cleanup() { if [[ $keep == --keep ]]; then echo "Retained private diagnostic directory: $work"; else ssh -o BatchMode=yes "$HOST" rm -rf -- "$work"; fi; }
trap cleanup EXIT
scp -q "$HERE/0001-xavier-flash-sdpa-integration.patch" "$HERE/pytorch_integration.inputs" "$HERE/test_pytorch_integration.py" \
  "$HERE/xavier_flash_torch.h" "$HERE/xavier_flash_torch.cu" "$HERE/xavier_flash_forward_tu.cu" "$HERE/xavier_flash_backward_tu.cu" \
  "$HERE/../xavier_flash.h" "$HERE/../forward.cu" "$HERE/../backward.cu" "$HOST:$work/"
ssh -o BatchMode=yes "$HOST" bash -s -- "$work" "$original" "$shadow" <<'REMOTE'
set -euo pipefail
work=$1 original=$2 shadow=$3
for path in "$original" "$shadow"; do
  [[ -d $path && ! -L $path && $(realpath -e "$path") == "$path" ]] || { echo "invalid tree: $path" >&2; exit 2; }
done
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x 9
rel=aten/src/ATen/native/transformers/cuda/attention_backward.cu
obj=caffe2/CMakeFiles/torch_cuda.dir/__/aten/src/ATen/native/transformers/cuda
patch=$work/0001-xavier-flash-sdpa-integration.patch
expected=$(awk -F= '$1 == "patch_sha256" {print $2}' "$work/pytorch_integration.inputs")
[[ $expected =~ ^[0-9a-f]{64}$ ]] || { echo 'invalid patch hash' >&2; exit 2; }
printf '%s  %s\n' "$expected" "$patch" | sha256sum -c -
shopt -s nullglob
wheels=("$shadow"/dist/resume-*/torch-*.whl)
((${#wheels[@]} == 1)) || { echo "expected one resumed wheel, found ${#wheels[@]}" >&2; exit 2; }
wheel=${wheels[0]}
sha256sum "$wheel" "$work/test_pytorch_integration.py"
mkdir -p "$work/obj" "$work/tmp" "$work/lib"
while read -r marker hash path; do
  [[ $marker == upstream_sha256 ]] || continue
  printf '%s  %s\n' "$hash" "$original/src/$path" | sha256sum -c -
  mkdir -p "$work/tree/$(dirname "$path")"
  cp "$original/src/$path" "$work/tree/$path"
done < "$work/pytorch_integration.inputs"
(cd "$work/tree" && git apply "$patch")
for path in aten/src/ATen/CMakeLists.txt caffe2/CMakeLists.txt; do
  cmp -s "$work/tree/$path" "$shadow/src/$path" || { echo "changed build configuration requires a broader build: $path" >&2; exit 2; }
done
stage=$shadow/src/aten/src/ATen/native/transformers/cuda/xavier_flash
mkdir -p "$work/stage/kernels" "$work/obj/xavier_flash"
for f in xavier_flash_torch.h xavier_flash_torch.cu xavier_flash_forward_tu.cu xavier_flash_backward_tu.cu; do
  cp "$work/$f" "$work/stage/$f"
done
for f in xavier_flash.h forward.cu backward.cu; do cp "$work/$f" "$work/stage/kernels/$f"; done
(cd "$work/stage" && sha256sum xavier_flash_torch.h xavier_flash_torch.cu xavier_flash_forward_tu.cu xavier_flash_backward_tu.cu kernels/xavier_flash.h kernels/forward.cu kernels/backward.cu)
objects=()
for f in attention.cu attention_backward.cu; do
  p=aten/src/ATen/native/transformers/cuda/$f
  if ! cmp -s "$work/tree/$p" "$shadow/src/$p" || ! cmp -s "$work/stage/xavier_flash_torch.h" "$stage/xavier_flash_torch.h"; then
    objects+=("$obj/$f.o")
  fi
done
if ! cmp -s "$work/stage/xavier_flash_torch.h" "$stage/xavier_flash_torch.h" ||
   ! cmp -s "$work/stage/xavier_flash_torch.cu" "$stage/xavier_flash_torch.cu" ||
   ! cmp -s "$work/stage/xavier_flash_forward_tu.cu" "$stage/xavier_flash_forward_tu.cu" ||
   ! cmp -s "$work/stage/xavier_flash_backward_tu.cu" "$stage/xavier_flash_backward_tu.cu" ||
   ! cmp -s "$work/stage/kernels/xavier_flash.h" "$stage/kernels/xavier_flash.h" ||
   ! cmp -s "$work/stage/kernels/forward.cu" "$stage/kernels/forward.cu" ||
   ! cmp -s "$work/stage/kernels/backward.cu" "$stage/kernels/backward.cu"; then
  for f in xavier_flash_torch.cu xavier_flash_forward_tu.cu xavier_flash_backward_tu.cu; do objects+=("$obj/xavier_flash/$f.o"); done
fi
(( ${#objects[@]} > 0 )) || { echo 'no changed attention objects to validate' >&2; exit 2; }
sha256sum "$work/tree/$rel"
cp -a "$shadow/src/build/lib/." "$work/lib/"
rm -f -- "$work/lib/libtorch_cuda.so"
cd "$shadow/src/build"
link=$(ninja -t commands lib/libtorch_cuda.so | tail -1)
[[ $link == *' -o lib/libtorch_cuda.so '* ]] || { echo 'unexpected Ninja link command' >&2; exit 2; }
depfile=caffe2/CMakeFiles/torch_cuda.dir/link.d
[[ $link == *"--dependency-file=$depfile"* ]] || { echo 'unexpected linker dependency file' >&2; exit 2; }
link=${link//"--dependency-file=$depfile"/--dependency-file=\/tmp\/xavier-link.d}
# shellcheck source=/dev/null
. "$HOME/.local/share/xavier-ccache/env.sh"
sensors() {
  local f value max=0
  for f in /sys/class/thermal/thermal_zone*/temp; do
    [[ -r $f ]] || continue; value=$(<"$f") || continue
    [[ $value =~ ^[0-9]+$ ]] && ((value > max)) && max=$value
  done
  TEMP_MC=$max
  RAM_PCT=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; h=1} END{if (t>0 && h) print int((t-a)*100/t); else print -1}' /proc/meminfo)
}
guarded() {
  sensors
  ((TEMP_MC > 0 && TEMP_MC < 70000 && RAM_PCT >= 0 && RAM_PCT < 92)) || { echo "unsafe sensors: ${TEMP_MC}mC RAM=$RAM_PCT%" >&2; return 1; }
  timeout --kill-after=10 1800 "$@" &
  local child=$! aborted=0 rc
  while [[ -n $(jobs -rp) ]]; do
    sensors
    if ((TEMP_MC <= 0 || TEMP_MC >= 75000 || RAM_PCT < 0 || RAM_PCT >= 92)); then
      echo "safety abort: ${TEMP_MC}mC RAM=$RAM_PCT%" >&2; aborted=1; kill -TERM "$child" 2>/dev/null || true; break
    fi
    sleep 1
  done
  rc=0; wait "$child" || rc=$?
  ((aborted == 0 && rc == 0)) || return 1
}
common=(--ro-bind / / --dev-bind /dev/null /dev/null --ro-bind "$shadow/src" "$original/src" --bind "$work/tmp" /tmp
  --bind "$HOME/.local/share/xavier-ccache" "$HOME/.local/share/xavier-ccache" --chdir "$shadow/src/build"
  --ro-bind "$work/tree/aten/src/ATen/native/transformers/cuda/attention.cu" "$original/src/aten/src/ATen/native/transformers/cuda/attention.cu"
  --ro-bind "$work/tree/$rel" "$original/src/$rel"
  --ro-bind "$work/stage" "$original/src/aten/src/ATen/native/transformers/cuda/xavier_flash")
mounts=()
for target in "${objects[@]}"; do
  compile=$(ninja -t commands "$target" | tail -1)
  [[ $compile == *'-DUSE_XAVIER_FLASH'* || $target == */xavier_flash/* ]] || { echo "unexpected compiler command for $target" >&2; exit 2; }
  output_dir=$work/obj
  [[ $target == */xavier_flash/* ]] && output_dir=$work/obj/xavier_flash
  echo "Compiling changed object $target"
  guarded bwrap "${common[@]}" --bind "$output_dir" "$shadow/src/build/$(dirname "$target")" bash -c "$compile"
  file=$output_dir/$(basename "$target")
  test -s "$file"
  mounts+=(--ro-bind "$file" "$shadow/src/build/$target")
done
echo 'Linking a temporary library from the updated and existing objects.'
guarded bwrap "${common[@]}" "${mounts[@]}" --bind "$work/lib" "$shadow/src/build/lib" bash -c "$link"
test -s "$work/lib/libtorch_cuda.so"
sha256sum "$work/lib/libtorch_cuda.so"
"$shadow/venv/bin/python" -m zipfile -e "$wheel" "$work/pkg"
cp "$work/lib/libtorch_cuda.so" "$work/pkg/torch/lib/libtorch_cuda.so"
echo 'Running the integration suite against the temporary linked library; this is not a packaged wheel.'
PYTHONPATH="$work/pkg:$work" LD_LIBRARY_PATH="$work/pkg/torch/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" XAVIER_LINK_WORK="$work" xavier-cuda-12.6-env "$shadow/venv/bin/python" -c 'import os, runpy; import test_pytorch_integration as t; t.gate(); expected=os.path.realpath(os.environ["XAVIER_LINK_WORK"] + "/pkg/torch/lib/libtorch_cuda.so"); mapped={line.split()[-1] for line in open("/proc/self/maps") if "libtorch_cuda.so" in line}; print("mapped libtorch_cuda:", mapped, flush=True); assert mapped == {expected}, "unexpected CUDA library"; runpy.run_module("test_pytorch_integration", run_name="__main__")'
REMOTE
