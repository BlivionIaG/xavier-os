#!/usr/bin/env bash
# Purpose: test a fresh CUDA package transaction in a disposable filesystem root on Xavier.
# Why: exercise the installer and package transaction without replacing the running CUDA installation.
# Usage: XAVIER_HOST=xavier bash validate_cuda126_install_root.sh HEADERS TOOLKIT EXTRA [CUDNN] [NSIGHT_COMPUTE] [NSIGHT_SYSTEMS] [DEBUGGER]
# Owner: Xavier OS. Take board snapshots before and after; this is not a bootable-system install.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# -ge 3 && $# -le 7 ]] || { echo 'usage: validate_cuda126_install_root.sh HEADERS TOOLKIT EXTRA [CUDNN] [NSIGHT_COMPUTE] [NSIGHT_SYSTEMS] [DEBUGGER]' >&2; exit 2; }
for path in "$@"; do
  [[ $path =~ ^/[a-zA-Z0-9_./+-]+$ ]] || { echo "invalid board package path: $path" >&2; exit 2; }
done
guard_b64=$(base64 < "$HERE/../llm/guard_pytorch_build.sh" | tr -d '\n')
test_b64=$(base64 < "$HERE/../../xavier_os/validate/cuda-extended/data/t_nvrtc.cu" | tr -d '\n')
cudnn_b64=$(base64 < "$HERE/../../xavier_os/validate/cuda-extended/data/t_cudnn.cu" | tr -d '\n')
header_b64=$(base64 < "$HERE/../../xavier_os/validate/cuda-extended/data/cudx.h" | tr -d '\n')
installer_b64=$(base64 < "$HERE/install_cuda126.sh" | tr -d '\n')
env_b64=$(base64 < "$HERE/../../xavier_os/ship/lib/xos-env.sh" | tr -d '\n')
ssh -o BatchMode=yes "$HOST" bash -s -- "$#" "$@" "$guard_b64" "$test_b64" "$header_b64" "$installer_b64" "$env_b64" "$cudnn_b64" <<'REMOTE'
set -euo pipefail
count=$1; shift
packages=("${@:1:count}"); shift "$count"
guard_b64=$1 test_b64=$2 header_b64=$3 installer_b64=$4 env_b64=$5 cudnn_b64=$6
headers=${packages[0]} toolkit=${packages[1]} extra=${packages[2]}
for pair in "$headers:cuda-host-headers-2-35" "$toolkit:cuda-toolkit-12-6" "$extra:cuda-toolkit-12-6-extra"; do
  path=${pair%:*}; expected=${pair##*:}
  read -r name _ < <(pacman -Qp "$path")
  [[ $name == "$expected" ]] || { echo "unexpected package: $path" >&2; exit 2; }
  sha256sum "$path"
done
names=(cuda-host-headers-2-35 cuda-toolkit-12-6 cuda-toolkit-12-6-extra)
for path in "${packages[@]:3}"; do
  read -r name _ < <(pacman -Qp "$path")
  case $name in cudnn-9-cuda-12-6|nsight-compute-12-6|nsight-systems-12-6|cuda-debugger-12-6) ;; *) echo "unexpected optional package: $path" >&2; exit 2 ;; esac
  for prior in "${names[@]}"; do [[ $name != "$prior" ]] || { echo "duplicate package: $name" >&2; exit 2; }; done
  names+=("$name")
  sha256sum "$path"
done
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'build or another validation is active' >&2; exit 2; }
work=$(mktemp -d /var/tmp/xavier-cuda126-install-root.XXXXXXXX)
cleanup() { sudo -n rm -rf -- "$work"; }
trap cleanup EXIT
printf '%s' "$guard_b64" | base64 -d > "$work/guard.sh"
printf '%s' "$test_b64" | base64 -d > "$work/t_nvrtc.cu"
printf '%s' "$header_b64" | base64 -d > "$work/cudx.h"
printf '%s' "$cudnn_b64" | base64 -d > "$work/t_cudnn.cu"
sha256sum "$work/guard.sh" "$work/t_nvrtc.cu" "$work/cudx.h"
mkdir -p "$work/root" "$work/db" "$work/cache" "$work/tmp" "$work/bin" \
  "$work/repo/scripts/post-install" "$work/repo/xavier_os/ship/lib"
