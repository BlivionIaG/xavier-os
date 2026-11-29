#!/usr/bin/env bash
# Purpose: restore a private PyTorch source-build archive into an isolated board directory and dry-run the resume checks.
# Why: an archive checksum alone does not prove its files can be restored or satisfy the pinned build environment.
# Usage: XAVIER_HOST=xavier bash scripts/llm/verify_pytorch_archive_restore.sh BACKUP_DIR
# Owner: Xavier CUDA workflow. Take before/after board snapshots; no build or installation is performed.
# The private restored tree is removed on exit; the original board tree and archive are never overwritten.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 1 && -d $1 ]] || { echo 'usage: verify_pytorch_archive_restore.sh BACKUP_DIR' >&2; exit 2; }
backup=$(cd "$1" && pwd -P)
shopt -s nullglob
archives=("$backup"/pytorch-sm72.????????.tar)
((${#archives[@]} == 1)) || { echo "expected exactly one build archive, found ${#archives[@]}" >&2; exit 2; }
archive=${archives[0]}
name=${archive##*/}; name=${name%.tar}
[[ $name =~ ^pytorch-sm72\.[[:alnum:]]{8}$ && -f $archive.sha256 ]] || { echo 'invalid archive name or missing checksum' >&2; exit 2; }
[[ $(wc -l <"$archive.sha256") -eq 1 ]] || { echo 'expected one checksum' >&2; exit 2; }
checksum=$(<"$archive.sha256")
[[ ${checksum:0:64} =~ ^[[:xdigit:]]{64}$ && ${checksum:64} == "  $name.tar" ]] || { echo 'checksum does not name the archive exactly' >&2; exit 2; }
(cd "$backup" && shasum -a 256 -c "$name.tar.sha256")
shadow=$(ssh -o BatchMode=yes "$HOST" 'umask 077; mktemp -d /var/tmp/xavier-cuda126-stage/pytorch-shadow.XXXXXXXX')
[[ $shadow =~ ^/var/tmp/xavier-cuda126-stage/pytorch-shadow\.[[:alnum:]]{8}$ ]] || { echo 'unexpected temporary path' >&2; exit 2; }
cleanup() { ssh -o BatchMode=yes "$HOST" rm -rf -- "$shadow"; }
trap cleanup EXIT
printf 'Restoring verified archive to private tree %s\n' "$shadow"
ssh -o BatchMode=yes "$HOST" "bash -c '
set -euo pipefail
shadow=\$1
[[ -d \$shadow && ! -L \$shadow && \$(realpath -e \"\$shadow\") == \"\$shadow\" ]] || exit 2
lock=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
[[ -f \$lock && ! -L \$lock ]] || { echo \"build lock unavailable\" >&2; exit 2; }
exec 9<\"\$lock\"
flock -s -n 9 || { echo \"build lock is held\" >&2; exit 2; }
tar --no-same-owner --strip-components=1 -xf - -C \"\$shadow\"
' -- '$shadow'" <"$archive"
XAVIER_HOST="$HOST" bash "$HERE/resume_pytorch_cuda126.sh" --dry-run --profile baseline --shadow "$shadow" "/var/tmp/xavier-cuda126-stage/$name"
printf 'Archive restored and resume preflight passed; no build was run.\n'
