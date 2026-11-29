#!/usr/bin/env bash
# Host-side driver (run on the build host). Politeness for a shared production
# host: nice 19, container capped at CPUS cpus / MEM memory, everything under $WORK.
#   ./build.sh image            build the docker image
#   ./build.sh stock            reproduce NVIDIA's stock build (nvbuild.sh, tegra_defconfig)
#   ./build.sh arch             stage-2: tegra_defconfig + fragments/arch.config (CONFIG_ONLY=1: stop after config check;
#                               TARGETS="Image dtbs": skip modules, e.g. for the reproducibility check)
#   ./build.sh package stock|arch   modules_install + boot/modules tarballs + SHA256SUMS
#   ./build.sh clean            drop build trees (keeps out/ artifacts, src/, keys/)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:-$HOME/xavier-build/kernel}
IMG=${IMG:-xavier-kernel-build:l4t-r35.6.5}
CPUS=${CPUS:-4}
MEM=${MEM:-8g}
mkdir -p "$WORK/out" "$WORK/keys"
[ -x "$WORK/ks/nvbuild.sh" ] || { [ "${1:-}" = image ] || [ "${1:-}" = fetch ] || { echo "run ./fetch.sh first ($WORK/ks missing)" >&2; exit 1; }; }
chmod 700 "$WORK/keys"

run() { # args to container-build.sh; ":z" = relabel our own dirs for SELinux (Fedora host)
  nice -n 19 docker run --rm --name "xavier-kernel-$$" --platform linux/amd64 \
    --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e JOBS="${JOBS:-$((CPUS+2))}" \
    ${SOURCE_DATE_EPOCH:+-e SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH} ${KBUILD_BUILD_USER:+-e KBUILD_BUILD_USER=$KBUILD_BUILD_USER} ${KBUILD_BUILD_HOST:+-e KBUILD_BUILD_HOST=$KBUILD_BUILD_HOST} ${CONFIG_ONLY:+-e CONFIG_ONLY=1} ${TARGETS:+-e "TARGETS=$TARGETS"} \
    -v "$WORK/ks:/work/ks:z" -v "$WORK/out:/work/out:z" \
    -v "$WORK/toolchain:/toolchain:ro,z" -v "$HERE:/kernel:ro,z" -v "$WORK/keys:/keys:z" \
    "$IMG" /kernel/container-build.sh "$@"
}

case ${1:-} in
  image)   nice -n 19 docker build --platform linux/amd64 -t "$IMG" "$HERE" ;;
  fetch)   "$HERE/fetch.sh" ;;
  stock|arch) shift_stage=$1; run "$shift_stage" ;;
  package) run package "${2:?stock|arch}" "${3:-$( [ "$2" = arch ] && echo 5.10.216-tegra-arch1 || echo 5.10.216-tegra-stockrebuild )}" ;;
  clean)   rm -rf "$WORK/out"/build-* "$WORK/out"/stage-* ;;
  *) sed -n '2,10p' "$0"; exit 2 ;;
esac
