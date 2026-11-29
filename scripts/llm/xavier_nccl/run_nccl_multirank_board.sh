#!/usr/bin/env bash
# Purpose: run the same-GPU multi-rank NCCL validation on the Xavier board from the workstation.
# Why: scripts/llm/build_nccl230_cuda126.sh proves the Xavier-patched NCCL 2.30.7 with ONE rank only. Xavier has one CUDA device, so
#   multi-device NCCL cannot run here; NCCL 2.30's documented NCCL_MULTI_RANK_GPU_ENABLE=1 allows several ranks on that one GPU. This
#   exercises it (N communicators in one process, and N processes) with bit-exact numerical checks, forced SHM and NET/Socket
#   transports, CUDA graph replay, and a negative control that requires NCCL to reject duplicate-GPU ranks when the switch is off.
#   A pass is same-GPU, single-board evidence: not multi-device, inter-board or multi-node. See nccl_multirank_board.sh for the cases.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_nccl/run_nccl_multirank_board.sh [--keep] [board options]
#   board options go to nccl_multirank_board.sh unchanged: --matrix quick|full (default full), --cases a,b,c, --nranks N (default 2),
#   --nccl-build DIR (default /var/tmp/xavier-cuda126-stage/nccl230-candidate; or an nccl230-clean.XXXXXXXX directory), --max-ctas N,
#   --wait-seconds S, --case-timeout S, --max-count-inproc N, --max-count-multiproc N.
#   --list prints the selected cases from the local copy and touches no board.
#   --keep leaves the board's private work directory (per-case NCCL logs) after a passing run; it is always kept after a failure.
# Needs a built NCCL: run `XAVIER_HOST=xavier bash scripts/llm/build_nccl230_cuda126.sh` first. The build tree must equal pinned NCCL
#   73cf112 plus scripts/llm/nccl-2.30.7-xavier.patch (the board script verifies this). Take before/after board snapshots around a run.
# Exit codes: 0 all selected cases passed | 1 a case failed | 2 usage or missing prerequisite | 4 board busy (build lock held) |
#   255 ssh failure. Owner: Xavier OS.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
keep=0
list=0
args=()
for a in "$@"; do
  case $a in
    --keep) keep=1 ;;
    -h | --help) usage ;;
    *)
      [[ $a =~ ^[A-Za-z0-9_./,=+-]+$ ]] || { echo "unsupported character in argument: $a" >&2; exit 2; }
      [[ $a != --list ]] || list=1
      args+=("$a")
      ;;
  esac
done
if ((list)); then exec bash "$HERE/nccl_multirank_board.sh" "${args[@]}"; fi

sources=("$HERE/nccl_multirank_samegpu.cu" "$HERE/nccl_multirank_board.sh" "$HERE/../nccl-2.30.7-xavier.patch" "$HERE/../guard_pytorch_build.sh")
for f in "${sources[@]}"; do [[ -r $f ]] || { echo "missing $f" >&2; exit 2; }; done
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2

echo 'local source sha256:'
if command -v sha256sum >/dev/null; then sha256sum "${sources[@]}"; else shasum -a 256 "${sources[@]}"; fi

ssh -o BatchMode=yes "$HOST" mkdir -p /var/tmp/xavier-cuda126-stage
work=$(ssh -o BatchMode=yes "$HOST" mktemp -d /var/tmp/xavier-cuda126-stage/nccl-multirank.XXXXXXXX)
[[ $work =~ ^/var/tmp/xavier-cuda126-stage/nccl-multirank\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary directory' >&2; exit 1; }
cleanup() { ssh -o BatchMode=yes "$HOST" rm -rf -- "$work" || true; }
trap cleanup EXIT
scp -q "${sources[@]}" "$HOST:$work/"
trap - EXIT

rc=0
ssh -o BatchMode=yes "$HOST" bash "$work/nccl_multirank_board.sh" --work "$work" ${args[@]+"${args[@]}"} || rc=$?
if ((rc == 0 && keep == 0)); then
  cleanup
else
  echo "board work directory kept: $HOST:$work (per-case logs under results/)" >&2
fi
exit "$rc"
