#!/usr/bin/env bash
# migrate_nvme_to_arch.sh - replace the Ubuntu 20.04 rootfs on the Jetson's NVMe APP by the Arch Linux ARM rootfs, IN PLACE, and
# retire Ubuntu (ADR 0011, runbook docs/research/omarchy-port/17-ubuntu-exit-runbook.md). Runs ON THE BOARD, as root, booted from the
# Arch rescue key (label arch-usb), so /dev/nvme0n1p1 is not mounted. Needs a verified backup (backup_ubuntu_rootfs.sh) first.
# Why: the filesystem is KEPT (no mkfs/tune2fs: UEFI's Ext4Dxe rejects metadata_csum_seed, ADR 0007) and only its contents change; the
#   boot payload L4TLauncher reads (the entire /boot) is never removed, so the key can always boot and
#   every step is recoverable from the key or, in the worst case, restored from the backup (`rollback --full`).
#
#   migrate_nvme_to_arch.sh plan                       what will happen, with numbers and the state of every guard (read only, never fails)
#   migrate_nvme_to_arch.sh preflight [--recheck-remote]   all guards, exit 0 only if everything is green (read only)
#   migrate_nvme_to_arch.sh stage-boot      --yes      payload copy onto the key + trial extlinux.conf (DEFAULT arch-usb, mainline labels -> NVMe root)
#   migrate_nvme_to_arch.sh wipe-and-extract --yes --confirm FS_UUID [--keep REL]... [--redo]
#                                                      DESTRUCTIVE: erase APP except the boot payload and kept data, clone the key's rootfs in
#   migrate_nvme_to_arch.sh fixup           --yes      fstab, identity, modules, units, release stamp, backup record copy
#   migrate_nvme_to_arch.sh verify [--deep]            read-only checklist of the migrated NVMe (e2fsck -fn, features, boot files, identity...)
#   migrate_nvme_to_arch.sh set-default LABEL --yes    atomically change DEFAULT (primary only from a system booted from the NVMe)
#   migrate_nvme_to_arch.sh rollback --boot-only --yes             restore the boot payload + pre-stage extlinux.conf from the key's copy
#   migrate_nvme_to_arch.sh rollback --full --yes --confirm FS_UUID [--no-verify]
#                                                      restore the Ubuntu rootfs from the backup on the backup host (wipes APP except kept data)
# Global options: --dry-run (guards run, nothing is written: mounts are read-only, writes are printed), --record FILE (backup record).
# Guards (every mutating subcommand): root; booted from the key (the running root is a USB disk whose PARTUUID is in /proc/cmdline; pin it with
#   XOS_KEY_PARTUUID); the root device is not the target; target = /dev/nvme0n1p1 (PARTUUID detected, pin it with XOS_TARGET_PARTUUID), ext4,
#   >= XOS_MIN_TARGET_GIB (default 64), no metadata_csum_seed; target not mounted anywhere and nothing mounted on or below the mountpoint; a
#   backup record with COMPARE=OK whose filesystem UUID is the target's and whose write-time fingerprint says the target was not written since;
#   --confirm must equal the filesystem UUID (printed by `plan`); no journal to replay.
# Idempotent: stage-boot refreshes, wipe-and-extract resumes after an interruption (marker /.xavier-migrate-state on the target),
#   fixup converges, verify/plan/preflight are read-only. A completed migration is never wiped again without --redo.
# Env: XAVIER_STATE_DIR (default /var/lib/xavier-migrate on the key), XAVIER_MNT (/mnt/xavier-nvme-app); optional pins XOS_TARGET_PARTUUID,
#   XOS_KEY_PARTUUID, XOS_STOCK_IMAGE_SHA, XOS_STOCK_INITRD_SHA, XOS_HOSTKEY_FP, XOS_MIN_TARGET_GIB, XOS_USER (environment on the board, or a config file).
# Owner: UbuntuExit (track G).
set -euo pipefail

PROG=migrate_nvme_to_arch.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$here/common.sh"

STATE_MARK=.xavier-migrate-state
TRIAL_DEFAULT=arch-usb FINAL_DEFAULT=primary
# the ENTIRE /boot survives (142 MB on the real board: Image/initrd, their .t19x/.sig siblings, dtb dir + loose dtb/dtbo, extlinux, omarchy):
# L4TLauncher and the NVIDIA update tooling read from it and Arch's rootfs clone excludes /boot/*
BOOT_KEEP=(boot)
OLD_HOME_SRC= OLD_HOME_DST=   # home/<user>, home/ubuntu-20.04-<user>: set below once the login name is known
KEEP=(mnt/llm-models)
USER_NAME=
YES=0 CONFIRM= RECORD= REDO=0 DEEP=0 RECHECK=0 MODE= NOVERIFY=0
# what is cloned from the key (the running root); everything else is machine state
SRC_EXCLUDES=(--exclude='/proc/*' --exclude='/sys/*' --exclude='/dev/*' --exclude='/run/*' --exclude='/tmp/*' --exclude='/mnt/*'
  --exclude='/boot/*' --exclude='/lost+found' --exclude='/var/cache/pacman/pkg/*' --exclude='/var/tmp/*' --exclude='/var/log/journal/*'
  --exclude='/var/lib/xavier-migrate' --exclude='/etc/pacman.d/gnupg/S.*' --exclude='/swapfile' --exclude='/home/*/.cache')
TAR_C=(--numeric-owner --xattrs '--xattrs-include=*' --acls)
TAR_X=("${TAR_C[@]}" -p)

usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }
cmd=${1:-}; [[ -n $cmd && $cmd != -h && $cmd != --help ]] || { usage; exit 2; }
shift
ARGS_LABEL=
while (($#)); do
  case $1 in
    --dry-run) DRY=1 ;;
    --yes) YES=1 ;;
    --confirm) CONFIRM=${2:?}; shift ;;
    --record) RECORD=${2:?}; shift ;;
    --keep) KEEP+=("${2#/}"); shift ;;
    --redo) REDO=1 ;;
    --deep) DEEP=1 ;;
    --recheck-remote) RECHECK=1 ;;
    --boot-only) MODE=boot-only ;;
    --full) MODE=full ;;
    --no-verify) NOVERIFY=1 ;;
    -*) die "unknown argument $1" ;;
    *) [[ -z $ARGS_LABEL ]] || die "unexpected argument $1"; ARGS_LABEL=$1 ;;
  esac
  shift
done
mapfile -t KEEP < <(printf '%s\n' "${KEEP[@]}" | awk 'NF && !s[$0]++')
# the login name that must survive: XOS_USER, else the uid-1000 account of the key's rootfs (the account the Arch key was built for)
USER_NAME=$(xos_cfg XOS_USER || awk -F: '$3 == 1000 { print $1; exit }' "${KEY_ROOT%/}/etc/passwd" 2>/dev/null || true)
need_user() { [[ -n $USER_NAME ]] || die "no login name: set XOS_USER (environment or config), or build the key with a uid-1000 account"; }
OLD_HOME_SRC=home/$USER_NAME OLD_HOME_DST=home/ubuntu-20.04-$USER_NAME

