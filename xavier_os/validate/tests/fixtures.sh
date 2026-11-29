#!/usr/bin/env bash
# fixtures.sh - builds golden fixture trees (a mock root with /proc, /sys, /etc, /boot, /dev and cmds/) and per-check mutations. SOURCED by run_tests.sh.
# Purpose: give every check of xavier-validate a passing and (where the check can fail off-board) a failing input without hardware.
# Why: the checks read the system through $XAVIER_VALIDATE_ROOT and run commands through xrun, which answers from <root>/cmds/<key>.out (+ .rc).
#   The golden tree models a HEALTHY board per profile with values from the state snapshots (post-ubuntu-exit-20261112, post-e2-20261112,
#   report 14/15/17); a mutation breaks exactly one thing so the check named by the ID must go FAIL (blocker) or WARN (warn).
# API: mk_golden PROFILE DIR      builds DIR and DIR.override.json (baseline override with the sha256 of the fixture boot files)
#      mutate ID PROFILE DIR      breaks DIR for check ID; returns 3 when no mutation exists for that ID/profile combination
# Owner: BaseValidation.

# shellcheck disable=SC2034,SC2016  # SC2034: profile variables (KREL, ROOTDEV, ...) are globals shared by the g_* functions; SC2016: fixture text holds literal $ signs
FX_HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
FX_VALIDATE=$(cd "$FX_HERE/.." && pwd)
unset XAVIER_VALIDATE_ROOT XAVIER_VALIDATE_BASELINE_OVERRIDE
XV_DIR=$FX_VALIDATE
XV_WORK=$(mktemp -d "${TMPDIR:-/tmp}/xv-fx.XXXXXX")
# shellcheck source=../lib.sh
source "$FX_VALIDATE/lib.sh"

D='' P='' BR=''
fx_w() { mkdir -p "$(dirname "$D$1")"; printf '%s\n' "$2" >"$D$1"; }          # fx_w /abs/path CONTENT
fx_wn() { mkdir -p "$(dirname "$D$1")"; printf '%s' "$2" >"$D$1"; }            # no trailing newline
fx_cmd() { # fx_cmd "cmd args" OUTPUT [RC]
  local -a w; local k
  read -ra w <<<"$1"
  k=$(xkey "${w[@]}")
  mkdir -p "$D/cmds"
  printf '%s' "$2" >"$D/cmds/$k.out"
  [[ -z ${3:-} ]] || printf '%s' "$3" >"$D/cmds/$k.rc"
}
fx_ln() { mkdir -p "$(dirname "$D$2")"; ln -sfn "$1" "$D$2"; }                 # fx_ln TARGET /abs/link
fx_edit() { # fx_edit /abs/file FROM TO : replace every FROM by TO (no regex)
  local c; c=$(<"$D$1"); printf '%s\n' "${c//"$2"/"$3"}" >"$D$1"
}
fx_rm() { rm -rf "$D$1"; }
fx_chmod() { chmod "$1" "$D$2"; }

APP=a0000000-0000-4000-8000-000000000001 KEY=a0000000-0000-4000-8000-000000000002 FSU=a0000000-0000-4000-8000-000000000003 KEYFS=a0000000-0000-4000-8000-000000000004

# Synthetic identity of the fixture board: documentation values only (RFC 5737 address, RFC 7042 MAC, a0000000-... UUIDs, a fingerprint of 43 'A'); nothing here belongs to
# a real machine. The fixture trees are written with exactly these values and mk_golden hands them to the checks as the per-board baseline (DIR.override.json).
FX_HOST=xavier-board FX_USER=user FX_MAC=00:00:5e:00:53:01 FX_IP=192.0.2.45 FX_MID=0123456789abcdef0123456789abcdef FX_NVME="EXAMPLE-NVME 500GB" FX_USB_VID=dead FX_USB_PID=beef
FX_FP=$(printf 'A%.0s' {1..43})

# ---- profile facts -------------------------------------------------------------------------------------------------------
_profile_vars() {
  case $P in
    primary)
      KREL=5.10.216-tegra ROOTDEV=nvme0n1p1 ROOTUUID=$APP NCPU=4 DTMODEL=Jetson-AGX ASSIGN=0
      CMDLINE='root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off' ;;
    rescue)
      KREL=5.10.216-tegra ROOTDEV=sda1 ROOTUUID=$KEY NCPU=4 DTMODEL=Jetson-AGX ASSIGN=0
      CMDLINE="root=PARTUUID=$KEY rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off" ;;
    mainline-l1)
      KREL=6.18.63-xavier1 ROOTDEV=nvme0n1p1 ROOTUUID=$APP NCPU=8 DTMODEL='NVIDIA Jetson AGX Xavier Developer Kit' ASSIGN=3
      CMDLINE="root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 modprobe.blacklist=tegra_drm,host1x" ;;
    mainline-l2)
      KREL=6.18.63-xavier1 ROOTDEV=nvme0n1p1 ROOTUUID=$APP NCPU=8 DTMODEL='NVIDIA Jetson AGX Xavier Developer Kit' ASSIGN=3
      CMDLINE="root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 cma=256M" ;;
    mainline-l3)
      KREL=6.18.63-xavier1-gpu ROOTDEV=nvme0n1p1 ROOTUUID=$APP NCPU=8 DTMODEL='NVIDIA Jetson AGX Xavier Developer Kit' ASSIGN=3
      CMDLINE="root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7" ;;
    mainline-l4)
      KREL=7.3.6-xavier1-gpu ROOTDEV=nvme0n1p1 ROOTUUID=$APP NCPU=8 DTMODEL='NVIDIA Jetson AGX Xavier Developer Kit' ASSIGN=0
      CMDLINE="root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware cma=512M modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv,tegra_drm video=HDMI-A-1:e" ;;
    mainline-l5-736)
      KREL=7.3.6-xavier4k-gpu ROOTDEV=nvme0n1p1 ROOTUUID=$APP NCPU=8 DTMODEL='NVIDIA Jetson AGX Xavier Developer Kit' ASSIGN=0
      CMDLINE="root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware cma=512M modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv,tegra_drm video=HDMI-A-1:e" ;;
  esac
  if [[ $P == rescue ]]; then BR=$D/mnt/xavier-nvme-app; BRP=/mnt/xavier-nvme-app; else BR=$D; BRP=; fi
}
_ml() { [[ $P == mainline-* ]]; }
_ml2() { [[ $P == mainline-l2 || $P == mainline-l3 || $P == mainline-l4 || $P == mainline-l5-736 ]]; }
_stock() { [[ $P == primary || $P == rescue ]]; }
fx_bw() { mkdir -p "$(dirname "$BR$1")"; printf '%s\n' "$2" >"$BR$1"; }          # write below the boot root (APP)

