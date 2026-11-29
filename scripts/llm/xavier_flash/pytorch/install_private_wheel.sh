#!/usr/bin/env bash
# Purpose: install the tested private Xavier PyTorch wheel into a new isolated board venv.
# Why: use hash-pinned Python wheels offline without changing the system Python environment.
# Usage: XAVIER_HOST=xavier bash install_private_wheel.sh LOCAL_WHEELHOUSE BOARD_WHEEL SHA256 BOARD_DEST
# Owner: Xavier OS. Capture board snapshots before and after. NVIDIA-containing wheel stays private.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 4 && $2 =~ ^/[a-zA-Z0-9_./+-]+$ && $3 =~ ^[0-9a-f]{64}$ && $4 =~ ^/[a-zA-Z0-9_./+-]+$ ]] || {
  echo 'usage: install_private_wheel.sh LOCAL_WHEELHOUSE BOARD_WHEEL SHA256 BOARD_DEST' >&2; exit 2;
}
wheelhouse=$1 wheel=$2 hash=$3 dest=$4
python3 "$HERE/../../verify_pytorch_build_inputs.py" check-wheelhouse "$wheelhouse"
work=$(ssh -o BatchMode=yes "$HOST" 'mktemp -d /var/tmp/xavier-wheel-deploy.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-wheel-deploy\.[a-zA-Z0-9]{8}$ ]] || { echo 'unexpected staging directory' >&2; exit 1; }
cleanup() { ssh -o BatchMode=yes "$HOST" "rm -rf -- '$work'" || echo "remove owned staging directory manually: $work" >&2; }
trap cleanup EXIT
ssh -o BatchMode=yes "$HOST" mkdir "$work/wheels"
scp -q "$wheelhouse"/*.whl "$HOST:$work/wheels/"
scp -q "$HERE/../../pytorch-cuda126-experiment-requirements.lock" "$HERE/../../guard_pytorch_build.sh" "$HOST:$work/"
ssh -o BatchMode=yes "$HOST" bash -s -- "$work" "$wheel" "$hash" "$dest" <<'REMOTE'
set -euo pipefail
work=$1 wheel=$2 hash=$3 dest=$4
[[ $dest == "$HOME"/* && $dest != *'/../'* && $dest != */.. && $dest != *'/./'* && $dest != */. ]] || { echo 'destination must be a canonical path below the board home' >&2; exit 2; }
printf '%s  %s\n' "$hash" "$wheel" | sha256sum -c -
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'build or another validation is active' >&2; exit 2; }
[[ $(/usr/bin/python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])') = 3.14 ]] || { echo 'CPython 3.14 required' >&2; exit 2; }
parent=${dest%/*}
mkdir -p -- "$parent"
mkdir -m 700 -- "$dest" || { echo 'destination already exists or cannot be created' >&2; exit 2; }
created=1
cleanup_dest() { if [[ $created == 1 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup_dest EXIT
/usr/bin/python3 -m venv "$dest"
grep -Ev '^(nvidia-|torch==)' "$work/pytorch-cuda126-experiment-requirements.lock" > "$work/build-requirements.lock"
PIP_DISABLE_PIP_VERSION_CHECK=1 "$dest/bin/python" -m pip install --no-index --find-links "$work/wheels" --require-hashes --no-deps --no-cache-dir -r "$work/build-requirements.lock"
PIP_DISABLE_PIP_VERSION_CHECK=1 "$dest/bin/python" -m pip install --no-index --no-deps --no-cache-dir "$wheel"
"$dest/bin/python" -m pip check
cat > "$work/smoke.py" <<'PY'
import pathlib, sys
import torch
root = pathlib.Path(sys.argv[1]).resolve()
if not pathlib.Path(torch.__file__).resolve().is_relative_to(root):
    raise RuntimeError('torch imported outside the new venv')
if not torch.cuda.is_available() or torch.cuda.get_device_capability() != (7, 2):
    raise RuntimeError('Xavier sm_72 CUDA device unavailable')
a = torch.arange(64, dtype=torch.float32, device='cuda').reshape(8, 8)
b = a @ torch.eye(8, device='cuda')
torch.cuda.synchronize()
if not torch.equal(a, b):
    raise RuntimeError('CUDA matrix product differs from the reference')
names = {'libtorch_cuda.so', 'libcufile.so.0'}
with open('/proc/self/maps', encoding='utf-8') as f:
    libs = {pathlib.Path(p[-1]).resolve() for line in f if (p := line.split()) and p[-1].startswith('/') and pathlib.Path(p[-1]).name in names}
if len(libs) != 2 or any(not p.is_relative_to(root) for p in libs):
    raise RuntimeError(f'CUDA libraries not both loaded from venv: {sorted(map(str, libs))}')
print(f'PASS: private offline venv {root}; torch {torch.__version__}; CUDA identity matmul verified; libraries {sorted(map(str, libs))}')
PY
bash "$work/guard_pytorch_build.sh" -- xavier-cuda-12.6-env "$dest/bin/python" "$work/smoke.py" "$dest"
created=0
printf 'PASS: installed private venv %s; runtime still depends on the board CUDA driver and toolkit\n' "$dest"
REMOTE
