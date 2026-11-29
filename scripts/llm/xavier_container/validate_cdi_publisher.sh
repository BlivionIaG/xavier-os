#!/usr/bin/env bash
# Purpose: verify the CDI publisher under the proposed systemd protections without installing it.
# Why: opening files, publishing and removing the runtime directory must work under ProtectSystem=strict.
# Usage: XAVIER_HOST=xavier bash scripts/llm/xavier_container/validate_cdi_publisher.sh
# Owner: Xavier OS. Requires before/after snapshots. Creates one private transient unit; never restarts Docker.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../../xavier_os/ship/lib/xos-env.sh"
[[ $# == 0 ]] || { echo "usage: $0" >&2; exit 2; }
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
script=$(base64 <"$HERE/publish_xavier_cdi.sh" | tr -d '\n')
unit=$(base64 <"$HERE/xavier-docker-cdi.service" | tr -d '\n')
ssh -o BatchMode=yes -o ConnectTimeout=15 "$HOST" sudo -n bash -s -- "$script" "$unit" <<'REMOTE'
set -euo pipefail
umask 077
work=$(mktemp -d /var/tmp/xavier-cdi-publisher.XXXXXXXX)
name=${work##*/}
name=${name//./-}
rundir=/run/$name
started=0
cleanup() {
  if ((started)); then systemctl stop "$name.service" || return; fi
  rm -rf -- "$work"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM
printf '%s' "$1" | base64 -d >"$work/publisher.sh"
printf '%s' "$2" | base64 -d >"$work/xavier-docker-cdi.service"
systemd-analyze verify "$work/xavier-docker-cdi.service"
systemctl is-active --quiet xavier-userland-select.service
systemctl is-active --quiet xavier-gpu-load.service
# Copy the real unit directives, changing only the script and runtime paths.
props=()
while IFS= read -r line; do
  case $line in
    RuntimeDirectory=*) props+=("--property=RuntimeDirectory=$name") ;;
    '' | \[*\] | ExecStart=* | Description=*) ;;
    *) props+=("--property=$line") ;;
  esac
done <"$work/xavier-docker-cdi.service"
[[ ! -e $rundir && ! -L $rundir && $(systemctl show -P LoadState "$name.service") == not-found ]]
started=1
if ! systemd-run --quiet --collect --unit="$name" "${props[@]}" /usr/bin/bash "$work/publisher.sh" "$rundir"; then
  journalctl --no-pager -u "$name.service" -o cat
  exit 1
fi
[[ $(systemctl show -P SubState "$name.service") == exited ]]
[[ $(stat -c '%u:%a' "$rundir/xavier.json") == 0:600 ]]
sha256sum "$rundir/xavier.json"
systemctl stop "$name.service"
started=0
[[ ! -e $rundir && ! -L $rundir ]]
mkdir -m 700 "$work/plain"
/usr/bin/bash "$work/publisher.sh" "$work/plain"
inode=$(stat -c %i "$work/plain/xavier.json")
/usr/bin/bash "$work/publisher.sh" "$work/plain"
[[ $(stat -c %i "$work/plain/xavier.json") == "$inode" ]]
printf 'local conflicting content\n' >"$work/plain/xavier.json"
if /usr/bin/bash "$work/publisher.sh" "$work/plain" >"$work/conflict.log" 2>&1; then
  echo 'FAIL: publisher accepted a conflicting file' >&2
  exit 1
fi
grep -Fq 'could not publish CDI spec without overwriting' "$work/conflict.log"
grep -Fxq 'local conflicting content' "$work/plain/xavier.json"
[[ $(find "$work/plain" -mindepth 1 -maxdepth 1 -printf '%f\n') == xavier.json ]]
printf 'PASS: equivalent hardened service published and removed the spec; CLI idempotence and collision refusal passed\n'
REMOTE
