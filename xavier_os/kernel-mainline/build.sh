#!/usr/bin/env bash
# Host-side driver (run on the build host from this directory). Politeness: nice 19, container capped (CPUS/MEM), all state under $WORK.
#   KVER=7.3.4 ./build.sh image|fetch
#   KVER=7.3.4 PROFILE=boot|gpu [VARIANT=e2 XAVIER_LOCALVERSION=-xavier2] ./build.sh prep|config|dtb|kernel|package|all|oot|ootpackage     (CONFIG_ONLY=1 ./build.sh all : stop after config check)
#
#   KVER=6.18.63 PROFILE=gpu XAVIER_LOCALVERSION=-xavier3 ./build.sh dla-dtb
#     Build an experimental DLA DTB separately from the existing configured tree and baseline DTB; does not install or boot it.
#   VARIANT=e2 ... OBJS="drivers/x/y.o" ./build.sh objects   compile only those objects (patch compile check, ~2 min instead of the full build)
#   ./build.sh keygen                one-time: module signing key (never commit); MODULE_SIG_FORCE=0 builds without force
#   ./build.sh shell                 interactive container (debugging)
#   KVER=7.3.4 ./build.sh clean      drop tree/ (sources, build dir, OOT copy); keeps src/ and out/
#   KVER=6.18.63 PROFILE=gpu OOT_DISPLAY=1 ./build.sh oot|ootpackage   full (non-compute) OOT build; ootpackage additionally packs the display set
#                                    (compute set + tegra-drm, tegra_wmark): xavier-mainline-gpu-oot-modules-display-<KREL>.tar.zst (E4 display+CUDA)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
. "$HERE/versions.env"
WORK=${WORK:-$HOME/xavier-build/mainline}
KVER=${KVER:-$DEFAULT_KVER}
PROFILE=${PROFILE:-boot}
IMG=${IMG:-xavier-mainline-build:ubuntu24.04}
CPUS=${CPUS:-4}; MEM=${MEM:-8g}
mkdir -p "$WORK"/{src,tree,out}; mkdir -p -m 700 "$WORK/keys/modsign"

run() {
  nice -n 19 docker run --rm --name "xavier-mainline-$$" --platform linux/amd64 \
    --cpus "$CPUS" --memory "$MEM" --memory-swap "$MEM" \
    --user "$(id -u):$(id -g)" -e HOME=/tmp -e JOBS="${JOBS:-$((CPUS+2))}" -e KVER="$KVER" -e PROFILE="$PROFILE" ${VARIANT:+-e VARIANT=$VARIANT} ${OBJS:+-e "OBJS=$OBJS"} ${PATCHES:+-e PATCHES=$PATCHES} ${USB_BUILTIN_FW:+-e USB_BUILTIN_FW=$USB_BUILTIN_FW} ${MODULE_SIG_FORCE:+-e MODULE_SIG_FORCE=$MODULE_SIG_FORCE} ${TEGRA_ONLY:+-e TEGRA_ONLY=$TEGRA_ONLY} ${TRIM_DGPU:+-e TRIM_DGPU=$TRIM_DGPU} ${OOT_MAKE_EXTRA:+-e "OOT_MAKE_EXTRA=$OOT_MAKE_EXTRA"} ${OOT_REUSE:+-e OOT_REUSE=$OOT_REUSE} ${OOT_DIR:+-e OOT_DIR=$OOT_DIR} ${OOT_COMPUTE_ONLY:+-e OOT_COMPUTE_ONLY=$OOT_COMPUTE_ONLY} \
    -e XAVIER_LOCALVERSION="$XAVIER_LOCALVERSION" ${KBUILD_BUILD_USER:+-e KBUILD_BUILD_USER=$KBUILD_BUILD_USER} ${KBUILD_BUILD_HOST:+-e KBUILD_BUILD_HOST=$KBUILD_BUILD_HOST} ${CONFIG_ONLY:+-e CONFIG_ONLY=1} ${FRAGMENTS:+-e "FRAGMENTS=$FRAGMENTS"} ${OOT_DISPLAY:+-e OOT_DISPLAY=$OOT_DISPLAY} \
    -v "$WORK/src:/work/src:ro,z" -v "$WORK/tree:/work/tree:z" -v "$WORK/out:/work/out:z" -v "$HERE:/kernel-mainline:ro,z" -v "$WORK/keys/modsign:/keys:ro,z" \
    "$@"
}

case ${1:-} in
  image)  nice -n 19 docker build --platform linux/amd64 -t "$IMG" "$HERE" ;;
  fetch)  "$HERE/fetch.sh" ;;
  prep|config|prepare|dtb|dla-dtb|objects|kernel|package|all|oot|ootpackage) run "$IMG" /kernel-mainline/container-build.sh "$1" ;;
  keygen) # persistent module-signing key+cert (PEM, 0600) outside git; the public cert is baked into every kernel by CONFIG_MODULE_SIG_KEY
          k=$WORK/keys/modsign/xavier-module-signing.pem
          [ -e "$k" ] && { echo "exists: $k"; exit 0; }
          ( umask 077; openssl req -new -x509 -newkey rsa:4096 -nodes -sha512 -days 36500 -subj "/CN=Xavier mainline module signing/" \
              -keyout "$k.key" -out "$k.crt" && cat "$k.key" "$k.crt" > "$k" && rm -f "$k.key" )
          echo "created $k (fingerprint: $(openssl x509 -in "$k.crt" -noout -fingerprint -sha256))" ;;
  shell)  run -it "$IMG" bash ;;
  clean)  T=$KVER-$PROFILE${VARIANT:+-$VARIANT}; run "$IMG" rm -rf /work/tree/linux-"$T" /work/tree/build-"$T" /work/tree/oot-"$T" /work/tree/stage-"$T" /work/tree/oot-stage-"$T" ;;
  *) sed -n '2,9p' "$0"; exit 2 ;;
esac