# ---- BOOT --------------------------------------------------------------------------------------------------------------------
g_boot() {
  fx_bw /boot/Image STOCKIMAGE; fx_bw /boot/initrd STOCKINITRD
  fx_bw /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1 MLIMAGE; fx_bw /boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb MLDTB
  fx_bw /boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu MLGPUIMAGE; fx_bw /boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb MLGPUDTB
  fx_bw /boot/omarchy/mainline-6.18.63-xavier2-gpu/Image-6.18.63-xavier2-gpu MLGPU2IMAGE; fx_bw /boot/omarchy/mainline-6.18.63-xavier2-gpu/tegra194-p2972-0000.dtb MLGPU2DTB
  fx_bw /boot/omarchy/mainline-6.18.63-xavier3-gpu/Image-6.18.63-xavier3-gpu MLGPU3IMAGE; fx_bw /boot/omarchy/mainline-6.18.63-xavier3-gpu/tegra194-p2972-0000.dtb MLGPU3DTB
  fx_bw /boot/omarchy/mainline-7.3.6-gpu/Image-7.3.6-xavier1-gpu MLGPU736IMAGE; fx_bw /boot/omarchy/mainline-7.3.6-gpu/tegra194-p2972-0000.dtb MLGPU736DTB
  fx_bw /boot/omarchy/mainline-7.3.6-gds64k/Image-7.3.6-xavier4k-gpu MLGPU7364KIMAGE; fx_bw /boot/omarchy/mainline-7.3.6-gds64k/tegra194-p2972-0000.dtb MLGPU7364KDTB
  fx_bw /boot/extlinux/extlinux.conf "TIMEOUT 30
DEFAULT arch-mainline-L4

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND \${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off

# BEGIN xavier-arch-usb (managed by apply_extlinux_label.sh; undo with: apply_extlinux_label.sh remove)
LABEL arch-usb
      MENU LABEL Arch Linux ARM (USB key, stock kernel)
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND \${cbootargs} root=PARTUUID=$KEY rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off
# END xavier-arch-usb

# BEGIN xavier-arch-mainline-L1
LABEL arch-mainline-L1
      MENU LABEL Arch Linux ARM (NVMe, mainline 6.18.63-xavier1, E1)
      LINUX /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1
      FDT /boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 modprobe.blacklist=tegra_drm,host1x
# END xavier-arch-mainline-L1

# BEGIN xavier-arch-mainline-L2
LABEL arch-mainline-L2
      MENU LABEL Arch Linux ARM (NVMe, mainline 6.18.63-xavier1, E2 display)
      LINUX /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1
      FDT /boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 cma=256M
# END xavier-arch-mainline-L2

# BEGIN xavier-arch-mainline-L4
LABEL arch-mainline-L4
      MENU LABEL Arch Linux ARM (NVMe, mainline 7.3.6-xavier1-gpu, E4 display + CUDA)
      LINUX /boot/omarchy/mainline-7.3.6-gpu/Image-7.3.6-xavier1-gpu
      FDT /boot/omarchy/mainline-7.3.6-gpu/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware cma=512M video=HDMI-A-1:e
# END xavier-arch-mainline-L4

# BEGIN xavier-arch-mainline-prev-L4
LABEL arch-mainline-L4-prev
      MENU LABEL Arch Linux ARM (NVMe, mainline 6.18.63-xavier3-gpu, L4-prev rollback)
      LINUX /boot/omarchy/mainline-6.18.63-xavier3-gpu/Image-6.18.63-xavier3-gpu
      FDT /boot/omarchy/mainline-6.18.63-xavier3-gpu/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware cma=512M video=HDMI-A-1:e
# END xavier-arch-mainline-prev-L4

# BEGIN xavier-arch-mainline-L5
LABEL arch-mainline-L5
      MENU LABEL Arch Linux ARM (NVMe, mainline 7.3.6-xavier4k-gpu, L5 test)
      LINUX /boot/omarchy/mainline-7.3.6-gds64k/Image-7.3.6-xavier4k-gpu
      FDT /boot/omarchy/mainline-7.3.6-gds64k/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=$APP rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware cma=512M video=HDMI-A-1:e
# END xavier-arch-mainline-L5"
  local k
  mkdir -p "$D/dev/disk/by-uuid" "$D/dev/disk/by-partuuid" "$D/dev/disk/by-label" "$D/dev/disk/by-partlabel"
  ln -sfn ../../nvme0n1p1 "$D/dev/disk/by-partuuid/$APP"; ln -sfn ../../sda1 "$D/dev/disk/by-partuuid/$KEY"
  ln -sfn ../../sda1 "$D/dev/disk/by-label/ARCH-ROOT"
  if [[ $P == rescue ]]; then
    ln -sfn ../../sda1 "$D/dev/disk/by-uuid/$KEYFS"; fx_w /etc/fstab "UUID=$KEYFS / ext4 rw,noatime 0 1"
    fx_w /etc/xavier-usb-release "XAVIER_USB_ROOTFS=1"
  else
    ln -sfn ../../nvme0n1p1 "$D/dev/disk/by-uuid/$FSU"; fx_w /etc/fstab "# <fs> <dir> <type> <opts> <dump> <pass>
UUID=$FSU / ext4 rw,noatime 0 1"
    fx_w /etc/xavier-nvme-release "XAVIER_NVME_MIGRATED=2026-11-12T09:39:58Z
FS_UUID=$FSU
PARTUUID=$APP"
  fi
  for k in 5.10.216-tegra 6.18.63-xavier1; do fx_w "/usr/lib/modules/$k/modules.dep" "x"; done
  [[ $P != mainline-l3 ]] || fx_w /usr/lib/modules/6.18.63-xavier1-gpu/modules.dep x
  [[ $P != mainline-l4 && $P != mainline-l5-736 ]] || fx_w /usr/lib/modules/6.18.63-xavier3-gpu/modules.dep x
  [[ $P != mainline-l4 && $P != mainline-l5-736 ]] || fx_w /usr/lib/modules/7.3.6-xavier1-gpu/modules.dep x
  [[ $P != mainline-l5-736 ]] || fx_w /usr/lib/modules/7.3.6-xavier4k-gpu/modules.dep x
  local rsrc=/dev/$ROOTDEV
  # mainline without initramfs shows the pseudo source /dev/root; the real device is named by /sys/dev/block/<major:minor> (measured on L4)
  if _ml; then rsrc=/dev/root; fx_ln "../../devices/platform/bus@0/14100000.pcie/pci0004:00/0004:00:00.0/0004:01:00.0/nvme/nvme0/nvme0n1/$ROOTDEV" /sys/dev/block/259:1; fi
  fx_w /proc/self/mountinfo "29 1 259:1 / / rw,noatime shared:1 - ext4 $rsrc rw
35 29 0:30 / /sys/fs/cgroup rw,nosuid,nodev,noexec,relatime shared:5 - cgroup2 cgroup2 rw"
  fx_cmd "dumpe2fs -h /dev/nvme0n1p1" "Filesystem UUID:          $FSU
Filesystem features:      has_journal ext_attr resize_inode dir_index orphan_file filetype needs_recovery extent 64bit flex_bg sparse_super large_file huge_file dir_nlink extra_isize metadata_csum
Filesystem state:         clean
Errors behavior:          Continue"
}

# ---- UEFI --------------------------------------------------------------------------------------------------------------------
g_uefi() {
  fx_cmd "systemctl show -p ActiveState,SubState,Result,ExecMainStatus nv-update-verifier.service" "ActiveState=active
SubState=exited
Result=success
ExecMainStatus=0"
  fx_cmd "systemctl is-enabled nv-update-verifier.service" enabled
  fx_cmd "systemctl show -p NRestarts nv-update-verifier.service" "NRestarts=0"
  fx_w /etc/nv_boot_control.conf "TNSPEC 2888-400-0004-L.0-1-2-jetson-xavier-
TEGRA_BOOT_STORAGE nvme0n1"
  mkdir -p "$D/sys/firmware/efi/efivars"
  if _stock; then
    printf '\007\000\000\000\000\000\000\000' >"$D/sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9"
    fx_cmd "nvbootctrl dump-slots-info" "Capsule update status: 0
Current bootloader slot: A
Active bootloader slot: A
num_slots: 2
slot: 0,             status: normal
slot: 1,             status: normal" 0
  else
    fx_cmd "nvbootctrl dump-slots-info" "Error: open fail errno = 2 reason = No such file or directory
Current version: 0.0.2
Error: read variable BootChainFwCurrent failed!
Error: invalid current bootloader slot: return(-22)" 0   # exit 0 with the error text (measured on L4, 2026-11-12)
  fi
}

# ---- KERN --------------------------------------------------------------------------------------------------------------------
g_kern() {
  local m
  fx_w /proc/sys/kernel/osrelease "$KREL"; fx_w /proc/cmdline "$CMDLINE"
  # the -gpu kernels load out-of-tree modules (nvgpu, nvmap, host1x, tegra-drm): taint bit 12 (O) is expected there, measured 4096 on L4
  if [[ $P == mainline-l3 || $P == mainline-l4 || $P == mainline-l5-736 ]]; then fx_w /proc/sys/kernel/tainted 4096; else fx_w /proc/sys/kernel/tainted 0; fi
  fx_w /proc/sys/kernel/random/boot_id "a0000000-0000-4000-8000-000000000005"
  fx_w /proc/sys/kernel/hostname xavier-board
  fx_w /sys/fs/cgroup/cgroup.controllers "cpuset cpu io memory hugetlb pids rdma misc"
  fx_w /proc/sys/net/core/bpf_jit_enable 1
  fx_w /proc/pressure/cpu "some avg10=0.00 avg60=0.00 avg300=0.00 total=0"; fx_w /proc/pressure/memory "some avg10=0.00"; fx_w /proc/pressure/io "some avg10=0.00"
  fx_w /sys/block/zram0/comp_algorithm "lzo lzo-rle lz4 lz4hc [zstd]"
  fx_w /proc/swaps "Filename Type Size Used Priority
/dev/zram0 partition 15934436 0 100"
  for m in user mnt net pid uts ipc cgroup; do fx_w /proc/self/ns/$m "ns"; done
  fx_w /proc/sys/user/max_user_namespaces 253000
  fx_cmd "dmesg" "[    0.000000] Booting Linux on physical CPU 0x0000000000
[    0.335611] tegra-mc 2c00000.memory-controller: eqosw: write @0x000000007535f000: EMEM address decode error (EMEM decode error)
[    3.823041] Console: switching to colour frame buffer device 240x67
[    8.443089] EXT4-fs (nvme0n1p1): mounted filesystem with ordered data mode. Opts: (null)"
  fx_cmd "dmesg -l err,crit,alert,emerg" "[    0.335611] tegra-mc 2c00000.memory-controller: eqosw: write @0x000000007535f000: EMEM address decode error (EMEM decode error)"
  fx_cmd "systemd-analyze" "Startup finished in 9.063s (kernel) + 11.500s (userspace) = 20.564s
graphical.target reached after 11.4s in userspace."
  mkdir -p "$D/proc/device-tree"
  printf '%s\0' "$DTMODEL" >"$D/proc/device-tree/model"
  printf 'nvidia,p2972-0000\0nvidia,tegra194\0' >"$D/proc/device-tree/compatible"
  fx_cmd "uname -m" aarch64
  if _ml; then
    fx_w /sys/module/module/parameters/sig_enforce Y
    fx_w /sys/kernel/btf/vmlinux x; mkdir -p "$D/sys/fs/bpf"
    fx_w /sys/kernel/security/lockdown "none [integrity] confidentiality"
  fi
}

# ---- IDENT / NET -------------------------------------------------------------------------------------------------------------
g_ident() {
  fx_w /etc/hostname xavier-board
  if [[ $P == rescue ]]; then fx_w /etc/os-release 'NAME="Arch Linux ARM"
ID=archarm
ID_LIKE=arch'
  else fx_w /etc/os-release 'NAME="Omarchy"
ID=omarchy
ID_LIKE=arch
BUILD_ID="4.5.0"'; fi
  fx_w /etc/passwd "root:x:0:0::/root:/bin/bash
user:x:1000:1000::/home/user:/bin/bash"
  fx_w /home/user/.ssh/authorized_keys "ssh-ed25519 AAAA test"
  fx_w /etc/sudoers.d/10-user "user ALL=(ALL:ALL) ALL"
  fx_cmd "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub" "256 SHA256:$FX_FP root@xavier-builder (ED25519)"
  fx_w /etc/machine-id "$FX_MID"
  fx_cmd "systemctl is-active sshd.service" active
  fx_cmd "ss -H -ltn" "LISTEN 0      128          0.0.0.0:22        0.0.0.0:*
LISTEN 0      128             [::]:22           [::]:*"
  fx_cmd "timedatectl show -p NTPSynchronized" "NTPSynchronized=yes"
  fx_cmd "date -u +%s" 1799000000
  fx_w /etc/locale.conf "LANG=en_US.UTF-8"
  fx_cmd "locale -a" "C
C.utf8
en_US.utf8
POSIX"
  fx_ln /usr/share/zoneinfo/UTC /etc/localtime
  # shellcheck disable=SC2016  # '$6$' is literal shadow-hash text
  fx_w /etc/shadow 'root:!*:19000::::::
user:$6$abc$def:19000:0:99999:7:::'
}
g_net() {
  local n=/sys/class/net/eth0
  fx_w $n/operstate up; fx_w $n/carrier 1; fx_w $n/speed 1000; fx_w $n/duplex full
  fx_w $n/address 00:00:5e:00:53:01; fx_w $n/addr_assign_type "$ASSIGN"
  fx_cmd "ip -4 -o addr show dev eth0" "2: eth0    inet 192.0.2.45/24 metric 1024 brd 192.0.2.255 scope global dynamic eth0\\       valid_lft 86000sec preferred_lft 86000sec"
  fx_cmd "ip -4 route show default" "default via 192.0.2.1 dev eth0 proto dhcp src 192.0.2.45 metric 1024"
  fx_cmd "ping -c1 -W2 192.0.2.1" "1 packets transmitted, 1 received"
  fx_w /etc/resolv.conf "nameserver 127.0.0.53
options edns0 trust-ad"
  fx_cmd "getent hosts archlinuxarm.org" "142.132.0.1  archlinuxarm.org"
  fx_cmd "ss -H -ltnup" "tcp   LISTEN 0      4096         0.0.0.0:5355      0.0.0.0:*
tcp   LISTEN 0      4096      127.0.0.54:53        0.0.0.0:*
tcp   LISTEN 0      4096   127.0.0.53%lo:53        0.0.0.0:*
tcp   LISTEN 0      128          0.0.0.0:22        0.0.0.0:*
tcp   LISTEN 0      4096            [::]:5355         [::]:*
tcp   LISTEN 0      128             [::]:22           [::]:*
udp   UNCONN 0      0       192.0.2.45%eth0:68        0.0.0.0:*"
}

# ---- STOR / PWR --------------------------------------------------------------------------------------------------------------
g_stor() {
  fx_w /sys/class/nvme/nvme0/model "$FX_NVME"
  fx_w /sys/bus/pci/devices/0000:01:00.0/current_link_speed "8.0 GT/s PCIe"; fx_w /sys/bus/pci/devices/0000:01:00.0/current_link_width 4
  fx_cmd "nvme smart-log /dev/nvme0" "Smart Log for NVME device:nvme0 namespace-id:ffffffff
critical_warning                    : 0
temperature                         : 36 C (309 K)
available_spare                     : 100%
available_spare_threshold           : 5%
percentage_used                     : 0%
media_errors                        : 0
unsafe_shutdowns                    : 89"
  fx_cmd "smartctl -H /dev/nvme0" "SMART overall-health self-assessment test result: PASSED"
  fx_cmd "df -P -k /" "Filesystem     1024-blocks     Used Available Capacity Mounted on
/dev/nvme0n1p1   480000000 43000000 417000000      10% /"
  fx_wn /mnt/llm-models/Qwen3-8B-Q4_K_M.gguf GGUF
  fx_cmd "systemctl is-enabled fstrim.timer" enabled
  fx_w /sys/bus/usb/devices/2-4/idVendor $FX_USB_VID; fx_w /sys/bus/usb/devices/2-4/idProduct $FX_USB_PID; fx_w /sys/bus/usb/devices/2-4/product "Example USB stick"
  # the rescue key's partition sits below its USB device: capture_baseline.sh walks up from /sys/class/block/sda1 to idVendor/idProduct
  fx_w /sys/devices/platform/xhci/usb2/2-4/idVendor $FX_USB_VID; fx_w /sys/devices/platform/xhci/usb2/2-4/idProduct $FX_USB_PID
  mkdir -p "$D/sys/devices/platform/xhci/usb2/2-4/2-4:1.0/host0/target0:0:0/0:0:0:0/block/sda/sda1"
  fx_ln "../../devices/platform/xhci/usb2/2-4/2-4:1.0/host0/target0:0:0/0:0:0:0/block/sda/sda1" /sys/class/block/sda1
}
g_pwr() {
  local c
  fx_w /sys/devices/system/cpu/online "0-$((NCPU - 1))"
  for ((c = 0; c < NCPU; c++)); do fx_w /sys/devices/system/cpu/cpu$c/cpufreq/scaling_governor schedutil; done
  fx_w /sys/kernel/debug/bpmp/debug/clk/emc/rate 1331200000
  fx_w /sys/class/thermal/thermal_zone0/temp 45000; fx_w /sys/class/thermal/thermal_zone0/type cpu-thermal
  fx_w /sys/class/thermal/thermal_zone1/temp 44500; fx_w /sys/class/thermal/thermal_zone1/type gpu-thermal
  fx_w /sys/class/hwmon/hwmon1/name pwmfan
  if _stock; then
    fx_cmd "nvpmodel -q" "NV Power Mode: MODE_15W_DESKTOP
7"
    fx_w /etc/nvpmodel.conf "< PM_CONFIG DEFAULT=7 >"
    fx_cmd "systemctl is-active nvfancontrol.service" active
    fx_cmd "jetson_clocks --show" "SOC family:tegra194  Machine:Jetson-AGX
GPU MinFreq=318750000 MaxFreq=675750000 CurrentFreq=318750000
EMC MinFreq=204000000 MaxFreq=1331200000 CurrentFreq=1331200000 FreqOverride=0"
  else
    fx_cmd "systemctl is-active xavier-emc-pin.service" active
    fx_w /sys/class/thermal/cooling_device0/type pwm-fan
    fx_cmd "systemctl is-active nvfancontrol.service" inactive
    fx_w /etc/xavier/emc-pin.conf "EMC_PIN_MHZ=1331"
    fx_w /sys/kernel/debug/emc/min_rate 1331200000; fx_w /sys/kernel/debug/emc/max_rate 1331200000
  fi
}

# ---- GPU (stock) / DISP, AUD, USB ------------------------------------------------------------------------------------------------
g_gpu() {
  if _stock; then
    fx_w /proc/modules "nvgpu 2000000 0 - Live 0x0000000000000000
nvmap 100000 1 nvgpu, Live 0x0000000000000000"
    local n; for n in nvmap nvhost-gpu nvhost-ctrl-gpu nvhost-as-gpu nvgpu/igpu0/ctrl nvgpu/igpu0/power; do fx_w /dev/$n x; done
    fx_cmd "cuda_sanity" "DEVICE name=Xavier sm=7.2 driver=12020 runtime=12020 sms=8
VECADD PASS n=1048576
SGEMM PASS max_abs_diff=0.0001"
    fx_wn /usr/local/cuda-12.2/targets/aarch64-linux/lib/libcublas.so.12.2.5.6 ELF
    fx_ln libcublas.so.12.2.5.6 /usr/local/cuda-12.2/targets/aarch64-linux/lib/libcublas.so.12
    fx_cmd "cuobjdump --list-elf /usr/local/cuda-12.2/targets/aarch64-linux/lib/libcublas.so.12" "ELF file    1: libcublas.1.sm_72.cubin
ELF file    2: libcublas.2.sm_72.cubin"
    fx_cmd "/usr/local/cuda-12.2/bin/nvcc --version" "Cuda compilation tools, release 12.2, V12.2.140"
    fx_cmd "llama_bench_run" "| model                          |       size |     params | backend    | ngl | fa |          test |                  t/s |
| qwen3 8B Q4_K_M                |   4.68 GiB |     8.19 B | CUDA       |  99 |  1 |         pp512 |        151.37 ± 0.09 |
| qwen3 8B Q4_K_M                |   4.68 GiB |     8.19 B | CUDA       |  99 |  1 |         tg128 |          9.07 ± 0.01 |"
  fi
}
g_disp() {
  local c=/sys/class/drm/card1
  _ml2 || return 0
  fx_w /proc/modules "tegra_drm 339968 3 - Live 0x0
host1x 188416 1 tegra_drm, Live 0x0
zram 36864 1 - Live 0x0
snd_hda_tegra 16384 0 - Live 0x0
tegra_xudc 45056 0 - Live 0x0
ina3221 16384 0 - Live 0x0"
  fx_w /dev/dri/by-path/platform-13e00000.host1x-card x; fx_w /dev/dri/by-path/platform-13e00000.host1x-render x
  fx_w /dev/dri/card1 x; fx_w /dev/dri/renderD128 x
  fx_w $c-HDMI-A-1/status connected; fx_w $c-HDMI-A-1/modes "3840x2160
4096x2160"
  { printf '\000\377\377\377\377\377\377\000'; head -c 248 /dev/zero; } >"$D$c-HDMI-A-1/edid"
  fx_w $c-DP-1/status disconnected
  fx_cmd "modetest -M tegra -c" "Connectors:
id	encoder	status		name		size (mm)	modes	encoders
47	46	connected	HDMI-A-1       	1210x680	26	46
  modes:
	index name refresh (Hz) hdisp hss hse htot vdisp vss vse vtot
  #0 3840x2160 60.00 3840 4016 4104 4400 2160 2168 2178 2250 533250 flags: phsync, pvsync; type: preferred, driver"
  fx_w /dev/fb0 x; fx_w /sys/class/graphics/fb0/name tegradrmfb
}
g_aud() {
  fx_w /proc/asound/cards " 0 [HDA            ]: tegra-hda - NVIDIA Jetson AGX Xavier HDA
 1 [APE            ]: tegra-ape - NVIDIA Jetson AGX Xavier APE"
  fx_w '/proc/asound/card0/eld#5.0' "monitor_present		1
eld_valid		1
monitor_name		Example TV"
  fx_cmd "aplay -l" "**** List of PLAYBACK Hardware Devices ****
card 0: HDA [NVIDIA Jetson AGX Xavier HDA], device 3: HDMI 0 [HDMI 0]"
}
g_usb() {
  fx_w /sys/bus/usb/devices/usb1/idVendor 1d6b; fx_w /sys/bus/usb/devices/usb1/product "xHCI Host Controller"; fx_w /sys/bus/usb/devices/usb1/speed 480
  fx_w /sys/bus/usb/devices/usb2/idVendor 1d6b; fx_w /sys/bus/usb/devices/usb2/product "xHCI Host Controller"; fx_w /sys/bus/usb/devices/usb2/speed 10000
  fx_w /proc/bus/input/devices "I: Bus=0003 Vendor=046d Product=c31c
H: Handlers=sysrq kbd leds event0
I: Bus=0003 Vendor=046d Product=c077
H: Handlers=mouse0 event1"
  fx_w /sys/class/udc/3550000.xudc x
}

# ---- SVC / PKG / SEC / OMA -----------------------------------------------------------------------------------------------------
g_svc() {
  local u a
  if _ml; then
    fx_cmd "systemctl --failed --no-legend --plain" "nvpmodel.service loaded failed failed NVIDIA nvpmodel (apply the default power mode)"
    fx_cmd "systemctl is-system-running" degraded
  else
    fx_cmd "systemctl --failed --no-legend --plain" ""
    fx_cmd "systemctl is-system-running" running
  fi
  fx_cmd "journalctl -b -p err --no-pager -q" "Nov 12 10:00:00 xavier-board kernel: tegra-mc 2c00000.memory-controller: eqosw: write @0x000000007535f000: EMEM address decode error (EMEM decode error)"
  fx_cmd "journalctl -b -p warning --no-pager -q" "Nov 12 10:00:00 xavier-board kernel: tegra-mc 2c00000.memory-controller: eqosw: write @0x000000007535f000: EMEM address decode error (EMEM decode error)
Nov 12 10:00:00 xavier-board kernel: mmc0: running CQE recovery
Nov 12 10:00:03 xavier-board zram_generator::setup[260]: Warning: algorithm \"zstd\" not recognised; consult /sys/block/zram0/comp_algorithm for a list of available ones
Nov 12 10:00:04 xavier-board kernel: faux_driver regulatory: Direct firmware load for regulatory.db failed with error -2"
  for u in $(bl services.base) $(bl services.extra || true); do
    local IFS='|'
    for a in $u; do IFS=$' \t\n'; fx_cmd "systemctl is-active $a" active; IFS='|'; done
    IFS=$' \t\n'
  done
  fx_cmd "coredumpctl list --no-pager" "No coredumps found." 1
}
g_dkr() {
  [[ $P == mainline-l4 || $P == mainline-l5-736 ]] || return 0
  fx_cmd "systemctl is-active docker.service" active
  fx_w /etc/docker/daemon.json '{"log-driver":"json-file","log-opts":{"max-size":"10m","max-file":"3"}}'
  fx_cmd "docker info --format {{.ServerVersion}}|{{.CgroupDriver}}|{{.LoggingDriver}}" "27.3.1|systemd|json-file"
  fx_cmd "systemctl is-active xavier-docker-cdi.service" active
  fx_w /run/xavier-docker-cdi/xavier.json '{"cdiVersion":"0.6.0","kind":"nvidia.com/gpu","devices":[{"name":"0"},{"name":"all"}]}'
  fx_cmd "docker info --format {{range .DiscoveredDevices}}{{.Source}}:{{.ID}};{{end}}" "cdi:nvidia.com/gpu=0;cdi:nvidia.com/gpu=all;"
}
g_pkg() {
  local p inst=() list
  list="base 1-2
pacman 7.0.0-1
systemd 262.1-1
linux-firmware 20261101-1
l4t-core 35.6.5-1
l4t-cuda 35.6.5-1
l4t-r36-core 36.5.2-1
xavier-userland-select 1.2.0-1
cuda-toolkit-12-6 12.6.3-2
cuda-host-headers-2-35 2.35-1
gcc12 12.3.0-1
omarchy-jetson-platform 0.1.0-2
omarchy-desktop 0.1.0-1
hyprland 0.57.0-1
uwsm 0.26.0-1
sddm 0.21.0-1
quickshell 0.3.2-1
wayvnc 0.9.1-1"
  fx_cmd "pacman -Q" "$list"
  for p in $(bl packages.ours); do printf '%s\n' "$list" | awk -v p="$p" '$1==p{f=1} END{exit !f}' && inst+=("$p"); done
  fx_cmd "pacman -Qkk ${inst[*]}" "l4t-core: 1200 total files, 0 altered files
omarchy-desktop: 900 total files, 1 altered files
warning: omarchy-desktop: /etc/docker/daemon.json (Modification time mismatch)"
  fx_cmd "pacman -Dk" ""
  mkdir -p "$D/lock"; printf 'name\tversion\trepo\nbase\t1-2\tcore\n' >"$D/lock/packages-base.lock"
  printf '%s\n' "$list" | awk 'NR>1{printf "%s\t%s\txavier-os\n", $1, $2}' >>"$D/lock/packages-base.lock"
  fx_w /etc/pacman.conf "[options]
HoldPkg     = pacman glibc
SigLevel    = Required DatabaseOptional
[core]
Include = /etc/pacman.d/mirrorlist
[extra]
Include = /etc/pacman.d/mirrorlist
[alarm]
Include = /etc/pacman.d/mirrorlist
[aur]
Include = /etc/pacman.d/mirrorlist
[xavier-os]
SigLevel = Optional TrustAll
Server = file:///var/lib/xavier-repo
[omarchy]
Server = https://pkgs.omarchy.org/stable/\$arch"
  fx_cmd "pacman-key --list-keys" "pub   rsa4096 2012-01-01 [SC]
      69DD9E5C0F5E0A5F
uid           [  full  ] Arch Linux ARM Build System"
  fx_cmd "pacman -Qu" "linux-firmware 20261101-1 -> 20261110-1"
}
g_sec() {
  fx_w /proc/sys/kernel/kptr_restrict 2; fx_w /proc/sys/kernel/dmesg_restrict 1; fx_w /proc/sys/kernel/unprivileged_bpf_disabled 2
  fx_w /proc/sys/kernel/yama/ptrace_scope 1; fx_w /proc/sys/kernel/sysrq 176; fx_w /proc/sys/kernel/perf_event_paranoid 2
  fx_w /proc/sys/fs/protected_symlinks 1; fx_w /proc/sys/fs/protected_hardlinks 1
  fx_w /etc/sysctl.d/90-xavier-hardening.conf "kernel.kptr_restrict=2"
  fx_cmd "sshd -T" "port 22
permitrootlogin no
passwordauthentication no"
  fx_cmd "ufw status" "Status: active

To                         Action      From
22/tcp                     ALLOW IN    Anywhere                   # xavier-ssh
53317/udp                  ALLOW IN    Anywhere
53317/tcp                  ALLOW IN    Anywhere
22/tcp (v6)                ALLOW IN    Anywhere (v6)              # xavier-ssh"
  fx_cmd "id -nG user" "user wheel video"
  fx_w /usr/bin/arch-audit x
  fx_wn /dev/null ""; fx_chmod 666 /dev/null; fx_wn /dev/dri/renderD128 ""; fx_chmod 666 /dev/dri/renderD128
  fx_wn /dev/nvmap ""; fx_chmod 660 /dev/nvmap
}
g_oma() {
  local u f
  fx_w /etc/omarchy-edition desktop
  fx_cmd "omarchy-version" "0.1.0-4"
  for u in $(bl omarchy.units_enabled); do fx_cmd "systemctl is-enabled $u" enabled; done
  fx_w /usr/bin/omarchy-remote-vnc "#!/bin/sh"; chmod +x "$D/usr/bin/omarchy-remote-vnc"
  fx_w /usr/lib/systemd/user/omarchy-remote-vnc.service "[Unit]"
  fx_cmd "_runas_user env HYPRLAND_INSTANCE_SIGNATURE=xavier-validate Hyprland --verify-config" "DEBUG ]: [Config::initConfigManager] [cfg] Regular config at /home/user/.config/hypr/hyprland.lua
ERR ]: [IPC::Socket2::CUnixImpl::CUnixImpl] [Socket2::UnixImpl] Couldn't bind the Hyprland Socket 2. (3) IPC will not work." 139
  fx_cmd "_runas_user systemctl --user --failed --no-legend --plain" ""
  mkdir -p "$D/run/user/1000"
  local t=/home/user/.local/state/omarchy/toggles
  fx_w $t/hypr/no-animations.lua "hl.config({ animations = { enabled = false } })"; fx_w $t/hypr/window-opaque.lua "o.window({ tag = \"transparent-window\" }, { opacity = \"1 1\" })"
  fx_w $t/screensaver-off ""
  fx_w /home/user/.config/hypr/monitors.lua '-- hl.monitor({ output = "DP-2", mode = "preferred", position = "auto", scale = 1, transform = 1 })
-- BEGIN xavier-omarchy monitor (install_omarchy_desktop.sh --monitor-mode; report 18)
hl.monitor({ output = "", mode = "1920x1080@60", position = "auto", scale = 1 })
-- END xavier-omarchy monitor'
  fx_w /etc/xdg/uwsm/env.d/50-xavier-jetson 'case "$(uname -r)" in
  *xavier*) export MESA_LOADER_DRIVER_OVERRIDE=kms_swrast ;;
