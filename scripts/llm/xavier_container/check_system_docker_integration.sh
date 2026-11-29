#!/usr/bin/env bash
# Purpose: READ-ONLY report on what the SYSTEM Docker daemon would need before `--runtime nvidia` / `--gpus` can work on the Xavier.
# Why: the private-daemon validation (validate_docker_gpu.sh) does not say anything about the system dockerd. This records its facts
#   (runtimes, daemon flags and PATH, toolkit files, live CDI registry, device nodes and network state) and derives per-route verdicts.
#   (ADR 0018, SYSTEM_INTEGRATION.md): save the output of each run.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_container/check_system_docker_integration.sh [facts | assess [--require ROUTE_ID]]
#   default: assess. ROUTE_ID: runtime-nvidia | gpus-all-with-runtime-nvidia | gpus-all-plain. Exit 3 when the required route is not
#   PREREQ-MET. PREREQ-MET is a statement about prerequisites, not proof that the system daemon works.
# Owner: Xavier OS. Needs passwordless sudo on the board (reads the dockerd process entries and uses the system docker socket).
#   Starts no container, installs and restarts nothing, writes no file on the board; see system_docker_integration_board.sh.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# -gt 0 ]] || set -- assess
case $1 in
  facts) [[ $# -eq 1 ]] || { echo "usage: $0 [facts | assess [--require ROUTE_ID]]" >&2; exit 2; } ;;
  assess)
    if [[ $# -gt 1 ]]; then
      [[ $# -eq 3 && $2 = --require ]] || { echo "usage: $0 [facts | assess [--require ROUTE_ID]]" >&2; exit 2; }
      # The arguments are re-parsed by the remote shell: only a known route id may reach it.
      case $3 in
        runtime-nvidia | gpus-all-with-runtime-nvidia | gpus-all-plain) ;;
        *) echo "unknown ROUTE_ID '$3'" >&2; exit 2 ;;
      esac
    fi
    ;;
  *) echo "usage: $0 [facts | assess [--require ROUTE_ID]]" >&2; exit 2 ;;
esac
exec ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 -o ServerAliveCountMax=4 "$HOST" sudo -n bash -s -- "$@" <"$HERE/system_docker_integration_board.sh"
