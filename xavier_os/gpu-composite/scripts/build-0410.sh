#!/bin/bash
# Off-board build of ONE changed module, tegra-drm.ko of the running kernel 6.18.63-xavier3-gpu, with kernel patch 0410
# (DRIVER_SYNCOBJ_TIMELINE, patches/kernel/0410-*.patch). It does not touch the default kernel series, the DockerKernel
# work tree or any artifact there: it works on a private COPY under $W/k0410 and only READS ~/xavier-build/DockerKernel/work3.
# Production Docker host rules: nice 19, 2 CPUs, one throw-away container.
#   sh gpu-composite/scripts/build-0410.sh prep     # copy the xavier3 trees (11 GB) + apply 0410 (host side)
#   sh gpu-composite/scripts/build-0410.sh build    # container: incremental make (drm.o + relink) + signed modules_install
#   sh gpu-composite/scripts/build-0410.sh verify   # container-free checks of out/k0410/*.ko (vermagic, sig, symbols vs the deployed module)
# Result: ~/xavier-build/GpuComposite/out/k0410/{tegra-drm.ko,tegra-drm.ko.deployed,SHA256SUMS,build.log}
set -eu
W=$HOME/xavier-build/GpuComposite
SRC=$HOME/xavier-build/DockerKernel/work3
TAG=6.18.63-gpu
KREL=6.18.63-xavier3-gpu
IMG=xavier-mainline-build:ubuntu24.04
PATCH=$W/gpu-composite/patches/kernel/0410-tegra-drm-advertise-drm-syncobj-timeline.patch
T=$W/k0410/tree
OUT=$W/out/k0410
cd "$W"
case ${1:-} in
  prep)
    df -h "$W" | tail -1
    mkdir -p "$T" "$OUT"
    for d in linux-$TAG build-$TAG oot-$TAG; do
      [ -d "$T/$d" ] || { echo "copy $d"; nice -n 19 cp -a "$SRC/tree/$d" "$T/$d"; }
    done
    # build-$TAG/source points at the container path /work/tree/linux-$TAG: the container mounts $T there.
    # Patch 0410 is applied inside the container (container-0410.sh): the build host has no patch(1).
    # the deployed module of the same build, for the comparison
    tar -I zstd -xOf "$SRC/out/$TAG/xavier-mainline-gpu-oot-modules-display-$KREL.tar.zst" \
        lib/modules/$KREL/updates/drivers/gpu/drm/tegra/tegra-drm.ko > "$OUT/tegra-drm.ko.deployed"
    ;;
  build)
    mkdir -p "$OUT"
    exec nice -n 19 docker run --rm --platform linux/amd64 --security-opt label=disable --cpus 2 --memory 8g --memory-swap 8g \
      --user "$(id -u):$(id -g)" -e HOME=/tmp -e KREL=$KREL -e TAG=$TAG ${KBUILD_BUILD_USER:+-e KBUILD_BUILD_USER=$KBUILD_BUILD_USER} ${KBUILD_BUILD_HOST:+-e KBUILD_BUILD_HOST=$KBUILD_BUILD_HOST} \
      -v "$T:/work/tree:z" -v "$W/out/k0410:/out:z" -v "$SRC/keys/modsign:/keys:ro,z" -v "$W/gpu-composite:/gpuc:ro,z" \
      "$IMG" bash /gpuc/scripts/container-0410.sh
    ;;
  verify)
    cd "$OUT"
    for f in tegra-drm.ko tegra-drm.ko.deployed; do
      echo "== $f"; ls -l "$f"; modinfo -F vermagic "$f" 2>/dev/null || strings -a "$f" | grep -m1 '^vermagic='
      modinfo -F signer "$f" 2>/dev/null || true
    done
    sha256sum tegra-drm.ko tegra-drm.ko.deployed | tee SHA256SUMS
    # symbols: the new module must export/import exactly the same set (patch 0410 changes one flag word)
    for f in tegra-drm.ko tegra-drm.ko.deployed; do nm -D --undefined-only "$f" 2>/dev/null | sort > "$f.undef" || true; done
    cmp tegra-drm.ko.undef tegra-drm.ko.deployed.undef && echo "undefined-symbol set identical"
    ;;
  *) echo "usage: $0 prep|build|verify" >&2; exit 2 ;;
esac
