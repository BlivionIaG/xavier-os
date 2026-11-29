#!/usr/bin/env bash
# Purpose: register the tested NVIDIA CSV runtime with the system Docker daemon on Xavier.
# Why: enable explicit --runtime nvidia without changing Docker's default or restarting the daemon.
# Usage: XAVIER_HOST=xavier bash install_system_runtime.sh RENDERED_PLAN_DIRECTORY
# Owner: Xavier OS. Capture board snapshots before and after; never reboot or restart Docker here.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 1 && -d $1/payload && ! -L $1/payload ]] || { echo 'usage: install_system_runtime.sh RENDERED_PLAN_DIRECTORY' >&2; exit 2; }
plan=$1
expected_manifest=1c2f6801e12886f3d2b543c0770b8051d1184eec261346e2098c570b0a79214d
if command -v sha256sum >/dev/null; then actual=$(sha256sum "$plan/payload/MANIFEST.sha256" | awk '{print $1}'); else actual=$(shasum -a 256 "$plan/payload/MANIFEST.sha256" | awk '{print $1}'); fi
[[ $actual == "$expected_manifest" ]] || { echo 'unexpected payload manifest' >&2; exit 1; }
work=$(ssh -o BatchMode=yes "$HOST" 'mktemp -d /var/tmp/xavier-runtime-install.XXXXXXXX')
[[ $work =~ ^/var/tmp/xavier-runtime-install\.[A-Za-z0-9]{8}$ ]] || { echo 'unexpected temporary directory' >&2; exit 1; }
cleanup() { ssh -o BatchMode=yes "$HOST" "rm -rf -- '$work'" || echo "remove owned temporary directory manually: $work" >&2; }
trap cleanup EXIT
scp -qr "$plan/payload" "$HOST:$work/"
ssh -o BatchMode=yes "$HOST" sudo -n bash -s -- "$work/payload" <<'REMOTE'
set -euo pipefail
umask 077
payload=$1
base=/opt/xavier-nvidia-container-toolkit
prefix=$base/1.20.1
state=/var/lib/xavier-docker-integration
config=/etc/docker/daemon.json
manifest=1c2f6801e12886f3d2b543c0770b8051d1184eec261346e2098c570b0a79214d
config_sha=cc5363eb0a7012bd0fb9c76799393582d77904d4c9f3920655419b36a4097274
pkg_sha=3f8522d45affed2bf29d805432fd6039803fb63384a6ba2534d5ef40f24445d3
[[ $(id -u) == 0 && $(</run/xavier/userland) == r36 ]] || { echo 'root and R36 userland required' >&2; exit 2; }
[[ ! -e $state && ! -e $base && ! -e $config && ! -L $config ]] || { echo 'existing state, prefix or Docker configuration; refusing' >&2; exit 2; }
systemctl is-active --quiet docker.service
[[ -z $(docker ps -q) ]] || { echo 'running containers; refusing' >&2; exit 2; }
[[ $(docker info --format '{{.DefaultRuntime}}') == runc ]] || { echo 'default runtime is not runc' >&2; exit 2; }
[[ $(docker info --format '{{json .Runtimes}}') != *'"nvidia"'* ]] || { echo 'NVIDIA runtime already registered' >&2; exit 2; }
pid=$(systemctl show -p MainPID --value docker.service)
cmd=$(tr '\0' ' ' <"/proc/$pid/cmdline")
[[ $cmd != *--add-runtime* && $cmd != *--default-runtime* && $cmd != *--config-file* ]] || { echo 'conflicting dockerd flags' >&2; exit 2; }
[[ -n $(systemctl show -p ExecReload --value docker.service) ]] || { echo 'Docker reload unavailable' >&2; exit 2; }
before=$(systemctl show -p MainPID -p NRestarts docker.service)
nft_before=$(nft -s list ruleset | sha256sum | cut -d' ' -f1)
links_before=$(ip -o link show | sha256sum | cut -d' ' -f1)
forward_before=$(sysctl -n net.ipv4.ip_forward)
created_state=0 created_base=0 created_configdir=0 config_installed=0 committed=0
rollback() {
  local status=$?
  ((committed == 0)) || return 0
  set +e
  if ((config_installed)); then
    if [[ -f $config && $(sha256sum "$config" | cut -d' ' -f1) == "$config_sha" ]]; then
      printf '{"runtimes":{}}\n' >"$state/rollback-empty.json"
      if ! dockerd --validate --config-file="$state/rollback-empty.json" ||
         ! install -m 644 "$state/rollback-empty.json" /etc/docker/.daemon.json.xavier-rollback ||
         ! mv -f /etc/docker/.daemon.json.xavier-rollback "$config" ||
         ! systemctl reload docker.service ||
         [[ $(docker info --format '{{json .Runtimes}}') == *'"nvidia"'* ]]; then
        echo 'ROLLBACK INCOMPLETE: Docker reload did not remove runtime; retained files and state' >&2
        return "$status"
      fi
      if [[ $(sha256sum "$config" | cut -d' ' -f1) != $(sha256sum "$state/rollback-empty.json" | cut -d' ' -f1) ]]; then
        echo 'ROLLBACK INCOMPLETE: Docker configuration changed during reload; retained files and state' >&2
        return "$status"
      fi
      rm -- "$config"
    else
      echo 'ROLLBACK INCOMPLETE: Docker configuration changed; retained files and state' >&2
      return "$status"
    fi
  fi
  if ((created_configdir)); then rmdir -- /etc/docker 2>/dev/null || echo 'NOTE: /etc/docker is not empty; retained' >&2; fi
  if ((created_base)); then rm -rf --one-file-system -- "$base"; fi
  if ((created_state)); then rm -rf --one-file-system -- "$state"; fi
  return "$status"
}
trap rollback EXIT
mkdir -m 700 "$state"; created_state=1
: >"$state/daemon.json.was-absent"
printf '%s\n' "$before" >"$state/service-before.txt"
read -r token </proc/sys/kernel/random/uuid
printf '%s\n' "$token" >"$state/token"
cp -rT --no-dereference --no-preserve=all "$payload" "$state/payload"
[[ -z $(find "$state/payload" ! -type f ! -type d -print -quit) ]] || { echo 'payload contains non-regular entries' >&2; exit 1; }
[[ $(sha256sum "$state/payload/MANIFEST.sha256" | cut -d' ' -f1) == "$manifest" ]]
(cd "$state/payload" && sha256sum -c MANIFEST.sha256)
dockerd --validate --config-file="$state/payload/daemon.json.proposed"
mkdir -m 700 "$state/pkgcache"
version=$(pacman -Si nvidia-container-toolkit | awk -F: '/^Version[[:space:]]*:/ {gsub(/^[[:space:]]+/,"",$2); print $2}')
[[ $version == 1.20.1-* ]] || { echo "unexpected toolkit version: $version" >&2; exit 1; }
pacman -Sw --noconfirm --noprogressbar --nodeps --nodeps --cachedir "$state/pkgcache" nvidia-container-toolkit
shopt -s nullglob
pkgs=("$state"/pkgcache/nvidia-container-toolkit-1.20.1-*-aarch64.pkg.tar.xz "$state"/pkgcache/nvidia-container-toolkit-1.20.1-*-aarch64.pkg.tar.zst)
((${#pkgs[@]} == 1)) || { echo 'expected one toolkit package' >&2; exit 1; }
pkg=${pkgs[0]}
[[ -f $pkg.sig ]] && pacman-key --verify "$pkg.sig"
[[ $(sha256sum "$pkg" | cut -d' ' -f1) == "$pkg_sha" ]] || { echo 'toolkit package hash mismatch' >&2; exit 1; }
mkdir -m 755 "$base"; created_base=1
mkdir -m 755 "$prefix" "$prefix/root"
bsdtar -xpf "$pkg" -C "$prefix/root" usr
chown -R root:root "$prefix"; chmod -R go-w "$prefix"
for b in nvidia-container-runtime nvidia-ctk nvidia-container-runtime-hook; do readelf -h "$prefix/root/usr/bin/$b" | grep -q AArch64; done
install -m 755 "$state/payload/bin-nvidia-runtime" "$prefix/bin-nvidia-runtime"
install -m 644 "$state/payload/config.toml" "$prefix/config.toml"
install -d -m 755 "$prefix/csv.d"
install -m 644 "$state/payload/csv.d/devices.csv" "$state/payload/csv.d/drivers.csv" "$prefix/csv.d/"
install -m 644 "$state/token" "$prefix/.xavier-install-token"
"$prefix/root/usr/bin/nvidia-container-runtime" --version
[[ ! -e $config && ! -L $config ]] || { echo 'Docker configuration appeared concurrently' >&2; exit 1; }
[[ -z $(docker ps -q) ]] || { echo 'a container started during staging; refusing reload' >&2; exit 1; }
if [[ ! -e /etc/docker && ! -L /etc/docker ]]; then
  mkdir -m 755 /etc/docker
  created_configdir=1
  : >"$state/config-dir-created"
fi
[[ -d /etc/docker && ! -L /etc/docker && $(stat -c %u /etc/docker) == 0 ]] || { echo 'unsafe Docker configuration directory' >&2; exit 1; }
mode=$(stat -c %a /etc/docker)
(( (8#$mode & 8#022) == 0 )) || { echo 'Docker configuration directory is writable by non-root' >&2; exit 1; }
install -m 644 "$state/payload/daemon.json.proposed" "$state/daemon.json.proposed"
ln "$state/daemon.json.proposed" "$config"
config_installed=1
systemctl reload docker.service
[[ $(systemctl show -p MainPID -p NRestarts docker.service) == "$before" ]] || { echo 'Docker process changed' >&2; exit 1; }
[[ $(docker info --format '{{.DefaultRuntime}}') == runc ]] || { echo 'default runtime changed' >&2; exit 1; }
[[ $(docker info --format '{{json .Runtimes}}') == *'"nvidia"'* ]] || { echo 'NVIDIA runtime missing after reload' >&2; exit 1; }
[[ $(nft -s list ruleset | sha256sum | cut -d' ' -f1) == "$nft_before" && $(ip -o link show | sha256sum | cut -d' ' -f1) == "$links_before" && $(sysctl -n net.ipv4.ip_forward) == "$forward_before" ]] || { echo 'measured networking state changed' >&2; exit 1; }
committed=1
printf '%s\n' 'PASS: NVIDIA CSV runtime registered; default runc and measured Docker/network state unchanged. --gpus is not enabled by this step.'
REMOTE
