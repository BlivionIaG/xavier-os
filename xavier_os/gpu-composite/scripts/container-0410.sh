#!/bin/bash
# Runs INSIDE xavier-mainline-build (see build-0410.sh). Same make arguments as kernel-mainline/container-build.sh oot_make,
# but only what the patched drm.c invalidates is recompiled (the copied trees keep their .o files and mtimes).
set -euo pipefail
: "${KREL:?}" "${TAG:?}"
S=/work/tree/linux-$TAG B=/work/tree/build-$TAG O=/work/tree/oot-$TAG
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
# build identity (kernel banner): neutral default, same variables as kernel-mainline/build.sh passes in
export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-xavier} KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-xavier-build}
[ "$(cat "$B/include/config/kernel.release")" = "$KREL" ] || { echo "kernel.release mismatch" >&2; exit 1; }
# patch 0410 (the host has no patch(1)): idempotent, -p1 against nvidia-oot
D=$O/nvidia-oot/drivers/gpu/drm/tegra/drm.c
if grep -q DRIVER_SYNCOBJ_TIMELINE "$D"; then
  echo "0410 already applied"
else
  ( cd "$O/nvidia-oot" && patch -p1 --no-backup-if-mismatch < /gpuc/patches/kernel/0410-tegra-drm-advertise-drm-syncobj-timeline.patch )
fi
grep -n DRIVER_SYNCOBJ "$D"
oot_make() {
  make -C "$O" "$@" ARCH=arm64 CROSS_COMPILE=$CROSS_COMPILE \
    KERNEL_PATH="$B" KERNEL_HEADERS="$B" KERNEL_OUTPUT="$B" KERNEL_SRC="$S" KBUILD_OUTPUT="$B" \
    CONFIG_TEGRA_HOST1X=y CONFIG_TEGRA_OOT_MODULE=m NV_OOT_BPMP_SKIP_BUILD=y NV_OOT_HEADLESS=y CONFIG_MEDIA_SUPPORT= \
    IGNORE_PREEMPT_RT_PRESENCE=1 IGNORE_CC_MISMATCH=1 \
    CC="${CROSS_COMPILE}gcc -std=gnu17" CXX="${CROSS_COMPILE}g++" HOSTCC=gcc LD="${CROSS_COMPILE}ld.bfd"
}
t0=$SECONDS
oot_make modules -j4 2>&1 | tee /out/build.log | tail -40
echo "modules: $((SECONDS - t0)) s"
st=/work/tree/oot-stage-0410
rm -rf "$st"; mkdir -p "$st"
oot_make modules_install -j4 MODLIB="$st/lib/modules/$KREL" INSTALL_MOD_PATH="$st" INSTALL_MOD_STRIP=1 > /out/install.log 2>&1
ko=$(find "$st" -name tegra-drm.ko)
install -m644 "$ko" /out/tegra-drm.ko
sha256sum /out/tegra-drm.ko | tee -a /out/SHA256SUMS
ls -l /out
