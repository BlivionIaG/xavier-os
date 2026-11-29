#!/usr/bin/env bash
# build_nvfs_73.sh - Reproducibly build and sign out-of-tree nvidia-fs.ko (+ nvidia-p2p depmod bundle)
# for Linux 7.3.6-xavier4k-gpu (64 KiB pages, GDS v2 nvme-nvfs blk-mq path) on the build host (<BUILD_HOST>).
#
# Usage (from ~/xavier-build/mainline/tool-run on <BUILD_HOST>, AFTER build.sh all/oot/ootpackage for VARIANT=gds64k):
#   NVFS_TAR=~/xavier-build/gds-port/nvfs.tar.gz nice -n 19 bash build_nvfs_73.sh
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
WORK=${WORK:-$(cd "$HERE/.." && pwd)}
KVER=${KVER:-7.3.6}
PROFILE=${PROFILE:-gpu}
VARIANT=${VARIANT:-gds64k}
XAVIER_LOCALVERSION=${XAVIER_LOCALVERSION:--xavier4k}
TAG="$KVER-$PROFILE${VARIANT:+-$VARIANT}"
KREL="$KVER${XAVIER_LOCALVERSION}-$PROFILE"
[ "$PROFILE" = gpu ] || KREL="$KVER${XAVIER_LOCALVERSION}"

NVFS_TAR=${NVFS_TAR:-$WORK/../gds-port/nvfs.tar.gz}
NVFS_SHA256="16133566badafbfd73cc874f34fb2cd223d58bdcf71f08b2a75850aac66ab24c"
BUILD_IMAGE=${BUILD_IMAGE:-xavier-mainline-build:ubuntu24.04}
KEY_DIR=${KEY_DIR:-$WORK/keys/modsign}
OUT_HOST="$WORK/out/$TAG"

[ -f "$NVFS_TAR" ] || { echo "missing NVFS_TAR: $NVFS_TAR" >&2; exit 2; }
printf '%s  %s\n' "$NVFS_SHA256" "$NVFS_TAR" | sha256sum -c -
[ -d "$WORK/tree/build-$TAG" ] || { echo "missing kernel build tree $WORK/tree/build-$TAG" >&2; exit 2; }
[ -d "$WORK/tree/oot-$TAG" ] || { echo "missing OOT tree $WORK/tree/oot-$TAG" >&2; exit 2; }
[ -f "$KEY_DIR/xavier-module-signing.pem" ] || { echo "missing signing key in $KEY_DIR" >&2; exit 2; }

NVFS_WORK="$WORK/tree/nvfs-$TAG"

docker run --rm --cpus 4 --entrypoint bash \
  -v "$WORK:/work" \
  -v "$HERE:/kernel-mainline:ro" \
  -v "$KEY_DIR:/keys:ro" \
  -v "$NVFS_TAR:/nvfs.tar.gz:ro" \
  "$BUILD_IMAGE" -euo pipefail -c "
    TAG='$TAG'
    KREL='$KREL'
    NVFS=/work/tree/nvfs-\$TAG
    B=/work/tree/build-\$TAG
    O=/work/tree/oot-\$TAG
    OUT=/work/out/\$TAG

    rm -rf \"\$NVFS\"
    mkdir -p \"\$NVFS\"
    tar --strip-components=1 -xzf /nvfs.tar.gz -C \"\$NVFS\"

    while IFS= read -r p; do
      case \"\$p\" in ''|\#*) continue ;; esac
      patch -d \"\$NVFS\" -p1 -F0 < \"/kernel-mainline/patches/gds/\$p\"
    done < /kernel-mainline/patches/gds/series

    cat > \"\$NVFS/src/config-host.h\" <<'EOF'
