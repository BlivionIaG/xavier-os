#!/usr/bin/env bash
# scripts/flash/extract_bsp.sh
#
# Purpose: Extract L4T driver + sample rootfs, run apply_binaries.sh, and
#          stage the Linux_for_Tegra/ tree ready for l4t_initrd_flash.sh.
# Idempotent — skips if Linux_for_Tegra/ already extracted.
#
# Usage:
#   ./scripts/flash/extract_bsp.sh [--user NAME] [--pubkey FILE]
#   L4T_DIR=/path/to/l4t ./scripts/flash/extract_bsp.sh
# The account name comes from --user, env DEFAULT_USER or XOS_USER (config file
# ~/.config/xavier-os/config); there is no built-in name. The user's own public
# key (--pubkey FILE or XOS_SSH_PUBKEY) is seeded into that account's authorized_keys.

set -euo pipefail

L4T_VERSION="${L4T_VERSION:-r35.6.5}"
# NVIDIA's tarball names use uppercase R followed by the version (e.g. R35.6.5),
# but the L4T_VERSION env var conventionally uses lowercase "r" (e.g. r35.6.5).
# Strip the leading "r" so ${L4T_VERSION:-r35.6.5} → R35.6.5.
L4T_VERSION_UPPER="R${L4T_VERSION#r}"
L4T_DIR="${L4T_DIR:-$HOME/l4t}"
WORK="${WORK:-$L4T_DIR/Linux_for_Tegra}"

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"

PUBKEY_FILE=$(xos_cfg_any PUBKEY SSH_PUBKEY_FILE XOS_SSH_PUBKEY || true)
while [ $# -gt 0 ]; do
  case "$1" in
    --user)   DEFAULT_USER="${2:?--user needs a name}"; shift 2 ;;
    --pubkey) PUBKEY_FILE="${2:?--pubkey needs a file}"; shift 2 ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

DRIVER_FILE="$L4T_DIR/Jetson_Linux_${L4T_VERSION_UPPER}_aarch64.tbz2"
ROOTFS_FILE="$L4T_DIR/tegra_linux_sample-root-filesystem_${L4T_VERSION_UPPER}_aarch64.tbz2"

echo "=== L4T ${L4T_VERSION} extract ==="

# Pre-flight
for f in "$DRIVER_FILE" "$ROOTFS_FILE"; do
  if [ ! -f "$f" ]; then
    echo "ERROR: $f not found." >&2
    echo "Run ./scripts/flash/get_bsp.sh first." >&2
    exit 1
  fi
done

# Extract driver package
if [ -d "$WORK/rootfs" ]; then
  echo "  ✓ $WORK already extracted"
else
  echo "  extracting $DRIVER_FILE"
  cd "$L4T_DIR"
  tar xpf "$(basename "$DRIVER_FILE")"
  echo "  extracting $ROOTFS_FILE → $WORK/rootfs/"
  sudo tar xpf "$(basename "$ROOTFS_FILE")" -C "$WORK/rootfs/"
fi

# Apply NVIDIA's user-space binaries (qemu cross-arch install)
echo "  running apply_binaries.sh (qemu cross-arch)"
cd "$WORK"
sudo ./apply_binaries.sh

# Default user
if [ -x ./tools/l4t_create_default_user.sh ]; then
  echo
  echo "=== create default user ==="
  DEFAULT_USER=$(xos_need_cfg "the login account created in the flashed rootfs (or pass --user NAME)" DEFAULT_USER XOS_USER) || exit 2
  echo "  user: $DEFAULT_USER"
  if [ -n "${DEFAULT_PASSWORD:-}" ]; then
    sudo ./tools/l4t_create_default_user.sh -u "$DEFAULT_USER" -p "$DEFAULT_PASSWORD" --accept-license
  else
    sudo ./tools/l4t_create_default_user.sh -u "$DEFAULT_USER" -a --accept-license
    echo "  ⚠ user created with NOPASSWD sudo (passwordless). Set DEFAULT_PASSWORD before re-running for prod."
  fi

  # Seed SSH authorized_keys so post-flash SSH works without console access.
  # l4t_create_default_user.sh creates a fresh user with no keys. The key is the
  # user's own public key (--pubkey FILE, XOS_SSH_PUBKEY), for any account name.
  if [ -n "$PUBKEY_FILE" ]; then
    if [ ! -f "$PUBKEY_FILE" ]; then
      echo "ERROR: public key file not found: $PUBKEY_FILE" >&2
      exit 2
    fi
    HOME_DIR="$WORK/rootfs/home/$DEFAULT_USER"
    mkdir -p "$HOME_DIR/.ssh"
    chmod 700 "$HOME_DIR/.ssh"
    cat "$PUBKEY_FILE" > "$HOME_DIR/.ssh/authorized_keys"
    chmod 600 "$HOME_DIR/.ssh/authorized_keys"
    echo "  seeded $(wc -l < "$HOME_DIR/.ssh/authorized_keys") SSH key(s) for $DEFAULT_USER"
    echo "  ($HOME_DIR/.ssh/authorized_keys)"
  else
    echo "  no public key configured (--pubkey FILE or XOS_SSH_PUBKEY): none seeded; log in with DEFAULT_PASSWORD or the serial console"
  fi
fi

# Default APP partition size — bump to 64 GiB so rootfs + LLM models fit.
# (L4T default is 28 GiB which is acceptable for rootfs but tight for LLM models.)
# Only patch the APP partition's <size> (which uses APPSIZE placeholder), not
# other partitions (GPTH/BCT/MEM etc have their own specifics).
if [ -f "$WORK/flash_l4t_external.xml" ]; then
  echo
  echo "=== APP partition size in flash_l4t_external.xml ==="
  if grep -q 'name="APP"' "$WORK/flash_l4t_external.xml"; then
    # Use python for surgical insertion so we don't blow away other size tags.
    python3 - "$WORK/flash_l4t_external.xml" <<'PYEOF'
import re, sys
path = sys.argv[1]
with open(path) as f: content = f.read()
pattern = re.compile(
    r'(<partition name="APP"[^>]*>\s*<allocation_policy>[^<]*</allocation_policy>\s*<filesystem_type>[^<]*</filesystem_type>\s*)<size>[^<]*</size>',
    re.DOTALL,
)
new_content, n = pattern.subn(r'\1<size> 64 GiB </size>', content)
if n != 1:
    print(f"ERROR: matched {n} APP partitions, expected 1")
    sys.exit(1)
with open(path, 'w') as f: f.write(new_content)
print(f"OK: bumped APP size to 64 GiB")
PYEOF
    grep -A4 'name="APP"' "$WORK/flash_l4t_external.xml" | head -5 || true
  fi
fi

echo
echo "=== ready ==="
echo "  $WORK/ — extracted + apply_binaries + user created"
echo "  Next:"
echo "    Power off the Jetson, put in USB recovery mode (hold RECOVERY, press+release POWER, release RECOVERY)"
echo "    Then run:"
echo "      ./scripts/flash/flash_xavier.sh --nvme"