esac'
  fx_w /etc/sddm.conf.d/20-xavier-greeter.conf '[General]
GreeterEnvironment=LIBGL_ALWAYS_SOFTWARE=1

[Wayland]
CompositorCommand=env -u LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE=kms_swrast start-hyprland -- --config /usr/share/sddm/hyprland.lua'
  fx_w /etc/sddm.conf.d/20-xavier-autologin.conf '[Autologin]
User=user
Session=omarchy'
  fx_w /etc/systemd/system/sddm.service.d/10-xavier-mainline.conf '[Unit]
ConditionKernelVersion=*xavier*'
  fx_w /etc/systemd/system-preset/00-xavier-omarchy.preset "disable NetworkManager.service
disable linux-modules-cleanup.service"
  fx_w /usr/share/omarchy/default/hypr/jetson-session.lua 'if platform() == "aarch64-jetson" then
  hl.on("hyprland.start", function()
    hl.env("LIBGL_ALWAYS_SOFTWARE", "1")
  end)
end'
  fx_cmd "/usr/share/omarchy/bin/omarchy-hw-platform" "aarch64-jetson"
  fx_cmd "pacman -Qi quickshell" "Name            : quickshell
Version         : 0.3.2.r7.g2b4501a-1
Packager        : Omarchy <pkgs@example.org>"
  fx_cmd "systemctl is-enabled linux-modules-cleanup.service" masked 1
  if _ml2; then fx_cmd "systemctl is-active sddm.service" active; fx_cmd "pgrep -x Hyprland" 1234
  else fx_cmd "systemctl is-active sddm.service" inactive 3; fx_cmd "pgrep -x Hyprland" "" 1; fi
  # the Omarchy lock: the whole installed set, then the sha256 of the config files the install placed
  {
    echo "# fixture omarchy lock"
    awk '{printf "%s %s extra\n", $1, $2}' "$D/cmds/$(xkey pacman -Q).out"
    echo "# sha256 of the config files the install scripts placed"
    for f in /etc/pacman.conf /etc/sddm.conf.d/20-xavier-greeter.conf /etc/systemd/system-preset/00-xavier-omarchy.preset /etc/systemd/system/sddm.service.d/10-xavier-mainline.conf /etc/xdg/uwsm/env.d/50-xavier-jetson; do
      printf '%s  %s\n' "$(sha_of "$D$f")" "$f"
    done
  } >"$D/lock/omarchy-desktop-pkglist.txt"
}

