#!/usr/bin/env bash
# test_migrate_fixture.sh - tests of the Ubuntu-exit tooling on loop-mounted ext4 fixtures; no board, no real disk. Owner: UbuntuExit.
# Why: backup_ubuntu_rootfs.sh and migrate_nvme_to_arch.sh erase a root filesystem; every guard, every subcommand, the rollback and the
#   resume path must be exercised on a faithful copy of the situation first (ADR 0011, report 17).
# What: builds fixture "boards" (2 GiB sparse GPT image, partition 1 named APP with a generated PARTUUID, ext4 made with
#   the board's mke2fs.conf (scripts/flash/make_mke2fs_conf.sh) plus orphan_file like the real APP, an Ubuntu-20.04-like tree with
#   xattrs, ACLs, hard links, fifo, device node, socket, sparse file, odd names, /boot with extlinux.conf copied from the real board
#   (pre-e2 snapshot + the L2 block), 'models' that must be kept) and an Arch "key root" directory, then drives the REAL scripts in
#   test mode (XAVIER_MIGRATE_TESTMODE=1: loop devices only; the "remote" of the backup is a local directory).
#   World A  happy path: backup, preflight, stage-boot, wipe-and-extract, fixup, verify --deep, verify_nvme_arch --static, set-default,
#            rollback --boot-only, rollback --full (byte-compare against the pre-migration copy), and the whole migration a second time.
#   World B  guards: every refusal the design promises, tampered archive, written-after-backup, wrong key, wrong confirm, subtrees.
#   World C  interruption: crash after the marker / after the wipe, resume; crash then rollback --full.
#   World D  a filesystem with metadata_csum_seed is refused by backup and preflight.
# Usage: sudo bash test_migrate_fixture.sh [--keep-work]   (needs Linux, root for losetup/mount; touches only the /dev/loopN it creates)
# Exit 0 = all checks passed. One line per check.
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
MIG=$HERE/migrate_nvme_to_arch.sh BAK=$HERE/backup_ubuntu_rootfs.sh VER=$HERE/verify_nvme_arch.sh
REPO=$(cd "$HERE/../../.." && pwd)
[[ $EUID -eq 0 ]] || exec sudo -E bash "$0" "$@"
KEEP_WORK=0; [[ ${1:-} == --keep-work ]] && KEEP_WORK=1
VERBOSE=${VERBOSE:-0}   # VERBOSE=1: also print the output of every passing check (used to record the expected output in report 17)
T=$(mktemp -d /var/tmp/xavier-migrate-test.XXXXXX)
LOOPS=() PASS=0 FAIL=0
# every identity of the fixture is synthetic and generated per run (never a value of a real board); the scripts must not read the user's own config
for _v in $(compgen -v | grep '^XOS_' || true); do unset "$_v"; done
export XOS_CONFIG=/nonexistent/xavier-os-config
APP_PARTUUID=$(cat /proc/sys/kernel/random/uuid) KEY_PARTUUID=$(cat /proc/sys/kernel/random/uuid)
OTHER_PARTUUID=$(cat /proc/sys/kernel/random/uuid) FIXTURE_FS_UUID=$(cat /proc/sys/kernel/random/uuid)
FU=tester   # the fixture login (uid 1000), detected by the scripts from the key's /etc/passwd
OLDH=ubuntu-20.04-$FU   # Ubuntu's home as the migration renames it
MNTPT=/mnt/xavier-nvme-app-test

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
check() { local d=$1; shift; if "$@" >"$T/last.out" 2>&1; then ok "$d"; ((VERBOSE)) && sed 's/^/     | /' "$T/last.out"; else bad "$d"; sed 's/^/     | /' "$T/last.out" | tail -12; fi; return 0; }
check_fail() { local d=$1; shift; if "$@" >"$T/last.out" 2>&1; then bad "$d (succeeded, must fail)"; sed 's/^/     | /' "$T/last.out" | tail -5; else ok "$d"; fi; }
# expect_msg DESC PATTERN CMD...: CMD must FAIL and its output must contain PATTERN
expect_msg() { local d=$1 p=$2; shift 2; if "$@" >"$T/last.out" 2>&1; then bad "$d (succeeded, must fail)"; sed 's/^/     | /' "$T/last.out" | tail -5
  elif grep -q -- "$p" "$T/last.out"; then ok "$d"; else bad "$d (failed, but without '$p')"; sed 's/^/     | /' "$T/last.out" | tail -6; fi; }
# expect_out DESC PATTERN CMD...: CMD must SUCCEED and its output must contain PATTERN
expect_out() { local d=$1 p=$2; shift 2; if "$@" >"$T/last.out" 2>&1 && grep -q -- "$p" "$T/last.out"; then ok "$d"; else bad "$d (rc/pattern '$p')"; sed 's/^/     | /' "$T/last.out" | tail -8; fi; }

cleanup() {
  set +e
  mountpoint -q "$MNTPT" && umount "$MNTPT"
  mountpoint -q "$T/m" && umount "$T/m"
  local l; for l in "${LOOPS[@]}"; do losetup -d "$l" 2>/dev/null; done
  ((KEEP_WORK)) || rm -rf "$T"
  rmdir "$MNTPT" 2>/dev/null
}
trap cleanup EXIT

# ----------------------------------------------------------------------------------------------------------------------- tools
for t in sgdisk losetup mke2fs dumpe2fs e2fsck rsync zstd tar setfattr getfattr setfacl getfacl blkid lsblk findmnt xxd udevadm ssh-keygen systemctl; do
  command -v "$t" >/dev/null || { echo "missing tool $t"; exit 2; }
done
MKE2FS_CONF=$(MKE2FS_UEFI_CONF=$T/mke2fs-uefi.conf bash "$REPO/scripts/flash/make_mke2fs_conf.sh") || { echo "make_mke2fs_conf.sh failed"; exit 2; }

