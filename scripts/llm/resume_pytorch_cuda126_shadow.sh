#!/usr/bin/env bash
# Purpose: verify guarded ccache on the host before entering a build-tree shadow namespace.
# Why: unprivileged user namespaces cannot represent host-root ownership for pacman -Qkk.
# Usage: resume_pytorch_cuda126_shadow.sh BUNDLE SHADOW ORIGINAL MODE [DRIVER_ARGS...]
# Owner: Xavier OS. The mount namespace shields only the original tree path.
set -euo pipefail
[[ $# -ge 5 ]] || { echo 'missing shadow launcher arguments' >&2; exit 2; }
bundle=$1 shadow=$2 original=$3 mode=$4
shift 4
(cd "$bundle" && sha256sum -c --strict --quiet SHA256SUMS)
if [[ " $* " == *' --ccache-guard '* ]]; then
  bash "$bundle/ccache-installer.sh" --on-board verify
  export XAVIER_RESUME_HOST_CCACHE_VERIFIED=1
fi
exec bwrap --unshare-user --bind / / --dev-bind /dev /dev --bind "$shadow" "$original" -- \
  bash "$bundle/driver.sh" "$mode" "$@"
