#!/usr/bin/env bash
# Purpose: functional validation of a REGISTERED NVIDIA runtime in the SYSTEM Docker daemon of the Xavier with a real CUDA 12.6 sm_72 workload,
#   plus negative controls. Launcher: sends validate_system_docker_gpu_board.sh (and the helper scripts it reuses) to the board as root.
# Why: validate_docker_gpu.sh proved `--runtime nvidia [--gpus]` only in a private dockerd; check_system_docker_integration.sh only reports
#   prerequisites. After the owner has registered the runtime (SYSTEM_INTEGRATION.md, stage 1) this is the missing functional proof, run
#   with the same probe image and the same judging code. See the board script's header for exactly what is created, checked and removed.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_container/validate_system_docker_gpu.sh preflight [--require-gpus]
#          every refusal check, creates nothing, exit 0 = "a run would start" (exit 4 refused, 3 --require-gpus not PREREQ-MET)
#        XAVIER_HOST=xavier bash scripts/llm/xavier_container/validate_system_docker_gpu.sh run --confirm-system-daemon [--require-gpus]
#          imports ONE image and starts up to 9 short containers in the SYSTEM dockerd, then removes only what it created.
#   --confirm-system-daemon is mandatory for `run`: it records that the owner approved a window. Save check_system_docker_integration.sh output
#   before and after (ADR 0018); the run itself also compares the full facts and the docker inventory.
#   --require-gpus: refuse (exit 3) unless the `--gpus` route is PREREQ-MET too; without it a not-ready `--gpus` route is reported as NOT RUN
#   and the result is labelled "runtime route only".
# Needs passwordless sudo on the board, the GPU/build lock file of the board, and no other GPU workload, no running container and no earlier
#   unfinished run for the whole run. It never restarts or reloads docker/containerd, never changes daemon settings, networks, firewall or
#   power/boot state, and needs no network access. Offline checks (no board): bash scripts/llm/xavier_container/selftest_system_validation.sh
# Owner: Xavier OS.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
usage() {
  echo "usage: $0 preflight [--require-gpus] [--allow-desktop] | run --confirm-system-daemon [--require-gpus] [--allow-desktop]" >&2
  exit 2
}
[[ $# -gt 0 ]] || usage
mode=$1
shift
confirm=0
flags=()
for a in "$@"; do
  # The arguments are re-parsed by the remote shell: only these exact words may reach it.
  case $a in
    --require-gpus) flags+=("$a") ;;
    --allow-desktop) flags+=("$a") ;;
    --confirm-system-daemon) confirm=1; flags+=("$a") ;;
    *) usage ;;
  esac
done
case $mode in
  preflight) [[ $confirm = 0 ]] || usage ;;
  run) [[ $confirm = 1 ]] || { echo "run creates and removes an image and containers in the SYSTEM dockerd: add --confirm-system-daemon once the owner has approved a window" >&2; exit 2; } ;;
  *) usage ;;
esac
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
args=("$mode")
if [[ $mode = run ]]; then args+=("$(base64 <"$HERE/docker_gpu_probe.cu" | tr -d '\n')"); fi
args+=(${flags[@]+"${flags[@]}"})
# One stdin stream under `bash -s`: the two helper scripts only define functions (SOURCE_ONLY), the board script then runs.
{
  printf 'XAVIER_DOCKER_GPU_SOURCE_ONLY=1\nXAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY=1\n'
  cat "$HERE/validate_docker_gpu_board.sh" "$HERE/system_docker_integration_board.sh"
  printf '\nunset XAVIER_DOCKER_GPU_SOURCE_ONLY XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY\n'
  cat "$HERE/validate_system_docker_gpu_board.sh"
} | ssh -o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$HOST" sudo -n bash -s -- "${args[@]}"
