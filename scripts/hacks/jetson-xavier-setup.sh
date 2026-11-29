#!/usr/bin/env bash
# scripts/hacks/jetson-xavier-setup.sh
#
# Purpose: Idempotent first-run optimization for Jetson AGX Xavier used for
#          LLM inference. Sets MAXN power mode, locks jetson_clocks, disables
#          zram (frees RAM for the GPU), creates an NVMe swap file, sets
#          swappiness low, locks EMC at 2133 MHz.
#
# Why: GPU/CUDA cannot use swap, so zram is wasted RAM for LLM workloads.
#      NVMe swap helps only user-space (Docker, builds, etc.).
#
# Usage:
#   ./scripts/hacks/jetson-xavier-setup.sh
#
# Env: XAVIER_HOST or XOS_BOARD_HOST (config file); no default, the script stops without one
#
# Requires: SSH passwordless to the board, sudo NOPASSWD on the board.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
SWAP_FILE="${SWAP_FILE:-/mnt/16GB.swap}"
SWAP_SIZE="${SWAP_SIZE:-16G}"
EMC_TARGET_HZ="${EMC_TARGET_HZ:-2133000000}"

echo "=== Jetson Xavier AGX performance setup on ${HOST} ==="

ssh "$HOST" "set -euo pipefail; \
  echo '[1/7] MAXN power mode (sudo nvpmodel -m 0)...' ; \
  sudo nvpmodel -m 0 ; \
  echo '[2/7] jetson_clocks...'; \
  sudo jetson_clocks; \
  echo '[3/7] disabling zram (free RAM for GPU)...'; \
  sudo systemctl disable --now nvzramconfig 2>/dev/null || true; \
  echo '[4/7] NVMe swap file (${SWAP_SIZE}) if NVMe exists...'; \
  if [ -b /dev/nvme0n1p1 ] || [ -b /dev/nvme0n1 ]; then \
    SWAP_DIR=\"\$(dirname ${SWAP_FILE})\"; \
    sudo mkdir -p \"\$SWAP_DIR\"; \
    if [ ! -f ${SWAP_FILE} ]; then \
      sudo fallocate -l ${SWAP_SIZE} ${SWAP_FILE}; \
      sudo chmod 600 ${SWAP_FILE}; \
      sudo mkswap ${SWAP_FILE}; \
    fi; \
    sudo swapon ${SWAP_FILE} 2>/dev/null || true; \
    grep -qF '${SWAP_FILE}' /etc/fstab || \
      echo '${SWAP_FILE}  none  swap  sw  0  0' | sudo tee -a /etc/fstab > /dev/null; \
  else \
    echo '  (no NVMe detected; skipping swap file)'; \
  fi; \
  echo '[5/7] lowering swappiness to 10...'; \
  if ! grep -q '^vm.swappiness=' /etc/sysctl.conf; then \
    echo 'vm.swappiness=10' | sudo tee -a /etc/sysctl.conf > /dev/null; \
  else \
    sudo sed -i 's/^vm.swappiness=.*/vm.swappiness=10/' /etc/sysctl.conf; \
  fi; \
  sudo sysctl -p; \
  echo '[6/7] locking EMC at ${EMC_TARGET_HZ} Hz...'; \
  if [ -w /sys/kernel/debug/bpmp/debug/clk/emc/rate ]; then \
    echo ${EMC_TARGET_HZ} | sudo tee /sys/kernel/debug/bpmp/debug/clk/emc/max_rate > /dev/null; \
    sudo bash -c 'echo 1 > /sys/kernel/debug/bpmp/debug/clk/emc/mrq_rate_locked'; \
    sudo bash -c 'echo 1 > /sys/kernel/debug/bpmp/debug/clk/emc/state'; \
    echo ${EMC_TARGET_HZ} | sudo tee /sys/kernel/debug/bpmp/debug/clk/emc/rate > /dev/null; \
    echo \"  EMC now: \$(cat /sys/kernel/debug/bpmp/debug/clk/emc/rate) Hz\"; \
  else \
    echo '  (no permission to BPMP debug fs; skipping EMC lock)'; \
  fi; \
  echo '[7/7] final state:'; \
  sudo nvpmodel -q | tail -3; \
  echo ''; \
  free -h; \
  echo ''; \
  swapon --show || true; \
"

echo
echo "=== Done. A reboot is recommended to verify all settings stick. ==="
