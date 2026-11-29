#!/usr/bin/env bash
# Purpose: stage pinned NVIDIA cuFile build inputs in a new private board directory.
# Why: reproduce the PyTorch build's headers and library from already obtained vendor debs, without installing them system-wide.
# Usage: XAVIER_HOST=xavier bash stage_cufile_cuda126.sh BOARD_RUNTIME_DEB BOARD_DEV_DEB NEW_BOARD_DIRECTORY
# Owner: Xavier OS. Capture board snapshots before and after; NVIDIA files remain private.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST)
[[ $# == 3 ]] || { echo 'usage: stage_cufile_cuda126.sh BOARD_RUNTIME_DEB BOARD_DEV_DEB NEW_BOARD_DIRECTORY' >&2; exit 2; }
for p in "$@"; do [[ $p =~ ^/[A-Za-z0-9_./+-]+$ && $p != *'/../'* && $p != */.. && $p != *'/./'* && $p != */. ]] || { echo "invalid path: $p" >&2; exit 2; }; done
ssh -o BatchMode=yes "$HOST" bash -s -- "$@" <<'REMOTE'
set -euo pipefail
runtime=$1 dev=$2 dest=$3
[[ $dest == /var/tmp/xavier-cuda126-stage/* && $dest != /var/tmp/xavier-cuda126-stage/ ]] || { echo 'destination must be below the private CUDA stage' >&2; exit 2; }
printf '%s  %s\n' a47bb7b4b591146d3bcb4ee664b4f3a327b4ecd73ad8b6cc77ededceb5586ab5 "$runtime" 63301a525936f69b149d51352c5c197da6c5183c05d2824b688466a7e8eb823a "$dev" | sha256sum -c -
mkdir -m 700 -- "$dest" || { echo 'destination already exists or cannot be created' >&2; exit 2; }
completed=0
cleanup() { if [[ $completed == 0 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT
cp -- "$runtime" "$dest/libcufile-12-6_1.11.1.6-1_arm64.deb"
cp -- "$dev" "$dest/libcufile-dev-12-6_1.11.1.6-1_arm64.deb"
printf '%s  %s\n' a47bb7b4b591146d3bcb4ee664b4f3a327b4ecd73ad8b6cc77ededceb5586ab5 "$dest/libcufile-12-6_1.11.1.6-1_arm64.deb" 63301a525936f69b149d51352c5c197da6c5183c05d2824b688466a7e8eb823a "$dest/libcufile-dev-12-6_1.11.1.6-1_arm64.deb" | sha256sum -c -
mkdir "$dest/root"
base=./usr/local/cuda-12.6/targets/aarch64-linux
ar p "$dest/libcufile-12-6_1.11.1.6-1_arm64.deb" data.tar.xz | tar -xJ -C "$dest/root" "$base/lib/libcufile.so.1.11.1" "$base/lib/libcufile.so.0"
ar p "$dest/libcufile-dev-12-6_1.11.1.6-1_arm64.deb" data.tar.xz | tar -xJ -C "$dest/root" "$base/include/cufile.h" "$base/lib/libcufile.so"
root=$dest/root/usr/local/cuda-12.6/targets/aarch64-linux
[[ $(readlink -f "$root/lib/libcufile.so") == "$root/lib/libcufile.so.1.11.1" ]] || { echo 'unexpected library symlink' >&2; exit 1; }
printf '%s  %s\n' 6c5450197d560568677fc4d927ce0ee470a62c5d6399fa120ba5d83d491a66d0 "$root/include/cufile.h" 98ce18118307566b66d4a36abe7a1b3a40e1dad51e71c7fd1ae0227fad7ca4b7 "$root/lib/libcufile.so" | sha256sum -c -
completed=1
printf 'PASS: pinned private cuFile inputs staged at %s (not installed system-wide)\n' "$dest"
REMOTE