/* Generated for Linux 7.3.x arm64 (no HAVE_VM_FLAGS_PRIVATE; vma->vm_flags direct) */
#ifndef CONFIG_HOST_H
#define CONFIG_HOST_H
#define HAVE_ACCESS_OK_2_PARAMS 1
#define HAVE_BLK_RQ_PAYLOAD_BYTES 1
#define HAVE_FILEMAP_RANGE_HAS_PAGE 1
#define HAVE_KI_COMPLETE 1
#define HAVE_VM_FAULT 1
#define HAVE_PCIE_SPEED_32_0GT 1
#define HAVE_PCIE_SPEED_64_0GT 1
#define HAVE_STRUCT_PROC_OPS 1
#define HAVE_VM_OPS_MREMAP_ONE_PARAM 1
#define HAVE_BLK_INTEGRITY_H 1
#define HAVE_PIN_USER_PAGES_FAST 1
#define HAVE_MMAP_READ_LOCK 1
#define HAVE_PAGE_FOLIO_INDEX 1
#define HAVE_BLK_RQ_DMA_MAP_ITER_START 1
#define HAVE_PF_BLOCK_TS 1
#define HAVE_BLK_MAP_ITER 1
#define HAVE_MEMDESC_FLAGS_T 1
#endif
EOF

    find \"\$O\" -name Module.symvers -exec grep -h 'nvidia_p2p' {} + | sort -u > \"\$NVFS/src/nv.symvers\"
    [ -s \"\$NVFS/src/nv.symvers\" ] || { echo 'failed to extract nvidia_p2p symbols from OOT Module.symvers' >&2; exit 1; }

    make -j4 -C \"\$B\" ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu- \
      NVIDIA_SRC_DIR=\"\$O/nvidia-oot/include/linux\" \
      KCPPFLAGS=\"-DGDS_VERSION=1.20.0\" \
      CONFIG_NVFS_STATS= \
      KBUILD_EXTRA_SYMBOLS=\"\$NVFS/src/nv.symvers\" \
      M=\"\$NVFS/src\" modules

    aarch64-linux-gnu-strip --strip-debug \"\$NVFS/src/nvidia-fs.ko\"
    \"\$B/scripts/sign-file\" sha512 /keys/xavier-module-signing.pem /keys/xavier-module-signing.pem.crt \"\$NVFS/src/nvidia-fs.ko\"
    modinfo \"\$NVFS/src/nvidia-fs.ko\" | tee \"\$OUT/nvfs-modinfo.txt\"
    grep -q \"vermagic:.*\$KREL \" \"\$OUT/nvfs-modinfo.txt\"
    grep -q 'signer:.*Xavier mainline module signing' \"\$OUT/nvfs-modinfo.txt\"

    # Verify full depmod ABI closure with kernel + display OOT + nvidia-p2p + nvidia-fs
    ST=/work/tree/nvfs-stage-\$TAG
    ABI=/work/tree/nvfs-abi-\$TAG
    rm -rf \"\$ST\" \"\$ABI\"
    mkdir -p \"\$ABI\"
    zstd -dc \"\$OUT/xavier-mainline-$PROFILE-modules-\$KREL.tar.zst\" | tar -C \"\$ABI\" -xf -
    zstd -dc \"\$OUT/xavier-mainline-$PROFILE-oot-modules-display-\$KREL.tar.zst\" | tar -C \"\$ABI\" -xf -
    NVP2P=\$(find /work/tree/oot-stage-\$TAG -name nvidia-p2p.ko | head -n1)
    [ -n \"\$NVP2P\" ] || { echo 'nvidia-p2p.ko missing in oot-stage' >&2; exit 1; }
    install -D -m 644 \"\$NVP2P\" \"\$ABI/lib/modules/\$KREL/updates/nv-p2p/nvidia-p2p.ko\"
    install -D -m 644 \"\$NVFS/src/nvidia-fs.ko\" \"\$ABI/lib/modules/\$KREL/extra/nvidia-fs.ko\"
    cat \"\$B/Module.symvers\" \"\$NVFS/src/nv.symvers\" \$(find \"\$O\" -name Module.symvers) > \"\$ABI/all.symvers\"
    depmod -b \"\$ABI\" -e -E \"\$ABI/all.symvers\" \"\$KREL\" > \"\$OUT/nvfs-depmod.txt\" 2>&1
    [ ! -s \"\$OUT/nvfs-depmod.txt\" ] || { cat \"\$OUT/nvfs-depmod.txt\" >&2; exit 1; }
    depmod -b \"\$ABI\" \"\$KREL\"

    install -D -m 644 \"\$NVP2P\" \"\$ST/lib/modules/\$KREL/updates/nv-p2p/nvidia-p2p.ko\"
    install -D -m 644 \"\$NVFS/src/nvidia-fs.ko\" \"\$ST/lib/modules/\$KREL/extra/nvidia-fs.ko\"
    for f in modules.dep modules.dep.bin modules.alias modules.alias.bin modules.symbols modules.symbols.bin modules.softdep modules.devname; do
      [ -e \"\$ABI/lib/modules/\$KREL/\$f\" ] && install -D -m 644 \"\$ABI/lib/modules/\$KREL/\$f\" \"\$ST/lib/modules/\$KREL/\$f\"
    done
    tar --sort=name --owner=0 --group=0 --numeric-owner -C \"\$ST\" -cf - lib | zstd -19 -T0 -q -f -o \"\$OUT/xavier-mainline-$PROFILE-nvfs-\$KREL.tar.zst\"
    rm -rf \"\$ST\" \"\$ABI\"
    (cd \"\$OUT\" && sha256sum \"xavier-mainline-$PROFILE-nvfs-\$KREL.tar.zst\" > SHA256SUMS.nvfs && cat SHA256SUMS.nvfs)
  "