trap cleanup_mounts EXIT
guard_root_user
mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
log_to "$STATE_DIR/migrate.log"

need_yes() { ((DRY || YES)) || die "$cmd changes the board: add --yes (or --dry-run to look first)"; }
need_confirm() {
  ((DRY)) && return 0
  [[ -n $CONFIRM ]] || die "$cmd needs --confirm <filesystem UUID of $TARGET_DEV> (run '$PROG plan' to see it)"
  [[ $CONFIRM == "$FS_UUID" ]] || die "--confirm $CONFIRM is not the UUID of $TARGET_DEV ($FS_UUID)"
}
sha_of() { sha256sum "$1" | cut -d' ' -f1; }
hostkey_fp() { ssh-keygen -lf "$1" 2>/dev/null | awk '{print $2}'; }
common_guards() { # everything that does not need the record
  guard_target_device_kind
  guard_booted_from_key
  guard_target_identity
  guard_target_unmounted
  guard_not_busy
  FS_UUID=$(fs_uuid "$TARGET_DEV")
  FP_NOW=$(fs_fingerprint "$TARGET_DEV")
}

# ---- the backup record (guard G4) ---------------------------------------------------------------------------------------------
REC= REC_NAME=
load_record() { # sets REC, REC_NAME; checks everything but the fingerprint
  REC=${RECORD:-$(latest_record)}
  [[ -n $REC && -f $REC ]] || die "no backup record (*.verified) in $STATE_DIR: run backup_ubuntu_rootfs.sh backup first"
  [[ $(rec_get "$REC" RECORD_VERSION) == 1 ]] || die "$REC: unknown record version"
  [[ $(rec_get "$REC" COMPARE) == OK ]] || die "$REC: COMPARE=$(rec_get "$REC" COMPARE): the archive content was never verified against the source"
  [[ $(rec_get "$REC" ARCHIVE_SHA256) =~ ^[0-9a-f]{64}$ ]] || die "$REC: no sha256"
  [[ $(rec_get "$REC" TARGET_PARTUUID) == "$TARGET_PARTUUID" ]] || die "$REC was made for another partition ($(rec_get "$REC" TARGET_PARTUUID))"
  [[ $(rec_get "$REC" FS_UUID) == "$FS_UUID" ]] || die "$REC is a backup of filesystem $(rec_get "$REC" FS_UUID), the target is $FS_UUID: wrong or recreated filesystem"
  [[ $TESTMODE == 1 || $(rec_get "$REC" SOURCE_OS) == Ubuntu_20.04* ]] || die "$REC is not a backup of Ubuntu 20.04"
  REC_NAME=$(rec_get "$REC" NAME)
}
accepted_fingerprints() { # the write-time fingerprints at which the target is known to be "as backed up / as staged / as restored"
  local f
  printf '%s\n' "$(rec_get "$REC" FS_FINGERPRINT)"
  for f in stage-boot.done rollback.done; do
    [[ -f $STATE_DIR/$f && $(rec_get "$STATE_DIR/$f" RECORD_NAME) == "$REC_NAME" ]] && rec_get "$STATE_DIR/$f" FS_FINGERPRINT
  done
  return 0
}
peek_phase() { mount_target ro >&2; PEEKED=$(target_phase); umount_target >&2; }   # sets PEEKED (mount_target prints PASS lines on stdout)
guard_record() { # $1 = fingerprint policy: strict (target unchanged since backup/stage/restore) | aware (strict unless this migration already modified it) | none
  local policy=${1:-strict} ph note_txt=
  load_record
  if [[ $policy != none ]] && ! accepted_fingerprints | grep -qx "$FP_NOW"; then
    ph=
    [[ $policy == aware ]] && { peek_phase; ph=$PEEKED; }
    case $ph in
      wiping | extracted | fixed) note_txt=", target already modified by this migration (phase $ph)" ;;
      *) die "$TARGET_DEV was written after the backup (write-time fingerprint $FP_NOW is not one of the recorded states; policy $policy, phase '${ph:-not checked}'): something booted or mounted it read-write. Take a new backup." ;;
    esac
  elif [[ $policy != none ]]; then note_txt=", target unchanged since"; fi
  pass "backup record $(basename "$REC"): $(rec_get "$REC" NAME), sha256 $(rec_get "$REC" ARCHIVE_SHA256 | cut -c1-16)..., COMPARE=OK, fs UUID matches$note_txt"
  if ((RECHECK)); then
    say "re-checking the remote archive (sha256 on the remote side)"
    bash "$here/backup_ubuntu_rootfs.sh" verify --record "$REC" >/dev/null || die "remote archive check failed"
    pass "remote archive re-verified"
  fi
}

# ---- the key as source ------------------------------------------------------------------------------------------------------
# the host-key fingerprint that must survive the clone: XOS_HOSTKEY_FP when pinned, else the key's own ed25519 host key
want_hostkey_fp() { if [[ -n $EXPECT_HOSTKEY_FP ]]; then printf '%s' "$EXPECT_HOSTKEY_FP"; else hostkey_fp "${KEY_ROOT%/}/etc/ssh/ssh_host_ed25519_key.pub"; fi; }
check_source_tree() { # KEY_ROOT must look like the finished Arch key
  local r=$KEY_ROOT ok=0 fp
  [[ -n $USER_NAME ]] || { fail "no login name: set XOS_USER (environment or config), or build the key with a uid-1000 account"; ok=1; }
  [[ -r $r/etc/os-release ]] && grep -Eq '^ID="?arch(arm)?"?$' "$r/etc/os-release" || { fail "source $r is not an Arch rootfs"; ok=1; }
  [[ -s $r/etc/ssh/ssh_host_ed25519_key.pub ]] && fp=$(hostkey_fp "$r/etc/ssh/ssh_host_ed25519_key.pub") || fp=
  if [[ -z $fp ]]; then fail "source has no ssh ed25519 host key (the identity that must survive)"; ok=1
  elif [[ -n $EXPECT_HOSTKEY_FP && $fp != "$EXPECT_HOSTKEY_FP" ]]; then fail "source ssh host key is '$fp', expected $EXPECT_HOSTKEY_FP (the pinned XOS_HOSTKEY_FP: the identity that must survive)"; ok=1; fi
  [[ $(awk -F: -v u="$USER_NAME" '$1==u{print $3}' "$r/etc/passwd" 2>/dev/null) == 1000 ]] || { fail "source has no $USER_NAME uid 1000"; ok=1; }
  [[ -s $r/home/$USER_NAME/.ssh/authorized_keys ]] || { fail "source has no $USER_NAME authorized_keys (ssh login would be impossible)"; ok=1; }
  [[ -s $r/usr/lib/modules/$STOCK_KVER/modules.dep ]] || { fail "source has no modules for $STOCK_KVER (stock kernel label would boot without nvgpu)"; ok=1; }
  [[ -e $r/usr/lib/systemd/system/nv-update-verifier.service || -e $r/etc/systemd/system/nv-update-verifier.service ]] || { fail "source lacks nv-update-verifier.service (RootfsStatus retry counter, ADR 0003)"; ok=1; }
  [[ -x $r/usr/lib/systemd/systemd ]] || { fail "source has no systemd"; ok=1; }
  [[ -x $r/usr/bin/nvbootctrl || -f $r/usr/bin/nvbootctrl ]] || { fail "source has no nvbootctrl"; ok=1; }
  [[ -s $r/etc/pacman.d/gnupg/trustdb.gpg ]] || { fail "source pacman keyring (etc/pacman.d/gnupg/trustdb.gpg) missing"; ok=1; }
  [[ ! -e $r/etc/apt && ! -e $r/var/lib/dpkg ]] || { fail "source looks like a Debian/Ubuntu root"; ok=1; }
  ((ok)) || pass "source $r: Arch, host key $fp, user $USER_NAME, stock modules, nv-update-verifier, keyring"
  return $ok
}
KEY_ROOT=${KEY_ROOT%/}; KEY_ROOT=${KEY_ROOT:-/}
rsync_src() { echo "${KEY_ROOT%/}/"; }
# size estimate only: names are excluded wherever they occur
source_bytes() { du -sxB1 --exclude=proc --exclude=sys --exclude=dev --exclude=run --exclude=tmp --exclude=mnt --exclude=boot --exclude=journal --exclude=pkg "$KEY_ROOT" 2>/dev/null | cut -f1; }

