#!/usr/bin/env bash
# image.sh - `xavier-os flash-plan` (flash a bare board with NVIDIA's BSP) and `xavier-os image` (Arch USB key + NVMe migration). SOURCED.
# Purpose: print the exact commands for the user's own values (user name, hostname, ssh key, USB device, board name); run the host-side ones only with --yes.
# Why: every flash/format step is destructive and partly physical (recovery mode, cold power-cycle). The Makefile already prints these plans for the authors' own
#   machine (make flash-plan|image-key|nvme); this is the same sequence with values from the user's config, plus an honest list of the places where the
#   underlying scripts still assume the authors' board (docs/ship/DEVELOPER.md section 1). NOTHING here has been exercised by us on a second board: [UNTESTED].
# Owner: ShipInstaller.

help_flash_plan() {
  cat <<EOF
Usage: $XOS_PROG flash-plan [--emmc] [--yes] [--dry-run]

Flash a BARE Jetson AGX Xavier (no L4T R35.6.5 yet, or a board you want to start over) with NVIDIA's Jetson Linux R35.6.5 BSP, rootfs on the NVMe.
Prints the plan with your values and runs nothing. With --yes the host-side steps run in order (stopping at the first failure):
    fetch the BSP (--accept-nvidia-eula is NOT implied: the licence prompt applies), extract it + create user '$XOS_USER' (scripts/flash/extract_bsp.sh),
    preflight (scripts/flash/preflight_host.sh --strict), flash (scripts/flash/flash_xavier.sh --nvme).
The board must already be in USB recovery mode (power off, hold RECOVERY, press and release POWER, release RECOVERY; 'lsusb' shows 0955:7019). The user password for the
sample rootfs is read from the environment (DEFAULT_PASSWORD), never from the config file and never printed.

  --emmc     flash rootfs + bootloader to the eMMC instead of the NVMe (fallback; the rest of the project assumes the NVMe)
  --yes      execute the plan (DESTROYS the contents of the board's NVMe/eMMC)
  --dry-run  with --yes: print the commands, run none

[UNTESTED] on any board other than the authors'. A flash that fails half-way leaves a board in recovery mode, not a brick (it can be flashed again).
EOF
}

help_image() {
  cat <<EOF
Usage: $XOS_PROG image [--yes] [--dry-run]

The path from a flashed board to the Arch Linux ARM system: write the Arch rescue/bootstrap USB key on this machine, boot the board from it, migrate the NVMe to Arch.
Prints the full plan with your values. With --yes only the host-side, non-physical part runs (stock module tar, public key, prepare_usb.sh --yes on XOS_USB_DEVICE).
The board-side steps (extlinux label, boot from the key, backup, migration) are always printed, never run from here: they need a person at the board.

Needs: '$XOS_PROG build' finished (rootfs tree), the BSP extracted (flash-plan), XOS_USB_DEVICE (a whole USB disk such as /dev/sdX; its contents are destroyed),
XOS_SSH_PUBKEY, XOS_BOARD_HOST for the on-board steps.

[UNTESTED] on any board other than the authors'. The scripts take your values from the config (docs/ship/DEVELOPER.md section 2.2); read 'CAVEATS' in the output.
EOF
}

# bsp_names: dest file names of the BSP rows, one per line
image_bsp_names() { xos_lock_rows '^bsp$' | cut -f7; }

image_caveats() {
  cat <<'EOF'

CAVEATS for a second person (the steps below were run by the authors on one board only; docs/ship/DEVELOPER.md section 1):
  1. scripts/usb/prepare_usb.sh writes ONE whole USB disk that you name (--device, XOS_USB_DEVICE, or a by-id glob XOS_USB_BYID); it refuses a mounted disk, a non-USB disk, the
     system disk and a size outside XOS_USB_MIN_GIB..XOS_USB_MAX_GIB (default 14..2048 GiB).
  2. scripts/migrate/* run ON THE BOARD from the key, as root, with no config file there: pass any pins in their environment (XOS_TARGET_PARTUUID, XOS_KEY_PARTUUID,
     XOS_STOCK_IMAGE_SHA, XOS_STOCK_INITRD_SHA, XOS_HOSTKEY_FP); unpinned they detect the target and require the stock kernel banner. They only act on /dev/nvme0n1p1 of at least
     XOS_MIN_TARGET_GIB (default 64) GiB.
  3. scripts/flash/extract_bsp.sh creates the account XOS_USER (or --user / DEFAULT_USER) and seeds XOS_SSH_PUBKEY into it; without a key you log in with DEFAULT_PASSWORD or the serial console.
  4. scripts/migrate/backup_ubuntu_rootfs.sh streams the backup to an ssh host that YOU name (--dest, BACKUP_DEST_HOST or XOS_BUILDER_HOST); the migration refuses without its record.
  5. Recovery from a boot hang needs a serial console: a USB serial adapter on a machine you name (XOS_SERIAL_SSH, XOS_SERIAL_DEVICE; scripts/usb/e1_serial.sh).
Do not treat the 'image' steps as a tested path for a second board: they are a plan to read.
EOF
}

cmd_flash_plan() {
  local target=nvme
  while (($#)); do
    case $1 in
      -h | --help) help_flash_plan; return 0 ;;
      --emmc) target=emmc ;;
      --yes) YES=1 ;;
      *) xos_usage_err "flash-plan: unknown argument $1" ;;
    esac
    shift
  done
  local l4t=$XOS_L4T_DIR names f
  names=$(image_bsp_names)
  local -a link_cmds=()
  while IFS= read -r f; do [[ -z $f ]] || link_cmds+=("ln -sfn $XOS_CACHE/$f $l4t/$f"); done <<<"$names"

  cat <<EOF
== Flash plan for a BARE board (target: $target, board config: $XOS_BOARD_CONF, new user: $XOS_USER) -- [UNTESTED] by us on a second board
Host: Linux x86_64 with USB (not WSL, not macOS). Physical: NVMe installed, USB-C data cable to this host, DC power. See docs/ship/INSTALL.md and docs/ship/SAFETY.md.
  1. $XOS_PROG fetch --group bsp                      # NVIDIA BSP + sample rootfs from NVIDIA, sha256 verified, licence acknowledgement
  2. mkdir -p $l4t
$(for c in "${link_cmds[@]}"; do printf '     %s\n' "$c"; done)
  3. L4T_DIR=$l4t DEFAULT_USER=$XOS_USER DEFAULT_PASSWORD=<yours, from the environment> $XOS_ROOT/scripts/flash/extract_bsp.sh
                                                      # apply_binaries (qemu), creates '$XOS_USER', sets APP to 64 GiB; the ext4 setting that keeps UEFI reading extlinux is done at flash time
  4. $XOS_ROOT/scripts/flash/preflight_host.sh --strict
  5. PHYSICAL: power off, hold RECOVERY, press+release POWER, release RECOVERY; check: lsusb | grep 0955:7019
  6. L4T_DIR=$l4t BOARD=$XOS_BOARD_CONF $XOS_ROOT/scripts/flash/flash_xavier.sh --$target --dry-run    # shows the l4t_initrd_flash.sh line (and patches the BSP for OpenSSH >= 10)
  7. L4T_DIR=$l4t BOARD=$XOS_BOARD_CONF $XOS_ROOT/scripts/flash/flash_xavier.sh --$target             # 20-60 min. $( [[ $target == nvme ]] && echo 'NVMe: NO --external-only, so BootOrderNvme.dtbo reaches UEFI; MKE2FS_CONFIG without metadata_csum_seed is set by the script')
  8. After the board reboots (Ubuntu 20.04 sample rootfs): $XOS_PROG doctor --scope board    # needs XOS_BOARD_HOST; ssh-copy-id your key first
  9. If the board shows the NVIDIA logo and never boots: UEFI RootfsStatusSlotA = 0xFF (doctor reports it); docs/ship/TROUBLESHOOTING.md.
Result: JetPack 5.1.7 / L4T R35.6.5 with Ubuntu on the NVMe. The Arch system replaces it: '$XOS_PROG image'.
EOF

  if ((YES)); then
    ((DRY)) || [[ $(uname -s) == Linux ]] || xos_die -c 3 "flash-plan --yes needs a Linux host (this is $(uname -s))"
    xos_note "flash-plan --yes: running the host-side steps$( ((DRY)) && echo ' (dry-run)')"
    cmd_fetch --group bsp
    xos_run mkdir -p "$l4t"
    for f in $names; do xos_run ln -sfn "$XOS_CACHE/$f" "$l4t/$f"; done
    xos_run env L4T_DIR="$l4t" DEFAULT_USER="$XOS_USER" "$XOS_ROOT/scripts/flash/extract_bsp.sh"
    xos_run "$XOS_ROOT/scripts/flash/preflight_host.sh" --strict
    xos_run env L4T_DIR="$l4t" BOARD="$XOS_BOARD_CONF" "$XOS_ROOT/scripts/flash/flash_xavier.sh" "--$target"
  else
    xos_note "plan only: nothing was run (add --yes to execute steps 1-7)"
  fi
}

cmd_image() {
  while (($#)); do
    case $1 in
      -h | --help) help_image; return 0 ;;
      --yes) YES=1 ;;
      *) xos_usage_err "image: unknown argument $1" ;;
    esac
    shift
  done
  local usb=${XOS_USB_DEVICE:-/dev/sdX} pub=${XOS_SSH_PUBKEY:-<your .pub file>} tree=$XOS_XB/rootfs-tree state=$XOS_WORK/usb
  local mods=$state/modules-5.10.216-tegra.tar host=${XOS_BOARD_HOST:-<board>}
  cat <<EOF
== Image plan: Arch USB key, then the NVMe -- [UNTESTED] by us on a second board (read CAVEATS at the end)
A. On THIS machine (Linux x86_64, root via sudo). Prerequisites: '$XOS_PROG build' done ($tree), BSP extracted ($XOS_L4T_DIR/Linux_for_Tegra).
  1. make -C $XOS_DIR stock-modules BUILD_ROOT=$XOS_WORK L4T_DIR=$XOS_L4T_DIR USB_STATE=$state    # 5.10.216 module tar from the BSP, no running board needed
  2. $XOS_DIR/scripts/usb/prepare_usb.sh --device $usb --rootfs $tree --modules-tar $mods --pubkey $pub --hostname $XOS_HOSTNAME --user $XOS_USER      # prints the plan only
  3. STATE=$state $XOS_DIR/scripts/usb/prepare_usb.sh --device $usb --rootfs $tree --modules-tar $mods --pubkey $pub --hostname $XOS_HOSTNAME --user $XOS_USER --yes   # DESTROYS $usb
     note the key's PARTUUID it prints (KEY_PARTUUID below); a serial-console password is generated once and kept in $state (mode 600, never printed by this tool)

B. On the BOARD (still on the flashed Ubuntu; ssh $host; run as root; the key plugged into a USB-A port):
  4. $XOS_DIR/scripts/usb/apply_extlinux_label.sh add --partuuid <KEY_PARTUUID>                 # adds the arch-usb label; stock labels stay
  5. (mainline kernels: $XOS_DIR/scripts/usb/stage_mainline_e1.sh stage && ... config)     # BLOCKED: kernel distribution undecided, see '$XOS_PROG build --target kernel'
  6. $XOS_DIR/scripts/usb/set_default_label.sh set arch-usb                                 # the board then boots the key without a serial menu key (rescue label needs no extra flag)
  7. PHYSICAL: cold power-cycle (never warm resets: they spend the UEFI retry budget). The board boots Arch from the key.

C. On the BOARD booted from the key (ssh as $XOS_USER with your key), as root:
  8. BACKUP_DEST_HOST=<ssh host that keeps the backup> BACKUP_DEST_DIR=<dir> $XOS_DIR/scripts/migrate/backup_ubuntu_rootfs.sh backup
  9. $XOS_DIR/scripts/migrate/migrate_nvme_to_arch.sh plan && ... preflight && ... stage-boot --yes
 10. $XOS_DIR/scripts/migrate/migrate_nvme_to_arch.sh wipe-and-extract --yes --confirm <filesystem UUID printed by plan>     # DESTRUCTIVE to the NVMe root
 11. $XOS_DIR/scripts/migrate/migrate_nvme_to_arch.sh fixup --yes && ... verify --deep
 12. PHYSICAL: cold power-cycle; then $XOS_PROG install-onboard (desktop, firewall, GPU units) and $XOS_PROG validate.
Rollback: migrate_nvme_to_arch.sh rollback --boot-only|--full (from the key). The kept Ubuntu backup restores the old system.
EOF
  image_caveats
  if ((YES)); then
    [[ -n $XOS_USB_DEVICE ]] || xos_die -c 2 "image --yes needs XOS_USB_DEVICE (a whole USB disk, e.g. /dev/sdX)"
    [[ -n $XOS_SSH_PUBKEY && -s $XOS_SSH_PUBKEY ]] || xos_die -c 2 "image --yes needs XOS_SSH_PUBKEY (a readable public key file)"
    ((DRY)) || [[ $(uname -s) == Linux ]] || xos_die -c 3 "image --yes needs a Linux host (this is $(uname -s))"
    xos_note "image --yes: running part A (host side)$( ((DRY)) && echo ' (dry-run)')"
    xos_run make -C "$XOS_DIR" stock-modules BUILD_ROOT="$XOS_WORK" L4T_DIR="$XOS_L4T_DIR" USB_STATE="$state"
    xos_run env STATE="$state" "$XOS_DIR/scripts/usb/prepare_usb.sh" --device "$XOS_USB_DEVICE" --rootfs "$tree" --modules-tar "$mods" --pubkey "$XOS_SSH_PUBKEY" \
      --hostname "$XOS_HOSTNAME" --user "$XOS_USER" --yes
    xos_note "part B/C are printed above: they need you at the board"
  else
    xos_note "plan only: nothing was run (--yes runs part A only)"
  fi
}
