#!/usr/bin/env bash
# stage_fsfix_initramfs.sh - clear ext4 `metadata_csum_seed` on the NVMe/eMMC rootfs offline.
#
# Purpose: NVIDIA's UEFI Ext4Dxe cannot mount ext4 with metadata_csum_seed (incompat 0x2000;
#   "[ext4] Unsupported features 2000"), so L4TLauncher never finds boot/extlinux/extlinux.conf and
#   falls back to the kernel/boot.img partition. Fedora 44 mke2fs (flash host) enables that feature.
#   See docs/decisions/0007-ext4-csum-seed-uefi.md and docs/research/omarchy-port/07-phase-c-prep.md.
# Why: extlinux edits (Arch USB label) are ignored until UEFI can read the rootfs.
# How: stage Arch e2fsprogs 1.47 + libs into /run/initramfs, then `systemctl reboot`: systemd-shutdown
#   pivots into /run/initramfs after unmounting the real root and runs /run/initramfs/shutdown, which
#   runs tune2fs/e2fsck on the unmounted devices and reboots. Refuses to touch a device that is still mounted.
# Usage (on the board, as root):
#   sudo bash stage_fsfix_initramfs.sh stage    # build /run/initramfs from /srv/alarm/root (Arch rootfs)
#   sudo bash stage_fsfix_initramfs.sh test     # run the staged script in test mode (never writes a device)
#   sudo bash stage_fsfix_initramfs.sh clean    # remove /run/initramfs
#   then: sudo systemctl reboot   (watch the serial console)
# Idempotent: stage re-creates /run/initramfs; /run is tmpfs so nothing persists across boots (one-shot).
# Owner: Main agent (Phase C). Env: ARCH_ROOT (default /srv/alarm/root), DEVICES (default "/dev/nvme0n1p1 /dev/mmcblk0p1").
set -euo pipefail

ARCH_ROOT="${ARCH_ROOT:-/srv/alarm/root}"
DEVICES="${DEVICES:-/dev/nvme0n1p1 /dev/mmcblk0p1}"
DEST=/run/initramfs
BINS="bash e2fsck tune2fs dumpe2fs sync umount mount grep cat sleep tail"

need_root() { [ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }; }

stage() {
  need_root
  [ -x "$ARCH_ROOT/usr/bin/tune2fs" ] || { echo "no $ARCH_ROOT/usr/bin/tune2fs" >&2; exit 1; }
  rm -rf "$DEST"; mkdir -p "$DEST/usr/bin" "$DEST/usr/lib" "$DEST/proc" "$DEST/sys" "$DEST/dev" "$DEST/run" "$DEST/tmp" "$DEST/oldroot"
  ln -s usr/bin "$DEST/bin"; ln -s usr/bin "$DEST/sbin"; ln -s usr/lib "$DEST/lib"
  local f libs
  libs=$(mktemp)
  for b in $BINS; do
    cp -a "$ARCH_ROOT/usr/bin/$b" "$DEST/usr/bin/$b"
    # resolve libraries with the Arch loader (host ldd would use Ubuntu's libc)
    "$ARCH_ROOT/usr/lib/ld-linux-aarch64.so.1" --library-path "$ARCH_ROOT/usr/lib" --list "$ARCH_ROOT/usr/bin/$b" 2>/dev/null \
      | awk '/=> \//{print $3}' >> "$libs"
  done
  sort -u "$libs" | while read -r f; do
    [ -e "$f" ] || continue
    cp -aL "$f" "$DEST/usr/lib/$(basename "$f")"
  done
  cp -aL "$ARCH_ROOT/usr/lib/ld-linux-aarch64.so.1" "$DEST/usr/lib/ld-linux-aarch64.so.1"
  rm -f "$libs"
  cat > "$DEST/shutdown" <<EOF
#!/bin/bash
# one-shot: runs in /run/initramfs after systemd-shutdown unmounted the real root.
export PATH=/usr/bin
TESTMODE=\${XAVIER_FSFIX_TEST:-0}
[ -c /dev/null ] || mount -t devtmpfs devtmpfs /dev 2>/dev/null
# /dev/console follows the LAST console= (tty0, the display); the serial console is ttyTCU0.
if [ "\$TESTMODE" != 1 ]; then
  CON=/dev/ttyTCU0; [ -c "\$CON" ] || CON=/dev/console
  exec >"\$CON" 2>&1 </dev/null
fi
echo "XAVIER-FSFIX: start (\$*)"
mount -t proc proc /proc 2>/dev/null; mount -t sysfs sys /sys 2>/dev/null
DEVICES="$DEVICES"
# systemd 245 leaves the old root mounted (ro) at /oldroot; unmounting it is this script's job.
if grep -q " /oldroot" /proc/self/mountinfo; then
  echo "XAVIER-FSFIX: unmounting /oldroot"
  umount -R /oldroot 2>&1 || echo "XAVIER-FSFIX: umount -R /oldroot failed rc=\$?"
  grep " /oldroot" /proc/self/mountinfo
fi
for dev in \$DEVICES; do
  echo "XAVIER-FSFIX: == \$dev"
  # /proc/mounts shows the live root as /dev/root, so compare major:minor against mountinfo instead.
  mm=\$(cat "/sys/class/block/\${dev#/dev/}/dev" 2>/dev/null)
  if [ -z "\$mm" ] || grep -q " \$mm " /proc/self/mountinfo; then
    echo "XAVIER-FSFIX: \$dev (\$mm) mounted or unknown, SKIP"; grep " \$mm " /proc/self/mountinfo; continue
  fi
  if ! dumpe2fs -h "\$dev" 2>/dev/null | grep -q metadata_csum_seed; then
    echo "XAVIER-FSFIX: \$dev has no metadata_csum_seed, nothing to do"; continue
  fi
  if [ "\$TESTMODE" = 1 ]; then echo "XAVIER-FSFIX: TEST: would clear on \$dev"; e2fsck -fn "\$dev" | tail -2; continue; fi
  e2fsck -fp "\$dev"; rc=\$?
  echo "XAVIER-FSFIX: pre-fsck rc=\$rc"
  if [ \$rc -ge 4 ]; then echo "XAVIER-FSFIX: fsck failed, NOT changing \$dev"; continue; fi
  tune2fs -O ^metadata_csum_seed "\$dev"; echo "XAVIER-FSFIX: tune2fs rc=\$?"
  e2fsck -fp "\$dev"; echo "XAVIER-FSFIX: post-fsck rc=\$?"
  dumpe2fs -h "\$dev" 2>/dev/null | grep -i "features"
done
sync
echo "XAVIER-FSFIX: done, rebooting"
[ "\$TESTMODE" = 1 ] && exit 0
echo 1 > /proc/sys/kernel/sysrq
sleep 2
echo b > /proc/sysrq-trigger
sleep 30
EOF
  chmod 0755 "$DEST/shutdown"
  echo "staged $DEST: $(du -sh "$DEST" | cut -f1), $(find "$DEST/usr/lib" -type f | wc -l) libs"
}

test_run() {
  need_root
  [ -x "$DEST/shutdown" ] || { echo "stage first" >&2; exit 1; }
  # private mount namespace; test mode never writes a device
  unshare -m sh -c "mount --bind /dev $DEST/dev && XAVIER_FSFIX_TEST=1 chroot $DEST /bin/bash /shutdown test" || true
}

case "${1:-}" in
  stage) stage ;;
  test) test_run ;;
  clean) need_root; rm -rf "$DEST"; echo removed ;;
  *) sed -n '2,20p' "$0"; exit 2 ;;
esac