# ---- the target's phase -------------------------------------------------------------------------------------------------------
# ubuntu | wiping | extracted | fixed | other   (read from the mounted target; marker beats os-release)
target_phase() {
  local m=$MNT/$STATE_MARK
  if [[ -f $m ]]; then rec_get "$m" STATE; return 0; fi
  if [[ -r $MNT/etc/os-release ]] && grep -q '^ID=ubuntu' "$MNT/etc/os-release"; then echo ubuntu; else echo other; fi
}
set_marker() { # $1 state; keeps STARTED_UTC
  local m=$MNT/$STATE_MARK started
  started=$(rec_get "$m" STARTED_UTC 2>/dev/null || true); [[ -n $started ]] || started=$(date -u +%FT%TZ)
  act bash -c "{ echo STATE=$1; echo STARTED_UTC=$started; echo UPDATED_UTC=$(date -u +%FT%TZ); echo BACKUP_NAME=$REC_NAME; echo BACKUP_SHA256=$(rec_get "$REC" ARCHIVE_SHA256); } >'$m.new' && mv -f '$m.new' '$m' && sync"
}

# ---- boot payload --------------------------------------------------------------------------------------------------------------
payload_members() { local p; for p in "${BOOT_KEEP[@]}"; do [[ -e $MNT/$p ]] && echo "$p"; done; return 0; }
check_boot_files() { # mounted target: stock Image/initrd are the known ones; extlinux valid
  local ok=0
  check_stock_payload "$MNT" || ok=1
  extlinux_validate "$MNT/boot/extlinux/extlinux.conf" "$MNT" || ok=1
  return $ok
}
# every non-key label boots the NVMe, arch-usb boots the key: no label may point at an unknown root
check_label_roots() { # $1 extlinux file
  local lab k v ok=0
  while IFS=$'\t' read -r lab k v; do
    [[ $k == APPEND ]] || continue
    if [[ $lab == arch-usb ]]; then
      [[ $v == *"root=PARTUUID=$KEY_PARTUUID"* ]] || { fail "label arch-usb must boot the key (root=PARTUUID=$KEY_PARTUUID)"; ok=1; }
    else
      [[ $v == *"root=PARTUUID=$TARGET_PARTUUID"* || $v == *"root=/dev/nvme0n1p1"* ]] || { fail "label $lab does not boot the NVMe root: $v"; ok=1; }
    fi
  done < <(awk '/^[ \t]*LABEL[ \t]/{lab=$2} /^[ \t]*APPEND[ \t]/{v=$0; sub(/^[ \t]*APPEND[ \t]+/,"",v); print lab "\tAPPEND\t" v}' "$1")
  ((ok)) || pass "label roots: arch-usb -> key, every other label -> NVMe"
  return $ok
}

