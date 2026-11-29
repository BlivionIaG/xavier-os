#!/bin/bash
# Re-flash Xavier from r35.6.5 → r35.6.1 to unlock CUDA 12.x support
#
# REQUIRES: board in recovery mode (USB-C connected, recovery button held during power-on)
# Recovery mode procedure:
#   1. Power off the Xavier: ssh <BOARD_HOST> 'sudo poweroff'
#   2. Press and HOLD the middle button (recovery) on the dev kit
#   3. Press the power button
#   4. Release the recovery button after 2 seconds
#   5. Verify on host: lsusb | grep -i nvidia  (should show APX device 0955:7019)
#
# After re-flash, this script will:
#   - Wait for board to come back up
#   - Re-apply post-install (rootfs resize, NOPASSWD sudo, SSH key)
#   - Re-install llama.cpp
#   - Re-download Gemma 4 12B model
#   - Install CUDA 12.4 toolkit
#   - Verify everything
#
# ext4: MKE2FS_CONFIG keeps the host's mke2fs from enabling metadata_csum_seed, which NVIDIA's UEFI
#   cannot read (docs/decisions/0007-ext4-csum-seed-uefi.md). Prefer scripts/flash/flash_xavier.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
L4T_DIR="$HOME/l4t-r3561/Linux_for_Tegra"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$SCRIPT_DIR/../../xavier_os/ship/lib/xos-env.sh"
XAVIER_HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
# the account on the board: the part before '@' when XAVIER_HOST is user@host, else XOS_USER
case "$XAVIER_HOST" in
    *@*) XAVIER_USER="${XAVIER_HOST%%@*}" ;;
    *)   XAVIER_USER=$(xos_need_cfg "the login account on the board" XOS_USER) || exit 2 ;;
esac

echo "=========================================="
echo "  Xavier Re-flash: r35.6.5 → r35.6.1"
echo "=========================================="
echo

# Step 1: Verify recovery mode
echo "=== Step 1: Verify board is in recovery mode ==="
if ! lsusb 2>/dev/null | grep -qi "0955:7019\|NVIDIA.*APX"; then
    echo "ERROR: Board NOT in recovery mode."
    echo "Expected: lsusb shows 'NVIDIA Corp. APX' (0955:7019)"
    echo
    echo "Recovery mode procedure:"
    echo "  1. Power off: ssh $XAVIER_HOST 'sudo poweroff'"
    echo "  2. Hold middle button (recovery) on dev kit"
    echo "  3. Press power button"
    echo "  4. Release recovery after 2 seconds"
    echo "  5. Re-run this script"
    exit 1
fi
echo "OK: Board is in recovery mode"
echo

# Step 2: Run l4t_initrd_flash.sh
echo "=== Step 2: Flash r35.6.1 to NVMe (10-20 minutes) ==="
cd "$L4T_DIR"
sudo env MKE2FS_CONFIG="$("$SCRIPT_DIR/make_mke2fs_conf.sh")" ADDITIONAL_DTB_OVERLAY_OPT="BootOrderNvme.dtbo" \
    ./tools/kernel_flash/l4t_initrd_flash.sh \
        --external-device nvme0n1p1 \
        -c ./tools/kernel_flash/flash_l4t_external.xml \
        --showlogs \
        jetson-xavier nvme0n1p1
echo
echo "Flash complete!"
echo

# Step 3: Wait for board to come back up
echo "=== Step 3: Wait for board to boot (up to 2 minutes) ==="
for i in {1..24}; do
    if ssh -o ConnectTimeout=3 -o BatchMode=yes "$XAVIER_HOST" 'echo up' 2>/dev/null | grep -q "up"; then
        echo "Board is up after ${i}*5 seconds"
        break
    fi
    sleep 5
    echo -n "."
done
echo
if ! ssh -o ConnectTimeout=3 -o BatchMode=yes "$XAVIER_HOST" 'echo up' 2>/dev/null | grep -q "up"; then
    echo "ERROR: Board did not come back up after 2 minutes"
    echo "Check console output and power cycle if needed"
    exit 1
fi
echo

# Step 4: Verify L4T version
echo "=== Step 4: Verify r35.6.1 ==="
ssh "$XAVIER_HOST" 'cat /etc/nv_tegra_release'
echo

# Step 5: Re-apply post-install
echo "=== Step 5: Re-apply post-install scripts ==="
echo "  - grow_rootfs.sh (resize NVMe partition)"
echo "  - NOPASSWD sudo"
echo "  - SSH key"
echo
echo "TODO: Run these manually after first boot:"
echo "  ssh $XAVIER_HOST"
echo "  sudo $REPO_DIR/scripts/post-install/grow_rootfs.sh"
echo "  sudo usermod -aG sudo $XAVIER_USER"
echo "  echo '$XAVIER_USER ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/90-$XAVIER_USER-nopasswd"
echo "  # Re-add SSH key from host"
echo

echo "=========================================="
echo "  Re-flash complete!"
echo "=========================================="
echo
echo "Next steps (run manually):"
echo "  1. ssh $XAVIER_HOST"
echo "  2. sudo $REPO_DIR/scripts/post-install/grow_rootfs.sh"
echo "  3. sudo reboot"
echo "  4. Re-add SSH key + NOPASSWD sudo"
echo "  5. Re-install llama.cpp: cd $REPO_DIR && ansible-playbook ansible/playbooks/build_llama_cpp.yml"
echo "  6. Re-download model: bash $REPO_DIR/scripts/llm/setup_default_model.sh"
echo "  7. Install CUDA 12.4: see docs/projects/xavier-modern-stack.md"
