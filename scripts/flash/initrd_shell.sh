#!/usr/bin/env bash
# scripts/flash/initrd_shell.sh
#
# Purpose: Put the Xavier into the NVIDIA flash initrd WITHOUT flashing anything,
#          so its eMMC/NVMe can be inspected or repaired over ssh.
# Why:     When a board "flashes fine but never boots" this is the only way to read
#          its disks and the UEFI variable store (docs/setup/flash-playbook.md 6c).
# Usage:   On the x86_64 flash host, with the board in recovery (0955:7019):
#            ./scripts/flash/initrd_shell.sh
#          then, from the same host (USB net iface name varies, e.g. enp0s13f0u1):
#            ssh root@fe80::1%<usb-if>    # root login of the flash initrd: see NVIDIA's README_initrd_flash.txt
#          Reboot the board normally from that shell with: reboot
# Env:     BSP_DIR (default ~/l4t65/Linux_for_Tegra), BOARD (default jetson-xavier),
#          EXTERNAL (default nvme0n1p1)
# Owner:   xavier repo, scripts/flash/

set -euo pipefail

BSP_DIR="${BSP_DIR:-$HOME/l4t65/Linux_for_Tegra}"
BOARD="${BOARD:-jetson-xavier}"
EXTERNAL="${EXTERNAL:-nvme0n1p1}"

echo "Waiting for the board in recovery mode (0955:7019)..."
until lsusb | grep -q "0955:7019"; do sleep 1; done
sleep 3

cd "$BSP_DIR"
export ADDITIONAL_DTB_OVERLAY_OPT="BootOrderNvme.dtbo"
sudo env ADDITIONAL_DTB_OVERLAY_OPT="$ADDITIONAL_DTB_OVERLAY_OPT" \
  ./tools/kernel_flash/l4t_initrd_flash.sh --flash-only --initrd \
  --external-device "$EXTERNAL" -c ./tools/kernel_flash/flash_l4t_external.xml \
  --showlogs "$BOARD" "$EXTERNAL"
