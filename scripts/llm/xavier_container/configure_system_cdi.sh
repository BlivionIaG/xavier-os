#!/usr/bin/env bash
# Purpose: preflight, enable or remove the opt-in Xavier CDI layer above the existing CSV runtime.
# Why: Docker registers CDI GPU support at startup; a config reload cannot register its discovery hook.
# Usage: XAVIER_HOST=xavier bash configure_system_cdi.sh preflight|enable|disable
# Owner: Xavier OS. Enable/disable restart Docker; use an exclusive maintenance window and before/after snapshots.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
[[ $# == 1 && $1 =~ ^(preflight|enable|disable)$ ]] || { echo "usage: $0 preflight|enable|disable" >&2; exit 2; }
HOST=$(xos_need_cfg 'the board SSH host' XAVIER_HOST XOS_BOARD_HOST)
encode() { base64 <"$HERE/$1" | tr -d '\n'; }
ssh -o BatchMode=yes -o ConnectTimeout=15 -o ServerAliveInterval=15 "$HOST" sudo -n bash -s -- \
  "$1" "$(encode publish_xavier_cdi.sh)" "$(encode xavier-docker-cdi.service)" "$(encode 91-xavier-cdi.conf)" <<'REMOTE'
set -euo pipefail
umask 077
export LC_ALL=C
unset DOCKER_HOST DOCKER_CONTEXT DOCKER_API_VERSION
mode=$1
base=/var/lib/xavier-docker-integration
state=$base/cdi
prefix=/opt/xavier-nvidia-container-toolkit/1.20.1
svc=xavier-docker-cdi.service
conf=91-xavier-cdi.conf
unit=/etc/systemd/system/$svc
drop=/etc/systemd/system/docker.service.d/$conf
hook=$prefix/docker-hook-bin/nvidia-cdi-hook
hook_target=$prefix/root/usr/bin/nvidia-cdi-hook
rundir=/run/xavier-docker-cdi
legacy_dirs='["/etc/cdi","/var/run/cdi"]'
cdi_dirs='["/etc/cdi","/var/run/cdi","/run/xavier-docker-cdi"]'
gpu_names='["nvidia.com/gpu=0","nvidia.com/gpu=all"]'
die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
absent() { [[ ! -e $1 && ! -L $1 ]]; }
secure_dir() {
  local m
  [[ -d $1 && ! -L $1 && $(stat -c %u -- "$1") == 0 ]] || return 1
  m=$(stat -c %a -- "$1")
  (( (8#$m & 8#022) == 0 ))
}
link_is() { [[ -L $1 && $(readlink -- "$1") == "$2" ]]; }
emit() { printf '%s' "$1" | base64 -d; }
verify_stage2() {
  local p
  for p in "$base" "$prefix" "$prefix/docker-hook-bin" /etc/systemd/system /etc/systemd/system/docker.service.d; do
    secure_dir "$p" || die "unsafe directory: $p"
  done
  cmp -s "$base/token" "$prefix/.xavier-install-token" || die 'stage-2 installation token mismatch'
  sha256sum --status -c <<PINS || die 'stage-2 configuration or toolkit hook differs from validated baseline'
ee44f2df3215c4ce313de8a088196c8bab5f7d2c906ee687b9e39b01d3809179  /usr/local/sbin/xavier-dockerd
fdaa7eec51843569411382f6c18dacdd428ea874a3e73e04ed158cdfa572b48d  /etc/systemd/system/docker.service.d/90-xavier-gpu-hook.conf
cc5363eb0a7012bd0fb9c76799393582d77904d4c9f3920655419b36a4097274  /etc/docker/daemon.json
7b68812b863b5a9da2eb561bd5ac33da75c69c571959506e85838d08b15d43b3  $hook_target
PINS
  link_is "$prefix/docker-hook-bin/nvidia-container-runtime-hook" "$prefix/root/usr/bin/nvidia-container-runtime-hook" || die 'stage-2 CSV hook mismatch'
}
assert_no_containers() {
  local ids
  systemctl is-active --quiet docker.service || die 'Docker is not running'
  ids=$(docker ps -aq) || die 'cannot enumerate containers'
  [[ -z $ids ]] || die 'Docker containers exist; refusing maintenance restart'
}
await_daemon() {
  local dirs=$1 names=$2 json
  systemctl is-active --quiet docker.service || return 1
  json=$(docker info --format '{{json .}}') || return 1
  jq -e --argjson dirs "$dirs" --argjson names "$names" '
    .DefaultRuntime == "runc" and (.Runtimes | has("nvidia")) and .CDISpecDirs == $dirs
    and ([.DiscoveredDevices[]? | select(.Source == "cdi") | .ID] | sort) == $names
  ' <<<"$json" >/dev/null || return 1
  [[ -d /sys/class/net/docker0 && $(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}') == "$gateway" ]]
}
remove_owned() {
  local file target
  for file in "$drop" "$unit" "$hook"; do
    case $file in
      "$drop") target=$state/$conf ;;
      "$unit") target=$state/$svc ;;
      "$hook") target=$hook_target ;;
    esac
    if ! absent "$file"; then
      link_is "$file" "$target" || { echo "refusing to remove changed path $file" >&2; return 1; }
      rm -- "$file" || return 1
    fi
  done
}
restore_stage2() {
  if systemctl is-active --quiet docker.service; then assert_no_containers; fi
  systemctl stop "$svc" || return 1
  remove_owned || return 1
  systemctl daemon-reload || return 1
  systemctl restart docker.service || return 1
  await_daemon "$legacy_dirs" '[]' || return 1
  absent "$rundir" || return 1
}
verify_stage2
# Serialize stage-3 transitions without creating a lock file.
if [[ $mode != preflight ]]; then
  exec 9<"$base"
  flock -n 9 || die 'another Docker CDI transition holds the integration lock'
fi
assert_no_containers
gateway=$(docker network inspect bridge --format '{{(index .IPAM.Config 0).Gateway}}')
[[ -d /sys/class/net/docker0 && -n $gateway ]] || die 'Docker bridge is not operational'
if [[ $mode == disable ]]; then
  secure_dir "$state" || die 'activation state missing or unsafe'
  for item in "publish_xavier_cdi.sh:$2" "$svc:$3" "$conf:$4"; do
    [[ -f $state/${item%%:*} && ! -L $state/${item%%:*} ]] &&
      emit "${item#*:}" | cmp -s - "$state/${item%%:*}" || die 'activation payload differs; retain files for review'
  done
  link_is "$drop" "$state/$conf" && link_is "$unit" "$state/$svc" && link_is "$hook" "$hook_target" || die 'activation links differ; retain files for review'
  restore_stage2 || die 'rollback did not restore stage-2 Docker; retained activation state'
  rm -- "$state/publish_xavier_cdi.sh" "$state/$svc" "$state/$conf"
  rmdir -- "$state"
  printf 'PASS: restored stage-2 CSV runtime, default runc and bridge gateway %s\n' "$gateway"
  exit 0
fi
for p in "$state" "$unit" "$drop" "$hook" "$rundir" /etc/cdi /var/run/cdi; do
  absent "$p" || die "path already present, refusing activation: $p"
done
[[ $(systemctl show -P LoadState "$svc") == not-found ]] || die 'CDI publisher unit already exists'
[[ $(docker info --format '{{.ServerVersion}}') == 29.9.3 ]] || die 'Docker version differs from qualified CDI/CSV coexistence build'
await_daemon "$legacy_dirs" '[]' || die 'stage-2 live runtime or bridge differs'
systemctl is-active --quiet xavier-userland-select.service
systemctl is-active --quiet xavier-gpu-load.service
[[ -r /run/xavier/userland && $(</run/xavier/userland) == r36 ]] || die 'R36 userland is not active'
read -r -a start < <(emit "$4" | sed -n 's/^ExecStart=\/usr\/local\/sbin\/xavier-dockerd /\/usr\/bin\/dockerd /p')
[[ ${start[*]} == "/usr/bin/dockerd --cdi-spec-dir=/etc/cdi --cdi-spec-dir=/var/run/cdi --cdi-spec-dir=$rundir" ]] ||
  die 'unexpected Docker CDI startup command'
"${start[@]}" --validate --config-file=/etc/docker/daemon.json
if [[ $mode == preflight ]]; then
  printf 'PASS: stage-2 baseline, exact Docker flags and ownership preflight; no change applied\n'
  exit 0
fi
mkdir -m 700 "$state"
restart=0
rollback() {
  local rc=$?
  ((rc != 0)) || return 0
  trap - EXIT
  if ((restart)); then
    restore_stage2 || { echo 'ROLLBACK INCOMPLETE: retained activation state' >&2; return "$rc"; }
    echo 'ROLLBACK OK: stage-2 daemon, CSV runtime and bridge restored'
  else
    remove_owned && systemctl daemon-reload || return "$rc"
  fi
  rm -f -- "$state/publish_xavier_cdi.sh" "$state/$svc" "$state/$conf"
  rmdir -- "$state"
  return "$rc"
}
trap rollback EXIT
trap 'exit 130' HUP INT TERM
emit "$2" >"$state/publish_xavier_cdi.sh"
emit "$3" >"$state/$svc"
emit "$4" >"$state/$conf"
systemd-analyze verify "$state/$svc"
ln -sT -- "$state/$svc" "$unit"
ln -sT -- "$state/$conf" "$drop"
ln -sT -- "$hook_target" "$hook"
systemctl daemon-reload
assert_no_containers
restart=1
systemctl restart docker.service
systemctl is-active --quiet "$svc" || die 'CDI publisher did not run successfully'
await_daemon "$cdi_dirs" "$gpu_names" || die 'Docker did not enumerate both Xavier CDI names or bridge changed'
printf 'PASS: stage-3 CDI registered; runc default, CSV runtime and bridge gateway %s retained. Run CUDA validation separately.\n' "$gateway"
REMOTE
