#!/bin/sh
# board-probe.sh - READ-ONLY probe of a Jetson AGX Xavier. Piped to `sh -s` over ssh by `xavier-os doctor` / `xavier-os status`.
# Purpose: print the facts the doctor needs as key=value lines (one line per key, newlines in values folded to spaces).
# Why: one ssh round trip, one reviewable script, and a test (tests/run_tests.sh) that greps this file for anything that could write or
#   change state. It reads /proc, /sys, /etc, /boot and the output of query commands; it never writes a file, starts or stops a unit,
#   changes the boot slot (no `nvbootctrl verify|set-*`), touches a partition or reboots. `sudo -n` is only used for read-only queries.
# Contract: POSIX sh (the board may run dash/ash/bash); a missing fact prints an empty value, never an error.
p() { printf '%s=%s\n' "$1" "$(printf '%s' "$2" | tr '\n\t' '  ')"; }
rd() { [ -r "$1" ] && tr -d '\000' <"$1" 2>/dev/null; }
SUDO=''
if [ "$(id -u)" != 0 ] && command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then SUDO=yes; fi
sx() { if [ -n "$SUDO" ]; then sudo -n "$@"; else "$@"; fi; }

p probe_version 1
p whoami "$(id -un)"
p root_uid "$(id -u)"
if [ "$(id -u)" = 0 ]; then SUDO_STATE=root; elif [ -n "$SUDO" ]; then SUDO_STATE=yes; else SUDO_STATE=no; fi
p sudo_nopasswd "$SUDO_STATE"
p kernel "$(uname -r)"
p arch "$(uname -m)"
p hostname "$(uname -n)"
p model "$(rd /proc/device-tree/model)"
p os "$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release 2>/dev/null | tr -d '"')"
p l4t_release "$(sed -n 1p /etc/nv_tegra_release 2>/dev/null)"
XREL=''
if [ -e /etc/xavier-os-release ]; then XREL=$(sed -n 1p /etc/xavier-os-release); elif [ -e /etc/xavier-nvme-release ]; then XREL=$(sed -n 1p /etc/xavier-nvme-release); fi
p xavier_os_release "$XREL"
p mem_total_kb "$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo 2>/dev/null)"
p cmdline "$(rd /proc/cmdline)"
p root_source "$(awk '$2 == "/" { src = $1 } END { print src }' /proc/mounts 2>/dev/null)"
p root_fstype "$(awk '$2 == "/" { t = $3 } END { print t }' /proc/mounts 2>/dev/null)"
p root_free_kb "$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $4 }')"
p root_size_kb "$(df -Pk / 2>/dev/null | awk 'NR == 2 { print $2 }')"
p nvme_block "$([ -b /dev/nvme0n1 ] && echo yes || echo no)"
p nvme_model "$(rd /sys/class/nvme/nvme0/model | sed 's/ *$//')"
p nvme_root_part "$([ -b /dev/nvme0n1p1 ] && echo yes || echo no)"
p serial_tty "$([ -e /dev/ttyTCU0 ] && echo yes || echo no)"
p eth0_mac "$(rd /sys/class/net/eth0/address)"
p sshd_active "$(systemctl is-active sshd 2>/dev/null || systemctl is-active ssh 2>/dev/null)"
p systemd_state "$(systemctl is-system-running 2>/dev/null)"
p ufw_enabled "$(systemctl is-enabled ufw 2>/dev/null)"
p gpu_load_unit "$(systemctl list-unit-files xavier-gpu-load.service 2>/dev/null | awk '/xavier-gpu-load/ { print $2 }')"
p nvpmodel_query "$(sx nvpmodel -q 2>/dev/null)"
p nvpmodel_default "$(sed -n 's/^< *PM_CONFIG *DEFAULT=\([0-9]*\) *>.*/\1/p' /etc/nvpmodel.conf 2>/dev/null)"
p nvbootctrl_bootloader "$(sx nvbootctrl dump-slots-info 2>/dev/null)"
p nvbootctrl_rootfs "$(sx nvbootctrl -t rootfs dump-slots-info 2>/dev/null)"
# UEFI variable RootfsStatusSlotA: 4 attribute bytes + 4 data bytes; data ff000000 = "unbootable" (ADR 0003). Read-only efivarfs read.
rsv=''
for f in /sys/firmware/efi/efivars/RootfsStatusSlotA-*; do
  [ -r "$f" ] && rsv=$(od -An -tx1 -v "$f" 2>/dev/null | tr -d ' \n' | cut -c9-16) && break
done
p rootfs_status_slot_a "$rsv"
p extlinux_default "$(sed -n 's/^[[:space:]]*DEFAULT[[:space:]]*//p' /boot/extlinux/extlinux.conf 2>/dev/null | sed -n 1p)"
p extlinux_timeout "$(sed -n 's/^[[:space:]]*TIMEOUT[[:space:]]*//p' /boot/extlinux/extlinux.conf 2>/dev/null | sed -n 1p)"
p extlinux_labels "$(sed -n 's/^[[:space:]]*LABEL[[:space:]]*//p' /boot/extlinux/extlinux.conf 2>/dev/null | tr '\n' ',')"
rootdev=$(awk '$2 == "/" { src = $1 } END { print src }' /proc/mounts 2>/dev/null)
p root_ext4_features "$(case $rootdev in /dev/*) sx dumpe2fs -h "$rootdev" 2>/dev/null | sed -n 's/^Filesystem features: *//p' ;; esac)"