# ---- wiping --------------------------------------------------------------------------------------------------------------------
KEEP_ALL=()
in_keep() { local k; for k in "${KEEP_ALL[@]}"; do [[ $1 == "$k" ]] && return 0; done; return 1; }
is_keep_ancestor() { local k; for k in "${KEEP_ALL[@]}"; do [[ $k == "$1"/* ]] && return 0; done; return 1; }
guard_mnt_is_target() { # called before every destructive walk
  [[ $MNT == /mnt/?* ]] || die "refusing to wipe: MNT '$MNT' is not below /mnt"
  mountpoint -q "$MNT" || die "refusing to wipe: $MNT is not a mountpoint"
  [[ $(readlink -f "$(findmnt -no SOURCE "$MNT")") == "$(readlink -f "$TARGET_DEV")" ]] || die "refusing to wipe: $MNT is not $TARGET_DEV"
  [[ $(findmnt -rn -R "$MNT" | wc -l) -eq 1 ]] || die "refusing to wipe: something is mounted below $MNT"
}
wipe_dir() { # $1 absolute dir below MNT, $2 its path relative to the fs root ('' for the root)
  local e rel name n=0
  while IFS= read -r -d '' e; do
    name=${e##*/}; rel=${2:+$2/}$name
    if in_keep "$rel"; then continue
    elif is_keep_ancestor "$rel" && [[ -d $e && ! -L $e ]]; then wipe_dir "$e" "$rel"
    else
      act rm -rf --one-file-system -- "$e"; n=$((n + 1))
    fi
  done < <(find "$1" -mindepth 1 -maxdepth 1 -print0)
  WIPED=$((WIPED + n))
}
WIPED=0

# ---- subcommands ---------------------------------------------------------------------------------------------------------------
cmd_plan() {
  local rc=0 g est used
  say "== plan: replace Ubuntu 20.04 on $TARGET_DEV (PARTUUID $TARGET_PARTUUID) by the Arch rootfs of the running key"
  for g in guard_target_device_kind guard_booted_from_key guard_target_identity guard_target_unmounted guard_not_busy; do
    ( set +e; "$g" ) || rc=1
  done
  FS_UUID=$(fs_uuid "$TARGET_DEV" 2>/dev/null || true); FP_NOW=$(fs_fingerprint "$TARGET_DEV" 2>/dev/null || true)
  ( load_record && accepted_fingerprints | grep -qx "$FP_NOW" && say "backup record OK: $REC_NAME" ) || { say "GUARD: no usable backup record yet (backup_ubuntu_rootfs.sh backup)"; rc=1; }
  ( check_source_tree ) || rc=1
  say "filesystem UUID of the target (needed as --confirm): ${FS_UUID:-unknown}"
  say "keep in place (not wiped, not in the default backup): ${KEEP[*]}; Ubuntu's /$OLD_HOME_SRC is moved to /$OLD_HOME_DST"
  say "boot payload that survives the wipe: ${BOOT_KEEP[*]}"
  say "clone source: ${KEY_ROOT} (rsync -aHAX --numeric-ids -x, excluding machine state: ${SRC_EXCLUDES[*]})"
  est=$(source_bytes || true)
  say "clone size about $((${est:-0} / 1048576)) MiB"
  if ((rc == 0)) || [[ -b $TARGET_DEV ]]; then
    if guard_target_unmounted >/dev/null 2>&1; then
      mount_target ro
      used=$(df -B1 --output=used,avail "$MNT" | tail -n1)
      say "target now: phase $(target_phase), used/avail bytes: $used; OS: $(awk -F= '$1=="PRETTY_NAME"{print $2}' "$MNT/etc/os-release" 2>/dev/null)"
      if [[ -f $MNT/boot/extlinux/extlinux.conf ]]; then
        say "extlinux.conf change (stage-boot) as a diff:"
        extlinux_render_trial "$MNT/boot/extlinux/extlinux.conf" "$TRIAL_DEFAULT" "$KEY_PARTUUID" "$TARGET_PARTUUID" | diff -u "$MNT/boot/extlinux/extlinux.conf" - | sed 's/^/    /' || true
      fi
      umount_target
    fi
  fi
  cat <<EOF
steps: 1 backup_ubuntu_rootfs.sh backup (done before) | 2 preflight | 3 stage-boot | 4 wipe-and-extract | 5 fixup | 6 verify | 7 reboot into the NVMe label (digit of 'primary', serial)
       8 verify_nvme_arch.sh on the NVMe-booted system | 9 reboot loop x10 | 10 set-default primary (from the NVMe-booted system) | 11 eMMC copy, backup retention (runbook)
rollback: stage-boot -> 'rollback --boot-only'; any later step -> 'rollback --full' (restores the Ubuntu rootfs from the backup on the backup host, ~20-40 min)
guards: $([[ $rc == 0 ]] && echo "all green" || echo "SOME FAIL (above)")
EOF
}

cmd_preflight() {
  say "== preflight"
  common_guards
  guard_record aware
  check_source_tree || true
  mount_target ro
  local phase; phase=$(target_phase)
  case $phase in
    ubuntu) pass "target phase: ubuntu (Ubuntu 20.04 rootfs, no migration marker)" ;;
    wiping | extracted) note "target phase: $phase (an interrupted run: wipe-and-extract resumes)" ;;
    fixed) note "target phase: fixed (already migrated: only verify / set-default / rollback make sense)" ;;
    *) fail "target phase 'other': the target holds neither Ubuntu nor a migration marker ($(awk -F= '$1=="PRETTY_NAME"{print $2}' "$MNT/etc/os-release" 2>/dev/null))" ;;
  esac
  if [[ $phase == ubuntu ]]; then
    if [[ -r $MNT/etc/os-release ]] && grep -q 'VERSION_ID="20.04"' "$MNT/etc/os-release"; then pass "target is Ubuntu 20.04"
    elif [[ $TESTMODE == 1 ]]; then pass "target os-release ok (test fixture)"
    else fail "target is not Ubuntu 20.04"; fi
  fi
  check_boot_files || true
  local ex; ex=$MNT/boot/extlinux/extlinux.conf
  if [[ -f $ex ]]; then
    awk '/^[ \t]*LABEL[ \t]+arch-usb/{f=1} END{exit !f}' "$ex" && pass "extlinux has the rescue label arch-usb" || fail "extlinux has no arch-usb rescue label (the key could not be booted from the menu)"
    grep -q "root=PARTUUID=$KEY_PARTUUID" "$ex" && pass "arch-usb carries the key PARTUUID" || fail "no label carries the key PARTUUID $KEY_PARTUUID"
  fi
  local avail used
  read -r used avail < <(df -B1 --output=used,avail "$MNT" | tail -n1)
  pass "target usage: used $((used / 1048576)) MiB, avail $((avail / 1048576)) MiB"
  umount_target
  local kfree; kfree=$(df -B1 --output=avail "$STATE_DIR" | tail -n1 | tr -d ' ')
  ((kfree > 1024 ** 3)) && pass "state dir $STATE_DIR on the key has $((kfree / 1048576)) MiB free" || fail "state dir has only $((kfree / 1048576)) MiB free (boot payload copy needs ~300 MiB)"
  say "== preflight: $PASS_N pass, $FAIL_N fail, $WARN_N warn"
  ((FAIL_N == 0))
}