mk_golden() { # mk_golden PROFILE DIR
  P=$1 D=$2
  rm -rf "$D" "$D.override.json"; mkdir -p "$D"
  PROFILE=$P; export PROFILE
  _profile_vars
  g_boot; g_uefi; g_kern; g_ident; g_net; g_stor; g_pwr; g_gpu; g_disp; g_aud; g_usb; g_svc; g_dkr; g_pkg; g_sec; g_oma
  # modules list for non-display profiles (display profiles got theirs in g_disp)
  if ! _stock && ! _ml2; then fx_w /proc/modules "zram 36864 1 - Live 0x0
ina3221 16384 0 - Live 0x0
tegra_xudc 45056 0 - Live 0x0"; fi
  if _ml; then
    local m mods
    mods=$(awk '{print $1}' "$D/proc/modules" | head -3)
    for m in $mods; do fx_cmd "modinfo -F signer $m" "Xavier mainline module signing"; done
  fi
  # the fixture boot files are tiny and the fixture board is synthetic: the override is the PER-BOARD baseline of this tree (the production one is written by
  # capture_baseline.sh from a real board, lives in ~/.config/xavier-os/baselines and is never read in fixture mode)
  {
    echo '{'
    echo "  \"identity.hostname\": \"$FX_HOST\","
    echo "  \"identity.user\": \"$FX_USER\","
    echo "  \"identity.hostkey_fp\": \"SHA256:$FX_FP\","
    echo "  \"identity.machine_id\": \"$FX_MID\","
    echo "  \"boot.app_partuuid\": \"$APP\","
    echo "  \"boot.key_partuuid\": \"$KEY\","
    echo "  \"boot.fs_uuid\": \"$FSU\","
    echo "  \"net.mac\": \"$FX_MAC\","
    echo "  \"net.ip\": \"$FX_IP\","
    echo "  \"nvme.model_contains\": \"EXAMPLE\","
    echo "  \"nvme.unsafe_shutdowns_seen\": 89,"
    echo "  \"usb.key_id\": \"$FX_USB_VID:$FX_USB_PID\","
    echo "  \"audio.monitor_contains\": \"Example\","
    echo "  \"display.first_mode\": \"3840x2160\","
    echo "  \"bench.pp512\": 151.22,"
    echo "  \"bench.tg128\": 9.07,"
    echo "  \"boot.stock_image_sha256\": \"$(sha_of "$BR/boot/Image")\","
    echo "  \"boot.stock_initrd_sha256\": \"$(sha_of "$BR/boot/initrd")\","
    echo "  \"boot.mainline_image_sha256\": \"$(sha_of "$BR/boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1")\","
    echo "  \"boot.mainline_dtb_sha256\": \"$(sha_of "$BR/boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb")\""
    echo '}'
  } >"$D.override.json"
}

