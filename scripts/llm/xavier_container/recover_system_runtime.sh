#!/usr/bin/env bash
# Purpose: finish rollback after the Xavier NVIDIA runtime reload retained an in-memory runtime.
# Why: Docker may retain a runtime when its configuration file is removed before reload.
# Usage: XAVIER_HOST=xavier bash recover_system_runtime.sh
# Owner: Xavier OS. Capture board snapshots before and after; never restart Docker.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 0 ]] || { echo 'usage: recover_system_runtime.sh' >&2; exit 2; }
ssh -o BatchMode=yes "$HOST" sudo -n bash -s <<'REMOTE'
set -euo pipefail
state=/var/lib/xavier-docker-integration
base=/opt/xavier-nvidia-container-toolkit
prefix=$base/1.20.1
config=/etc/docker/daemon.json
[[ -d $state && -f $state/daemon.json.was-absent && -f $state/token && -f $prefix/.xavier-install-token ]] || { echo 'matching rollback state missing' >&2; exit 2; }
cmp -s "$state/token" "$prefix/.xavier-install-token" || { echo 'ownership token mismatch' >&2; exit 2; }
[[ ! -e $config && ! -L $config && -d /etc/docker && ! -L /etc/docker ]] || { echo 'Docker configuration is not absent; refusing' >&2; exit 2; }
[[ -z $(docker ps -q) && $(docker info --format '{{.DefaultRuntime}}') == runc ]] || { echo 'running containers or changed default; refusing' >&2; exit 2; }
[[ $(find "$base" -mindepth 1 -maxdepth 1 -printf '%f\n') == 1.20.1 ]] || { echo 'unexpected files in runtime prefix; refusing removal' >&2; exit 2; }
before=$(systemctl show -p MainPID -p NRestarts docker.service)
printf '{"runtimes":{}}\n' > "$state/rollback-empty.json"
dockerd --validate --config-file="$state/rollback-empty.json"
ln "$state/rollback-empty.json" "$config"
systemctl reload docker.service
[[ $(systemctl show -p MainPID -p NRestarts docker.service) == "$before" ]] || { echo 'daemon process changed; files retained' >&2; exit 1; }
[[ $(docker info --format '{{json .Runtimes}}') != *'"nvidia"'* ]] || { echo 'runtime retained by Docker; files and empty config retained' >&2; exit 1; }
[[ $(sha256sum "$config" | cut -d' ' -f1) == $(sha256sum "$state/rollback-empty.json" | cut -d' ' -f1) ]] || { echo 'configuration changed concurrently; files retained' >&2; exit 1; }
rm -- "$config"
if [[ -f $state/config-dir-created ]]; then rmdir /etc/docker 2>/dev/null || echo 'NOTE: /etc/docker not empty; retained' >&2; fi
rm -rf --one-file-system -- "$base"
rm -rf --one-file-system -- "$state"
echo 'PASS: NVIDIA runtime removed from running Docker; original absent config restored; no restart'
REMOTE