# ----------------------------------------------------------------------------------------------------------------------- fixtures
EXTLINUX_ORIG='TIMEOUT 30
DEFAULT primary

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND ${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off

# BEGIN xavier-arch-usb (managed by apply_extlinux_label.sh; undo with: apply_extlinux_label.sh remove)
LABEL arch-usb
      MENU LABEL Arch Linux ARM (USB key, stock kernel)
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND ${cbootargs} root=PARTUUID=@KEY_PARTUUID@ rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off
# END xavier-arch-usb

# BEGIN xavier-arch-mainline-L1 (managed by apply_extlinux_label.sh --target mainline-l1; undo with: apply_extlinux_label.sh --target mainline-l1 remove)
LABEL arch-mainline-L1
      MENU LABEL Arch Linux ARM (USB key, mainline 6.18.63-xavier1, E1)
      LINUX /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1
      FDT /boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=@KEY_PARTUUID@ rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 modprobe.blacklist=tegra_drm,host1x
# END xavier-arch-mainline-L1

# BEGIN xavier-arch-mainline-L2 (managed by apply_extlinux_label.sh --target mainline-l2; undo with: apply_extlinux_label.sh --target mainline-l2 remove)
LABEL arch-mainline-L2
      MENU LABEL Arch Linux ARM (USB key, mainline 6.18.63-xavier1, E2 display)
      LINUX /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1
      FDT /boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb
      APPEND root=PARTUUID=@KEY_PARTUUID@ rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 cma=256M
# END xavier-arch-mainline-L2'
EXTLINUX_ORIG=${EXTLINUX_ORIG//@KEY_PARTUUID@/$KEY_PARTUUID}   # the key's PARTUUID is generated per run (see the top of the file)

rnd() { dd if=/dev/urandom of="$1" bs=1M count="$2" status=none; }

populate_ubuntu() { # $1 = mounted fixture root
  local d=$1
  mkdir -p "$d"/{etc/apt,etc/ssh,var/lib/dpkg,var/lib/docker/overlay2/a,usr/bin,usr/share/test,home/$FU/.ssh,home/$FU/llama.cpp-cuda122/src,mnt/llm-models,boot/{dtb,extlinux,omarchy/mainline-6.18.63},root,tmp,opt}
  cat >"$d/etc/os-release" <<'EOF'
NAME="Ubuntu"
VERSION="20.04.6 LTS (Focal Fossa)"
ID=ubuntu
ID_LIKE=debian
PRETTY_NAME="Ubuntu 20.04.6 LTS"
VERSION_ID="20.04"
EOF
  echo 'DISTRIB_ID=Ubuntu' >"$d/etc/lsb-release"; echo bullseye/sid >"$d/etc/debian_version"; echo 'deb http://ports.ubuntu.com focal main' >"$d/etc/apt/sources.list"
  echo 'Package: apt' >"$d/var/lib/dpkg/status"; printf '#!/bin/sh\nexit 0\n' >"$d/usr/bin/apt"; chmod 755 "$d/usr/bin/apt"
  echo fixture-board >"$d/etc/hostname"; echo '/dev/root / ext4 defaults 0 1' >"$d/etc/fstab"
  ssh-keygen -q -t ed25519 -N '' -C ubuntu-host-key -f "$d/etc/ssh/ssh_host_ed25519_key"
  echo 'export UBUNTU_HOME=1' >"$d/home/$FU/.bashrc"; echo 'ssh-ed25519 AAAAubuntu fixture@old' >"$d/home/$FU/.ssh/authorized_keys"
  echo 'int main(){}' >"$d/home/$FU/llama.cpp-cuda122/src/main.cpp"; rnd "$d/home/$FU/llama.cpp-cuda122/big.bin" 20
  rnd "$d/mnt/llm-models/model.gguf" 30; rnd "$d/var/lib/docker/overlay2/a/layer.tar" 20
  chown -R 1000:1000 "$d/home/$FU" "$d/mnt/llm-models"
  local i; for i in $(seq 1 300); do echo "file $i" >"$d/usr/share/test/f$i.txt"; done
  # awkward things a rootfs really contains
  ln -s ../../etc/hostname "$d/usr/share/test/rel-link"; ln -s /nonexistent "$d/usr/share/test/dangling"
  echo hard >"$d/usr/share/test/hard1"; ln "$d/usr/share/test/hard1" "$d/usr/share/test/hard2"
  mkfifo "$d/usr/share/test/fifo"; mknod "$d/usr/share/test/chr-null" c 1 3
  printf '#!/bin/sh\n' >"$d/usr/bin/suid"; chmod 4755 "$d/usr/bin/suid"; mkdir -m 1777 "$d/var/tmp-sticky"
  : >"$d/usr/share/test/with space"; : >"$d/usr/share/test/-leading-dash"; : >"$d/usr/share/test/ünï©ode"; : >"$d/usr/share/test/new
line"
  truncate -s 50M "$d/usr/share/test/sparse.img"; printf x | dd of="$d/usr/share/test/sparse.img" bs=1 seek=20000000 conv=notrunc status=none
  echo cap >"$d/usr/bin/ping-like"; chmod 755 "$d/usr/bin/ping-like"
  setfattr -n user.xavier -v test-value "$d/usr/share/test/f1.txt"
  setfattr -n security.capability -v 0x0100000200200000000000000000000000000000 "$d/usr/bin/ping-like" 2>/dev/null || echo "     (note: security.capability not settable here)"
  setfacl -m u:1000:rwx,m::rwx "$d/usr/share/test/f2.txt"; mkdir "$d/opt/acl-dir"; setfacl -d -m g::rx,u:1000:rwx "$d/opt/acl-dir"
  command -v python3 >/dev/null && python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$d/usr/share/test/a.sock"
  # /boot like the board: stock kernel files, the dtb dir, extlinux, mainline payload, plus Ubuntu extras that the wipe must remove
  rnd "$d/boot/Image" 8; rnd "$d/boot/initrd" 2; rnd "$d/boot/dtb/kernel_tegra194-p2888-0001-p2822-0000.dtb" 1
  rnd "$d/boot/Image.sig" 1; rnd "$d/boot/initrd.img-5.10.216-tegra" 2; mkdir -p "$d/boot/grub"; echo x >"$d/boot/grub/grubenv"
  rnd "$d/boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1" 4; rnd "$d/boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb" 1
  printf '%s\n' "$EXTLINUX_ORIG" >"$d/boot/extlinux/extlinux.conf"
  echo 'old backup of the stock file' >"$d/boot/extlinux/extlinux.conf.xavier-orig"
}

populate_key() { # $1 = directory standing in for the running Arch key root
  local k=$1 kv
  mkdir -p "$k"/{etc/ssh/sshd_config.d,etc/sudoers.d,etc/systemd/network,etc/systemd/system/multi-user.target.wants,etc/pacman.d/gnupg,etc/xavier,usr/lib/systemd/system,usr/bin,usr/share/xavier-usb,var/cache/pacman/pkg,var/lib/pacman,var/log/journal/x,home/$FU/.ssh,boot,dev,proc,sys,run,tmp,mnt}
  ln -s usr/bin "$k/bin"; ln -s usr/bin "$k/sbin"; ln -s usr/lib "$k/lib"; ln -s ../run/systemd/resolve/stub-resolv.conf "$k/etc/resolv.conf"
  chmod 1777 "$k/tmp"
  printf 'NAME="Arch Linux ARM"\nID=archarm\nID_LIKE=arch\nPRETTY_NAME="Arch Linux ARM"\n' >"$k/etc/os-release"
  echo fixture-board >"$k/etc/hostname"; printf '127.0.0.1 localhost\n127.0.1.1 fixture-board\n' >"$k/etc/hosts"
  echo 8646cb0a8646cb0a8646cb0a8646cb0a >"$k/etc/machine-id"; chmod 444 "$k/etc/machine-id"; echo KEYMAP=us >"$k/etc/vconsole.conf"
  printf 'root:x:0:0:root:/root:/bin/bash\n%s:x:1000:1000::/home/%s:/bin/bash\n' "$FU" "$FU" >"$k/etc/passwd"
  printf 'root:!:20000::::::\n%s:$6$fixturesalt$abcdefghijklmnopqrstuvwxyz0123456789:20000:0:99999:7:::\n' "$FU" >"$k/etc/shadow"; chmod 600 "$k/etc/shadow"
  echo "$FU ALL=(ALL:ALL) NOPASSWD: ALL" >"$k/etc/sudoers.d/10-$FU"; chmod 440 "$k/etc/sudoers.d/10-$FU"
  ssh-keygen -q -t ed25519 -N '' -C arch-key -f "$k/etc/ssh/ssh_host_ed25519_key"
  printf 'PermitRootLogin no\nPasswordAuthentication no\n' >"$k/etc/ssh/sshd_config.d/10-xavier.conf"
  echo 'ssh-ed25519 AAAAarch fixture@mac' >"$k/home/$FU/.ssh/authorized_keys"; chmod 700 "$k/home/$FU/.ssh"; chmod 600 "$k/home/$FU/.ssh/authorized_keys"
  echo 'export ARCH=1' >"$k/home/$FU/.bashrc"; chown -R 1000:1000 "$k/home/$FU"
  printf '[Match]\nName=eth0 en*\n[Network]\nDHCP=ipv4\n' >"$k/etc/systemd/network/20-wired.network"
  printf '[Match]\nPath=platform-2490000.ethernet\n[Link]\nMACAddress=00:00:5e:00:53:01\n' >"$k/etc/systemd/network/10-eth0.link"
  for u in nv-update-verifier sshd systemd-networkd; do
    printf '[Unit]\nDescription=%s\n[Service]\nType=oneshot\nExecStart=/usr/bin/true\n[Install]\nWantedBy=multi-user.target\n' "$u" >"$k/usr/lib/systemd/system/$u.service"
    ln -s "/usr/lib/systemd/system/$u.service" "$k/etc/systemd/system/multi-user.target.wants/$u.service"
  done
  printf '#!/bin/sh\n' >"$k/usr/lib/systemd/systemd"; chmod 755 "$k/usr/lib/systemd/systemd"; printf '#!/bin/sh\n' >"$k/usr/bin/nvbootctrl"; chmod 755 "$k/usr/bin/nvbootctrl"
  echo 'TEGRA_BOOT_STORAGE nvme0n1' >"$k/etc/nv_boot_control.conf"
  echo trustdb >"$k/etc/pacman.d/gnupg/trustdb.gpg"; echo keyring >"$k/etc/pacman.d/gnupg/pubring.kbx"; echo sock >"$k/etc/pacman.d/gnupg/S.gpg-agent"
  rnd "$k/var/cache/pacman/pkg/big.pkg.tar.zst" 5; echo junk >"$k/tmp/junk"; echo log >"$k/var/log/journal/x/system.journal"; echo e >"$k/mnt/should-not-be-copied"
  printf 'ROOTFS_STAMP=dae71a46e0b374ce\nPARTUUID=%s\n' "$KEY_PARTUUID" >"$k/etc/xavier-usb-release"
  echo "UUID=$FIXTURE_FS_UUID / ext4 rw,noatime 0 1" >"$k/etc/fstab"
  for kv in 5.10.216-tegra 6.18.63-xavier1; do
    mkdir -p "$k/usr/lib/modules/$kv/kernel/drivers/gpu/nvgpu" "$k/usr/lib/modules/$kv/kernel/drivers/video/tegra/host/nvmap"
    echo ko1 >"$k/usr/lib/modules/$kv/kernel/drivers/gpu/nvgpu/nvgpu.ko"; echo ko2 >"$k/usr/lib/modules/$kv/kernel/drivers/video/tegra/host/nvmap/nvmap.ko"
    printf 'kernel/drivers/gpu/nvgpu/nvgpu.ko: kernel/drivers/video/tegra/host/nvmap/nvmap.ko\nkernel/drivers/video/tegra/host/nvmap/nvmap.ko:\n' >"$k/usr/lib/modules/$kv/modules.dep"
  done
  rnd "$k/usr/lib/big-lib.so" 30; ln -s big-lib.so "$k/usr/lib/libbig.so"
}

# new_world NAME [seed]: fresh image, loop device, filesystem, Ubuntu tree, reference copy, key root, test-mode environment
new_world() {
  W=$T/$1; mkdir -p "$W/m" "$W/remote" "$W/state"
  truncate -s 2G "$W/disk.img"
  sgdisk -o "$W/disk.img" >/dev/null && sgdisk -n 1:2048:0 -t 1:8300 -c 1:APP -u "1:$APP_PARTUUID" "$W/disk.img" >/dev/null
  LOOP=$(losetup -fP --show "$W/disk.img"); LOOPS+=("$LOOP"); DEV=${LOOP}p1
  udevadm settle; for _ in 1 2 3 4 5 6 7 8 9 10; do [[ -b $DEV ]] && break; sleep 0.3; done
  if [[ ${2:-} == seed ]]; then mke2fs -q -t ext4 -F -L APP -O metadata_csum_seed,orphan_file "$DEV"
  else MKE2FS_CONFIG=$MKE2FS_CONF mke2fs -q -t ext4 -F -L APP -O orphan_file "$DEV"; fi
  udevadm settle
  mount "$DEV" "$W/m"; populate_ubuntu "$W/m"; sync
  rm -rf "$W/ref"; mkdir "$W/ref"; rsync -aHAX "$W/m/" "$W/ref/" 2>/dev/null || true   # file-content reference; the root-dir SELinux xattr warning is a host artifact
  IMG_SHA=$(sha256sum "$W/m/boot/Image" | cut -d' ' -f1); INITRD_SHA=$(sha256sum "$W/m/boot/initrd" | cut -d' ' -f1)
  EXT_SHA=$(sha256sum "$W/m/boot/extlinux/extlinux.conf" | cut -d' ' -f1)
  umount "$W/m"
  cp --sparse=always "$W/disk.img" "$W/ref.img"   # block-level pristine copy: the byte-comparison reference (same fs, same SELinux behaviour)
  KEYROOT=$W/keyroot; mkdir -p "$KEYROOT"; populate_key "$KEYROOT"
  export XAVIER_MIGRATE_TESTMODE=1 XAVIER_TARGET_DEV=$DEV XAVIER_TEST_KEY_ROOT=$KEYROOT XAVIER_STATE_DIR=$W/state XAVIER_MNT=$MNTPT
  export XAVIER_TEST_ROOT_SOURCE=/dev/fixture-key XAVIER_TEST_ROOT_PARTUUID=$KEY_PARTUUID XAVIER_TEST_CMDLINE="root=PARTUUID=$KEY_PARTUUID rw rootwait"
  export XAVIER_TEST_TARGET_PARTUUID=$APP_PARTUUID XAVIER_TEST_KEY_PARTUUID=$KEY_PARTUUID
  export XAVIER_TEST_IMAGE_SHA=$IMG_SHA XAVIER_TEST_INITRD_SHA=$INITRD_SHA XAVIER_TEST_HOSTKEY_FP; XAVIER_TEST_HOSTKEY_FP=$(ssh-keygen -lf "$KEYROOT/etc/ssh/ssh_host_ed25519_key.pub" | awk '{print $2}')
  export BACKUP_DEST_DIR=$W/remote
  FS_UUID=$(blkid -s UUID -o value "$DEV")
}
end_world() { mountpoint -q "$MNTPT" && umount "$MNTPT"; losetup -d "$LOOP" 2>/dev/null; rm -f "$W/disk.img" "$W/ref.img"; }

ro_mount() { mount -o ro "$DEV" "$W/m"; }
ro_umount() { umount "$W/m"; }
# content+metadata hash of the target (read-only mount), optionally ignoring the migration marker
fs_hash() { ro_mount; (cd "$W/m" && find . -mindepth 1 -maxdepth 1 ! -name .xavier-migrate-state -printf '%P\0' | sort -z | tar --null -T - --format=posix --numeric-owner --xattrs --acls -cf - | sha256sum | cut -d' ' -f1); ro_umount; }
# differences between the pre-migration reference and the target, except the kept models (rsync -c: content, -A/-X: ACLs/xattrs)
ref_diff() {
  local rl; rl=$(losetup -fP --show -r "$W/ref.img"); LOOPS+=("$rl"); udevadm settle; mkdir -p "$W/refm"; mount -o ro,noload "${rl}p1" "$W/refm"
  ro_mount
  rsync -aHAXnc --delete --itemize-changes --exclude='/mnt/llm-models/***' --exclude='/lost+found/***' --exclude=/usr/share/test/a.sock "$W/refm/" "$W/m/" 2>&1 | awk '$2!="./"'   # "./": root-dir xattr = host SELinux label artifact of the fixture
  ro_umount; umount "$W/refm"; losetup -d "$rl"
}
fs_list() { ro_mount; find "$W/m" -xdev -mindepth 1 ! -name .xavier-migrate-state -printf '%P %y %m %u:%g %T@ %s\n' | sort; ro_umount; }
mig() { bash "$MIG" "$@"; }
bak() { bash "$BAK" "$@"; }
latest_rec() { ls -1t "$W"/state/backup-*.verified 2>/dev/null | head -n1; }
rec() { awk -F= -v k="$2" '$1==k{sub(/^[^=]*=/,""); print; exit}' "$1"; }
extfile_hash() { ro_mount; sha256sum "$W/m/boot/extlinux/extlinux.conf" | cut -d' ' -f1; ro_umount; }

# =========================================================================================================== WORLD A
echo "=== World A: happy path, rollback, second migration"
new_world A
echo "fixture: loop $DEV PARTUUID $(blkid -s PARTUUID -o value "$DEV"), fs UUID $FS_UUID"
FEATS=$(dumpe2fs -h "$DEV" 2>/dev/null | sed -n 's/^Filesystem features: *//p'); echo "fixture features: $FEATS"
check "fixture built with the board's mke2fs.conf has no metadata_csum_seed" bash -c "! echo '$FEATS' | grep -qw metadata_csum_seed"
check "fixture has orphan_file like the real APP" bash -c "echo '$FEATS' | grep -qw orphan_file"
for s in "$MIG" "$BAK" "$VER" "$HERE/common.sh" "$HERE/test_migrate_fixture.sh"; do check "bash -n $(basename "$s")" bash -n "$s"; done

# --- the real guards on this host (no test mode): a Fedora build host is not the key and /dev/loop is not the NVMe
expect_msg "production mode refuses an XAVIER_TARGET_DEV override" "only honoured in test mode" env -u XAVIER_MIGRATE_TESTMODE XAVIER_TARGET_DEV=$DEV bash "$MIG" preflight
expect_msg "production mode on a non-key host: 'not booted from the rescue key' (or no NVMe device)" "not booted from the rescue key\|is not a block device" \
  env -u XAVIER_MIGRATE_TESTMODE -u XAVIER_TARGET_DEV -u XAVIER_TEST_KEY_ROOT XAVIER_STATE_DIR=$W/state bash "$MIG" preflight
expect_msg "test mode refuses a non-loop target" "test mode accepts only /dev/loop" env XAVIER_TARGET_DEV=/dev/sdz9 bash "$MIG" preflight

# --- before any backup
expect_out "plan runs and prints the filesystem UUID" "$FS_UUID" mig plan
expect_msg "preflight without a backup record fails" "no backup record" mig preflight
expect_msg "stage-boot without --yes refuses" "add --yes" mig stage-boot
expect_msg "wipe-and-extract without a backup record refuses" "no backup record" mig wipe-and-extract --yes --confirm "$FS_UUID"

# --- backup
H0=$(fs_hash)
check "backup --dry-run" bak backup --dry-run
check "backup --dry-run changed nothing (remote empty, fs identical)" bash -c "[ -z \"\$(ls -A '$W/remote')\" ] && [ '$H0' = '$(fs_hash)' ]"
T0=$(date +%s); check "backup (tar | zstd | remote, sha256, tar --compare)" bak backup --name worldA; echo "     backup took $(( $(date +%s) - T0 )) s"
REC=$W/state/backup-worldA.verified
check "record exists with COMPARE=OK" test "$(rec "$REC" COMPARE)" = OK
echo "     record: sha256=$(rec "$REC" ARCHIVE_SHA256) bytes=$(rec "$REC" ARCHIVE_BYTES) objects=$(rec "$REC" SOURCE_OBJECTS) excludes=$(rec "$REC" EXCLUDES) fs_uuid=$(rec "$REC" FS_UUID)"
check "remote sha256 file verifies (sha256sum -c)" bash -c "cd '$W/remote/worldA' && sha256sum -c worldA.tar.zst.sha256"
check "remote record copy and manifest exist" bash -c "[ -s '$W/remote/worldA/worldA.verified' ] && [ -s '$W/remote/worldA/worldA.manifest.txt' ]"
check "fs untouched by the backup (hash identical)" test "$(fs_hash)" = "$H0"
check "backup verify (remote sha256 + size + COMPARE)" bak verify --record "$REC"
check "the models are excluded from the archive" bash -c "! zstd -dc '$W/remote/worldA/worldA.tar.zst' | tar -tf - | grep -q 'mnt/llm-models/model.gguf'"
check "the old home IS in the archive" bash -c "zstd -dc '$W/remote/worldA/worldA.tar.zst' | tar -tf - | grep -q 'home/$FU/llama.cpp-cuda122/big.bin'"
mkdir -p "$W/xcheck"; zstd -dc "$W/remote/worldA/worldA.tar.zst" | tar -x --numeric-owner --xattrs '--xattrs-include=*' --acls -C "$W/xcheck" ./usr/share/test/f1.txt ./usr/share/test/f2.txt ./opt/acl-dir ./usr/bin/ping-like ./usr/bin/suid 2>/dev/null
check "archive keeps user xattr" test "$(getfattr -n user.xavier --only-values "$W/xcheck/usr/share/test/f1.txt" 2>/dev/null)" = test-value
check "archive keeps the POSIX ACL" bash -c "getfacl -pn '$W/xcheck/usr/share/test/f2.txt' | grep -q 'user:1000:rwx'"
check "archive keeps the default ACL" bash -c "getfacl -pn '$W/xcheck/opt/acl-dir' | grep -q 'default:user:1000:rwx'"
check "archive keeps security.capability (if the fixture could set it)" bash -c "if getfattr -n security.capability '$W/m/../ref/usr/bin/ping-like' >/dev/null 2>&1; then getfattr -n security.capability '$W/xcheck/usr/bin/ping-like' >/dev/null 2>&1; else true; fi"
check "archive keeps the setuid bit" test "$(stat -c %a "$W/xcheck/usr/bin/suid")" = 4755

check "preflight passes" mig preflight
check "preflight --recheck-remote passes" mig preflight --recheck-remote
expect_out "plan shows the extlinux diff" "DEFAULT arch-usb" mig plan

# --- stage-boot
H1=$(fs_hash); check "stage-boot --dry-run" mig stage-boot --dry-run; check "stage-boot --dry-run changed nothing" test "$(fs_hash)" = "$H1"
check "stage-boot --yes" mig stage-boot --yes
check "stage-boot.done and boot payload copy exist on the key" bash -c "[ -s '$W/state/stage-boot.done' ] && [ -s '$W/state/boot-payload.tar' ] && [ -s '$W/state/boot-payload.sha256' ]"
ro_mount; EXT=$W/m/boot/extlinux/extlinux.conf
check "extlinux DEFAULT is arch-usb" test "$(awk '/^DEFAULT/{print $2}' "$EXT")" = arch-usb
check "extlinux keeps the TIMEOUT and the MENU TITLE" bash -c "grep -qx 'TIMEOUT 30' '$EXT' && grep -qx 'MENU TITLE L4T boot options' '$EXT'"
check "extlinux label order primary, arch-usb, L1, L2" test "$(awk '/^LABEL/{printf "%s ", $2}' "$EXT")" = "primary arch-usb arch-mainline-L1 arch-mainline-L2 "
check "primary + arch-usb blocks are byte-identical to the original" bash -c "diff <(sed -n '/^LABEL primary/,/^# END xavier-arch-usb/p' '$W/ref/boot/extlinux/extlinux.conf') <(sed -n '/^LABEL primary/,/^# END xavier-arch-usb/p' '$EXT')"
check "mainline labels boot the NVMe PARTUUID, not the key" bash -c "[ \"\$(grep -c 'root=PARTUUID=$APP_PARTUUID' '$EXT')\" = 2 ] && [ \"\$(grep -c 'root=PARTUUID=$KEY_PARTUUID' '$EXT')\" = 1 ]"
check "mainline menu labels say (NVMe," bash -c "[ \"\$(grep -c 'MENU LABEL Arch Linux ARM (NVMe,' '$EXT')\" = 2 ]"
check "premigrate copy of extlinux.conf == original" test "$(sha256sum "$W/m/boot/extlinux/extlinux.conf.ubuntu-premigrate" | cut -d' ' -f1)" = "$EXT_SHA"
expect_out "the repo's own parser (apply_extlinux_label.sh status) reads the new file" "arch-usb" bash "$REPO/xavier_os/scripts/usb/apply_extlinux_label.sh" status --extlinux "$EXT"
ro_umount
check "no metadata_csum_seed after stage-boot" bash -c "! dumpe2fs -h '$DEV' 2>/dev/null | grep -i '^Filesystem features' | grep -qw metadata_csum_seed"
check "journal clean after stage-boot (UEFI cannot replay one)" bash -c "! dumpe2fs -h '$DEV' 2>/dev/null | grep -i '^Filesystem features' | grep -qw needs_recovery"
EXT_TRIAL=$(extfile_hash); check "stage-boot is idempotent (second run, same extlinux.conf)" mig stage-boot --yes; check "  extlinux.conf unchanged by the second run" test "$(extfile_hash)" = "$EXT_TRIAL"

# --- wipe-and-extract
expect_msg "wipe: missing --confirm" "needs --confirm" mig wipe-and-extract --yes
expect_msg "wipe: wrong --confirm" "is not the UUID" mig wipe-and-extract --yes --confirm 00000000-0000-0000-0000-000000000000
expect_msg "wipe: missing --yes" "add --yes" mig wipe-and-extract --confirm "$FS_UUID"
H2=$(fs_hash); check "wipe-and-extract --dry-run" mig wipe-and-extract --dry-run; check "wipe-and-extract --dry-run changed nothing" test "$(fs_hash)" = "$H2"
T0=$(date +%s); check "wipe-and-extract --yes --confirm UUID" mig wipe-and-extract --yes --confirm "$FS_UUID"; echo "     wipe+clone took $(( $(date +%s) - T0 )) s"
ro_mount; M=$W/m
check "phase marker says extracted" test "$(rec "$M/.xavier-migrate-state" STATE)" = extracted
check "models kept byte-identical" cmp "$M/mnt/llm-models/model.gguf" "$W/ref/mnt/llm-models/model.gguf"
check "Ubuntu home kept as /home/$OLDH (content + owner)" bash -c "cmp '$M/home/$OLDH/llama.cpp-cuda122/big.bin' '$W/ref/home/$FU/llama.cpp-cuda122/big.bin' && [ \"\$(stat -c %u '$M/home/$OLDH/.bashrc')\" = 1000 ]"
check "the Arch $FU home came from the key" grep -q 'ARCH=1' "$M/home/$FU/.bashrc"
check "Ubuntu is gone (no apt/dpkg/lsb-release/debian_version, no Ubuntu ssh key)" bash -c "[ ! -e '$M/etc/apt' ] && [ ! -e '$M/var/lib/dpkg' ] && [ ! -e '$M/etc/lsb-release' ] && [ ! -e '$M/etc/debian_version' ] && [ ! -e '$M/var/lib/docker' ] && ! grep -q ubuntu-host-key '$M/etc/ssh/ssh_host_ed25519_key.pub'"
check "the ENTIRE /boot survived (every file identical to before, only extlinux/ changed by stage-boot)" bash -c "diff -r -x extlinux '$W/ref/boot' '$M/boot' && [ -e '$M/boot/Image.sig' ] && [ -e '$M/boot/grub/grubenv' ]"
check "stock Image/initrd byte-identical to the originals" bash -c "cmp '$M/boot/Image' '$W/ref/boot/Image' && cmp '$M/boot/initrd' '$W/ref/boot/initrd' && cmp -s '$M/boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1' '$W/ref/boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1'"
check "extlinux.conf still the trial file (DEFAULT arch-usb)" test "$(awk '/^DEFAULT/{print $2}' "$M/boot/extlinux/extlinux.conf")" = arch-usb
check "machine state of the key was NOT cloned (pkg cache, tmp, journal, mnt/*, gpg socket, boot/*)" bash -c "[ ! -e '$M/var/cache/pacman/pkg/big.pkg.tar.zst' ] && [ ! -e '$M/tmp/junk' ] && [ ! -e '$M/var/log/journal/x' ] && [ ! -e '$M/mnt/should-not-be-copied' ] && [ ! -e '$M/etc/pacman.d/gnupg/S.gpg-agent' ]"
check "the Arch tree is complete (modules, units, keys, symlinks)" bash -c "[ -s '$M/usr/lib/modules/5.10.216-tegra/modules.dep' ] && [ -L '$M/bin' ] && [ -L '$M/lib' ] && cmp '$M/usr/lib/big-lib.so' '$KEYROOT/usr/lib/big-lib.so' && [ \"\$(readlink '$M/usr/lib/libbig.so')\" = big-lib.so ]"
check "pseudo-fs mount points exist (proc sys dev run tmp 1777)" bash -c "[ -d '$M/proc' ] && [ -d '$M/sys' ] && [ -d '$M/dev' ] && [ -d '$M/run' ] && [ \"\$(stat -c %a '$M/tmp')\" = 1777 ]"
ro_umount
check "e2fsck -fn clean after the clone" e2fsck -fn "$DEV"
expect_out "wipe-and-extract resumes when run again (phase extracted)" "resuming" mig wipe-and-extract --yes --confirm "$FS_UUID"

# --- fixup + verify
expect_msg "verify before fixup fails (phase not fixed)" "phase is 'extracted'" mig verify
check "fixup --dry-run" mig fixup --dry-run
check "fixup --yes" mig fixup --yes
ro_mount
check "fstab mounts / by the NVMe filesystem UUID" grep -q "^UUID=$FS_UUID  *[/] " "$W/m/etc/fstab"
check "key release stamp gone, nvme stamp written" bash -c "[ ! -e '$W/m/etc/xavier-usb-release' ] && grep -q XAVIER_NVME_MIGRATED '$W/m/etc/xavier-nvme-release' && grep -q 'UBUNTU_BACKUP_SHA256=$(rec "$REC" ARCHIVE_SHA256)' '$W/m/etc/xavier-nvme-release'"
check "backup record copied into the new rootfs" test -s "$W/m/var/lib/xavier-migrate/backup-worldA.verified"
check "ssh host key = the key's (same fingerprint)" test "$(ssh-keygen -lf "$W/m/etc/ssh/ssh_host_ed25519_key.pub" | awk '{print $2}')" = "$XAVIER_TEST_HOSTKEY_FP"
check "nv-update-verifier enabled (offline symlink)" systemctl --root="$W/m" is-enabled nv-update-verifier.service
ro_umount
fs_list >"$W/list1"; HF1=$(fs_hash); check "fixup is idempotent (second run)" mig fixup --yes; fs_list >"$W/list2"; check "  second fixup changed no file" test "$(fs_hash)" = "$HF1"
[[ $(cat "$W/list1") == "$(cat "$W/list2")" ]] || diff "$W/list1" "$W/list2" | head -8 | sed 's/^/     | /'
check "verify --deep" mig verify --deep
check "e2fsck -fn clean after fixup" e2fsck -fn "$DEV"
check "dumpe2fs: no metadata_csum_seed after the whole migration" bash -c "! dumpe2fs -h '$DEV' 2>/dev/null | grep -i '^Filesystem features' | grep -qw metadata_csum_seed"
check "the filesystem UUID did not change (no mkfs)" test "$(blkid -s UUID -o value "$DEV")" = "$FS_UUID"
check "the partition PARTUUID did not change" test "$(blkid -s PARTUUID -o value "$DEV")" = "$APP_PARTUUID"
check "a completed migration is not wiped again" bash -c "bash '$MIG' wipe-and-extract --yes --confirm '$FS_UUID' 2>&1 | grep -q 'already a migrated Arch system'"

# --- post-boot checklist, static part, on the mounted result
ro_mount
expect_out "verify_nvme_arch.sh --static passes on the migrated tree" " pass, 0 fail," bash "$VER" --static --root "$W/m" --kernel stock; ((VERBOSE)) && sed 's/^/     | /' "$T/last.out"
ro_umount
ro_mount; chmod u+w "$W/m/etc" 2>/dev/null; mount -o remount,rw "$W/m"; echo 'ID=ubuntu' >"$W/m/etc/os-release"; mkdir -p "$W/m/etc/apt"; mount -o remount,ro "$W/m"
expect_msg "verify_nvme_arch.sh --static fails on an Ubuntu-looking tree" "FAIL" bash "$VER" --static --root "$W/m" --kernel stock
mount -o remount,rw "$W/m"; rm -rf "$W/m/etc/apt"; printf 'NAME="Arch Linux ARM"\nID=archarm\nID_LIKE=arch\nPRETTY_NAME="Arch Linux ARM"\n' >"$W/m/etc/os-release"; ro_umount

# --- set-default
expect_msg "set-default primary from the key is refused" "only from a system that booted from the NVMe" mig set-default primary --yes
expect_msg "set-default needs --yes" "add --yes" mig set-default primary
expect_msg "set-default of an unknown label" "not in" mig set-default nosuchlabel --yes
HERE_ROOT=$W/here; mkdir -p "$HERE_ROOT"; mount "$DEV" "$HERE_ROOT"
EXT_BEFORE=$(cat "$HERE_ROOT/boot/extlinux/extlinux.conf")
expect_out "set-default primary from the NVMe-booted system (simulated root)" "DEFAULT is now 'primary' (menu digit 0)" env XAVIER_TEST_ROOT_PARTUUID=$APP_PARTUUID XAVIER_TEST_HERE_ROOT=$HERE_ROOT bash "$MIG" set-default primary --yes; ((VERBOSE)) && sed 's/^/     | /' "$T/last.out"
check "only the DEFAULT line changed" bash -c "[ \"\$(diff <(echo \"\$1\") '$HERE_ROOT/boot/extlinux/extlinux.conf' | grep -c '^[<>]')\" = 2 ] && grep -qx 'DEFAULT primary' '$HERE_ROOT/boot/extlinux/extlinux.conf'" _ "$EXT_BEFORE"
umount "$HERE_ROOT"
check "verify still passes with DEFAULT primary" mig verify
expect_out "set-default arch-usb from the key (back to the trial layout)" "DEFAULT is now 'arch-usb'" mig set-default arch-usb --yes

# --- rollback --boot-only
ro_mount; rm -f "$W/m/boot/Image" 2>/dev/null; ro_umount
mount "$DEV" "$W/m"; rm -f "$W/m/boot/Image" "$W/m/boot/extlinux/extlinux.conf"; umount "$W/m"
check_fail "verify detects the damaged boot payload" mig verify
check "rollback --boot-only --yes" mig rollback --boot-only --yes
ro_mount; check "boot-only restored Image and the pre-stage extlinux.conf byte-identically" bash -c "cmp '$W/m/boot/Image' '$W/ref/boot/Image' && cmp '$W/m/boot/extlinux/extlinux.conf' '$W/ref/boot/extlinux/extlinux.conf'"; ro_umount

# --- rollback --full (restore Ubuntu from the archive) and byte comparison against the pre-migration copy
expect_msg "rollback --full without --confirm refuses" "needs --confirm" mig rollback --full --yes
expect_msg "rollback --full without --yes refuses" "add --yes" mig rollback --full --confirm "$FS_UUID"
check "rollback --full --dry-run" mig rollback --full --dry-run
T0=$(date +%s); check "rollback --full --yes --confirm UUID" mig rollback --full --yes --confirm "$FS_UUID"; echo "     restore took $(( $(date +%s) - T0 )) s"
DIFF=$(ref_diff); check "RESTORED TREE IS BYTE-IDENTICAL to the pre-migration copy (rsync -aHAXnc: content, owner, mode, xattr, ACL, links)" test -z "$DIFF"
[[ -z $DIFF ]] || echo "$DIFF" | head -10 | sed 's/^/     | /'
ro_mount; check "kept models untouched by backup/migrate/restore" cmp "$W/m/mnt/llm-models/model.gguf" "$W/ref/mnt/llm-models/model.gguf"
check "Ubuntu extlinux.conf (DEFAULT primary) restored, hash == original" test "$(sha256sum "$W/m/boot/extlinux/extlinux.conf" | cut -d' ' -f1)" = "$EXT_SHA"
check "no migration marker, Ubuntu os-release back" bash -c "[ ! -e '$W/m/.xavier-migrate-state' ] && grep -q ubuntu '$W/m/etc/os-release'"
check "special files restored (fifo, device node, setuid, sparse size, hard link, ACL, xattr)" bash -c "[ -p '$W/m/usr/share/test/fifo' ] && [ -c '$W/m/usr/share/test/chr-null' ] && [ \"\$(stat -c %a '$W/m/usr/bin/suid')\" = 4755 ] && [ \"\$(stat -c %s '$W/m/usr/share/test/sparse.img')\" = 52428800 ] && [ \"\$(stat -c %i '$W/m/usr/share/test/hard1')\" = \"\$(stat -c %i '$W/m/usr/share/test/hard2')\" ] && getfacl -pn '$W/m/usr/share/test/f2.txt' | grep -q 'user:1000:rwx' && [ \"\$(getfattr -n user.xavier --only-values '$W/m/usr/share/test/f1.txt')\" = test-value ]"
ro_umount
check "e2fsck -fn clean after the restore" e2fsck -fn "$DEV"
check "restored fs has no metadata_csum_seed" bash -c "! dumpe2fs -h '$DEV' 2>/dev/null | grep -i '^Filesystem features' | grep -qw metadata_csum_seed"

# --- the whole migration again on the restored board (rollback must leave a re-runnable state)
check "preflight after the rollback" mig preflight
check "2nd migration: stage-boot" mig stage-boot --yes
check "2nd migration: wipe-and-extract" mig wipe-and-extract --yes --confirm "$FS_UUID"
check "2nd migration: fixup" mig fixup --yes
check "2nd migration: verify --deep" mig verify --deep
end_world

# =========================================================================================================== WORLD B
echo "=== World B: guards"
new_world B
check "backup B (no remote compare: --no-compare)" bak backup --name worldB-nocmp --no-compare
expect_msg "a COMPARE=SKIPPED record is refused by migrate" "never verified" mig preflight
check "backup B (full)" bak backup --name worldB
check "preflight with the full record passes" mig preflight --record "$W/state/backup-worldB.verified"
expect_msg "backup refuses to overwrite an existing archive name" "already exists" bak backup --name worldB
expect_msg "backup refuses when the remote has too little space" "remote free space" env BACKUP_DEST_DIR=/proc/self/fdinfo bash "$BAK" backup --name worldB-space --dry-run
# the root device is the target
expect_msg "running root IS the target device" "IS the target device" env XAVIER_TEST_ROOT_SOURCE=$DEV bash "$MIG" preflight
expect_msg "running root is not the key (PARTUUID of the NVMe)" "not booted from the rescue key" env XAVIER_TEST_ROOT_PARTUUID=$APP_PARTUUID bash "$MIG" preflight
expect_msg "cmdline without the key's root=" "does not carry root=PARTUUID" env XAVIER_TEST_CMDLINE='root=/dev/nvme0n1p1 rw' bash "$MIG" preflight
expect_msg "unknown target PARTUUID is refused" "PARTUUID is" env XAVIER_TEST_TARGET_PARTUUID=$OTHER_PARTUUID bash "$MIG" preflight
expect_msg "target too small for the NVMe APP" "not the NVMe APP" env XAVIER_TEST_MIN_TARGET_BYTES=$((8 * 1024 ** 3)) bash "$MIG" preflight
# mounts
mkdir -p "$W/other"; mount -o ro "$DEV" "$W/other"
expect_msg "target mounted elsewhere is refused" "is mounted at" mig preflight
expect_msg "backup refuses a mounted target" "is mounted at" bak backup --name worldB-mounted
umount "$W/other"
mkdir -p "$MNTPT"; mount -t tmpfs tmpfs "$MNTPT"; mkdir "$MNTPT/sub"; mount -t tmpfs tmpfs "$MNTPT/sub"
expect_msg "a mounted subtree below the mountpoint is refused" "mounted on or below" mig preflight
umount "$MNTPT/sub"; umount "$MNTPT"
# key sanity
mv "$KEYROOT/etc/ssh/ssh_host_ed25519_key.pub" "$W/hk.pub"; ssh-keygen -q -t ed25519 -N '' -f "$W/otherkey"; cp "$W/otherkey.pub" "$KEYROOT/etc/ssh/ssh_host_ed25519_key.pub"
expect_msg "source with a different ssh host key is refused" "expected SHA256" mig preflight
mv "$W/hk.pub" "$KEYROOT/etc/ssh/ssh_host_ed25519_key.pub"
mv "$KEYROOT/usr/lib/systemd/system/nv-update-verifier.service" "$W/nvu.service"
expect_msg "source without nv-update-verifier is refused" "lacks nv-update-verifier" mig preflight
mv "$W/nvu.service" "$KEYROOT/usr/lib/systemd/system/nv-update-verifier.service"
touch "$KEYROOT/var/lib/pacman/db.lck"; expect_msg "pacman lock refuses" "pacman database lock" mig preflight; rm -f "$KEYROOT/var/lib/pacman/db.lck"
check "preflight green again" mig preflight
# stage-boot guards
expect_msg "wipe without stage-boot is refused" "stage-boot has not been run" mig wipe-and-extract --yes --confirm "$FS_UUID"
expect_msg "an unpinned stock Image without the stock kernel banner is refused by preflight" "is not the stock kernel" env XAVIER_TEST_IMAGE_SHA= XAVIER_TEST_INITRD_SHA= bash "$MIG" preflight
expect_msg "an unexpected stock Image is refused by stage-boot" "boot files are not what the migration expects" env XAVIER_TEST_IMAGE_SHA=$(printf '0%.0s' {1..64}) bash "$MIG" stage-boot --yes
# the target was written after the backup
mount "$DEV" "$W/m"; echo later >"$W/m/written-after-backup"; umount "$W/m"
expect_msg "target written after the backup: preflight refuses" "was written after the backup" mig preflight
expect_msg "target written after the backup: stage-boot refuses" "was written after the backup" mig stage-boot --yes
check "...and nothing was changed by the refused stage-boot" bash -c "! ls '$W/state/stage-boot.done' 2>/dev/null"
# tampered archive
cp "$W/remote/worldB/worldB.tar.zst" "$W/archive.orig"
printf '\xff\xfe\xfd' | dd of="$W/remote/worldB/worldB.tar.zst" bs=1 seek=4096 conv=notrunc status=none
expect_msg "backup verify detects a flipped byte" "THE BACKUP IS NOT INTACT" bak verify --record "$W/state/backup-worldB.verified"
cp "$W/archive.orig" "$W/remote/worldB/worldB.tar.zst"; check "backup verify passes again after restoring the archive" bak verify --record "$W/state/backup-worldB.verified"
# a bad archive stops a rollback BEFORE anything is wiped
mount "$DEV" "$W/m"; rm -f "$W/m/written-after-backup"; umount "$W/m"
cp "$W/remote/worldB/worldB.tar.zst" "$W/archive.orig"; printf '\xff\xfe\xfd' | dd of="$W/remote/worldB/worldB.tar.zst" bs=1 seek=4096 conv=notrunc status=none
HB=$(fs_hash); expect_msg "rollback --full with a damaged archive refuses before wiping" "not intact" mig rollback --full --yes --confirm "$FS_UUID" --record "$W/state/backup-worldB.verified"
check "...and the filesystem was not modified" test "$(fs_hash)" = "$HB"
cp "$W/archive.orig" "$W/remote/worldB/worldB.tar.zst"
# phase 'other'
mount "$DEV" "$W/m"; printf 'ID=archarm\n' >"$W/m/etc/os-release"; umount "$W/m"
expect_msg "target that is neither Ubuntu nor a migration is refused" "phase 'other'" mig stage-boot --yes --record "$W/state/backup-worldB.verified"
end_world

# =========================================================================================================== WORLD C
echo "=== World C: interruption and resume"
new_world C
check "backup C" bak backup --name worldC
check "stage-boot C" mig stage-boot --yes
expect_msg "crash injected right after the marker" "test crash injected after step 'marker'" env XAVIER_TEST_CRASH_AFTER=marker bash "$MIG" wipe-and-extract --yes --confirm "$FS_UUID"
ro_mount; check "marker says wiping, Ubuntu still intact" bash -c "[ \"\$(awk -F= '\$1==\"STATE\"{print \$2}' '$W/m/.xavier-migrate-state')\" = wiping ] && [ -e '$W/m/etc/apt' ]"; ro_umount
check "the crashed run left nothing mounted" bash -c "! findmnt -rn -S '$DEV'"
expect_msg "crash injected right after the wipe" "test crash injected after step 'wiped'" env XAVIER_TEST_CRASH_AFTER=wiped bash "$MIG" wipe-and-extract --yes --confirm "$FS_UUID"
ro_mount; check "after the wipe: Ubuntu is gone, boot payload + models + old home survive" bash -c "[ ! -e '$W/m/etc/apt' ] && [ -s '$W/m/boot/Image' ] && [ -s '$W/m/mnt/llm-models/model.gguf' ] && [ -d '$W/m/home/$OLDH' ] && [ ! -e '$W/m/usr/bin/apt' ]"; ro_umount
check "preflight in the interrupted state is phase-aware (passes, notes the phase)" mig preflight
check "wipe-and-extract resumes and finishes" mig wipe-and-extract --yes --confirm "$FS_UUID"
check "fixup after the resume" mig fixup --yes
check "verify --deep after the resume" mig verify --deep
# now interrupt a second migration after the wipe and roll back instead
check "rollback --full from the finished state" mig rollback --full --yes --confirm "$FS_UUID"
DIFF=$(ref_diff); check "World C: restored tree byte-identical to the reference" test -z "$DIFF"
check "stage + crash after the wipe again" bash -c "bash '$MIG' stage-boot --yes >/dev/null 2>&1; ! XAVIER_TEST_CRASH_AFTER=wiped bash '$MIG' wipe-and-extract --yes --confirm '$FS_UUID' >/dev/null 2>&1"
mount "$DEV" "$W/m"; echo 'dirty' >"$W/m/dirty-file"; umount "$W/m"
check "rollback --full from a crashed, half-wiped state (journal/dirt included)" mig rollback --full --yes --confirm "$FS_UUID"
DIFF=$(ref_diff); check "World C: byte-identical again after rollback from the half-wiped state" test -z "$DIFF"
end_world

# =========================================================================================================== WORLD D
echo "=== World D: filesystem with metadata_csum_seed (UEFI-unreadable)"
new_world D seed
check "fixture D really has metadata_csum_seed" bash -c "dumpe2fs -h '$DEV' 2>/dev/null | grep -i '^Filesystem features' | grep -qw metadata_csum_seed"
expect_msg "backup refuses a filesystem UEFI cannot read" "metadata_csum_seed" bak backup --name worldD
expect_msg "preflight refuses it too" "metadata_csum_seed" mig preflight
end_world

echo
echo "RESULT: $PASS passed, $FAIL failed"
((FAIL == 0))