cmd_stage_boot() {
  need_yes
  common_guards
  guard_record aware
  mount_target rw
  local phase; phase=$(target_phase)
  [[ $phase == ubuntu ]] || die "stage-boot only runs while the target is still the Ubuntu rootfs (phase is '$phase')"
  check_boot_files || die "boot files are not what the migration expects (see FAIL lines)"
  local ex=$MNT/boot/extlinux/extlinux.conf pre=$MNT/boot/extlinux/extlinux.conf.ubuntu-premigrate
  [[ -f $pre ]] || act cp -p -- "$ex" "$pre"
  # payload copy on the KEY (a second, independent copy of everything L4TLauncher needs). Made ONCE, before extlinux.conf is touched:
  # a re-run must not overwrite it with the already-staged (trial) files, so boot-payload.ok keeps the first copy.
  local members tar_out=$STATE_DIR/boot-payload.tar ok=$STATE_DIR/boot-payload.ok
  mapfile -t members < <(payload_members)
  ((${#members[@]} >= 1)) || die "boot payload incomplete: ${members[*]}"
  say "payload members: ${members[*]}"
  if [[ -f $ok && $(sha_of "$tar_out" 2>/dev/null) == "$(cat "$STATE_DIR/boot-payload.tar.sha256" 2>/dev/null)" ]]; then
    pass "boot payload copy from the first stage-boot kept ($tar_out, holds the original files)"
  elif ((DRY)); then say "DRY-RUN: tar -C $MNT -cf $tar_out ${members[*]} (+ sha256 manifest)"
  else
    tar --create --format=posix "${TAR_C[@]}" -C "$MNT" -f "$tar_out.new" "${members[@]}"
    tar --compare --numeric-owner -C "$MNT" -f "$tar_out.new" || die "payload copy does not compare equal to the source"
    mv -f "$tar_out.new" "$tar_out"
    (cd "$MNT" && find "${members[@]}" -type f -print0 | sort -z | xargs -0 sha256sum) >"$STATE_DIR/boot-payload.sha256"
    sha_of "$tar_out" >"$STATE_DIR/boot-payload.tar.sha256"
    date -u +%FT%TZ >"$ok"
    pass "boot payload copied to $tar_out ($(stat -c %s "$tar_out") bytes) and compared"
  fi
  # trial extlinux.conf
  local new; new=$(mktemp "$STATE_DIR/extlinux.XXXXXX")
  extlinux_render_trial "$ex" "$TRIAL_DEFAULT" "$KEY_PARTUUID" "$TARGET_PARTUUID" >"$new"
  extlinux_validate "$new" "$MNT" || die "the rendered extlinux.conf is invalid"
  check_label_roots "$new" || die "label roots are wrong in the rendered extlinux.conf"
  # exactly the intended lines may differ from the previous file
  local bad
  bad=$(diff <(cat "$ex") "$new" | grep '^[<>]' | grep -Ev '^[<>] (DEFAULT |[ \t]*(APPEND|MENU LABEL) .*)' || true)
  [[ -z $bad ]] || die "unexpected differences in the rendered extlinux.conf: $bad"
  if cmp -s "$ex" "$new"; then say "extlinux.conf already is the trial layout (idempotent)"
  else act atomic_install "$new" "$ex"; fi
  rm -f "$new"
  if ((!DRY)); then
    extlinux_validate "$ex" "$MNT" || die "installed extlinux.conf failed validation"
    umount_target
    {
      echo "RECORD_NAME=$REC_NAME"
      echo "STAGED_UTC=$(date -u +%FT%TZ)"
      echo "FS_UUID=$FS_UUID"
      echo "FS_FINGERPRINT=$(fs_fingerprint "$TARGET_DEV")"
      echo "IMAGE_SHA=$(sha_of "$MNT/boot/Image" 2>/dev/null || true)"
      echo "INITRD_SHA=$(sha_of "$MNT/boot/initrd" 2>/dev/null || true)"
      echo "PAYLOAD_TAR_SHA256=$(cat "$STATE_DIR/boot-payload.tar.sha256")"
      echo "DEFAULT_LABEL=$TRIAL_DEFAULT"
    } >"$STATE_DIR/stage-boot.done.new"
    mv -f "$STATE_DIR/stage-boot.done.new" "$STATE_DIR/stage-boot.done"
    pass "stage-boot done: DEFAULT is now $TRIAL_DEFAULT (the key), mainline labels point at the NVMe, the Ubuntu extlinux.conf is kept as extlinux.conf.ubuntu-premigrate"
  else
    umount_target
  fi
  say "== stage-boot: $PASS_N pass, $FAIL_N fail"
}

cmd_wipe_and_extract() {
  need_user
  need_yes
  common_guards
  need_confirm
  guard_record aware
  check_source_tree || die "the key (clone source) failed its sanity check"
  [[ -f $STATE_DIR/stage-boot.done && $(rec_get "$STATE_DIR/stage-boot.done" RECORD_NAME) == "$REC_NAME" ]] || die "stage-boot has not been run for this backup record"
  tools_need rsync tar find
  mount_target rw
  local phase; phase=$(target_phase)
  case $phase in
    ubuntu) ;;
    wiping | extracted) say "resuming: target phase is '$phase'" ;;
    fixed) ((REDO)) || die "the target is already a migrated Arch system (phase 'fixed'); wiping it again destroys data written since. Use --redo only if that is intended." ;;
    *) die "target phase '$phase': neither Ubuntu nor an interrupted migration" ;;
  esac
  # the NVMe's extlinux must already be the trial layout, otherwise a reboot between wipe and fixup would hit the half-built rootfs
  [[ $(extlinux_default "$MNT/boot/extlinux/extlinux.conf") == "$TRIAL_DEFAULT" ]] || die "extlinux DEFAULT is not $TRIAL_DEFAULT: run stage-boot first"
  check_boot_files || die "boot files check failed"
  KEEP_ALL=("${KEEP[@]}" "${BOOT_KEEP[@]}" lost+found "$STATE_MARK" "$OLD_HOME_DST")
  guard_mnt_is_target
  set_marker wiping
  crash_point marker
  # Ubuntu's home survives as /$OLD_HOME_DST (same filesystem: a rename)
  if [[ -d $MNT/$OLD_HOME_SRC && ! -L $MNT/$OLD_HOME_SRC && ! -e $MNT/$OLD_HOME_DST ]]; then act mv -- "$MNT/$OLD_HOME_SRC" "$MNT/$OLD_HOME_DST"; fi
  say "== wiping (kept: ${KEEP_ALL[*]})"
  guard_mnt_is_target
  wipe_dir "$MNT" ""
  say "removed $WIPED top-level entries"
  crash_point wiped
  say "== cloning the key's rootfs ($KEY_ROOT) into $MNT: rsync -aHAX --numeric-ids -x (the long step; ~11 GB, a few minutes)"
  guard_mnt_is_target
  local rc=0 rsync_opts=(-aHAX --numeric-ids -x --info=stats2)
  ((!DRY)) || rsync_opts+=(-n)
  set +e
  rsync "${rsync_opts[@]}" "${SRC_EXCLUDES[@]}" "$(rsync_src)" "$MNT/" >"$STATE_DIR/rsync.out" 2>"$STATE_DIR/rsync.err"
  rc=$?
  set -e
  sed -n '/^Number of files/p;/^Total file size/p;/^Total transferred file size/p' "$STATE_DIR/rsync.out"
  if ((DRY && rc == 23)); then
    warn "dry-run rsync rc=23 is expected: nothing was erased, so old Ubuntu directories block new symlinks: $(tr '\n' ' ' <"$STATE_DIR/rsync.err" | cut -c1-200)"
  elif ((rc != 0 && rc != 24)); then cat "$STATE_DIR/rsync.err" >&2; die "rsync failed (rc=$rc); the target is in phase 'wiping': re-run this command or 'rollback --full'"; fi
  ((rc != 24)) || warn "rsync rc=24 (files vanished on the live key; harmless: logs/temp)"
  if ((!DRY)); then
    local d
    for d in proc sys dev run tmp mnt boot; do mkdir -p "$MNT/$d"; done
    chmod 1777 "$MNT/tmp"; chmod 755 "$MNT/proc" "$MNT/sys" "$MNT/dev" "$MNT/run" "$MNT/mnt" "$MNT/boot"
    crash_point extracted-raw
    set_marker extracted
    pass "clone complete; phase is now 'extracted'"
  fi
  umount_target
  say "== wipe-and-extract: $PASS_N pass, $FAIL_N fail; next: fixup --yes, then verify"
}

