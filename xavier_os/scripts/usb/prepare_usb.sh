#!/usr/bin/env bash
# prepare_usb.sh - turn a USB stick on the build host into the Phase-C Arch Linux ARM
# boot key: GPT + ONE ext4 partition "ARCH-ROOT" holding the assembled rootfs, configured for the Xavier.
# Runs on the build host (x86_64 Linux) as root (re-execs itself with sudo). NOTHING here touches the board.
#
#   prepare_usb.sh --device /dev/sdb [--yes] [options]
#   prepare_usb.sh --device /dev/sdb --verify-only          fsck + read-only checks + chroot smoke test, no writes
#
# Without --yes the plan is printed and nothing is written. Idempotent: re-running keeps the partition table,
# PARTUUID, filesystem UUID, ssh host keys, machine-id and the serial password, and only re-syncs the rootfs and
# re-applies the configuration. --reformat wipes and recreates partition + filesystem.
#
# Hard guards (any mismatch -> refuse): whole disk /dev/sdX, TRAN=usb, nothing on it mounted, not the disk of / /home /boot /var,
# size inside XOS_USB_MIN_GIB..XOS_USB_MAX_GIB (default 14..2048), and, when XOS_USB_BYID is set, the disk matches that by-id glob.
#
# Inputs (defaults under $STATE=~/xavier-build/usb, rootfs from build_rootfs.sh):
#   --rootfs DIR        assembled rootfs tree (needs .xavier-rootfs-stamp = build finished)   [~/xavier-build/rootfs/rootfs-tree]
#   --modules-tar FILE  tar of /lib/modules/5.10.216-tegra pulled read-only from the board    [$STATE/modules-5.10.216-tegra.tar]
#   --pubkey FILE       public key for the login user                                         [$STATE/id_ed25519_xavier.pub]
#   --extlinux-ref FILE copy of the board's extlinux.conf (for the snippet)                   [$STATE/extlinux.conf.board or the repo fixture]
#   --partuuid GUID     lowercase GUID for the partition (default: keep existing, else random)
#   --hostname NAME [XOS_HOSTNAME]   --user NAME [XOS_USER]   --label NAME [ARCH-ROOT]
#   --emit-dir DIR      where arch-usb.extlinux.snippet is written                            [this script's directory]
# Secrets stay out of git: the serial-console password of the login user is random, stored in $STATE
# (mode 600) and as a SHA-512 hash on the key only; ssh host keys are kept in $STATE/hostkeys.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# Config reader (runs on the build host: fall back to the environment alone when the lib was not copied along).
if [[ -r $here/../../ship/lib/xos-env.sh ]]; then
  # shellcheck source=/dev/null
  . "$here/../../ship/lib/xos-env.sh"
else
  xos_cfg() { local v=${!1:-}; [[ -n $v ]] && printf %s "$v"; }
  xos_need_cfg() { local w=$1 k; shift; for k in "$@"; do xos_cfg "$k" && return 0; done; echo "${0##*/}: set $1 in the environment ($w)" >&2; return 2; }
fi
repo_root=$(cd "$here/../../.." && pwd)
CALLER_HOME=${SUDO_USER:+$(getent passwd "$SUDO_USER" | cut -d: -f6)}
CALLER_HOME=${CALLER_HOME:-$HOME}
STATE=${STATE:-$CALLER_HOME/xavier-build/usb}
ROOTFS=${ROOTFS:-$CALLER_HOME/xavier-build/rootfs/rootfs-tree}
MODULES_TAR=${MODULES_TAR:-$STATE/modules-5.10.216-tegra.tar}
KVER=5.10.216-tegra
PUBKEY=${PUBKEY:-${SSH_PUBKEY_FILE:-$(xos_cfg XOS_SSH_PUBKEY || true)}}
PUBKEY=${PUBKEY:-$STATE/id_ed25519_xavier.pub}
EXTLINUX_REF=${EXTLINUX_REF:-}
EMIT_DIR=${EMIT_DIR:-$here}
HOSTNAME_=${HOSTNAME_:-}
TARGET_USER=${TARGET_USER:-}
FS_LABEL=${FS_LABEL:-ARCH-ROOT}
PARTUUID_ARG=
DEVICE= YES=0 REFORMAT=0 VERIFY_ONLY=0

die() { echo "prepare_usb: ERROR: $*" >&2; exit 1; }
say() { echo "prepare_usb: $*"; }

