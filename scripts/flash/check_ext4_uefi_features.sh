#!/usr/bin/env bash
# scripts/flash/check_ext4_uefi_features.sh
#
# Purpose: check that an ext4 image or block device that holds /boot/extlinux (the Jetson `APP`
#   rootfs) has no `metadata_csum_seed`, so NVIDIA's UEFI Ext4Dxe can mount it and L4TLauncher
#   reads extlinux.conf. Optionally clear the feature on an IMAGE FILE.
#
# Why: UEFI logs "[ext4] Unsupported features 2000" for metadata_csum_seed (incompat 0x2000) and
#   L4TLauncher silently falls back to the `kernel` partition; extlinux edits are then ignored.
#   mke2fs >= 1.47 enables the feature by default. See docs/decisions/0007-ext4-csum-seed-uefi.md.
#   `orphan_file` (compat 0x1000) is reported as a warning only: UEFI ignores compat features and
#   it did not stop the 2026-11-11 boot, but Linux 5.10 cannot use it (needs >= 6.x).
#
# Usage:
#   ./scripts/flash/check_ext4_uefi_features.sh IMAGE_OR_DEVICE...        # read-only (dumpe2fs -h)
#   ./scripts/flash/check_ext4_uefi_features.sh --fix IMAGE_FILE...       # regular files only:
#       e2fsck -fp; tune2fs -O ^metadata_csum_seed; e2fsck -fp  (needs e2fsprogs >= 1.47 if the
#       image also has orphan_file; stock focal 1.45.5 refuses such images)
# Exit: 0 all clean, 1 a target has metadata_csum_seed (after --fix: still has it), 2 usage/tool error.
# Devices are never modified: for a LIVE board rootfs use scripts/hacks/stage_fsfix_initramfs.sh
# (offline fix from a shutdown environment).
# Idempotent. Owner: xavier repo, scripts/flash/
set -euo pipefail

FIX=0
TARGETS=()
for a in "$@"; do
  case "$a" in
    --fix) FIX=1 ;;
    -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
    *) TARGETS+=("$a") ;;
  esac
done
[ "${#TARGETS[@]}" -gt 0 ] || { sed -n '2,20p' "$0" >&2; exit 2; }
command -v dumpe2fs >/dev/null || { echo "dumpe2fs not found (install e2fsprogs)" >&2; exit 2; }

rc=0
for t in "${TARGETS[@]}"; do
  [ -e "$t" ] || { echo "ERROR: $t does not exist" >&2; exit 2; }
  feats() { dumpe2fs -h "$t" 2>/dev/null | grep -i '^Filesystem features:' || true; }
  f="$(feats)"
  [ -n "$f" ] || { echo "ERROR: $t: dumpe2fs found no ext4 superblock" >&2; exit 2; }
  if echo "$f" | grep -q metadata_csum_seed; then
    if [ "$FIX" = 1 ]; then
      [ -f "$t" ] || { echo "ERROR: --fix only works on image files; use scripts/hacks/stage_fsfix_initramfs.sh for devices ($t)" >&2; exit 2; }
      command -v tune2fs >/dev/null && command -v e2fsck >/dev/null || { echo "tune2fs/e2fsck not found" >&2; exit 2; }
      e2fsck -fp "$t" || [ $? -lt 4 ]
      tune2fs -O ^metadata_csum_seed "$t"
      e2fsck -fp "$t" || [ $? -lt 4 ]
      f="$(feats)"
    fi
  fi
  if echo "$f" | grep -q metadata_csum_seed; then
    echo "FAIL  $t: metadata_csum_seed present (UEFI cannot read it): $f"
    rc=1
  else
    echo "OK    $t: no metadata_csum_seed"
    echo "$f" | grep -q orphan_file && echo "WARN  $t: orphan_file present (compat flag; ignored by UEFI, unusable by Linux 5.10)"
  fi
done
exit "$rc"