cmd_fixup() {
  need_user
  need_yes
  common_guards
  guard_record none
  mount_target rw
  local phase; phase=$(target_phase)
  [[ $phase == extracted || $phase == fixed ]] || die "fixup needs phase 'extracted' (or 'fixed' to converge again), found '$phase'"
  local r=$KEY_ROOT t=$MNT f fp want
  # a. fstab: root by the NVMe filesystem UUID (never by /dev/nvme names)
  want="# written by xavier_os/scripts/migrate/migrate_nvme_to_arch.sh fixup: the Arch rootfs on the NVMe (APP).
# <device>             <mount>  <type>  <options>        <dump> <pass>
UUID=$FS_UUID  /        ext4    rw,noatime       0      1"
  if [[ -f $t/etc/fstab && $(cat "$t/etc/fstab") == "$want" ]]; then pass "fstab already mounts / by UUID=$FS_UUID"
  else printf '%s\n' "$want" >"$STATE_DIR/fstab.new"; act install -m644 "$STATE_DIR/fstab.new" "$t/etc/fstab"; pass "fstab written: / by UUID=$FS_UUID"; fi
  # b. identity files that must equal the key's (host name, machine-id, ssh host keys)
  for f in etc/hostname etc/hosts etc/machine-id etc/vconsole.conf etc/ssh/sshd_config.d/10-xavier.conf; do
    [[ -e $r/$f ]] || continue
    if cmp -s "$r/$f" "$t/$f"; then pass "$f identical to the key"
    else act install -D -m "$(stat -c %a "$r/$f")" -o 0 -g 0 "$r/$f" "$t/$f"; pass "$f copied from the key"; fi
  done
  for f in "$r"/etc/ssh/ssh_host_*; do
    [[ -e $f ]] || continue
    if cmp -s "$f" "$t/etc/ssh/${f##*/}"; then :; else act install -D -m "$(stat -c %a "$f")" -o 0 -g 0 "$f" "$t/etc/ssh/${f##*/}"; fi
  done
  ((DRY)) || { fp=$(hostkey_fp "$t/etc/ssh/ssh_host_ed25519_key.pub"); want=$(want_hostkey_fp); [[ -n $want && $fp == "$want" ]] && pass "ssh ed25519 host key $fp preserved" || fail "ssh host key is '$fp', expected '${want:-the host key of the key}'"; }
  # c. login user (the clone carries it; assert, never guess a password)
  [[ $(awk -F: -v u="$USER_NAME" '$1==u{print $3}' "$t/etc/passwd") == 1000 ]] && pass "user $USER_NAME uid 1000" || fail "user $USER_NAME missing"
  [[ $(awk -F: -v u="$USER_NAME" '$1==u{print $2}' "$t/etc/shadow") == "$(awk -F: -v u="$USER_NAME" '$1==u{print $2}' "$r/etc/shadow")" ]] && pass "$USER_NAME's serial-console password hash equals the key's" || fail "shadow entry differs from the key"
  [[ -s $t/home/$USER_NAME/.ssh/authorized_keys ]] && pass "authorized_keys present" || fail "authorized_keys missing"
  [[ -e $t/etc/sudoers.d/10-$USER_NAME ]] && pass "sudoers drop-in present" || fail "sudoers.d/10-$USER_NAME missing"
  # d. kernel modules: every module directory of the key must be complete on the NVMe (stock 5.10 and the mainline builds)
  local d kv
  for d in "$r"/usr/lib/modules/*/; do
    kv=$(basename "$d")
    if [[ -s $t/usr/lib/modules/$kv/modules.dep ]]; then pass "modules $kv present"
    else act rsync -aHAX --numeric-ids "$d" "$t/usr/lib/modules/$kv/"; pass "modules $kv copied from the key"; fi
  done
  # e. the UEFI retry-counter unit (ADR 0003): enabled offline
  if systemctl --root="$t" is-enabled nv-update-verifier.service >/dev/null 2>&1; then pass "nv-update-verifier.service enabled"
  else act systemctl --root="$t" enable nv-update-verifier.service; pass "nv-update-verifier.service enabled by fixup"; fi
  # f. pacman keyring present (offline-initialised at build time; nothing is re-initialised)
  [[ -s $t/etc/pacman.d/gnupg/trustdb.gpg && ( -s $t/etc/pacman.d/gnupg/pubring.kbx || -s $t/etc/pacman.d/gnupg/pubring.gpg ) ]] && pass "pacman keyring state present" || fail "pacman keyring state incomplete"
  # g. release stamp (the key's is meaningless here) and a copy of the backup record
  act rm -f "$t/etc/xavier-usb-release"
  if [[ ! -f $t/etc/xavier-nvme-release ]]; then
    act bash -c "{ echo 'XAVIER_NVME_MIGRATED=$(date -u +%FT%TZ)'; echo 'FS_UUID=$FS_UUID'; echo 'PARTUUID=$TARGET_PARTUUID'; echo 'ROOTFS_FROM_KEY_STAMP=$(rec_get "$r/etc/xavier-usb-release" ROOTFS_STAMP 2>/dev/null)'; echo 'UBUNTU_BACKUP=$REC_NAME'; echo 'UBUNTU_BACKUP_SHA256=$(rec_get "$REC" ARCHIVE_SHA256)'; } >'$t/etc/xavier-nvme-release'"
  fi
  act install -d -m 700 "$t/var/lib/xavier-migrate"
  cmp -s "$REC" "$t/var/lib/xavier-migrate/$(basename "$REC")" 2>/dev/null || act install -m 600 "$REC" "$t/var/lib/xavier-migrate/$(basename "$REC")"
  # h. the NVMe boot files and labels (stage-boot already wrote them; re-check what UEFI will read)
  check_boot_files || true
  check_label_roots "$t/boot/extlinux/extlinux.conf" || true
  if ((!DRY)); then
    set_marker fixed
    pass "phase is now 'fixed'"
  fi
  umount_target
  say "== fixup: $PASS_N pass, $FAIL_N fail"
  ((FAIL_N == 0))
}

cmd_verify() {
  need_user
  common_guards
  say "== verify (read only)"
  e2fsck -fn "$TARGET_DEV" >"$STATE_DIR/fsck.out" 2>&1 && pass "e2fsck -fn clean" || { fail "e2fsck -fn reported problems: $(tail -3 "$STATE_DIR/fsck.out" | tr '\n' ' ')"; }
  mount_target ro
  local t=$MNT phase r=$KEY_ROOT f kv fp bad
  phase=$(target_phase)
  [[ $phase == fixed ]] && pass "migration phase: fixed" || fail "migration phase is '$phase', expected 'fixed'"
  grep -Eq '^ID="?arch(arm)?"?$' "$t/etc/os-release" 2>/dev/null && pass "target is Arch Linux ARM" || fail "target os-release is not Arch"
  local rem=0
  for f in etc/apt var/lib/dpkg etc/debian_version usr/bin/apt usr/bin/dpkg etc/lsb-release; do
    if [[ -e $t/$f ]]; then fail "Ubuntu remnant: /$f"; rem=1; fi
  done
  ((rem)) || pass "no Ubuntu remnants (apt, dpkg, debian_version, lsb-release)"
  [[ $(cat "$t/etc/hostname" 2>/dev/null) == "$(cat "$r/etc/hostname")" ]] && pass "hostname $(cat "$t/etc/hostname")" || fail "hostname differs from the key"
  [[ $(cat "$t/etc/machine-id" 2>/dev/null) == "$(cat "$r/etc/machine-id")" ]] && pass "machine-id equals the key's" || fail "machine-id differs from the key"
  grep -q "^UUID=$FS_UUID  */ " "$t/etc/fstab" && pass "fstab root = UUID=$FS_UUID" || fail "fstab does not mount / by UUID=$FS_UUID"
  fp=$(hostkey_fp "$t/etc/ssh/ssh_host_ed25519_key.pub"); want=$(want_hostkey_fp); [[ -n $want && $fp == "$want" ]] && pass "ssh host key $fp" || fail "ssh host key '$fp' != '${want:-unknown}'"
  [[ $(stat -c %a "$t/etc/ssh/ssh_host_ed25519_key") == 600 ]] && pass "host key mode 600" || fail "host key mode is not 600"
  [[ $(awk -F: -v u="$USER_NAME" '$1==u{print $3}' "$t/etc/passwd") == 1000 ]] && pass "user $USER_NAME uid 1000" || fail "user $USER_NAME missing"
  [[ $(stat -c '%a %u' "$t/home/$USER_NAME/.ssh/authorized_keys" 2>/dev/null) == "600 1000" ]] && pass "authorized_keys 600 uid 1000" || fail "authorized_keys missing/wrong mode"
  systemctl --root="$t" is-enabled nv-update-verifier.service >/dev/null 2>&1 && pass "nv-update-verifier.service enabled" || fail "nv-update-verifier.service not enabled"
  for f in sshd.service systemd-networkd.service; do
    [[ -e $t/usr/lib/systemd/system/$f ]] || continue
    systemctl --root="$t" is-enabled "$f" >/dev/null 2>&1 && pass "$f enabled" || fail "$f not enabled"
  done
  for d in "$t"/usr/lib/modules/*/; do
    kv=$(basename "$d")
    bad=$(awk -v root="$t/usr/lib/modules/$kv/" '{p=$1; sub(/:$/,"",p); if (p !~ /^\//) { if (system("test -f \"" root p "\"")) print p }}' "$d/modules.dep" 2>/dev/null | head -3)
    [[ -s $d/modules.dep && -z $bad ]] && pass "modules $kv: modules.dep complete" || fail "modules $kv: modules.dep missing or lists missing files: $bad"
  done
  [[ -n $(find "$t/usr/lib/modules/$STOCK_KVER" -name nvgpu.ko 2>/dev/null) && -n $(find "$t/usr/lib/modules/$STOCK_KVER" -name nvmap.ko 2>/dev/null) ]] && pass "nvgpu.ko and nvmap.ko for $STOCK_KVER" || fail "nvgpu/nvmap modules missing for $STOCK_KVER"
  [[ -x $t/usr/lib/systemd/systemd && -e $t/usr/bin/nvbootctrl && -s $t/etc/nv_boot_control.conf ]] && pass "systemd, nvbootctrl and nv_boot_control.conf present" || fail "systemd/nvbootctrl/nv_boot_control.conf missing"
  [[ -s $t/etc/pacman.d/gnupg/trustdb.gpg ]] && pass "pacman keyring state present" || fail "pacman keyring missing"
  check_boot_files || true
  check_label_roots "$t/boot/extlinux/extlinux.conf" || true
  local dflt; dflt=$(extlinux_default "$t/boot/extlinux/extlinux.conf")
  say "INFO: extlinux DEFAULT is '$dflt' ($([[ $dflt == "$TRIAL_DEFAULT" ]] && echo "trial layout: promote with set-default primary after the NVMe boot passed" || echo "final layout"))"
  for f in "${KEEP[@]}"; do [[ -e $t/$f ]] && pass "kept data present: /$f" || note "kept path /$f not present (nothing to keep?)"; done
  [[ -d $t/$OLD_HOME_DST ]] && pass "Ubuntu's old home kept as /$OLD_HOME_DST" || note "no /$OLD_HOME_DST (Ubuntu had no /$OLD_HOME_SRC)"
  # the extlinux file must be a plain regular file UEFI can read, journal clean
  [[ -f $t/boot/extlinux/extlinux.conf && ! -L $t/boot/extlinux/extlinux.conf ]] && pass "extlinux.conf is a regular file" || fail "extlinux.conf is missing or a symlink"
  if ((DEEP)); then
    say "== deep: rsync -c dry run key -> NVMe (reads both trees; minutes)"
    local diffs
    diffs=$(rsync -aHAXnc --numeric-ids -x --itemize-changes --delete "${SRC_EXCLUDES[@]}" --exclude="/$STATE_MARK" --exclude="/$OLD_HOME_DST" --exclude="/$OLD_HOME_DST/***" --exclude='/mnt/llm-models/***' \
      --exclude='/boot/***' --exclude='/lost+found/***' --exclude=/etc/fstab --exclude=/etc/xavier-usb-release --exclude=/etc/xavier-nvme-release --exclude=/var/lib/xavier-migrate/ --exclude='/var/lib/xavier-migrate/***' \
      --exclude='/home/*/.ssh/agent/***' --exclude=/var/lib/lastlog --exclude='/var/lib/lastlog/***' --exclude=/var/lib/systemd/timesync/clock \
      "$(rsync_src)" "$t/" 2>/dev/null | grep -Ev '^\.d\.\.t\.{6} |^\.d\.\.\.\.\.\.\.\.\. |^\.d\.\.\.p\.{5} (proc|sys|dev|run|tmp)/$' || true)
    [[ -z $diffs ]] && pass "deep compare: the NVMe equals the key except fstab, release stamp, kept data, boot payload" || { fail "deep compare found differences:"; echo "$diffs" | head -20; }
  fi
  umount_target
  fs_features "$TARGET_DEV" | tr ' ' '\n' | grep -qx metadata_csum_seed && fail "metadata_csum_seed is set (ADR 0007)" || pass "no metadata_csum_seed in [$(fs_features "$TARGET_DEV")]"
  fs_needs_recovery "$TARGET_DEV" && fail "journal needs recovery: UEFI cannot read an unclean fs" || pass "journal clean after unmount"
  say "== verify: $PASS_N pass, $FAIL_N fail, $WARN_N warn"
  ((FAIL_N == 0))
}

cmd_set_default() {
  need_yes
  local label=$ARGS_LABEL file here=0 hroot=
  [[ $TESTMODE != 1 ]] || hroot=${XAVIER_TEST_HERE_ROOT:-}   # test mode only: a directory standing in for the booted NVMe root
  [[ -n $label ]] || die "usage: set-default LABEL"
  guard_target_device_kind
  if [[ $(root_partuuid) == "$TARGET_PARTUUID" ]]; then
    here=1; file=$hroot/boot/extlinux/extlinux.conf
    [[ -f $hroot/etc/xavier-nvme-release ]] || die "this root has no /etc/xavier-nvme-release: it is not a migrated system"
    pass "running from the NVMe root (PARTUUID $TARGET_PARTUUID)"
  else
    guard_booted_from_key; guard_target_identity; guard_target_unmounted; FS_UUID=$(fs_uuid "$TARGET_DEV")
    if [[ $label == "$FINAL_DEFAULT" && ${XAVIER_FORCE_PROMOTE_FROM_KEY:-0} != 1 ]]; then
      die "$FINAL_DEFAULT becomes DEFAULT only from a system that booted from the NVMe (proof that it works). From the key you may set '$TRIAL_DEFAULT'."
    fi
    mount_target rw
    [[ $(target_phase) == fixed ]] || die "target phase is not 'fixed'"
    file=$MNT/boot/extlinux/extlinux.conf
  fi
  extlinux_labels "$file" | grep -qx -- "$label" || die "label '$label' not in $file"
  local root=$hroot; ((here)) || root=$MNT
  local new; new=$(mktemp "$STATE_DIR/extlinux.XXXXXX")
  extlinux_set_default "$file" "$label" >"$new"
  extlinux_validate "$new" "$root" || die "resulting extlinux.conf invalid"
  if cmp -s "$file" "$new"; then say "DEFAULT already $label"; else act atomic_install "$new" "$file"; fi
  rm -f "$new"
  ((DRY)) || { extlinux_validate "$file" "$root" || die "installed file invalid"; [[ $(extlinux_default "$file") == "$label" ]] || die "DEFAULT readback mismatch"; }
  ((here)) || umount_target
  say "DEFAULT is now '$label' (menu digit $(extlinux_labels "$file" | grep -nx -- "$label" | cut -d: -f1 | awk '{print $1-1}'))"
}

cmd_rollback() {
  need_user
  need_yes
  [[ -n $MODE ]] || die "rollback needs --boot-only or --full"
  common_guards
  if [[ $MODE == boot-only ]]; then
    local done=$STATE_DIR/stage-boot.done tar_f=$STATE_DIR/boot-payload.tar
    [[ -f $done && -f $tar_f ]] || die "no stage-boot copy on the key ($tar_f): nothing to restore from"
    [[ $(sha_of "$tar_f") == "$(rec_get "$done" PAYLOAD_TAR_SHA256)" ]] || die "$tar_f is damaged (sha256 mismatch)"
    mount_target rw
    say "restoring the boot payload from $tar_f"
    act tar --extract "${TAR_X[@]}" -C "$MNT" -f "$tar_f"
    if ((!DRY)); then
      (cd "$MNT" && sha256sum -c --quiet "$STATE_DIR/boot-payload.sha256") && pass "boot payload restored; sha256 of every file matches the stage-boot manifest" || die "restored payload does not match the manifest"
      extlinux_validate "$MNT/boot/extlinux/extlinux.conf" "$MNT" || true
    fi
    umount_target
    ((DRY)) || rm -f "$STATE_DIR/stage-boot.done" "$STATE_DIR/boot-payload.ok"
    say "== rollback --boot-only done. extlinux DEFAULT is back to the pre-stage value"
    return 0
  fi
  # ---- full: restore the Ubuntu rootfs from the archive on the backup host
  need_confirm
  guard_record none
  bash "$here/backup_ubuntu_rootfs.sh" verify --record "$REC" >/dev/null || die "the remote archive is not intact: cannot restore (do NOT wipe further)"
  pass "remote archive re-verified before restoring"
  if fs_needs_recovery "$TARGET_DEV"; then
    say "journal of $TARGET_DEV needs recovery (a crashed run): replaying it with e2fsck -fp (contents are replaced anyway)"
    act bash -c "e2fsck -fp '$TARGET_DEV'; rc=\$?; [ \$rc -lt 4 ]"
  fi
  mount_target rw
  local phase excl_csv archive dest_host
  phase=$(target_phase)
  excl_csv=$(rec_get "$REC" EXCLUDES); archive=$(rec_get "$REC" DEST_FILE); dest_host=$(rec_get "$REC" DEST_HOST)
  KEEP_ALL=(lost+found "${BOOT_KEEP[@]}")   # the boot payload stays in place while Ubuntu is restored over it: a power loss mid-restore must not leave UEFI without an extlinux.conf
  local e; IFS=, read -r -a ex_arr <<<"$excl_csv"
  for e in "${ex_arr[@]}"; do [[ -z $e ]] || KEEP_ALL+=("$e"); done
  say "restoring from $dest_host:$archive; target phase was '$phase'; kept (not part of the backup, or boot payload overwritten in place): ${KEEP_ALL[*]}"
  guard_mnt_is_target
  wipe_dir "$MNT" ""
  say "wiped $WIPED top-level entries; extracting"
  crash_point rb-wiped
  # by-products of this tool in the kept boot dir go BEFORE the extraction (tar then restores the directory mtimes): the pre-stage copy of
  # extlinux.conf (kept on the key as $STATE_DIR/extlinux.conf.ubuntu-premigrate.saved; the archive holds the original anyway)
  if ((!DRY)); then
    [[ ! -f $MNT/boot/extlinux/extlinux.conf.ubuntu-premigrate ]] || cp -p -- "$MNT/boot/extlinux/extlinux.conf.ubuntu-premigrate" "$STATE_DIR/extlinux.conf.ubuntu-premigrate.saved"
    rm -f "$MNT/boot/extlinux/extlinux.conf.ubuntu-premigrate" "$MNT"/boot/extlinux/extlinux.conf.migrate-prev-*
  fi
  if ((DRY)); then say "DRY-RUN: <remote cat $archive> | zstd -dc | tar -x ${TAR_X[*]} -C $MNT"
  else
    local rc
    set +e
    if [[ $TESTMODE == 1 ]]; then bash -c "cat $(printf '%q' "$archive")"; else ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new "$dest_host" "cat $(printf '%q' "$archive")"; fi | zstd -dc | tar --extract "${TAR_X[@]}" -C "$MNT" -f -
    local ps=("${PIPESTATUS[@]}"); set -e
    ((ps[0] == 0 && ps[1] == 0 && ps[2] == 0)) || die "restore pipeline failed (fetch=${ps[0]} zstd=${ps[1]} tar=${ps[2]}); the target is partially restored: re-run rollback --full"
    rm -f "$MNT/$STATE_MARK"
    if ((!NOVERIFY)); then
      say "verifying the restore: tar --compare against the archive"
      set +e
      if [[ $TESTMODE == 1 ]]; then bash -c "cat $(printf '%q' "$archive")"; else ssh -o BatchMode=yes "$dest_host" "cat $(printf '%q' "$archive")"; fi | zstd -dc | tar --compare --numeric-owner -C "$MNT" -f - >/dev/null 2>"$STATE_DIR/restore-compare.err"
      ps=("${PIPESTATUS[@]}"); set -e
      ((ps[0] == 0 && ps[1] == 0 && ps[2] == 0)) && [[ ! -s $STATE_DIR/restore-compare.err ]] || { head -10 "$STATE_DIR/restore-compare.err" >&2; die "restore does not compare equal to the archive"; }
      pass "restore compares equal to the archive"
    fi
    rc=0
  fi
  umount_target
  if ((!DRY)); then
    {
      echo "RECORD_NAME=$REC_NAME"
      echo "RESTORED_UTC=$(date -u +%FT%TZ)"
      echo "FS_FINGERPRINT=$(fs_fingerprint "$TARGET_DEV")"
    } >"$STATE_DIR/rollback.done"
    rm -f "$STATE_DIR/stage-boot.done" "$STATE_DIR/boot-payload.ok"
  fi
  say "== rollback --full done: Ubuntu 20.04 is back on $TARGET_DEV; extlinux.conf is the pre-migration file (DEFAULT primary = Ubuntu). Reboot with the key unplugged or press nothing."
}

case $cmd in
  plan) cmd_plan ;;
  preflight) cmd_preflight ;;
  stage-boot) cmd_stage_boot ;;
  wipe-and-extract) cmd_wipe_and_extract ;;
  fixup) cmd_fixup ;;
  verify) cmd_verify ;;
  set-default) cmd_set_default ;;
  rollback) cmd_rollback ;;
  *) usage; die "unknown subcommand $cmd" ;;
esac
