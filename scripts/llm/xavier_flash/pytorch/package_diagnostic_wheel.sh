#!/usr/bin/env bash
# Purpose: package the validated incremental PyTorch CUDA library into a private test wheel.
# Why: test packaging without rebuilding PyTorch or altering the preserved original wheel.
# Usage: XAVIER_HOST=xavier bash package_diagnostic_wheel.sh WHEEL LIBTORCH_CUDA LIBCUFILE VENV_PYTHON PATCHELF_PACKAGE
# Owner: Xavier CUDA workflow. Capture board snapshots before and after; do not redistribute this wheel.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$HERE/../../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 5 ]] || { echo 'usage: package_diagnostic_wheel.sh WHEEL LIBTORCH_CUDA LIBCUFILE VENV_PYTHON PATCHELF_PACKAGE' >&2; exit 2; }
for path in "$1" "$2" "$3" "$4"; do
  [[ $path =~ ^/[a-zA-Z0-9_./+-]+$ ]] || { echo "invalid board path: $path" >&2; exit 2; }
done
package=$5
printf '%s  %s\n' e0419cf2419f339ba234cd241b568b7b5a965b100c207673b7b42c4db5bd4d15 "$package" | shasum -a 256 -c -
work=$(ssh -o BatchMode=yes "$HOST" 'mktemp -d /var/tmp/xavier-private-wheel.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-private-wheel\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary path' >&2; exit 2; }
keep=0
cleanup() { if ((keep)); then echo "Private wheel directory: $work/out"; else ssh -o BatchMode=yes "$HOST" rm -rf -- "$work"; fi; }
trap cleanup EXIT
scp -q "$package" "$HOST:$work/patchelf.pkg.tar.xz"
ssh -o BatchMode=yes "$HOST" bash -s -- "$work" "$1" "$2" "$3" "$4" <<'REMOTE'
set -euo pipefail
work=$1 wheel=$2 lib=$3 cufile=$4 python=$5
printf '%s  %s\n' \
  9a6a5709125bd62b1db36952b77ddd47a495fd62cfb0c454484196c8e100b4ec "$wheel" \
  85097227f11dd621a8e2db4540d98cb5947b844353d56e1043a64c1427158cf1 "$lib" \
  98ce18118307566b66d4a36abe7a1b3a40e1dad51e71c7fd1ae0227fad7ca4b7 "$cufile" \
  e0419cf2419f339ba234cd241b568b7b5a965b100c207673b7b42c4db5bd4d15 "$work/patchelf.pkg.tar.xz" | sha256sum -c -
[[ -x $python ]] || { echo 'missing build virtualenv Python' >&2; exit 2; }
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'build or another validation is active' >&2; exit 2; }
mkdir "$work/tool" "$work/unpacked" "$work/out"
tar -xJf "$work/patchelf.pkg.tar.xz" -C "$work/tool" usr/bin/patchelf
"$work/tool/usr/bin/patchelf" --version
"$python" -m wheel unpack "$wheel" --dest "$work/unpacked"
shopt -s nullglob
roots=("$work"/unpacked/torch-*)
((${#roots[@]} == 1)) || { echo 'unexpected unpacked wheel layout' >&2; exit 2; }
root=${roots[0]}
[[ -f $root/torch/lib/libtorch_cuda.so && -f $root/torch/lib/libtorch_python.so && ! -e $root/torch/lib/libcufile.so.0 ]] || { echo 'unexpected wheel library layout' >&2; exit 2; }
cp -- "$lib" "$root/torch/lib/libtorch_cuda.so"
cp -- "$cufile" "$root/torch/lib/libcufile.so.0"
for library in libtorch_cuda.so libtorch_python.so; do
  "$work/tool/usr/bin/patchelf" --set-rpath '$ORIGIN:/usr/local/cuda-12.6/lib64' "$root/torch/lib/$library"
  [[ $("$work/tool/usr/bin/patchelf" --print-rpath "$root/torch/lib/$library") == '$ORIGIN:/usr/local/cuda-12.6/lib64' ]] || exit 1
done
"$python" -m wheel pack "$root" --build-number 1 --dest-dir "$work/out"
outputs=("$work"/out/*.whl)
((${#outputs[@]} == 1)) || { echo 'unexpected output wheel count' >&2; exit 2; }
sha256sum "${outputs[0]}"
rm -rf -- "$work/unpacked" "$work/tool" "$work/patchelf.pkg.tar.xz"
REMOTE
keep=1