ORIG_ARGS=("$@")
while (($#)); do
  case $1 in
    --device) DEVICE=${2:?}; shift ;;
    --yes) YES=1 ;;
    --reformat) REFORMAT=1 ;;
    --verify-only) VERIFY_ONLY=1 ;;
    --rootfs) ROOTFS=${2:?}; shift ;;
    --modules-tar) MODULES_TAR=${2:?}; shift ;;
    --pubkey) PUBKEY=${2:?}; shift ;;
    --extlinux-ref) EXTLINUX_REF=${2:?}; shift ;;
    --partuuid) PARTUUID_ARG=${2,,}; shift ;;
    --hostname) HOSTNAME_=${2:?}; shift ;;
    --user) TARGET_USER=${2:?}; shift ;;
    --label) FS_LABEL=${2:?}; shift ;;
    --emit-dir) EMIT_DIR=${2:?}; shift ;;
    -h | --help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
# The device: --device, else XOS_USB_DEVICE, else the one disk matching the XOS_USB_BYID glob (a /dev/disk/by-id name). No vendor/model is built in.
USB_BYID=$(xos_cfg XOS_USB_BYID || true)
[[ -n $DEVICE ]] || DEVICE=$(xos_cfg XOS_USB_DEVICE || true)
byid_devs=
if [[ -n $USB_BYID ]]; then
  for l in /dev/disk/by-id/$USB_BYID; do
    [[ -e $l && $l != *-part* ]] || continue
    d=$(readlink -f "$l")
    [[ " $byid_devs " == *" $d "* ]] || byid_devs="$byid_devs $d"
  done
  [[ -n $byid_devs ]] || die "no disk under /dev/disk/by-id matches XOS_USB_BYID='$USB_BYID' (is the key plugged in?)"
  if [[ -z $DEVICE ]]; then
    # shellcheck disable=SC2086
    set -- $byid_devs
    (($# == 1)) || die "XOS_USB_BYID='$USB_BYID' matches $# disks ($byid_devs ): name one with --device"
    DEVICE=$1
  else
    [[ " $byid_devs " == *" $(readlink -f "$DEVICE") "* ]] || die "$DEVICE is not a disk matching XOS_USB_BYID='$USB_BYID' (matches:$byid_devs)"
  fi
fi
[[ -n $DEVICE ]] || die "no device: give --device /dev/sdX, or set XOS_USB_DEVICE / XOS_USB_BYID in ${XOS_CONFIG_FILE:-the xavier-os config} or the environment"
MIN_GIB=$(xos_cfg XOS_USB_MIN_GIB || echo 14)
MAX_GIB=$(xos_cfg XOS_USB_MAX_GIB || echo 2048)
[[ $MIN_GIB =~ ^[0-9]+$ && $MAX_GIB =~ ^[0-9]+$ ]] || die "XOS_USB_MIN_GIB/XOS_USB_MAX_GIB must be whole numbers"
[[ -n $HOSTNAME_ ]] || HOSTNAME_=$(xos_need_cfg "the login hostname baked into the key, or --hostname" HOSTNAME_ XOS_HOSTNAME) || exit 2
[[ -n $TARGET_USER ]] || TARGET_USER=$(xos_need_cfg "the login user baked into the key, or --user" TARGET_USER XOS_USER) || exit 2
export XOS_USB_DEVICE=$DEVICE XOS_USB_BYID=$USB_BYID XOS_USB_MIN_GIB=$MIN_GIB XOS_USB_MAX_GIB=$MAX_GIB HOSTNAME_ TARGET_USER PUBKEY
if [[ -z $EXTLINUX_REF ]]; then
  if [[ -s $STATE/extlinux.conf.board ]]; then EXTLINUX_REF=$STATE/extlinux.conf.board
  else EXTLINUX_REF=$repo_root/xavier_os/packages/omarchy/test/fixtures/extlinux.conf.stock; fi
fi

if [[ $EUID -ne 0 ]]; then
  exec sudo --preserve-env=STATE,ROOTFS,MODULES_TAR,PUBKEY,EXTLINUX_REF,EMIT_DIR,HOSTNAME_,TARGET_USER,FS_LABEL,XOS_USB_DEVICE,XOS_USB_BYID,XOS_USB_MIN_GIB,XOS_USB_MAX_GIB "$0" "${ORIG_ARGS[@]}"
fi
CALLER=${SUDO_USER:-root}

# ---- 1. device guards ------------------------------------------------------------------------------------
DEV=$(readlink -f "$DEVICE")
[[ -b $DEV ]] || die "$DEVICE is not a block device"
[[ $DEV =~ ^/dev/sd[a-z]+$ ]] || die "$DEV is not a whole /dev/sdX disk (refusing partitions, nvme, mmc, loop)"
dtype=$(lsblk -dnro TYPE "$DEV"); model=$(lsblk -dnro MODEL "$DEV" | sed 's/\\x20/ /g'); tran=$(lsblk -dnro TRAN "$DEV")
bytes=$(lsblk -dnbro SIZE "$DEV"); vendor=$(lsblk -dnro VENDOR "$DEV" | sed 's/\\x20/ /g'); serial=$(lsblk -dnro SERIAL "$DEV")
[[ $dtype == disk ]] || die "$DEV TYPE=$dtype"
[[ $tran == usb ]] || die "$DEV TRAN=$tran, not usb"
((bytes >= MIN_GIB * 1024 ** 3 && bytes <= MAX_GIB * 1024 ** 3)) || die "$DEV size $bytes bytes is outside $MIN_GIB-$MAX_GIB GiB (XOS_USB_MIN_GIB/XOS_USB_MAX_GIB)"
if lsblk -nrpo MOUNTPOINTS "$DEV" | grep -q .; then die "$DEV has mounted partitions: $(lsblk -nrpo NAME,MOUNTPOINTS "$DEV" | awk 'NF>1' | tr '\n' ' ')"; fi
for m in / /home /boot /var; do
  src=$(findmnt -nvo SOURCE --target "$m" 2>/dev/null || true)
  [[ $src != "$DEV"* ]] || die "$DEV backs $m"
done
PART=${DEV}1

# ---- 2. input guards -------------------------------------------------------------------------------------
[[ -d $ROOTFS ]] || die "rootfs tree $ROOTFS missing (run build_rootfs.sh)"
[[ -f $ROOTFS/.xavier-rootfs-stamp ]] || die "$ROOTFS has no .xavier-rootfs-stamp: build_rootfs.sh has not finished (it writes the stamp last)"
[[ -x $ROOTFS/usr/lib/systemd/systemd ]] || die "$ROOTFS has no systemd"
[[ -s $MODULES_TAR ]] || die "modules tar $MODULES_TAR missing (pull_board_inputs.sh, read-only on the board)"
[[ -s $PUBKEY ]] || die "public key $PUBKEY missing"
[[ $(wc -l <"$PUBKEY") -le 1 && $(head -c 11 "$PUBKEY") == ssh-ed25519 ]] || die "$PUBKEY is not a single ssh-ed25519 public key line"
[[ -s $EXTLINUX_REF ]] || die "extlinux reference $EXTLINUX_REF missing"
[[ -x $here/apply_extlinux_label.sh ]] || die "$here/apply_extlinux_label.sh missing"
for t in sgdisk mkfs.ext4 e2fsck dumpe2fs rsync systemctl ssh-keygen openssl depmod unshare blkid wipefs partprobe udevadm; do
  command -v "$t" >/dev/null || die "missing tool $t"
done
[[ ! -e $STATE ]] || [[ -d $STATE ]] || die "$STATE is not a directory"
install -d -m 700 "$STATE" "$STATE/hostkeys"

# ---- 3. what exists on the key now -----------------------------------------------------------------------
existing_ok=0 existing_partuuid=
if [[ -b $PART ]] && [[ $(blkid -s LABEL -o value "$PART" 2>/dev/null) == "$FS_LABEL" ]] \
  && [[ $(blkid -s TYPE -o value "$PART" 2>/dev/null) == ext4 ]] \
  && [[ $(sgdisk -p "$DEV" 2>/dev/null | awk '/^ +[0-9]+ /{n++} END{print n+0}') == 1 ]]; then
  existing_ok=1
  existing_partuuid=$(blkid -s PARTUUID -o value "$PART")
fi
((!REFORMAT)) || existing_ok=0
if [[ -n $PARTUUID_ARG ]]; then PARTUUID=$PARTUUID_ARG
elif ((existing_ok)); then PARTUUID=$existing_partuuid
else PARTUUID=$(cat /proc/sys/kernel/random/uuid | tr 'A-F' 'a-f'); fi
[[ $PARTUUID =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "bad PARTUUID '$PARTUUID'"

stamp=$(cat "$ROOTFS/.xavier-rootfs-stamp")
rootfs_size=$(du -sh "$ROOTFS" 2>/dev/null | cut -f1)
modules_sha=$(sha256sum "$MODULES_TAR" | cut -d' ' -f1)

# ---- 4. the plan -----------------------------------------------------------------------------------------
cat <<EOF
==================== prepare_usb plan ====================
target disk     : $DEV  vendor='$vendor' model='$model' serial=$serial  tran=$tran  size=$(numfmt --to=iec-i --suffix=B "$bytes") ($bytes bytes)
currently       : $(lsblk -nro NAME,SIZE,FSTYPE,LABEL "${DEV}" | sed -n '2,$p' | tr '\n' ';')
partitioning    : $( ((existing_ok)) && echo "KEEP (single ext4 partition $FS_LABEL already present, PARTUUID $PARTUUID)" || echo "WIPE disk, GPT, ONE partition (1 MiB aligned, rest of disk, type 8300, name $FS_LABEL, PARTUUID $PARTUUID)")
filesystem      : $( ((existing_ok)) && echo "KEEP" || echo "mkfs.ext4 -L $FS_LABEL -m 1, features restricted to what Linux 5.10 mounts (no orphan_file, no metadata_csum_seed)")
rootfs          : $ROOTFS ($rootfs_size, stamp ${stamp:0:12}) -> rsync -aHAX --numeric-ids --delete
modules         : $MODULES_TAR sha256 ${modules_sha:0:16}... -> /usr/lib/modules/$KVER (+ depmod)
configuration   : hostname $HOSTNAME_; user $TARGET_USER (uid 1000, sudo NOPASSWD, key $(ssh-keygen -lf "$PUBKEY" | cut -d' ' -f2)); root locked;
                  serial password for $TARGET_USER random (kept in $STATE, not in git); sshd key-only; networkd DHCP on eth0/en*;
                  serial-getty@ttyTCU0; nv-update-verifier (nvbootctrl verify); fstab by UUID; machine-id fixed (no first-boot prompt)
snippet         : $EMIT_DIR/arch-usb.extlinux.snippet  (reference extlinux: $EXTLINUX_REF)
state dir       : $STATE
board           : NOT TOUCHED
===========================================================
EOF
if ((VERIFY_ONLY)); then say "--verify-only: no writes"; elif ((!YES)); then say "plan only. Re-run with --yes to write $DEV."; exit 1; fi
((!VERIFY_ONLY)) || [[ -b $PART ]] || die "--verify-only: $PART does not exist"

# ---- 5. mount helpers ------------------------------------------------------------------------------------
MNT=
selinux_opt=()
if command -v getenforce >/dev/null && [[ $(getenforce) != Disabled ]]; then selinux_opt=(-o context=system_u:object_r:removable_t:s0); fi
cleanup() {
  set +e
  if [[ -n $MNT ]] && mountpoint -q "$MNT"; then
    sync; umount "$MNT" || { sleep 2; umount -l "$MNT"; }
    rmdir "$MNT" 2>/dev/null
  fi
}
trap cleanup EXIT
mount_key() { # $1 = rw|ro
  MNT=$(mktemp -d /mnt/xavier-usb.XXXXXX)
  mount -o "noatime,$1" "${selinux_opt[@]}" "$PART" "$MNT"
}
umount_key() { sync; umount "$MNT"; rmdir "$MNT"; MNT=; }
mounted_elsewhere() { findmnt -rno TARGET -S "$PART" | grep -q . || findmnt -rno TARGET -S "$DEV" | grep -q .; }

# ---- 6. partition + filesystem ---------------------------------------------------------------------------
ALLOWED_FEATURES="has_journal ext_attr resize_inode dir_index filetype extent 64bit flex_bg sparse_super large_file huge_file dir_nlink extra_isize metadata_csum"
check_features() {
  local f bad=
  for f in $(dumpe2fs -h "$PART" 2>/dev/null | sed -n 's/^Filesystem features: *//p'); do
    [[ " $ALLOWED_FEATURES " == *" $f "* ]] || bad+=" $f"
  done
  [[ -z $bad ]] || die "filesystem has features Linux 5.10 may not mount:$bad (re-run with --reformat)"
}
if ((!VERIFY_ONLY)); then
  if ((!existing_ok)); then
    say "partitioning $DEV"
    for p in "${DEV}"?*; do umount "$p" 2>/dev/null || true; done
    mounted_elsewhere && die "$DEV got mounted by something else"
    wipefs -a "${DEV}"?* >/dev/null 2>&1 || true
    wipefs -a "$DEV" >/dev/null
    sgdisk --zap-all "$DEV" >/dev/null
    sgdisk -a 2048 -n 1:0:0 -t 1:8300 -c "1:$FS_LABEL" -u "1:$PARTUUID" "$DEV" >/dev/null
    partprobe "$DEV"; udevadm settle
    for _ in $(seq 20); do [[ -b $PART ]] && break; sleep 0.5; done
    [[ -b $PART ]] || die "$PART did not appear"
    # desktop automounters may have grabbed the new partition
    umount "$PART" 2>/dev/null || true
    say "mkfs.ext4 $PART"
    # 5.10 cannot mount orphan_file (e2fsprogs >= 1.47 default); fail early if this mke2fs does not know the switch
    mkfs.ext4 -F -q -L "$FS_LABEL" -m 1 -O ^orphan_file,^metadata_csum_seed -E nodiscard,lazy_itable_init=1,lazy_journal_init=1 "$PART"
    udevadm settle
  elif [[ -n $PARTUUID_ARG && $PARTUUID_ARG != "$existing_partuuid" ]]; then
    say "setting PARTUUID $PARTUUID"; sgdisk -u "1:$PARTUUID" "$DEV" >/dev/null; partprobe "$DEV"; udevadm settle
  fi
  check_features
  FS_UUID=$(blkid -s UUID -o value "$PART")
  [[ $(blkid -s PARTUUID -o value "$PART") == "$PARTUUID" ]] || die "PARTUUID readback mismatch"
  [[ $FS_UUID =~ ^[0-9a-f-]{36}$ ]] || die "bad filesystem UUID '$FS_UUID'"

  # ---- 7. populate ----------------------------------------------------------------------------------------
  mount_key rw
  say "rsync rootfs -> $MNT (this is the long step)"
  # `-x security.selinux`: the build host's SELinux labels on the tree are meaningless on the Arch rootfs
  rsync -aHAX --numeric-ids --delete --info=stats2 --filter='-x security.selinux' --exclude=/.xavier-rootfs-stamp "$ROOTFS"/ "$MNT"/ | sed -n '/^Number of files/p;/^Total file size/p;/^Total transferred file size/p'
  for d in proc sys dev run tmp mnt; do install -d -m "$([[ $d == tmp ]] && echo 1777 || echo 755)" "$MNT/$d"; done

  # ---- 8. modules -----------------------------------------------------------------------------------------
  say "modules $KVER"
  rm -rf "${MNT:?}/usr/lib/modules/$KVER"
  tar --numeric-owner -C "$MNT/usr/lib/modules" -xpf "$MODULES_TAR"
  [[ -f $MNT/usr/lib/modules/$KVER/modules.dep ]] || die "modules tar did not produce $KVER/modules.dep"
  depmod -b "$MNT" "$KVER"

  # ---- 9. machine configuration --------------------------------------------------------------------------
  say "configuring"
  cd "$MNT"
  echo "$HOSTNAME_" >etc/hostname
  cat >etc/hosts <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $HOSTNAME_
EOF
  cat >etc/fstab <<EOF
# written by xavier_os/scripts/usb/prepare_usb.sh: the Arch rootfs on the USB key.
# <device>             <mount>  <type>  <options>        <dump> <pass>
UUID=$FS_UUID  /        ext4    rw,noatime       0      1
EOF
  # fixed machine-id: systemd-firstboot would otherwise prompt on the serial console (locked root, no locale set)
  [[ -s $STATE/machine-id ]] || { cat /proc/sys/kernel/random/uuid | tr -d '-' >"$STATE/machine-id"; }
  cp "$STATE/machine-id" etc/machine-id; chmod 444 etc/machine-id
  ln -sf /dev/null etc/systemd/system/systemd-firstboot.service
  printf 'KEYMAP=us\n' >etc/vconsole.conf
  [[ -s etc/locale.conf ]] || echo 'LANG=en_US.UTF-8' >etc/locale.conf

  # login user must exist in the assembled rootfs (build_rootfs.sh creates it with uid 1000)
  [[ $(awk -F: -v u="$TARGET_USER" '$1==u{print $3}' etc/passwd) == 1000 ]] || die "$TARGET_USER (uid 1000) missing in the rootfs: rebuild it with build_rootfs.sh"
  install -dm700 -o 1000 -g 1000 "home/$TARGET_USER/.ssh"
  install -m600 -o 1000 -g 1000 "$PUBKEY" "home/$TARGET_USER/.ssh/authorized_keys"
  echo "$TARGET_USER ALL=(ALL:ALL) NOPASSWD: ALL" >"etc/sudoers.d/10-$TARGET_USER"; chmod 440 "etc/sudoers.d/10-$TARGET_USER"
  install -d etc/ssh/sshd_config.d
  cat >etc/ssh/sshd_config.d/10-xavier.conf <<EOF
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
EOF

  # passwords: root locked; login user gets a random serial-console password (cleartext only in $STATE)
  if [[ ! -s $STATE/serial-password ]]; then
    umask 077; openssl rand -base64 18 | tr -d '/+=\n' | head -c 20 >"$STATE/serial-password"; echo >>"$STATE/serial-password"; umask 022
  fi
  chown "$CALLER" "$STATE/serial-password" 2>/dev/null || true; chmod 600 "$STATE/serial-password"
  if [[ ! -s $STATE/serial-password.hash ]]; then
    umask 077; openssl passwd -6 "$(head -n1 "$STATE/serial-password")" >"$STATE/serial-password.hash"; umask 022
  fi
  chmod 600 "$STATE/serial-password.hash"
  days=$(($(date +%s) / 86400))
  HASH=$(cat "$STATE/serial-password.hash") U=$TARGET_USER D=$days awk -F: -v OFS=: '
    $1=="root" { if ($2 !~ /^[!*]/) $2 = "!" $2 }
    $1==ENVIRON["U"] { $2 = ENVIRON["HASH"]; $3 = ENVIRON["D"] }
    { print }' etc/shadow >etc/shadow.new
  chmod --reference=etc/shadow etc/shadow.new; mv -f etc/shadow.new etc/shadow

  # ssh host keys: persistent per key (so the fingerprint is stable across re-preparations)
  if ! ls "$STATE"/hostkeys/ssh_host_*_key >/dev/null 2>&1; then
    mkdir -p "$STATE/hostkeys/etc/ssh"
    ssh-keygen -A -f "$STATE/hostkeys" >/dev/null   # creates $STATE/hostkeys/etc/ssh/*
    mv "$STATE"/hostkeys/etc/ssh/ssh_host_* "$STATE/hostkeys/"; rm -rf "$STATE/hostkeys/etc"
  fi
  install -m600 -o 0 -g 0 "$STATE"/hostkeys/ssh_host_*_key etc/ssh/
  install -m644 -o 0 -g 0 "$STATE"/hostkeys/ssh_host_*_key.pub etc/ssh/

  # network: eth0 comes from net.ifnames=0 on the stock cmdline (eth0 keeps the board's own MAC)
  install -d etc/systemd/network
  cat >etc/systemd/network/20-wired.network <<EOF
[Match]
Name=eth0 en*

[Network]
DHCP=ipv4

[DHCPv4]
# the router's lease for this board is by MAC; systemd-networkd would send a DUID-based client id by default
ClientIdentifier=mac
EOF
  ln -sf ../run/systemd/resolve/stub-resolv.conf etc/resolv.conf

  # units: enable offline with the build host's systemctl (symlinks only)
  have_unit() { [[ -e usr/lib/systemd/system/$1 || -e etc/systemd/system/$1 ]]; }
  verify_unit=
  for u in nv-update-verifier.service xavier-nvbootctrl-verify.service; do have_unit "$u" && { verify_unit=$u; break; }; done
  [[ -n $verify_unit ]] || die "no nbootctrl-verify unit (nv-update-verifier.service / xavier-nvbootctrl-verify.service) in the rootfs: without it three warm resets make slot A unbootable (ADR 0003)"
  [[ -x usr/bin/nvbootctrl && -s etc/nv_boot_control.conf ]] || die "nvbootctrl or /etc/nv_boot_control.conf missing in the rootfs (package l4t-tools)"
  for u in sshd.service systemd-networkd.service systemd-resolved.service systemd-timesyncd.service "serial-getty@ttyTCU0.service" "$verify_unit"; do
    st=$(systemctl --root="$MNT" is-enabled "$u" 2>/dev/null || true)
    case $st in enabled | enabled-runtime | static | alias) ;; *) systemctl --root="$MNT" enable "$u" >/dev/null ;; esac
  done

  # provenance + the extlinux helper, so the Ubuntu side can read them from the mounted key
  cat >etc/xavier-usb-release <<EOF
XAVIER_USB_PREPARED=$(date -u +%Y-%m-%dT%H:%M:%SZ)
ROOTFS_STAMP=$stamp
MODULES_TAR_SHA256=$modules_sha
KERNEL_MODULES=$KVER
PARTUUID=$PARTUUID
FS_UUID=$FS_UUID
FS_LABEL=$FS_LABEL
EOF
  install -d usr/share/xavier-usb
  "$here/apply_extlinux_label.sh" render --partuuid "$PARTUUID" --extlinux "$EXTLINUX_REF" >usr/share/xavier-usb/arch-usb.extlinux.snippet
  install -m755 "$here/apply_extlinux_label.sh" usr/share/xavier-usb/apply_extlinux_label.sh
  install -d "$EMIT_DIR"
  install -m644 usr/share/xavier-usb/arch-usb.extlinux.snippet "$EMIT_DIR/arch-usb.extlinux.snippet"
  chown "$CALLER" "$EMIT_DIR/arch-usb.extlinux.snippet" 2>/dev/null || true
  cd /
  umount_key
  blockdev --flushbufs "$DEV"
  say "written; PARTUUID=$PARTUUID FS_UUID=$FS_UUID"
fi

# ---- 10. verification (always runs; --verify-only runs only this) ----------------------------------------
REPORT=$STATE/key-report-$(date -u +%Y%m%dT%H%M%SZ).txt
exec 3>&1
fail=0
rm -f "$STATE/.verify-fail"
{
  echo "== key report $(date -u +%FT%TZ)  device $DEV  rootfs stamp ${stamp:0:12}"
  echo "== sgdisk"; sgdisk -p "$DEV" | sed -n '/^Disk /p;/^Partition table holds/p;/^Number/,$p'
  echo "   PARTUUID : $(blkid -s PARTUUID -o value "$PART")"
  echo "   UUID     : $(blkid -s UUID -o value "$PART")   LABEL: $(blkid -s LABEL -o value "$PART")   TYPE: $(blkid -s TYPE -o value "$PART")"
  echo "   features : $(dumpe2fs -h "$PART" 2>/dev/null | sed -n 's/^Filesystem features: *//p')"
  echo "== e2fsck -fn (unmounted)"
  if e2fsck -fn "$PART"; then echo "   fsck: CLEAN"; else echo "   fsck: PROBLEMS (rc=$?)"; echo FAILED >>"$STATE/.verify-fail"; fi
} 2>&1 | tee "$REPORT" >&3
check_features
PARTUUID=$(blkid -s PARTUUID -o value "$PART"); FS_UUID=$(blkid -s UUID -o value "$PART")
mount_key ro
{
  ok() { echo "ok    $*"; }
  bad() { echo "FAIL  $*"; return 0; }
  chk() { local d=$1; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; echo FAILED >>"$STATE/.verify-fail"; fi; }
  cd "$MNT"
  echo "== file checks"
  chk "hostname = $HOSTNAME_"            test "$(cat etc/hostname)" = "$HOSTNAME_"
  chk "fstab root by UUID=$FS_UUID"      grep -q "^UUID=$FS_UUID  */ " etc/fstab
  chk "machine-id is 32 hex"             grep -qE '^[0-9a-f]{32}$' etc/machine-id
  chk "systemd-firstboot masked"         test "$(readlink etc/systemd/system/systemd-firstboot.service)" = /dev/null
  chk "$TARGET_USER uid 1000"            test "$(awk -F: -v u="$TARGET_USER" '$1==u{print $3}' etc/passwd)" = 1000
  chk "authorized_keys = public key"     cmp -s "$PUBKEY" "home/$TARGET_USER/.ssh/authorized_keys"
  chk "authorized_keys 600 uid 1000"     test "$(stat -c '%a %u' home/$TARGET_USER/.ssh/authorized_keys)" = "600 1000"
  chk "sudo NOPASSWD for $TARGET_USER"   grep -q "^$TARGET_USER .*NOPASSWD" "etc/sudoers.d/10-$TARGET_USER"
  chk "sudoers file mode 440"            test "$(stat -c %a etc/sudoers.d/10-$TARGET_USER)" = 440
  chk "root password locked"             awk -F: '$1=="root"{ exit !($2 ~ /^[!*]/) }' etc/shadow
  chk "$TARGET_USER has a SHA-512 hash"  awk -F: -v u="$TARGET_USER" '$1==u{ exit !($2 ~ /^\$6\$/) }' etc/shadow
  chk "sshd key-only drop-in"            grep -q '^PasswordAuthentication no' etc/ssh/sshd_config.d/10-xavier.conf
  chk "ssh host ed25519 key (600)"       test "$(stat -c %a etc/ssh/ssh_host_ed25519_key)" = 600
  chk "networkd eth0 DHCP"               grep -q '^DHCP=ipv4' etc/systemd/network/20-wired.network
  chk "/sbin/init -> systemd"            test "$(readlink -f sbin/init)" = "$MNT/usr/lib/systemd/systemd"
  chk "nvbootctrl present + conf"        test -x usr/bin/nvbootctrl -a -s etc/nv_boot_control.conf
  chk "modules.dep for $KVER"            test -s usr/lib/modules/$KVER/modules.dep
  chk "nvgpu.ko + nvmap.ko in modules"   test -f usr/lib/modules/$KVER/kernel/drivers/gpu/nvgpu/nvgpu.ko -a -n "$(find usr/lib/modules/$KVER -name 'nvmap.ko')"
  chk ">= 1000 modules"                  test "$(find usr/lib/modules/$KVER -name '*.ko' | wc -l)" -ge 1000
  chk "no extlinux on the key"           test ! -e boot/extlinux
  chk "snippet root=PARTUUID=$PARTUUID"  grep -q "root=PARTUUID=$PARTUUID" usr/share/xavier-usb/arch-usb.extlinux.snippet
  for u in sshd.service systemd-networkd.service systemd-resolved.service systemd-timesyncd.service serial-getty@ttyTCU0.service nv-update-verifier.service; do
    [[ -e usr/lib/systemd/system/$u || -e etc/systemd/system/$u || $u == serial-getty@* ]] || continue
    st=$(systemctl --root="$MNT" is-enabled "$u" 2>/dev/null || true)
    case $st in enabled | enabled-runtime | static | alias) ok "unit $u: $st" ;; *) bad "unit $u: '$st'"; echo FAILED >>"$STATE/.verify-fail" ;; esac
  done
  echo "== sha256 of key files"
  sha256sum etc/hostname etc/fstab etc/machine-id etc/xavier-usb-release etc/systemd/network/20-wired.network "etc/sudoers.d/10-$TARGET_USER" \
    etc/ssh/ssh_host_ed25519_key.pub "home/$TARGET_USER/.ssh/authorized_keys" etc/nv_boot_control.conf usr/bin/nvbootctrl \
    usr/lib/modules/$KVER/modules.dep usr/lib/modules/$KVER/kernel/drivers/gpu/nvgpu/nvgpu.ko usr/share/xavier-usb/arch-usb.extlinux.snippet \
    usr/share/xavier-usb/apply_extlinux_label.sh usr/lib/systemd/systemd 2>&1
  echo "   ssh host key fingerprints: $(ssh-keygen -lf etc/ssh/ssh_host_ed25519_key.pub | cut -d' ' -f2) (ed25519)"
  echo "   modules tar sha256: $modules_sha (matches key: $(grep -c "MODULES_TAR_SHA256=$modules_sha" etc/xavier-usb-release))"
  echo "   $(cat etc/xavier-os-release 2>/dev/null | tr '\n' ' ')"
  echo "   used: $(df -h --output=used,avail,pcent "$MNT" | tail -1)"
  echo "== chroot smoke test (qemu-user aarch64 via binfmt; read-only mount, private mount namespace)"
  cd /
  SMOKE=$(mktemp)
  cat >"$SMOKE" <<'EOS'
export PATH=/usr/bin:/usr/sbin LC_ALL=C
echo "uname -m: $(uname -m)  (qemu-user, expect aarch64)"
echo "systemd: $(pacman -Q systemd 2>&1)"; echo "pacman packages: $(pacman -Q | wc -l)"
echo "kernel-facing: $(/usr/lib/systemd/systemd --version 2>&1 | head -1)"
echo "sshd -t: $(sshd -t 2>&1 && echo OK)"
echo "sudo -l -U $TARGET_USER: $(sudo -n -l -U "$TARGET_USER" 2>&1 | tail -1)"
echo "id: $(id "$TARGET_USER" 2>&1)"
echo "nvbootctrl ldd: $(ldd /usr/bin/nvbootctrl 2>&1 | tr '\n' ' ')"
echo "kmod depends nvgpu: $(modprobe -S "$KVER" --show-depends nvgpu 2>&1 | tr '\n' ';' | cut -c1-300)"
echo "modinfo nvgpu: $(modinfo -k "$KVER" nvgpu 2>&1 | grep -E '^(filename|vermagic|signer)' | tr '\n' ';' | cut -c1-300)"
echo "--- systemd-analyze verify (informational; qemu-user + offline)"
timeout 150 systemd-analyze --root=/ verify multi-user.target sshd.service systemd-networkd.service serial-getty@ttyTCU0.service nv-update-verifier.service 2>&1 | head -40
echo "(analyze rc=$?)"
EOS
  M=$MNT KV=$KVER TU=$TARGET_USER SM=$SMOKE unshare -m --propagation private bash -c '
    mount -t proc proc "$M/proc"; mount --rbind /dev "$M/dev"; mount -t tmpfs tmpfs "$M/run"; mount -t tmpfs tmpfs "$M/tmp"
    cp "$SM" "$M/tmp/smoke.sh"
    timeout 600 chroot "$M" /usr/bin/env -i TARGET_USER="$TU" KVER="$KV" /usr/bin/bash /tmp/smoke.sh 2>&1' | sed 's/^/   /' || echo "   (smoke test did not run: $?)"
  rm -f "$SMOKE"
} 2>&1 | tee -a "$REPORT" >&3
umount_key
blockdev --flushbufs "$DEV"
udevadm settle
if [[ -f $STATE/.verify-fail ]]; then fail=1; rm -f "$STATE/.verify-fail"; fi
[[ $CALLER == root ]] || chown -R "$CALLER": "$STATE"
echo "report: $REPORT" >&3
if ((fail)); then die "verification FAILED (see report above)"; fi
cat >&3 <<EOF

KEY READY (unmounted, synced). PARTUUID=$PARTUUID  UUID=$FS_UUID  LABEL=$FS_LABEL
  extlinux root= value : root=PARTUUID=$PARTUUID
  serial password      : $STATE/serial-password   (on this machine only)
  next                 : move the key to the Xavier; follow docs/research/omarchy-port/07-phase-c-prep.md
EOF
