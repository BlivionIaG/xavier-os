#!/usr/bin/env bash
# Purpose: restore pinned PyTorch, recursive submodule and NCCL sources from the private Git-object archive.
# Why: recover the source inputs without fetching Git repositories or rebuilding PyTorch.
# Usage: bash restore_pytorch_cuda126_sources.sh PRIVATE_ARCHIVE.tar NEW_DESTINATION
# Owner: Xavier OS. The archive is private; local patches and build/toolchain inputs are not applied here.
set -euo pipefail
[[ $# == 2 && -f $1 && ! -e $2 && ! -L $2 ]] || { echo 'usage: restore_pytorch_cuda126_sources.sh PRIVATE_ARCHIVE.tar NEW_DESTINATION (must not exist)' >&2; exit 2; }
archive=$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")
dest=$2
expected=c166473d26dd2baa21aff93633bc3747d8c446f82e704e79c6d8f5042c668a4b
if command -v sha256sum >/dev/null; then actual=$(sha256sum "$archive" | awk '{print $1}'); else actual=$(shasum -a 256 "$archive" | awk '{print $1}'); fi
[[ $actual == "$expected" ]] || { echo 'source archive SHA-256 mismatch' >&2; exit 1; }
mkdir -- "$dest"
dest=$(cd "$dest" && pwd -P)
completed=0
cleanup() { if [[ $completed == 0 ]]; then rm -rf -- "$dest"; fi; }
trap cleanup EXIT
tar -xf "$archive" -C "$dest"
export GIT_TERMINAL_PROMPT=0 GIT_ALLOW_PROTOCOL=file
# Do not run hooks from the restored object archive. --no-fetch refuses missing submodule objects.
git -c core.hooksPath=/dev/null -C "$dest" reset --hard -q 5c4886908584029761b579af026dcfb627c84070
git -c core.hooksPath=/dev/null -C "$dest" submodule update --init --recursive --no-fetch --jobs 4
git -c core.hooksPath=/dev/null -C "$dest/third_party/nccl" reset --hard -q 73cf112295c33aee2b895f329f592f2a9b4b0f97
[[ $(git -C "$dest/third_party/kineto" rev-parse HEAD) == 15f4784a3471d4db8b31720d528f2f57cd2b1f40 ]] || { echo 'Kineto revision mismatch' >&2; exit 1; }
status=$(git -C "$dest" submodule status --recursive)
if grep -Eq '^[-+U]' <<<"$status"; then echo 'submodule revision mismatch' >&2; exit 1; fi
[[ -f $dest/third_party/nccl/src/init.cc ]] || { echo 'NCCL source missing' >&2; exit 1; }
completed=1
printf 'PASS: restored pinned PyTorch, Kineto, NCCL and %s recursive submodules in %s; patches not applied\n' "$(wc -l <<<"$status" | tr -d ' ')" "$dest"
