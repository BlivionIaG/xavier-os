#!/usr/bin/env bash
# scripts/flash/preflight_host.sh
#
# Purpose: Verify the Linux host has everything needed to flash a Jetson.
# Idempotent — read-only.
#
# Usage: ./scripts/flash/preflight_host.sh [--strict]
#
# Why: l4t_initrd_flash.sh needs qemu (cross-arch), bzip2, sudo, USB passthrough,
# ~30 GB free. We check before downloading 30 GB of tarballs we can't apply.

set -euo pipefail

STRICT="${1:-}"

ok()   { printf "  \e[32m✓\e[0m %s\n" "$*"; }
warn() { printf "  \e[33m!\e[0m %s\n" "$*"; }
fail() { printf "  \e[31m✗\e[0m %s\n" "$*"; }

REQUIRED_TOOLS=(qemu-aarch64-static bzip2 xz sudo curl python3 mkbootimg lsusb)
DISTRO=""
PM=""

detect_pkg_manager() {
  if command -v dnf >/dev/null 2>&1; then PM=dnf; DISTRO="fedora/rhel"
  elif command -v apt-get >/dev/null 2>&1; then PM=apt-get; DISTRO="debian/ubuntu"
  elif command -v yum >/dev/null 2>&1; then PM=yum; DISTRO="rhel"
  elif command -v apk >/dev/null 2>&1; then PM=apk; DISTRO="alpine"
  else PM="?"; DISTRO="unknown"
  fi
}

check_tools() {
  echo
  echo "=== required tools ==="
  local missing=()
  for t in "${REQUIRED_TOOLS[@]}"; do
    if command -v "$t" >/dev/null 2>&1; then ok "$t"
    else fail "$t missing"; missing+=("$t"); fi
  done
  if [ ${#missing[@]} -gt 0 ]; then
    echo
    echo "Missing packages by package manager:"
    case "$PM" in
      dnf|yum) echo "  sudo $PM install qemu-user-static bzip2 xz libxml2-utils python3 usbutils binutils"
              echo "  (mkbootimg is in android-tools on Fedora 39+, or build from AOSP)"
              ;;
      apt-get) echo "  sudo apt-get install qemu-user-static bzip2 xz libxml2-utils python3 usbutils"
              ;;
      apk)     echo "  apk add qemu-user-static qemu-aarch64-static"
              ;;
    esac
    [ "$STRICT" = "--strict" ] && exit 1
  fi
}

check_sudo() {
  echo
  echo "=== sudo ==="
  if sudo -n true 2>/dev/null; then
    ok "passwordless sudo"
  else
    fail "sudo requires a password; flashing needs passwordless sudo (NOPASSWD for current user)"
  fi
}

check_disk() {
  echo
  echo "=== disk space ==="
  local need_gb=30
  local avail_gb
  avail_gb=$(df -BG /root /home 2>/dev/null | awk 'NR==2 {gsub("G",""); print $4}')
  if [ -z "$avail_gb" ]; then
    avail_gb=$(df -BG . | awk 'NR==2 {gsub("G",""); print $4}')
  fi
  if [ "$avail_gb" -ge "$need_gb" ] 2>/dev/null; then
    ok "$avail_gb GB free (need ≥ $need_gb)"
  else
    fail "only $avail_gb GB free (need ≥ $need_gb GB for L4T BSP + extracted Linux_for_Tegra/)"
    [ "$STRICT" = "--strict" ] && exit 1
  fi
}

check_usb() {
  echo
  echo "=== USB stack ==="
  if ! command -v lsusb >/dev/null 2>&1; then
    fail "lsusb not installed"; return
  fi
  if lsusb | grep -qE '0955:(7019|7023|7418|7723|7e18)'; then
    local devid
    devid=$(lsusb | grep -oE '0955:[0-9a-f]+' | head -1)
    ok "Jetson in recovery mode detected: $devid"
  else
    warn "no Jetson in recovery mode visible (need USB-C + recovery-mode button on board)"
  fi
  if uname -r | grep -qi 'microsoft'; then
    warn "running under WSL — USB passthrough is unreliable for Jetson flashing"
  fi
  if [ -e /sys/class/android_usb/android0 ]; then
    warn "android_usb already claimed — udev rules may interfere"
  fi
}

check_mke2fs() {
  echo
  echo "=== host mke2fs (UEFI cannot mount metadata_csum_seed) ==="
  if ! command -v mke2fs >/dev/null 2>&1; then
    warn "mke2fs not installed (e2fsprogs)"; return
  fi
  ok "$(mke2fs -V 2>&1 | head -1)"
  if grep -qE 'metadata_csum_seed|orphan_file' /etc/mke2fs.conf 2>/dev/null; then
    warn "/etc/mke2fs.conf enables metadata_csum_seed/orphan_file by default; flash_xavier.sh overrides it via MKE2FS_CONFIG (scripts/flash/make_mke2fs_conf.sh, ADR 0007)"
  else
    ok "no metadata_csum_seed/orphan_file named in /etc/mke2fs.conf (a >= 1.47 built-in default may still apply: flash_xavier.sh sets MKE2FS_CONFIG anyway)"
  fi
}

main() {
  echo "=== Jetson AGX Xavier flash preflight (host) ==="
  detect_pkg_manager
  echo "  distro: $DISTRO, pkg manager: $PM"
  check_tools
  check_sudo
  check_disk
  check_usb
  check_mke2fs
  echo
  echo "=== summary ==="
  if [ -t 1 ]; then
    printf "  \e[1mReady to flash\e[0m if all green above.\n"
  else
    echo "  Ready to flash if all green above."
  fi
}

main