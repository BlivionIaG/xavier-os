#!/usr/bin/env bash
# Purpose: enable Docker's --gpus hook for the existing Xavier NVIDIA CSV runtime.
# Why: dockerd discovers the hook at startup; a configuration reload alone cannot register it.
# Usage: XAVIER_HOST=xavier bash enable_system_gpus.sh
# Owner: Xavier OS. Requires before/after board snapshots. Restarts Docker, never reboots the board.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 0 ]] || { echo 'usage: enable_system_gpus.sh' >&2; exit 2; }
ssh -o BatchMode=yes "$HOST" sudo -n bash -s <<'REMOTE'
set -euo pipefail
prefix=/opt/xavier-nvidia-container-toolkit/1.20.1
state=/var/lib/xavier-docker-integration
hookdir=$prefix/docker-hook-bin
dropin=/etc/systemd/system/docker.service.d/90-xavier-gpu-hook.conf
config=$prefix/config.toml
hook=$prefix/root/usr/bin/nvidia-container-runtime-hook
[[ $(id -u) == 0 && -f $state/token && -f $prefix/.xavier-install-token ]] || { echo 'runtime ownership state missing' >&2; exit 2; }
cmp -s "$state/token" "$prefix/.xavier-install-token" || { echo 'runtime ownership token mismatch' >&2; exit 2; }
[[ ! -e $hookdir && ! -L $hookdir && ! -e $dropin && ! -L $dropin ]] || { echo 'hook or drop-in already exists' >&2; exit 2; }
[[ -d ${dropin%/*} && ! -L ${dropin%/*} && $(stat -c %u "${dropin%/*}") == 0 ]] || { echo 'unsafe systemd drop-in directory' >&2; exit 2; }
mode=$(stat -c %a "${dropin%/*}"); (( (8#$mode & 8#022) == 0 )) || { echo 'systemd drop-in directory is writable by non-root' >&2; exit 2; }
[[ -x $hook && $(sha256sum "$hook" | cut -d' ' -f1) == 9753ade5f5cc77b8d43025c04d5a980d2fa2cd9fb153dcece3b57c967b6bbfc2 ]] || { echo 'hook missing or mismatched' >&2; exit 2; }
[[ $(sha256sum "$config" | cut -d' ' -f1) == 666e92214dd4f3bace609f80244f05048e0b637c0702b55d3e0f1b31575913b8 ]] || { echo 'runtime config mismatch' >&2; exit 2; }
[[ $(sha256sum /etc/docker/daemon.json | cut -d' ' -f1) == cc5363eb0a7012bd0fb9c76799393582d77904d4c9f3920655419b36a4097274 ]] || { echo 'Docker configuration mismatch' >&2; exit 2; }
systemctl is-active --quiet docker.service
[[ -z $(docker ps -aq) ]] || { echo 'Docker containers exist; refusing service restart' >&2; exit 2; }
[[ $(docker info --format '{{.DefaultRuntime}}') == runc && $(docker info --format '{{json .Runtimes}}') == *'"nvidia"'* ]] || { echo 'unexpected Docker runtimes' >&2; exit 2; }
[[ -z $(systemctl show -p Environment --value docker.service) ]] || { echo 'Docker has existing service environment; refusing to overwrite it' >&2; exit 2; }
gateway=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')
[[ -n $gateway && -d /sys/class/net/docker0 ]] || { echo 'Docker bridge missing' >&2; exit 2; }
created_dir=0 created_dropin=0 committed=0 restarted=0
rollback() {
  local status=$?
  ((committed == 0)) || return 0
  set +e
  if [[ -n $(docker ps -aq 2>/dev/null) ]]; then echo 'ROLLBACK INCOMPLETE: Docker containers appeared; retained hook and drop-in' >&2; return "$status"; fi
  if ((created_dropin)); then
    if [[ -f $dropin && $(sha256sum "$dropin" | cut -d' ' -f1) == "${dropin_sha:-}" ]]; then rm -- "$dropin"; else echo 'ROLLBACK INCOMPLETE: drop-in changed; retained files' >&2; return "$status"; fi
  fi
  if ((created_dir)); then rm -rf --one-file-system -- "$hookdir"; fi
  if ! systemctl daemon-reload; then echo 'ROLLBACK INCOMPLETE: daemon-reload failed' >&2; return "$status"; fi
  if ((restarted)); then
    if ! systemctl restart docker.service || ! systemctl is-active --quiet docker.service; then echo 'ROLLBACK INCOMPLETE: Docker did not recover' >&2; return "$status"; fi
  fi
  return "$status"
}
trap rollback EXIT
mkdir -m 755 "$hookdir"; created_dir=1
ln -s "$hook" "$hookdir/nvidia-container-runtime-hook"
tmp=$(mktemp "$state/docker-hook-dropin.XXXXXXXX")
cat >"$tmp" <<EOF
[Service]
Environment="PATH=$hookdir:/usr/local/sbin:/usr/local/bin:/usr/bin" "NVIDIA_CTK_CONFIG_FILE_PATH=$config"
EOF
dropin_sha=$(sha256sum "$tmp" | cut -d' ' -f1)
install -m 644 "$tmp" "$state/docker-hook-dropin.conf"
ln "$state/docker-hook-dropin.conf" "$dropin"; created_dropin=1
rm -- "$tmp"
systemctl daemon-reload
[[ -z $(docker ps -aq) ]] || { echo 'Docker container appeared during staging' >&2; exit 1; }
restarted=1
systemctl restart docker.service
systemctl is-active --quiet docker.service
[[ $(docker info --format '{{.DefaultRuntime}}') == runc && $(docker info --format '{{json .Runtimes}}') == *'"nvidia"'* ]] || { echo 'Docker runtime configuration changed unexpectedly' >&2; exit 1; }
[[ -d /sys/class/net/docker0 && $(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}') == "$gateway" ]] || { echo 'Docker bridge or gateway changed' >&2; exit 1; }
pid=$(systemctl show -p MainPID --value docker.service)
env=$(tr '\0' '\n' <"/proc/$pid/environ")
grep -Fxq "PATH=$hookdir:/usr/local/sbin:/usr/local/bin:/usr/bin" <<<"$env"
grep -Fxq "NVIDIA_CTK_CONFIG_FILE_PATH=$config" <<<"$env"
[[ ! -e $hookdir/nvidia-cdi-hook ]] || { echo 'unexpected CDI hook on private path' >&2; exit 1; }
committed=1
printf 'PASS: Docker restarted with NVIDIA --gpus hook; bridge gateway %s retained; default remains runc. GPU workload not yet validated.\n' "$gateway"
REMOTE