printf '%s' "$installer_b64" | base64 -d > "$work/repo/scripts/post-install/install_cuda126.sh"
printf '%s' "$env_b64" | base64 -d > "$work/repo/xavier_os/ship/lib/xos-env.sh"
sha256sum "$work/repo/scripts/post-install/install_cuda126.sh" "$work/repo/xavier_os/ship/lib/xos-env.sh"
cp -a /var/lib/pacman/local "$work/db/local"
for name in "${names[@]}"; do
  shopt -s nullglob
  entries=("$work/db/local/$name"-[0-9]*)
  ((${#entries[@]} == 1)) || { echo "expected one installed database entry for $name" >&2; exit 2; }
  rm -rf -- "${entries[0]}"
done
# Run the real installer with an in-namespace transport and pacman redirected to
# the disposable root. The outer SSH connection is real; the inner one is not.
cat > "$work/bin/ssh" <<'SH'
#!/bin/bash
set -euo pipefail
[[ $# == 4 && $1 == -o && $2 == BatchMode=yes && $3 == isolated ]] || exit 2
exec /bin/bash -c "$4"
SH
cat > "$work/bin/sudo" <<'SH'
#!/bin/bash
set -euo pipefail
[[ ${1-} == -n ]] || exit 2
shift
exec "$@"
SH
cat > "$work/bin/pacman" <<'SH'
#!/bin/bash
set -euo pipefail
exec /usr/bin/pacman --root "$CUDA_TEST_WORK/root" --dbpath "$CUDA_TEST_WORK/db" \
  --cachedir "$CUDA_TEST_WORK/cache" "$@"
SH
chmod 755 "$work/bin/ssh" "$work/bin/sudo" "$work/bin/pacman"
# Root sees the host read-only, with only the disposable directory writable.
run_installer() {
  sudo -n bwrap --ro-bind / / --bind "$work" "$work" --dev /dev --proc /proc --unshare-net \
    /usr/bin/env PATH="$work/bin:/usr/bin:/bin" CUDA_TEST_WORK="$work" XAVIER_HOST=isolated \
    /bin/bash "$work/repo/scripts/post-install/install_cuda126.sh" "$@"
}
wrong_order_rc=0
run_installer "$toolkit" "$headers" "${packages[@]:2}" || wrong_order_rc=$?
((wrong_order_rc == 2)) || { echo "swapped required packages should be rejected, got exit $wrong_order_rc" >&2; exit 1; }
for name in "${names[@]}"; do
  if pacman --root "$work/root" --dbpath "$work/db" -Q "$name" >/dev/null 2>&1; then
    echo "package installed despite invalid argument order: $name" >&2
    exit 1
  fi
done
echo 'PASS: swapped required packages rejected without an install'
run_installer "${packages[@]}"
for name in "${names[@]}"; do
  pacman --root "$work/root" --dbpath "$work/db" -Q "$name"
done
[[ -x $work/root/usr/local/cuda-12.6/bin/nvcc && -r $work/root/usr/local/cuda-host-headers-2.35/usr/include/features.h ]] || { echo 'expected installed files missing' >&2; exit 1; }
"$work/root/usr/local/cuda-12.6/bin/nvcc" --version
overlay=(bwrap --ro-bind / / --bind "$work" "$work" --bind "$work/tmp" /tmp --dev-bind /dev /dev --proc /proc --unshare-net
  --ro-bind "$work/root/usr/local/cuda-12.6" /usr/local/cuda-12.6
  --ro-bind "$work/root/usr/local/cuda-host-headers-2.35" /usr/local/cuda-host-headers-2.35)
bash "$work/guard.sh" -- "${overlay[@]}" xavier-cuda-12.6-env nvcc -arch=sm_72 -O2 \
  "$work/t_nvrtc.cu" -o "$work/t_nvrtc" -lnvrtc -L/usr/local/cuda-12.6/lib64/stubs -lcuda
bash "$work/guard.sh" -- "${overlay[@]}" xavier-cuda-12.6-env "$work/t_nvrtc"
if [[ " ${names[*]} " == *' cudnn-9-cuda-12-6 '* ]]; then
  [[ -e $work/root/usr/local/cuda-12.6/targets/aarch64-linux/lib/libcudnn.so ]] || { echo 'cuDNN library missing' >&2; exit 1; }
  bash "$work/guard.sh" -- "${overlay[@]}" xavier-cuda-12.6-env nvcc -arch=sm_72 -O2 \
    "$work/t_cudnn.cu" -o "$work/t_cudnn" -lcudnn
  bash "$work/guard.sh" -- "${overlay[@]}" xavier-cuda-12.6-env "$work/t_cudnn"
fi
if [[ " ${names[*]} " == *' nsight-compute-12-6 '* ]]; then
  [[ -x $work/root/opt/nvidia/nsight-compute/2024.3.2/ncu ]] || { echo 'Nsight Compute binary missing' >&2; exit 1; }
  echo 'Nsight Compute package files present; profiler execution not tested in the disposable root'
fi
if [[ " ${names[*]} " == *' nsight-systems-12-6 '* ]]; then
  [[ -x $work/root/opt/nvidia/nsight-systems/2024.5.4/bin/nsys ]] || { echo 'Nsight Systems binary missing' >&2; exit 1; }
  echo 'Nsight Systems package files present; profiler execution not tested in the disposable root'
fi
if [[ " ${names[*]} " == *' cuda-debugger-12-6 '* ]]; then
  [[ -x $work/root/usr/bin/xavier-cuda-12.6-gdb && -r $work/root/opt/xavier-cuda-debugger/12.6/lib/libcudadebugger.so.1 ]] ||
    { echo 'CUDA debugger launcher or backend missing' >&2; exit 1; }
  echo 'Debugger package files present; debugger execution not tested in the disposable root'
fi
echo '== remove the tested packages from the disposable root =='
sudo -n bwrap --ro-bind / / --bind "$work" "$work" --dev /dev --proc /proc --unshare-net \
  /usr/bin/pacman --root "$work/root" --dbpath "$work/db" --cachedir "$work/cache" -R --noconfirm "${names[@]}"
for name in "${names[@]}"; do
  if pacman --root "$work/root" --dbpath "$work/db" -Q "$name" >/dev/null 2>&1; then
    echo "package still installed in disposable root: $name" >&2; exit 1
  fi
done
[[ ! -e $work/root/usr/local/cuda-12.6/bin/nvcc ]] || { echo 'nvcc survived disposable-root removal' >&2; exit 1; }
echo 'PASS: tested packages removed from disposable root; host installation was not removed'
printf '%s\n' 'PASS: installer transaction in an isolated root and NVRTC/driver checks using the host driver and copied host dependency database (inner SSH simulated)'
REMOTE
