#!/usr/bin/env bash
# scripts/flash/flash_xavier.sh
#
# Purpose: Wrapper around l4t_initrd_flash.sh for Jetson AGX Xavier.
# Two targets: NVMe (primary, recommended) and eMMC (fallback).
#
# Usage:
#   ./scripts/flash/flash_xavier.sh --nvme           # rootfs on NVMe, bootloader on eMMC
#   ./scripts/flash/flash_xavier.sh --emmc           # rootfs + bootloader on eMMC
#   ./scripts/flash/flash_xavier.sh --nvme --dry-run # show what would run, don't flash
#
# Why two modes: AGX Xavier boots the kernel from eMMC, then pivots root.
#   - NVMe rootfs: faster boot, more space for LLM models. Preferred.
#   - eMMC rootfs: works without NVMe. Falls back if NVMe install was skipped.
#
# ext4 features: the host's mke2fs (>= 1.47, e.g. Fedora 44) enables `metadata_csum_seed`, which
#   NVIDIA's UEFI cannot mount (L4TLauncher then ignores /boot/extlinux/extlinux.conf). This script
#   exports MKE2FS_CONFIG (scripts/flash/make_mke2fs_conf.sh) through `sudo env` so the BSP's
#   host-side `mkfs -t ext4` (flash.sh) omits it. After the flash, verify_post_flash.sh checks the
#   board's rootfs. ADR: docs/decisions/0007-ext4-csum-seed-uefi.md.
#
# Prerequisites:
#   - Board in USB recovery mode (powered off; hold RECOVERY, press+release POWER, release RECOVERY)
#   - USB-C cable from board to host
#   - L4T_DIR points to a fully-extracted Linux_for_Tegra/ tree

set -euo pipefail

L4T_VERSION="${L4T_VERSION:-r35.6.5}"
L4T_DIR="${L4T_DIR:-$HOME/l4t}"
WORK="${WORK:-$L4T_DIR/Linux_for_Tegra}"
BOARD="${BOARD:-jetson-xavier}"
TARGET=""
DRY_RUN=0
SKIP_RECOVERY_CHECK=0

usage() {
  sed -n '2,30p' "$0"
  exit "${1:-0}"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --nvme)        TARGET=nvme; shift;;
    --emmc)        TARGET=emmc; shift;;
    --dry-run)     DRY_RUN=1; shift;;
    --no-recovery-check) SKIP_RECOVERY_CHECK=1; shift;;
    --help|-h)     usage 0;;
    *)             echo "Unknown arg: $1" >&2; usage 2;;
  esac
done

if [ -z "$TARGET" ]; then
  echo "ERROR: specify --nvme or --emmc" >&2
  usage 2
fi

if [ ! -x "$WORK/tools/kernel_flash/l4t_initrd_flash.sh" ]; then
  echo "ERROR: $WORK not extracted yet." >&2
  echo "Run ./scripts/flash/extract_bsp.sh first." >&2
  exit 1
fi

# Verify board is in recovery mode (or trust the caller with --no-recovery-check)
check_recovery() {
  if [ "$SKIP_RECOVERY_CHECK" = "1" ]; then return; fi
  if ! command -v lsusb >/dev/null 2>&1; then
    echo "WARN: lsusb not installed; cannot verify recovery mode." >&2
    return
  fi
  if lsusb | grep -qE '0955:(7019|7023|7418|7723|7e18)'; then
    echo "  ✓ Jetson visible in recovery mode:"
    lsusb | grep -E '0955:' | sed 's/^/    /'
  else
    echo "ERROR: no Jetson in recovery mode." >&2
    echo "  Put the board in recovery mode (power off, hold RECOVERY, press+release POWER, release RECOVERY)" >&2
    echo "  then plug USB-C into this host, then retry." >&2
    echo "  Or pass --no-recovery-check to skip this." >&2
    exit 1
  fi
}

run_flash() {
  local nvme_dtb_overlay=""

  # Per NVIDIA README_initrd_flash.txt (NVMe example): NO --external-only, so the
  # QSPI/eMMC boot chain is flashed from the same BSP as the NVMe rootfs and the
  # BootOrderNvme overlay lands in the on-board UEFI. `sudo env` guarantees the
  # overlay variable survives sudo's env_reset.
  local cmd=(sudo env)
  local mke2fs_conf
  mke2fs_conf="$("$(dirname "$0")/make_mke2fs_conf.sh")"
  cmd+=(MKE2FS_CONFIG="$mke2fs_conf")
  if [ "$TARGET" = "nvme" ]; then
    cmd+=(ADDITIONAL_DTB_OVERLAY_OPT="BootOrderNvme.dtbo")
  fi
  cmd+=("$WORK/tools/kernel_flash/l4t_initrd_flash.sh")
  if [ "$TARGET" = "nvme" ]; then
    cmd+=(
      --external-device nvme0n1p1
      -c "$WORK/tools/kernel_flash/flash_l4t_external.xml"
      --showlogs
      "$BOARD" nvme0n1p1
    )
  else
    cmd+=(
      --showlogs
      "$BOARD" internal
    )
  fi
  echo "  ${cmd[*]}"
  if [ "$DRY_RUN" = "0" ]; then
    "${cmd[@]}"
  fi
}

echo "=== Jetson AGX Xavier flash ==="
echo "  BSP:    $WORK"
echo "  Board:  $BOARD"
echo "  Target: $TARGET"
echo "  Mode:   $([ "$DRY_RUN" = "1" ] && echo "dry-run (no flash)" || echo "LIVE FLASH")"
echo
check_recovery
echo
# OpenSSH >= 10 dropped DSA; the BSP's recovery-image builder still calls
# `ssh-keygen -t dsa` and aborts. Idempotent patch, see script header.
"$(dirname "$0")/patch_bsp_openssh10.sh" "$WORK"
echo
echo "  About to run:"
run_flash