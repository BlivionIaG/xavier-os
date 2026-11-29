#!/usr/bin/env bash
# Purpose: validate private-wheel installation without changing an existing Python environment.
# Why: extraction alone does not test whether pip accepts the wheel and its build tag.
# Usage: XAVIER_HOST=xavier bash check_wheel_install.sh WHEEL SHA256 VENV_PYTHON
# Owner: Xavier CUDA workflow. Capture board snapshots before and after.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=/dev/null
. "$HERE/../../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 3 && $1 =~ ^/[a-zA-Z0-9_./+-]+$ && $2 =~ ^[0-9a-f]{64}$ && $3 =~ ^/[a-zA-Z0-9_./+-]+$ ]] || { echo 'usage: check_wheel_install.sh WHEEL SHA256 VENV_PYTHON' >&2; exit 2; }
ssh -o BatchMode=yes "$HOST" bash -s -- "$1" "$2" "$3" <<'REMOTE'
set -euo pipefail
wheel=$1 sha=$2 python=$3
printf '%s  %s\n' "$sha" "$wheel" | sha256sum -c -
[[ -x $python ]] || { echo 'missing Python interpreter' >&2; exit 2; }
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'build or another validation is active' >&2; exit 2; }
work=$(mktemp -d /var/tmp/xavier-wheel-install.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
"$python" -m venv "$work/installer"
PIP_DISABLE_PIP_VERSION_CHECK=1 "$work/installer/bin/python" -m pip install --no-index --no-deps --no-cache-dir --no-compile --target "$work/target" "$wheel"
PYTHONPATH="$work/target" xavier-cuda-12.6-env "$python" - <<'PY'
import os
from pathlib import Path
import torch
root = Path(os.environ["PYTHONPATH"].split(os.pathsep)[0]).resolve()
names = {"libtorch_cuda.so", "libcufile.so.0"}
with open("/proc/self/maps", encoding="utf-8") as maps:
    mapped = {str(Path(fields[-1]).resolve()) for line in maps if (fields := line.split()) and fields[-1].startswith("/") and Path(fields[-1]).name in names}
expected = {str(root / "torch/lib" / name) for name in names}
if mapped != expected or not Path(torch.__file__).resolve().is_relative_to(root):
    raise RuntimeError(f"unexpected installed libraries: {sorted(mapped)}; expected {sorted(expected)}")
print(f"installed torch={torch.__file__}")
print(f"mapped libraries={sorted(mapped)}")
print(f"build_info={torch.ops.xavier_flash.build_info()}")
print("PASS: private wheel installed and imported from isolated target")
PY
REMOTE