# ---- mutations ---------------------------------------------------------------------------------------------------------------------
# mutate ID PROFILE DIR: break one thing. Returns 3 when the ID has no mutation for that profile.
mutate() {
  local id=$1 d
  P=$2 D=$3
  PROFILE=$P; export PROFILE
  _profile_vars
  case $id in
    BOOT-01) fx_rm /boot/initrd; [[ $P == rescue ]] && { fx_rm /mnt/xavier-nvme-app/boot/initrd; } ;;
    BOOT-02) fx_edit "$BRP/boot/extlinux/extlinux.conf" "DEFAULT arch-mainline-L4" "DEFAULT arch-usb" ;;
    BOOT-03) fx_edit "$BRP/boot/extlinux/extlinux.conf" "LABEL arch-usb" "LABEL arch-rescue-renamed" ;;
    BOOT-04) printf 'tampered\n' >"$BR/boot/Image" ;;
    BOOT-05) printf 'tampered\n' >"$BR/boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb" ;;
    BOOT-06) fx_edit "$BRP/boot/extlinux/extlinux.conf" "net.ifnames=0 efi=noruntime loglevel=7 cma=256M" "net.ifnames=0 loglevel=7 cma=256M" ;;
    BOOT-07) fx_edit "$BRP/boot/extlinux/extlinux.conf" "root=PARTUUID=$KEY" "root=PARTUUID=$APP" ;;
    BOOT-08) fx_w /proc/self/mountinfo "29 1 259:1 / / rw,noatime shared:1 - ext4 /dev/mmcblk0p1 rw" ;;
    BOOT-09) fx_cmd "dumpe2fs -h /dev/nvme0n1p1" "Filesystem features:      has_journal ext_attr metadata_csum_seed extent
