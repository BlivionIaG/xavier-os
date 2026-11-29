#!/usr/bin/env bash
# scripts/post-install/grow_rootfs.sh
#
# Purpose: Grow the ext4 rootfs to fill its containing partition.
#
# Why this script exists:
#   The default L4T flash creates a 28 GB ext4 rootfs on /dev/nvme0n1p1 even
#   when the NVMe is much larger (e.g. 500 GB KIOXIA). The partition table
#   already spans the rest of the disk (it gets auto-extended by gdisk during
#   flash), but the FILESYSTEM is still 28 GB. To use the disk, the filesystem
#   must be grown with `resize2fs`.
#
#   The catch: the host (Fedora 43) flash runs `mkfs.ext4 1.47.3` which sets
#   feature flags that the Jetson's default `e2fsprogs 1.45.5` (focal) cannot
#   read. The Jetson's resize2fs refuses with "unsupported feature(s)".
#
#   Workaround: build a newer e2fsprogs from source on the Jetson itself
#   (dynamically linked against focal's glibc 2.31, so no version mismatch)
#   and use it. The build is ~30 seconds.
#
#   Feature gate (ADR 0007): growing must not (re-)enable `metadata_csum_seed`. NVIDIA's UEFI
#   Ext4Dxe cannot mount ext4 with that incompat feature (`[ext4] Unsupported features 2000`), and
#   L4TLauncher then silently ignores /boot/extlinux/extlinux.conf. resize2fs only grows the
#   filesystem and leaves the feature set alone, so a grown rootfs is safe iff it was safe before.
#   Never run `tune2fs -O metadata_csum_seed`, never re-create the filesystem with a plain mke2fs
#   >= 1.47 (use scripts/flash/make_mke2fs_conf.sh), and after growing check:
#     sudo dumpe2fs -h /dev/nvme0n1p1 | grep -i features      # must NOT list metadata_csum_seed
#   (this script prints that line and warns). The offline fix is scripts/hacks/stage_fsfix_initramfs.sh.
#
#   This script is idempotent. Re-runs no-op if the filesystem already
#   fills its partition.
#
# Usage:
#   ./scripts/post-install/grow_rootfs.sh
#   ./scripts/post-install/grow_rootfs.sh --device /dev/nvme0n1p1   # explicit
#
# Env: XAVIER_HOST or XOS_BOARD_HOST (no default), GROW_ROOTFS_DEVICE (default /dev/nvme0n1p1)
#
# Owner: xavier repo, scripts/post-install/

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
DEVICE="${GROW_ROOTFS_DEVICE:-/dev/nvme0n1p1}"
E2FSPROGS_VERSION="${E2FSPROGS_VERSION:-1.47.3}"
SOURCE_URL="https://mirrors.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v${E2FSPROGS_VERSION}/e2fsprogs-${E2FSPROGS_VERSION}.tar.xz"
LOCAL_BIN="/usr/local/sbin/resize2fs.new"
BUILD_DIR="/tmp/e2fsprogs-${E2FSPROGS_VERSION}"

echo "=== Grow rootfs on ${HOST} (device=${DEVICE}) ==="

ssh "$HOST" "set -euo pipefail; \
  echo '--- current state ---'; \
  df -h /; \
  sudo -n fdisk -l ${DEVICE} 2>&1 | head -2; \
  echo; \
  echo '--- build newer resize2fs if missing ---'; \
  if [ ! -x '${LOCAL_BIN}' ]; then \
    sudo -n env DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl build-essential xz-utils >/dev/null; \
    if [ ! -d '${BUILD_DIR}' ]; then \
      cd /tmp; \
      if [ ! -f e2fsprogs-${E2FSPROGS_VERSION}.tar.xz ]; then \
        curl -fsSLO '${SOURCE_URL}'; \
      fi; \
      tar -xJf e2fsprogs-${E2FSPROGS_VERSION}.tar.xz; \
    fi; \
    cd '${BUILD_DIR}'; \
    ./configure --prefix=/usr/local >/dev/null; \
    make -j4 >/dev/null 2>&1 || true; \
    make -C resize resize2fs >/dev/null; \
    sudo -n install -m 0755 resize/resize2fs '${LOCAL_BIN}'; \
    echo 'installed ${LOCAL_BIN}'; \
  else \
    echo '${LOCAL_BIN} already present, skipping build'; \
  fi; \
  echo; \
  echo '--- grow filesystem ---'; \
  sudo -n '${LOCAL_BIN}' ${DEVICE}; \
  echo; \
  echo '--- post state ---'; \
  df -h /; \
  echo '--- ext4 features (UEFI cannot mount metadata_csum_seed) ---'; \
  sudo -n dumpe2fs -h ${DEVICE} 2>/dev/null | grep -i '^Filesystem features:' || true; \
  if sudo -n dumpe2fs -h ${DEVICE} 2>/dev/null | grep -q metadata_csum_seed; then \
    echo 'WARNING: metadata_csum_seed is set: L4TLauncher will ignore /boot/extlinux/extlinux.conf. Fix offline: scripts/hacks/stage_fsfix_initramfs.sh (docs/decisions/0007-ext4-csum-seed-uefi.md)'; \
  fi; \
"

echo
echo "=== rootfs grown. 433 GB+ free expected for LLM models. ==="
echo "Next:"
echo "  ./scripts/llm/run_llama_cpp.sh --help"
