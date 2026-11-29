#!/usr/bin/env bash
# scripts/flash/patch_bsp_openssh10.sh
#
# Purpose: Make the L4T R35.x initrd-flash recovery-image builder work on hosts
#          with OpenSSH >= 10.0 (Fedora 43+/44, Arch, Ubuntu 25.10+, macOS VMs...).
#
# Why: tools/ota_tools/version_upgrade/ota_make_recovery_img_dtb.sh
#      (prepare_sshd_files) runs `ssh-keygen -t dsa ...;check_error`. OpenSSH 10
#      removed DSA entirely ("unknown key type dsa"), so the script dies with the
#      unhelpful "command is failed" right after "_BASE_KERNEL_VERSION=...", and
#      flash.idx / the initrd never get generated. The initrd's sshd_config never
#      references the DSA host key (only rsa/ecdsa/ed25519), so dropping the
#      DSA line is lossless.
#
#      DO NOT "fix" this by making the function return early / faking
#      recovery.img: that yields an initrd without sshd, the host then waits
#      forever at "Waiting for target to boot-up", and the board falls back to
#      its old NVMe rootfs (this is exactly what burned the 2026-08-09..10
#      attempts).
#
# Usage:   ./scripts/flash/patch_bsp_openssh10.sh [path/to/Linux_for_Tegra]
#          (default: $L4T_DIR/Linux_for_Tegra, L4T_DIR default ~/l4t)
# Idempotent. Owner: xavier repo, scripts/flash/

set -euo pipefail

L4T_DIR="${L4T_DIR:-$HOME/l4t}"
WORK="${1:-$L4T_DIR/Linux_for_Tegra}"
F="$WORK/tools/ota_tools/version_upgrade/ota_make_recovery_img_dtb.sh"

[ -f "$F" ] || { echo "ERROR: $F not found" >&2; exit 1; }

if grep -qE '^\s*ssh-keygen -t dsa ' "$F"; then
  sed -i -E '/^\s*ssh-keygen -t dsa /d' "$F"
  echo "patched: removed DSA ssh-keygen line from $F"
else
  echo "already patched (no DSA ssh-keygen line): $F"
fi