Filesystem state:         clean" ;;
    BOOT-10) [[ $P != rescue ]] || return 3; fx_w /etc/fstab "UUID=a0000000-0000-4000-8000-0000000000ff / ext4 rw 0 1" ;;
    BOOT-11) fx_edit "$BRP/boot/extlinux/extlinux.conf" "root=/dev/nvme0n1p1" "root=LABEL=ubuntu" ;;
    BOOT-12) rm -f "$D/dev/disk/by-partuuid/$KEY" ;;
    BOOT-13) fx_w /etc/debian_version 11 ;;
    BOOT-14) fx_edit "$BRP/boot/extlinux/extlinux.conf" "TIMEOUT 30" "TIMEOUT 5" ;;
    BOOT-15) fx_rm /usr/lib/modules/6.18.63-xavier1/modules.dep ;;
    UEFI-01) fx_cmd "systemctl show -p ActiveState,SubState,Result,ExecMainStatus nv-update-verifier.service" "ActiveState=failed
Result=exit-code
ExecMainStatus=1" ;;
    UEFI-02) _stock || return 3; printf '\007\000\000\000\377\000\000\000' >"$D/sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9" ;;
    UEFI-03) _stock || return 3; fx_cmd "nvbootctrl dump-slots-info" "Current bootloader slot: A
slot: 0,             status: unbootable" 0 ;;
    UEFI-04) _ml || return 3; fx_edit /proc/cmdline " efi=noruntime" "" ;;
    UEFI-05) fx_cmd "systemctl is-enabled nv-update-verifier.service" disabled 1 ;;
    UEFI-06) fx_cmd "systemctl show -p NRestarts nv-update-verifier.service" "NRestarts=3" ;;
    KERN-01) fx_w /proc/sys/kernel/osrelease "5.15.0-generic" ;;
    KERN-02) fx_w /proc/sys/kernel/tainted 4224 ;;   # 4096 (O) is allowed on L3/L4; 128 (D: the kernel died, an oops) never
    KERN-03) fx_cmd "dmesg" "[   10.0] Call trace:
