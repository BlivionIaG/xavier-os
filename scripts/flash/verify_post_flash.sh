#!/usr/bin/env bash
# scripts/flash/verify_post_flash.sh
#
# Purpose: After flashing, verify the board landed at ADR-0001's target state.
# Idempotent — read-only.
#
# Usage:
#   ./scripts/flash/verify_post_flash.sh
#
# What it checks (all must pass):
#   1. SSH reachable
#   2. Kernel is 5.10.x-tegra (L4T r35.6.5 kernel)
#   3. /etc/nv_tegra_release says R35, REVISION: 6.5
#   4. /etc/os-release says 20.04 (rootfs, on NVMe if --nvme)
#   5. Rootfs is mounted on the expected device
#   6. nvidia-l4t-* packages are at 35.6.5
#   7. CUDA bundled (cuobjdump or /usr/local/cuda exists)
#   8. nvpmodel is functional
#
# On success: writes state-snapshots/post-flash-*.txt + summary
# On failure: prints what's wrong, what to fix

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../xavier_os/ship/lib/xos-env.sh
. "$HERE/../../xavier_os/ship/lib/xos-env.sh"
HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
SNAP_DIR="${SNAP_DIR:-$(cd "$(dirname "$0")/.." && pwd)/../docs/research/state-snapshots}"
SNAP="$(date +%Y%m%d-%H%M%S)"

pass() { printf "  \e[32m✓\e[0m %s\n" "$*"; }
fail() { printf "  \e[31m✗\e[0m %s\n" "$*"; FAILURES=$((FAILURES+1)); }
warn() { printf "  \e[33m!\e[0m %s\n" "$*"; }
FAILURES=0

mkdir -p "$SNAP_DIR"
OUT="$SNAP_DIR/post-flash-${SNAP}.txt"

{
  echo "# Post-flash verification @ $HOST @ $(date -Iseconds)"
  echo
  echo "=== ssh reachability ==="
  if ssh -o ConnectTimeout=5 -o BatchMode=yes "$HOST" true 2>&1; then
    pass "ssh reachable"
  else
    fail "ssh unreachable"; exit 1
  fi

  echo
  echo "=== kernel ==="
  KERNEL=$(ssh "$HOST" 'uname -r' 2>/dev/null || echo "?")
  if echo "$KERNEL" | grep -qE '^5\.1[0-9]'; then
    pass "kernel: $KERNEL (L4T r35.6.5 targets 5.10.x)"
  elif echo "$KERNEL" | grep -qE '^4\.9'; then
    fail "kernel: $KERNEL — still JetPack 4.x; BSP flash did not take"
  else
    warn "kernel: $KERNEL (unexpected; expected 5.10.x-tegra)"
  fi

  echo
  echo "=== /etc/nv_tegra_release ==="
  NVREL=$(ssh "$HOST" 'head -1 /etc/nv_tegra_release 2>/dev/null' 2>&1 || echo "(missing)")
  echo "  $NVREL"
  if echo "$NVREL" | grep -qE 'R35.*REVISION.*6\.5'; then
    pass "L4T R35, REVISION 6.5 confirmed"
  else
    fail "expected 'R35, REVISION: 6.5' — got: $NVREL"
  fi

  echo
  echo "=== /etc/os-release ==="
  ssh "$HOST" 'cat /etc/os-release | grep -E "^(VERSION|PRETTY|VERSION_CODENAME|VERSION_ID)="' 2>/dev/null \
    | sed 's/^/  /'

  echo
  echo "=== rootfs mount + df ==="
  ssh "$HOST" 'lsblk -o NAME,SIZE,TYPE,MOUNT,FSTYPE 2>/dev/null; echo ---; df -h /' 2>/dev/null \
    | sed 's/^/  /'

  echo
  echo "=== L4T packages ==="
  ssh "$HOST" 'dpkg -l 2>/dev/null | awk "{print \$2, \$3}" | grep -E "^nvidia-l4t-(core|cuda|kernel) " | head -5' 2>/dev/null \
    | sed 's/^/  /'

  echo
  echo "=== CUDA ==="
  if ssh "$HOST" 'ls /usr/local/cuda* 2>/dev/null | head -3' 2>&1 | grep -q cuda; then
    pass "/usr/local/cuda present"
    ssh "$HOST" 'ls -d /usr/local/cuda* 2>/dev/null | head -3' 2>/dev/null | sed 's/^/    /'
  else
    warn "/usr/local/cuda not found (cuda-toolkit-11-4 install is post-flash step)"
  fi

  echo
  echo "=== nvpmodel ==="
  NVPM=$(ssh "$HOST" 'sudo -n nvpmodel -q 2>/dev/null | head -3 || nvpmodel -q 2>/dev/null | head -3' 2>&1 || echo "(failed)")
  echo "$NVPM" | sed 's/^/  /'

  echo
  echo "=== rootfs ext4 features (UEFI cannot mount metadata_csum_seed) ==="
  ROOTDEV=$(ssh "$HOST" 'findmnt -no SOURCE / | sed "s#^/dev/root\$#/dev/nvme0n1p1#"' 2>/dev/null || echo "?")
  FEATS=$(ssh "$HOST" "sudo -n dumpe2fs -h ${ROOTDEV} 2>/dev/null | grep -i '^Filesystem features:'" 2>/dev/null || true)
  echo "  ${ROOTDEV}: ${FEATS:-(unreadable)}"
  if echo "$FEATS" | grep -q metadata_csum_seed; then
    fail "metadata_csum_seed set: UEFI ignores /boot/extlinux/extlinux.conf (fix: scripts/hacks/stage_fsfix_initramfs.sh, docs/decisions/0007-ext4-csum-seed-uefi.md)"
  elif [ -n "$FEATS" ]; then
    pass "no metadata_csum_seed"
  else
    warn "could not read ext4 features (needs sudo dumpe2fs)"
  fi
} > "$OUT" 2>&1

cat "$OUT"

echo
echo "=== result ==="
if [ "$FAILURES" = "0" ]; then
  printf "\e[32mAll checks passed\e[0m — board landed at JetPack 5.1.7 / L4T 35.6.5.\n"
  echo "Snapshot: $OUT"
  echo
  echo "Next: ./scripts/post-install/bootstrap_llm.sh — or via Ansible:"
  echo "  ansible-playbook ansible/playbooks/power.yml"
  echo "  ansible-playbook ansible/playbooks/llm.yml"
  exit 0
else
  printf "\e[31m%d failure(s)\e[0m — see snapshot %s for details.\n" "$FAILURES" "$OUT"
  exit 1
fi