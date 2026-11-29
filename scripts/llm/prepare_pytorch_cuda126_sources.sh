#!/usr/bin/env bash
# Purpose: restore and patch the exact PyTorch, Kineto and NCCL source inputs for Xavier.
# Why: prepare source inputs without GitHub or a PyTorch build, leaving existing jobs unchanged.
# Usage: bash prepare_pytorch_cuda126_sources.sh PRIVATE_ARCHIVE.tar NEW_DESTINATION
# Owner: Xavier OS. The restored source and archive are private; no build is started.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
[[ $# == 2 && ! -e $2 && ! -L $2 ]] || { echo 'usage: prepare_pytorch_cuda126_sources.sh PRIVATE_ARCHIVE.tar NEW_DESTINATION' >&2; exit 2; }
archive=$1 dest=$2
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | awk '{print $1}'; else shasum -a 256 "$1" | awk '{print $1}'; fi; }
kineto=$HERE/pytorch-kineto-gcc12.patch
nccl=$HERE/nccl-2.30.7-xavier.patch
[[ $(sha "$kineto") == d36036567df7789da6a8e870b8555df6c4c97e95a22a26ed6aa8a7b6a832b678 ]] || { echo 'Kineto patch hash mismatch' >&2; exit 1; }
[[ $(sha "$nccl") == 9dc94eb8ea591ebae87372e8bc5f913e75b9e7c7b2c5ae1e7d9a7e0704c112fb ]] || { echo 'NCCL patch hash mismatch' >&2; exit 1; }
bash "$HERE/restore_pytorch_cuda126_sources.sh" "$archive" "$dest"
dest=$(cd "$dest" && pwd -P)
completed=0
cleanup() { if [[ $completed == 0 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT
export GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=file
[[ $(<"$dest/.ci/docker/ci_commit_pins/nccl.txt") == v2.30.7-1 ]] || { echo 'PyTorch NCCL pin mismatch' >&2; exit 1; }
for pair in "third_party/kineto:$kineto" "third_party/nccl:$nccl"; do
  repo=$dest/${pair%%:*}; patch=${pair#*:}
  [[ -z $(git -C "$repo" status --porcelain --untracked-files=all) ]] || { echo "source is not clean: $repo" >&2; exit 1; }
  git -C "$repo" apply --check "$patch"
  git -C "$repo" apply "$patch"
  git -C "$repo" diff --check
  git -C "$repo" diff --binary | cmp -s - "$patch" || {
    # Patch headers can differ from Git's generated diff; compare to an independently patched index instead.
    index=$(mktemp "${TMPDIR:-/tmp}/xavier-patch-index.XXXXXXXX"); rm -f "$index"
    GIT_INDEX_FILE=$index git -C "$repo" read-tree HEAD
    GIT_INDEX_FILE=$index git -C "$repo" apply --cached "$patch"
    GIT_INDEX_FILE=$index git -C "$repo" diff --quiet || { rm -f "$index" "$index.lock"; echo "patched tree differs from pinned patch: $repo" >&2; exit 1; }
    rm -f "$index" "$index.lock"
  }
done
[[ $(git -C "$dest" status --porcelain) == ' M third_party/kineto' ]] || { echo 'unexpected PyTorch source changes' >&2; exit 1; }
completed=1
printf 'PASS: offline pinned source tree and both reviewed patches prepared at %s; no build run\n' "$dest"