[   10.1] Unable to handle kernel NULL pointer dereference" ;;
    KERN-04) fx_edit /proc/cmdline "net.ifnames=0" "net.ifnames=1" ;;
    KERN-05) _ml || return 3; fx_w /sys/module/module/parameters/sig_enforce N ;;
    KERN-06) fx_rm /sys/fs/cgroup/cgroup.controllers ;;
    KERN-07) fx_rm /proc/sys/net/core/bpf_jit_enable ;;
    KERN-08) fx_rm /proc/pressure/memory ;;
    KERN-09) fx_w /sys/block/zram0/comp_algorithm "lzo lzo-rle [lz4]" ;;
    KERN-10) fx_w /proc/sys/user/max_user_namespaces 0 ;;
    KERN-11) _ml || return 3; fx_w /sys/kernel/security/lockdown "[none] integrity confidentiality" ;;
    KERN-12) fx_cmd "systemd-analyze" "Startup finished in 1min 30.5s (kernel) + 1min 2.0s (userspace) = 2min 32.5s" ;;
    KERN-13) printf 'Raspberry Pi 5\0' >"$D/proc/device-tree/model" ;;
    IDENT-01) fx_w /etc/hostname ubuntu ;;
    IDENT-02) fx_w /etc/os-release "ID=ubuntu" ;;
    IDENT-03) fx_rm /home/user/.ssh/authorized_keys ;;
    IDENT-04) fx_cmd "ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub" "256 SHA256:$(printf '0%.0s' {1..43}) root@ubuntu (ED25519)" ;;
    IDENT-05) fx_w /etc/machine-id "" ;;
    IDENT-06) fx_cmd "systemctl is-active sshd.service" inactive 3 ;;
    IDENT-07) fx_cmd "timedatectl show -p NTPSynchronized" "NTPSynchronized=no" ;;
    IDENT-08) fx_w /etc/locale.conf "LANG=de_DE.UTF-8" ;;
    IDENT-09) fx_w /etc/passwd "root:x:0:0::/root:/bin/bash
alarm:x:1001:1001::/var/lib/alarm:/bin/bash
user:x:1000:1000::/home/user:/bin/bash" ;;
    NET-01) fx_w /sys/class/net/eth0/operstate down ;;
    NET-02) fx_w /sys/class/net/eth0/speed 100 ;;
    NET-03) fx_w /sys/class/net/eth0/address 00:00:5e:00:53:99 ;;
    NET-04) fx_cmd "ip -4 -o addr show dev eth0" "2: eth0    inet 192.0.2.74/24 brd 192.0.2.255 scope global dynamic eth0" ;;
    NET-05) fx_cmd "ping -c1 -W2 192.0.2.1" "0 received" 1 ;;
    NET-06) fx_w /etc/resolv.conf "# empty" ;;
    NET-07) fx_cmd "ip -4 route show default" "default via 192.0.2.99 dev l4tbr0" ;;
    NET-08) fx_cmd "ss -H -ltnup" "tcp   LISTEN 0      128          0.0.0.0:22        0.0.0.0:*
tcp   LISTEN 0      128          0.0.0.0:4444      0.0.0.0:*" ;;
    STOR-01) fx_w /sys/bus/pci/devices/0000:01:00.0/current_link_speed "5.0 GT/s PCIe" ;;
    STOR-02) fx_cmd "nvme smart-log /dev/nvme0" "critical_warning                    : 4
temperature                         : 36 C (309 K)
available_spare                     : 100%
available_spare_threshold           : 5%
percentage_used                     : 0%
media_errors                        : 0" ;;
    STOR-03) fx_cmd "smartctl -H /dev/nvme0" "SMART overall-health self-assessment test result: FAILED!" ;;
    STOR-04) fx_cmd "dumpe2fs -h /dev/nvme0n1p1" "Filesystem features:      has_journal extent
Filesystem state:         not clean
FS Error count:           3" ;;
    STOR-05) fx_cmd "df -P -k /" "Filesystem     1024-blocks     Used Available Capacity Mounted on
/dev/nvme0n1p1   480000000 479000000   1000000      99% /" ;;
    STOR-06) fx_rm /mnt/llm-models; [[ $P != rescue ]] || return 3 ;;
    STOR-07) fx_cmd "systemctl is-enabled fstrim.timer" disabled 1 ;;
    STOR-08) fx_w /proc/self/mountinfo "29 1 259:1 / / ro,noatime shared:1 - ext4 /dev/$ROOTDEV rw" ;;
    STOR-09) rm -rf "$D/sys/bus/usb/devices/2-4" ;;
    STOR-10) fx_cmd "dmesg" "[   99.0] EXT4-fs error (device nvme0n1p1): ext4_find_entry:1455: inode #2: comm ls: reading directory lblock 0" ;;
    PWR-01) _stock || return 3; fx_cmd "nvpmodel -q" "NV Power Mode: MAXN
0" ;;
    PWR-02) fx_w /sys/kernel/debug/bpmp/debug/clk/emc/rate 204000000 ;;
    PWR-03) _ml || return 3; fx_w /sys/kernel/debug/emc/min_rate 204000000 ;;
    PWR-04) fx_w /sys/class/thermal/thermal_zone0/temp 82000 ;;
    PWR-05) fx_w /sys/class/hwmon/hwmon1/name tmp451 ;;
    PWR-06) fx_w /sys/devices/system/cpu/cpu1/cpufreq/scaling_governor performance ;;
    PWR-07) fx_cmd "dmesg" "[   50.0] soctherm: throttling: critical temperature reached, cpu throttled" ;;
    PWR-08) _stock || return 3; fx_cmd "jetson_clocks --show" "GPU MinFreq=318750000 MaxFreq=1377000000 CurrentFreq=318750000" ;;
    GPU-01) _stock || return 3; fx_w /proc/modules "nvmap 100000 1 - Live 0x0" ;;
    GPU-02) _stock || return 3; fx_rm /dev/nvgpu/igpu0/ctrl ;;
    GPU-03) _stock || return 3; fx_cmd "cuda_sanity" "DEVICE name=Xavier sm=7.2 driver=11040 runtime=12020 sms=8
VECADD PASS n=1048576
SGEMM PASS max_abs_diff=0.0001" ;;
    GPU-04) _stock || return 3; fx_cmd "cuda_sanity" "DEVICE name=Xavier sm=7.2 driver=12020 runtime=12020 sms=8
VECADD FAIL err=0 mismatches=17
SGEMM PASS max_abs_diff=0.0001" ;;
    GPU-05) _stock || return 3; fx_cmd "cuobjdump --list-elf /usr/local/cuda-12.2/targets/aarch64-linux/lib/libcublas.so.12" "ELF file    1: libcublas.1.sm_80.cubin" ;;
    GPU-07) _stock || return 3; fx_cmd "dmesg" "[   77.0] nvgpu: 17000000.gv11b gk20a_fifo_error: mmu fault on engine 0" ;;
    GPU-08) _stock || return 3; fx_cmd "/usr/local/cuda-12.2/bin/nvcc --version" "Cuda compilation tools, release 12.4, V12.4.131" ;;
    DISP-01) _ml2 || return 3; fx_w /proc/modules "zram 36864 1 - Live 0x0" ;;
    DISP-02) _ml2 || return 3; rm -f "$D/dev/dri/by-path/platform-13e00000.host1x-render" ;;
    DISP-03) _ml2 || return 3; fx_w /sys/class/drm/card1-HDMI-A-1/status disconnected ;;
    DISP-04) _ml2 || return 3; fx_w /sys/class/drm/card1-HDMI-A-1/modes "" ;;
    DISP-05) _ml2 || return 3; fx_cmd "modetest -M tegra -c" "Connectors:
47	46	disconnected	HDMI-A-1" ;;
    DISP-06) _ml2 || return 3; printf 'garbage' >"$D/sys/class/drm/card1-HDMI-A-1/edid" ;;
    DISP-07) _ml2 || return 3; fx_w /sys/class/graphics/fb0/name efifb ;;
    DISP-08) _ml2 || return 3; fx_cmd "dmesg" "[    3.823041] Console: switching to colour frame buffer device 240x67
