#!/usr/bin/env bash
# scripts/probe/probe.sh — capture current hardware/OS state of the Xavier AGX
# into a JSON-ish text file under docs/research/state-snapshots/.
#
# Why: every decision in docs/decisions/* must reference an actual, dated
# snapshot of the board's state. This script makes that reproducible.
#
# Usage (from any host that can SSH to the board):
#   ./scripts/probe/probe.sh [output-file]
#
# The default output is docs/research/state-snapshots/$(hostname)-$(date +%Y%m%d-%H%M%S).txt

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
OUT="${1:-docs/research/state-snapshots/$(date +%Y%m%d-%H%M%S).txt}"

mkdir -p "$(dirname "$OUT")"

echo "# Snapshot of Jetson AGX @ ${HOST} at $(date -Iseconds)" > "$OUT"
echo "" >> "$OUT"

# Each command is bracketed so the diff between two snapshots is obvious.
SECTION() {
  echo "" >> "$OUT"
  echo "=== $* ===" >> "$OUT"
}

# Core identity
SECTION "identity"
ssh "$HOST" 'hostname; cat /etc/os-release; uname -a; cat /proc/device-tree/model 2>/dev/null | tr -d "\0" || true' >> "$OUT"

# NVMe health (needs smartmontools; installed by ansible role xavier_base)
SECTION "nvme health"
ssh "$HOST" 'sudo -n smartctl -H -A /dev/nvme0n1 2>&1 | sed -n "5,40p" || echo "smartctl unavailable"; \
            for f in current_link_speed current_link_width; do echo "$f=$(cat /sys/class/nvme/nvme0/device/$f 2>/dev/null)"; done' >> "$OUT"

# NVIDIA / JetPack stack
SECTION "jetpack"
ssh "$HOST" 'cat /etc/nvidia/version 2>/dev/null || echo "no /etc/nvidia/version"; \
            dpkg -l 2>/dev/null | grep -E "nvidia-l4t-(core|jetson-multimedia|cuda)" | awk "{print \$2, \$3}" || true; \
            which nvpmodel; which jetson_clocks; which tegrastats; which jetson_release 2>/dev/null || true' >> "$OUT"

SECTION "nvpmodel (power mode)"
ssh "$HOST" 'sudo -n nvpmodel -q 2>/dev/null || nvpmodel -q 2>/dev/null || echo "nvpmodel unavailable"; \
            sudo -n nvpmodel -p 2>/dev/null || true' >> "$OUT"

SECTION "jetson_clocks"
ssh "$HOST" 'sudo -n jetson_clocks --show 2>/dev/null || jetson_clocks --show 2>/dev/null || echo "jetson_clocks unavailable"; \
            cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || true' >> "$OUT"

# Storage / memory
SECTION "storage"
ssh "$HOST" 'lsblk -o NAME,SIZE,TYPE,MOUNT,FSTYPE 2>/dev/null; df -h / 2>/dev/null; \
            cat /proc/meminfo | head -5' >> "$OUT"

# Memory carveout (Tegra-specific)
SECTION "memory carveout"
ssh "$HOST" 'sudo -n cat /sys/kernel/debug/memblock/reserved 2>/dev/null | head -10 || cat /sys/kernel/debug/memblock/reserved 2>/dev/null | head -10 || echo "memblock debug fs unavailable"; \
            cat /sys/kernel/debug/tegra_memmap 2>/dev/null | head -20 || echo "tegra_memmap debug fs unavailable"' >> "$OUT"

# Power / thermal
SECTION "power + thermal"
ssh "$HOST" 'cat /sys/class/hwmon/hwmon*/name 2>/dev/null; \
            ls /sys/devices/virtual/thermal 2>/dev/null; \
            cat /sys/class/regulator/regulator.*/name 2>/dev/null | head; \
            cat /sys/bus/i2c/drivers/adp5061 2>/dev/null | head || true' >> "$OUT"

# Software stack status for LLM inference
SECTION "llm stack probe"
ssh "$HOST" 'for cmd in python3 pip3 uv docker nvidia-container-toolkit nvcc cmake make gcc g++ cargo go node; do \
              printf "%-25s " "$cmd"; command -v "$cmd" || echo "(missing)"; done; \
            echo "---"; \
            python3 -c "import torch; print(\"torch\", torch.__version__, torch.version.cuda, \"cuda_available=\", torch.cuda.is_available())" 2>&1 | head -5 || true' >> "$OUT"

# Network
SECTION "network"
ssh "$HOST" 'ip -4 addr show 2>/dev/null | grep -E "inet "; echo "---"; \
            cat /etc/resolv.conf 2>/dev/null; \
            echo "---"; ss -ltn 2>/dev/null | head -10 || netstat -ltn 2>/dev/null | head -10 || true' >> "$OUT"

echo
echo "Wrote snapshot to $OUT"
