#!/usr/bin/env bash
# Purpose: validate a PyTorch CUDA wheel on Xavier without installing it into an existing environment.
# Why: cubin presence is not evidence of GPU execution; use a pinned wheel and an isolated extraction.
# Usage: bash validate_pytorch_cuda126_board.sh WHEEL SHA256 BUILD_VENV_PYTHON [--benchmark|--integration|--integration-long]
# Owner: xavier project. Take before/after board snapshots when invoking this script.
set -euo pipefail
[[ $# == 3 || ( $# == 4 && ( $4 == --benchmark || $4 == --integration || $4 == --integration-long ) ) ]] || { echo "usage: $0 WHEEL SHA256 BUILD_VENV_PYTHON [--benchmark|--integration|--integration-long]" >&2; exit 2; }
wheel=$(realpath "$1")
sha=$2
python=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
test_script=$here/pytorch_cuda126_smoke.py
[[ ${4:-} != --benchmark ]] || test_script=$here/pytorch_cuda126_attention_bench.py
[[ ${4:-} != --integration && ${4:-} != --integration-long ]] || test_script=$here/xavier_flash/pytorch/test_pytorch_integration.py
[[ -f $wheel && -x $python && $sha =~ ^[0-9a-f]{64}$ ]] || { echo 'invalid wheel, interpreter or SHA-256' >&2; exit 2; }
printf '%s  %s\n' "$sha" "$wheel" | sha256sum -c -
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f $lock && ! -L $lock ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$lock"
flock -x -n 9 || { echo 'build, archive or another validation is active' >&2; exit 2; }
work=$(mktemp -d /var/tmp/xavier-cuda126-stage/pytorch-wheel-test.XXXXXXXX)
cleanup() { trap '' INT TERM; kill -TERM %% 2>/dev/null || true; wait 2>/dev/null || true; rm -rf -- "$work"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
unzip -q "$wheel" -d "$work"
sensors() {
  local f value max=0
  for f in /sys/class/thermal/thermal_zone*/temp; do
    [[ -r $f ]] || continue
    value=$(<"$f") || continue
    [[ $value =~ ^[0-9]+$ ]] && ((value > max)) && max=$value
  done
  TEMP_MC=$max
  RAM_PCT=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; h=1} END{if (t>0 && h) print int((t-a)*100/t); else print -1}' /proc/meminfo)
}
sensors
((TEMP_MC > 0 && TEMP_MC < 70000 && RAM_PCT >= 0 && RAM_PCT < 92)) || { echo "unsafe or unreadable sensors: ${TEMP_MC}mC RAM=${RAM_PCT}%" >&2; exit 2; }
printf 'Test source sha256: '; sha256sum "$test_script"
test_args=("$work")
timeout_s=300
case ${4:-} in
  --integration) test_args=(); timeout_s=900 ;;
  --integration-long) test_args=(--long); timeout_s=900 ;;
esac
PYTHONPATH="$work" timeout --kill-after=10 "$timeout_s" xavier-cuda-12.6-env "$python" "$test_script" "${test_args[@]}" &
child=$!
aborted=0
while [[ -n $(jobs -rp) ]]; do
  sensors
  if ((TEMP_MC <= 0 || TEMP_MC >= 75000 || RAM_PCT < 0 || RAM_PCT >= 92)); then
    echo "safety abort: ${TEMP_MC}mC RAM=${RAM_PCT}%" >&2
    aborted=1
    kill -TERM %% 2>/dev/null || true
    break
  fi
  sleep 1
done
set +e
wait "$child"
rc=$?
set -e
((aborted == 0)) || exit 1
exit "$rc"