[    9.0] arm-smmu 12000000.iommu: Unhandled context fault: fsr=0x402" ;;
    AUD-01) fx_w /proc/asound/cards " 1 [APE            ]: tegra-ape - NVIDIA Jetson AGX Xavier APE" ;;
    AUD-02) _ml2 || return 3; fx_w '/proc/asound/card0/eld#5.0' "monitor_present		1
eld_valid		0" ;;
    AUD-03) fx_cmd "aplay -l" "aplay: device_list:274: no soundcards found..." ;;
    USB-01) fx_rm /sys/bus/usb/devices/usb2 ;;
    USB-02) fx_w /proc/bus/input/devices "I: Bus=0019 Vendor=0000 Product=0001
H: Handlers=kbd event0" ;;
    USB-03) fx_rm /sys/class/udc/3550000.xudc ;;
    USB-04) fx_cmd "dmesg" "[   40.0] usb 2-4: device descriptor read/64, error -71
[   41.0] usb usb2-port4: unable to enumerate USB device" ;;
    SVC-01) fx_cmd "systemctl --failed --no-legend --plain" "sshd.service loaded failed failed OpenSSH Daemon" ;;
    SVC-02) fx_cmd "systemctl is-system-running" starting ;;
    SVC-03) fx_cmd "dmesg -l err,crit,alert,emerg" "[    0.3] tegra-mc 2c00000.memory-controller: eqosw: write @0x000000007535f000: EMEM address decode error (EMEM decode error)
[    0.4] tegra-mc 2c00000.memory-controller: eqosw: write @0x000000007535f000: EMEM address decode error (EMEM decode error)
[    9.9] something new: exploded" ;;
    SVC-04) fx_cmd "journalctl -b -p err --no-pager -q" "Nov 12 10:00:00 xavier-board foo[1]: a brand new error nobody has seen" ;;
    SVC-05) fx_cmd "journalctl -b -p warning --no-pager -q" "Nov 12 10:00:00 xavier-board bar[1]: an unknown warning" ;;
    SVC-06) fx_cmd "systemctl is-active systemd-timesyncd.service" inactive 3 ;;
    SVC-07) fx_cmd "coredumpctl list --no-pager" "TIME                           PID  UID  GID SIG     COREFILE EXE             SIZE
Wed 2026-11-12 10:00:00 CET   1234 1000 1000 SIGSEGV present  /usr/bin/foo    1.1M" 0 ;;
    DKR-01) [[ $P == mainline-l4 || $P == mainline-l5-736 ]] || return 3; fx_cmd "systemctl is-active docker.service" inactive 3 ;;
    DKR-02) [[ $P == mainline-l4 || $P == mainline-l5-736 ]] || return 3; fx_rm /run/xavier-docker-cdi/xavier.json ;;
    PKG-01) fx_cmd "pacman -Qkk $(_pkg_inst)" "l4t-core: 1200 total files, 3 altered files
warning: l4t-core: /usr/lib/aarch64-linux-gnu/tegra/libnvrm_gpu.so (Size mismatch)" ;;
    PKG-02) fx_cmd "pacman -Dk" "error: missing dependency" 1 ;;
    PKG-03) printf 'extra-pkg\t9.9\n' >>"$D/lock/packages-base.lock" ;;
    PKG-04) fx_edit /etc/pacman.conf "SigLevel    = Required DatabaseOptional" "SigLevel    = Never" ;;
    PKG-05) fx_edit /etc/pacman.conf "HoldPkg     = pacman glibc" "HoldPkg     = pacman glibc
IgnorePkg   = linux-aarch64 systemd" ;;
    PKG-06) fx_cmd "pacman -Qu" "$(for ((d = 0; d < 450; d++)); do echo "pkg$d 1 -> 2"; done)" ;;
    PKG-07) mkdir -p "$D/var/lib/pacman"; : >"$D/var/lib/pacman/db.lck" ;;
    PKG-08) fx_cmd "pacman -Q" "$(cat "$D/cmds/$(xkey pacman -Q).out")
nvidia-l4t-bootloader 35.6.5-1" ;;
    SEC-01) fx_w /proc/sys/kernel/kptr_restrict 0 ;;
    SEC-02) fx_w /proc/sys/kernel/dmesg_restrict 0 ;;
    SEC-03) fx_w /proc/sys/kernel/unprivileged_bpf_disabled 0 ;;
    SEC-04) fx_w /proc/sys/user/max_user_namespaces 0 ;;
    SEC-05) fx_cmd "sshd -T" "permitrootlogin yes
passwordauthentication yes" ;;
    SEC-06) fx_cmd "ufw status" "Status: inactive"; fx_cmd "nft list ruleset" "" ;;
    SEC-07) fx_wn /dev/nvmap ""; fx_chmod 666 /dev/nvmap ;;
    SEC-08) fx_cmd "id -nG user" "user wheel docker" ;;
    SEC-09) fx_rm /usr/bin/arch-audit ;;
    SEC-10) fx_w /proc/sys/kernel/sysrq 1 ;;
    SEC-11) fx_w /etc/sudoers.d/10-user "user ALL=(ALL) NOPASSWD: ALL" ;;
    OMA-01) fx_w /etc/omarchy-edition server ;;
    OMA-02) fx_cmd "pacman -Q" "$(awk '$1=="hyprland"{print "hyprland 0.56.2-1"; next} {print}' "$D/cmds/$(xkey pacman -Q).out")" ;;
    OMA-03) fx_cmd "_runas_user env HYPRLAND_INSTANCE_SIGNATURE=xavier-validate Hyprland --verify-config" "DEBUG ]: [Config::initConfigManager] [cfg] Regular config at /home/user/.config/hypr/hyprland.lua
ERR ]: [Config::Lua::Bindings::Internal::reportError] Lua error (unknown): /usr/share/omarchy/default/hypr/startup-cursor.lua:79: hl.env: second argument (value) must be a string" 139 ;;
    OMA-04) fx_cmd "systemctl is-enabled sddm.service" disabled 1 ;;
    OMA-05) fx_rm /usr/bin/omarchy-remote-vnc ;;
    OMA-06) fx_cmd "_runas_user systemctl --user --failed --no-legend --plain" "wayvnc.service loaded failed failed wayvnc" ;;
    OMA-07) fx_rm /home/user/.local/state/omarchy/toggles/hypr/window-opaque.lua ;;
    OMA-08) fx_edit /etc/pacman.conf "[core]" "[omarchy]
Server = x
[core]" ;;
    OMA-09) fx_w /home/user/.config/hypr/monitors.lua '-- hl.monitor({ output = "DP-2", mode = "preferred", position = "auto", scale = 1, transform = 1 })' ;;
    OMA-10) fx_w /etc/xdg/uwsm/env.d/50-xavier-jetson 'export LIBGL_ALWAYS_SOFTWARE=1' ;;
    OMA-11) fx_rm /etc/systemd/system/sddm.service.d/10-xavier-mainline.conf ;;
    OMA-12) fx_rm /usr/share/omarchy/default/hypr/jetson-session.lua ;;
    OMA-13) fx_cmd "pacman -Qi quickshell" "Name            : quickshell
Version         : 0.3.2-1
Packager        : Arch Linux ARM Build System <builder@example.org>" ;;
    OMA-14) fx_cmd "systemctl is-enabled linux-modules-cleanup.service" enabled ;;
    OMA-15) fx_w /etc/sddm.conf.d/20-xavier-greeter.conf '[General]
GreeterEnvironment=LIBGL_ALWAYS_SOFTWARE=1
# drifted' ;;
    OMA-16) _ml2 || return 3; fx_cmd "pgrep -x Hyprland" "" 1 ;;
    *) return 3 ;;
  esac
  return 0
}
_pkg_inst() { # the installed subset of packages.ours in baseline order (the same list PKG-01 passes to pacman -Qkk)
  local p l out=()
  l=$(<"$D/cmds/$(xkey pacman -Q).out")
  for p in $(bl packages.ours); do printf '%s\n' "$l" | awk -v p="$p" '$1==p{f=1} END{exit !f}' && out+=("$p"); done
  printf '%s' "${out[*]}"
}
