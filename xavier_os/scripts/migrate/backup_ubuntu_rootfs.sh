#!/usr/bin/env bash
# backup_ubuntu_rootfs.sh - stream a VERIFIED, restorable backup of the Ubuntu 20.04 rootfs on the Jetson's NVMe APP to a backup host.
# Runs ON THE BOARD, as root, booted from the Arch rescue key (label arch-usb), so /dev/nvme0n1p1 is NOT mounted and cannot change.
# Why: the Ubuntu exit (ADR 0011) replaces the contents of APP in place; nothing may be erased without a backup whose sha256 and
#   content (tar --compare against the live files) were checked. migrate_nvme_to_arch.sh refuses to wipe without the record this
#   script writes, and `rollback --full` restores from the archive it made.
#
#   backup_ubuntu_rootfs.sh backup [--dry-run] [--dest USER@HOST] [--dest-dir DIR] [--name NAME]
#                                  [--exclude REL]... [--include-models] [--no-compare] [--level N]
#   backup_ubuntu_rootfs.sh verify [--record FILE]      re-check the remote archive (size + sha256 on the remote side) against the record
#   backup_ubuntu_rootfs.sh status                      list records
#
# What is saved: everything on APP (tar --numeric-owner --xattrs --acls --one-file-system) streamed through zstd and ssh to
#   <dest>:<dest-dir>/<name>/<name>.tar.zst  (+ .sha256, manifest, record). NOT saved by default (it is not wiped either):
#   mnt/llm-models (29 GB of re-downloadable HF models, kept in place by the migration). --include-models saves it too.
#   Only APP content is needed: the other NVMe partitions (bootloader copies, ESP, kernel, ...) and the eMMC are untouched by the
#   migration and rebuilt by the flash tools on the host if ever needed (docs/setup/flash-playbook.md).
# Verification (all must pass, else no record is written and migrate refuses):
#   1. sha256 of the compressed stream computed on the board while sending == sha256sum of the stored file on the remote side;
#   2. the archive is read back from the remote side and `tar --compare`d against the mounted, read-only source (content, mode,
#      owner, mtime, symlinks), and its member count equals the source's file count.
# Transport: ssh with the OPERATOR'S FORWARDED AGENT (the board holds no key to the backup host): from the workstation `ssh-add <KEY-OF-THE-BACKUP-HOST>`,
#   `ssh -A <BOARD_HOST>`, then `sudo --preserve-env=SSH_AUTH_SOCK bash backup_ubuntu_rootfs.sh backup --dest <USER>@<BACKUP_HOST>`. Remote needs zstd, tar, sha256sum.
# Env: XAVIER_HOST is NOT used (this runs on the board). XAVIER_STATE_DIR (default /var/lib/xavier-migrate on the key).
#   BACKUP_DEST_HOST (or XOS_BUILDER_HOST; no default, --dest wins), BACKUP_DEST_DIR (default $XOS_BUILDER_DIR/backup, else xavier-build/backup), BACKUP_SSH_OPTS.
# Idempotent: every run writes a NEW timestamped archive (never overwrites); `verify`/`status` are read-only.
# Owner: UbuntuExit (track G).
set -euo pipefail

PROG=backup_ubuntu_rootfs.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$here/common.sh"

DEST_HOST=$(xos_cfg_any BACKUP_DEST_HOST XOS_BUILDER_HOST || true)
DEST_DIR=${BACKUP_DEST_DIR:-$(xos_cfg XOS_BUILDER_DIR || echo xavier-build)/backup}
NAME= LEVEL=3 COMPARE=1 INCLUDE_MODELS=0 RECORD=
EXCLUDES=()
read -r -a SSH_OPTS <<<"${BACKUP_SSH_OPTS:--o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ServerAliveInterval=15 -o Compression=no}"
TAR_CREATE=(tar --create --numeric-owner --xattrs '--xattrs-include=*' --acls --one-file-system --format=posix)
TAR_X_FLAGS=(--numeric-owner --xattrs '--xattrs-include=*' --acls -p)

usage() { sed -n '2,36p' "$0" | sed 's/^# \{0,1\}//'; }
cmd=${1:-}; [[ -n $cmd && $cmd != -h && $cmd != --help ]] || { usage; exit 2; }
shift
while (($#)); do
  case $1 in
    --dry-run) DRY=1 ;;
    --dest) DEST_HOST=${2:?}; shift ;;
    --dest-dir) DEST_DIR=${2:?}; shift ;;
    --name) NAME=${2:?}; shift ;;
    --exclude) EXCLUDES+=("${2#/}"); shift ;;
    --include-models) INCLUDE_MODELS=1 ;;
    --no-compare) COMPARE=0 ;;
    --level) LEVEL=${2:?}; shift ;;
    --record) RECORD=${2:?}; shift ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
((INCLUDE_MODELS)) || EXCLUDES+=(mnt/llm-models)
# de-duplicate
mapfile -t EXCLUDES < <(printf '%s\n' "${EXCLUDES[@]}" | awk 'NF && !s[$0]++')

# remote shell: ssh in production, a local bash in test mode (the "remote" is then a directory on the test host)
rsh() {
  if [[ $TESTMODE == 1 ]]; then bash -c "$1"
  else
    [[ -n $DEST_HOST ]] || die "no backup host: pass --dest USER@HOST, or set BACKUP_DEST_HOST (or XOS_BUILDER_HOST) in the environment of this run"
    ssh "${SSH_OPTS[@]}" "$DEST_HOST" "$1"
  fi
}
q() { printf '%q' "$1"; }

trap cleanup_mounts EXIT
guard_root_user
mkdir -p "$STATE_DIR"; chmod 700 "$STATE_DIR"
log_to "$STATE_DIR/migrate.log"

case $cmd in
  status)
    find "$STATE_DIR" -maxdepth 1 -name 'backup-*.verified' -printf '%f\n' | sort | while read -r f; do
      say "$f: archive=$(rec_get "$STATE_DIR/$f" DEST_FILE) sha256=$(rec_get "$STATE_DIR/$f" ARCHIVE_SHA256) compare=$(rec_get "$STATE_DIR/$f" COMPARE) excludes=$(rec_get "$STATE_DIR/$f" EXCLUDES)"
    done
    exit 0 ;;
  verify)
    tools_need awk
    [[ -n $RECORD ]] || RECORD=$(latest_record)
    [[ -f $RECORD ]] || die "no backup record in $STATE_DIR"
    [[ -n $DEST_HOST ]] || DEST_HOST=$(rec_get "$RECORD" DEST_HOST)
    f=$(rec_get "$RECORD" DEST_FILE); want=$(rec_get "$RECORD" ARCHIVE_SHA256); size=$(rec_get "$RECORD" ARCHIVE_BYTES)
    say "re-checking $f on the remote side (reads the whole archive there; a few minutes)"
    got=$(rsh "sha256sum $(q "$f") | cut -d' ' -f1") || die "cannot read $f on the remote side"
    gsize=$(rsh "stat -c %s $(q "$f")")
    [[ $got == "$want" ]] || die "remote sha256 $got != recorded $want: THE BACKUP IS NOT INTACT"
    [[ $gsize == "$size" ]] || die "remote size $gsize != recorded $size"
    [[ $(rec_get "$RECORD" COMPARE) == OK ]] || die "the record says COMPARE=$(rec_get "$RECORD" COMPARE): the content check was not done"
    say "OK: $f sha256 $want, $size bytes, content comparison was OK at $(rec_get "$RECORD" COMPARE_UTC)"
    exit 0 ;;
  backup) ;;
  *) usage; die "unknown subcommand $cmd" ;;
esac

# ------------------------------------------------------------------------------------------------------------------ backup
tools_need tar zstd dumpe2fs e2fsck blkid lsblk findmnt sha256sum awk find sort mountpoint mkfifo stat
[[ -n $NAME ]] || NAME=ubuntu2004-app-$(date -u +%Y%m%dT%H%M%SZ)
[[ $NAME =~ ^[A-Za-z0-9._-]+$ ]] || die "--name must match [A-Za-z0-9._-]+"
REMOTE_DIR=$DEST_DIR/$NAME
ARCHIVE=$REMOTE_DIR/$NAME.tar.zst
REC=$STATE_DIR/backup-$NAME.verified
WORK=$(mktemp -d "$STATE_DIR/work.XXXXXX")
trap 'cleanup_mounts; rm -rf "$WORK"' EXIT

say "== guards"
guard_target_device_kind
guard_booted_from_key
guard_target_identity
guard_target_unmounted
FS_UUID=$(fs_uuid "$TARGET_DEV")
FP_BEFORE=$(fs_fingerprint "$TARGET_DEV")   # taken again after the unmount below; both must agree
fs_needs_recovery "$TARGET_DEV" && die "$TARGET_DEV needs journal recovery (unclean shutdown). A read-only mount would be refused and the data may be older than the disk. Run: e2fsck -fp $TARGET_DEV  (e2fsprogs >= 1.47 on the key), then re-run."

say "== read-only mount"
mount_target ro
[[ -r $MNT/etc/os-release ]] || die "$MNT/etc/os-release missing: is this the Ubuntu rootfs?"
SRC_OS=$(awk -F= '$1=="PRETTY_NAME"{gsub(/"/,"",$2); gsub(/ /,"_",$2); print $2}' "$MNT/etc/os-release")
[[ $TESTMODE == 1 || $SRC_OS == Ubuntu_20.04* ]] || die "the target holds '$SRC_OS', not Ubuntu 20.04: refusing to record it as the Ubuntu backup"
[[ $TESTMODE == 1 || ! -e $MNT/.xavier-migrate-state ]] || die "the target carries .xavier-migrate-state: it is already being migrated; a backup of that is not the Ubuntu rootfs"
USED=$(df -B1 --output=used "$MNT" | tail -n1 | tr -d ' ')
EXCL_BYTES=0
for e in "${EXCLUDES[@]}"; do
  [[ -e $MNT/$e ]] && EXCL_BYTES=$((EXCL_BYTES + $(du -sxB1 "$MNT/$e" | cut -f1)))
done
EST=$((USED - EXCL_BYTES))
((EST > 0)) || EST=$USED
say "source: $SRC_OS fs UUID $FS_UUID, used $((USED / 1048576)) MiB, excluded [${EXCLUDES[*]:-nothing}] $((EXCL_BYTES / 1048576)) MiB -> to save about $((EST / 1048576)) MiB before compression"

say "== remote side"
rsh "mkdir -p $(q "$DEST_DIR") && [ ! -e $(q "$REMOTE_DIR") ]" || die "$DEST_HOST:$REMOTE_DIR already exists or $DEST_DIR is not creatable (backups are never overwritten)"
AVAIL=$(rsh "df -B1 --output=avail $(q "$DEST_DIR") | tail -n1" | tr -d ' ')
((AVAIL > EST + EST / 10 + 2 * 1024 ** 3)) || die "remote free space $((AVAIL / 1048576)) MiB < estimate $((EST / 1048576)) MiB + 10 % + 2 GiB (worst case: incompressible data)"
rsh "command -v zstd >/dev/null && command -v tar >/dev/null && command -v sha256sum >/dev/null" || die "remote side lacks zstd/tar/sha256sum"
say "remote $DEST_HOST: $((AVAIL / 1048576)) MiB free for $DEST_DIR"

excl_tar=() excl_find=(-type s -prune -o)   # sockets cannot be archived by tar (none expected on an offline rootfs): neither tar nor the count sees them
for e in "${EXCLUDES[@]}"; do excl_tar+=("--exclude=./$e"); excl_find+=(-path "./$e" -prune -o); done
if ((DRY)); then
  say "DRY-RUN: would run: ${TAR_CREATE[*]} ${excl_tar[*]} -C $MNT -f - . | zstd -T0 -$LEVEL | tee >(sha256sum) | ssh $DEST_HOST 'cat > $ARCHIVE.partial'"
  say "DRY-RUN: then mv .partial -> $ARCHIVE, sha256sum remote, read back + tar --compare, write $REC"
  umount_target
  exit 0
fi

say "== manifest of the source ($NAME)"
rsh "mkdir -p $(q "$REMOTE_DIR")"
( cd "$MNT" && find . -xdev "${excl_find[@]}" -printf '%y %#m %U %G %s %T@ %p -> %l\0' ) >"$WORK/manifest.nul"
FILES=$(tr -dc '\0' <"$WORK/manifest.nul" | wc -c | tr -d ' ')
tr '\0' '\n' <"$WORK/manifest.nul" | zstd -q -T0 -3 >"$WORK/manifest.txt.zst"
say "source has $FILES filesystem objects"

say "== streaming: tar | zstd -$LEVEL | ssh (this is the long step; 40-70 GB read, 15-40 min [INFERENCE: not measured on the board])"
T0=$(date +%s)
mkfifo "$WORK/sha.fifo"
( sha256sum <"$WORK/sha.fifo" | cut -d' ' -f1 >"$WORK/sha.local" ) &
SHAPID=$!
set +e
"${TAR_CREATE[@]}" "${excl_tar[@]}" -C "$MNT" -f - . | zstd -q -T0 "-$LEVEL" | tee "$WORK/sha.fifo" | rsh "cat > $(q "$ARCHIVE").partial"
ps=("${PIPESTATUS[@]}")
set -e
wait "$SHAPID" || true
((ps[0] == 0 && ps[1] == 0 && ps[2] == 0 && ps[3] == 0)) || die "pipeline failed (tar=${ps[0]} zstd=${ps[1]} tee=${ps[2]} ssh=${ps[3]}); partial archive left at $DEST_HOST:$ARCHIVE.partial, nothing recorded"
LOCAL_SHA=$(cat "$WORK/sha.local")
[[ $LOCAL_SHA =~ ^[0-9a-f]{64}$ ]] || die "no local sha256 computed"
say "stream done in $(($(date +%s) - T0)) s; local sha256 of the compressed stream: $LOCAL_SHA"

say "== remote verification"
REMOTE_SHA=$(rsh "sha256sum $(q "$ARCHIVE").partial | cut -d' ' -f1")
BYTES=$(rsh "stat -c %s $(q "$ARCHIVE").partial")
[[ $REMOTE_SHA == "$LOCAL_SHA" ]] || die "sha256 mismatch: sent $LOCAL_SHA, stored $REMOTE_SHA (partial left in place, nothing recorded)"
rsh "mv $(q "$ARCHIVE").partial $(q "$ARCHIVE") && cd $(q "$REMOTE_DIR") && sha256sum $(q "$NAME.tar.zst") >$(q "$NAME.tar.zst.sha256")"
zstd -dc "$WORK/manifest.txt.zst" | rsh "cat > $(q "$REMOTE_DIR/$NAME.manifest.txt")"
say "stored $BYTES bytes, sha256 $REMOTE_SHA identical on both sides"

COMPARE_RES=SKIPPED COMPARE_UTC=-
if ((COMPARE)); then
  say "== content verification: read back from the remote side and tar --compare against the read-only source"
  T1=$(date +%s)
  set +e
  rsh "zstd -dc $(q "$ARCHIVE")" | tar --compare --numeric-owner --quoting-style=escape --verbose -C "$MNT" -f - >"$WORK/compare.list" 2>"$WORK/compare.err"
  ps=("${PIPESTATUS[@]}")
  set -e
  MEMBERS=$(wc -l <"$WORK/compare.list" | tr -d ' ')
  if ((ps[0] == 0 && ps[1] == 0)) && [[ ! -s $WORK/compare.err ]] && ((MEMBERS == FILES)); then
    COMPARE_RES=OK COMPARE_UTC=$(date -u +%FT%TZ)
    say "tar --compare: OK, $MEMBERS members == $FILES source objects ($(($(date +%s) - T1)) s)"
  else
    head -20 "$WORK/compare.err" >&2 || true
    die "content verification FAILED (zstd=${ps[0]} tar=${ps[1]} members=$MEMBERS source-objects=$FILES): the archive is NOT trustworthy, nothing recorded"
  fi
else
  warn "--no-compare: content not verified; the record says COMPARE=SKIPPED and migrate_nvme_to_arch.sh will refuse it"
fi

FP_AFTER=$(fs_fingerprint "$TARGET_DEV")
[[ $FP_AFTER == "$FP_BEFORE" ]] || die "the target filesystem's write time changed while it was being backed up (fingerprint $FP_BEFORE -> $FP_AFTER)"
umount_target
{
  echo "RECORD_VERSION=1"
  echo "NAME=$NAME"
  echo "CREATED_UTC=$(date -u +%FT%TZ)"
  echo "DEST_HOST=$DEST_HOST"
  echo "DEST_FILE=$ARCHIVE"
  echo "ARCHIVE_SHA256=$REMOTE_SHA"
  echo "ARCHIVE_BYTES=$BYTES"
  echo "SOURCE_OS=$SRC_OS"
  echo "SOURCE_OBJECTS=$FILES"
  echo "SOURCE_USED_BYTES=$USED"
  echo "EXCLUDES=$(IFS=,; echo "${EXCLUDES[*]}")"
  echo "TARGET_DEV=$TARGET_DEV"
  echo "TARGET_PARTUUID=$TARGET_PARTUUID"
  echo "FS_UUID=$FS_UUID"
  echo "FS_FINGERPRINT=$FP_AFTER"
  echo "TAR_RESTORE_FLAGS=${TAR_X_FLAGS[*]}"
  echo "COMPARE=$COMPARE_RES"
  echo "COMPARE_UTC=$COMPARE_UTC"
} >"$REC.new"
mv "$REC.new" "$REC"; chmod 600 "$REC"
rsh "cat > $(q "$REMOTE_DIR/$NAME.verified")" <"$REC"
say "== BACKUP VERIFIED"
say "record   : $REC   (copy on remote: $REMOTE_DIR/$NAME.verified)"
say "archive  : $DEST_HOST:$ARCHIVE"
say "sha256   : $REMOTE_SHA"
say "size     : $BYTES bytes   objects: $FILES   excluded: ${EXCLUDES[*]:-none}"
say "fs UUID  : $FS_UUID  (migrate_nvme_to_arch.sh wipe-and-extract needs: --confirm $FS_UUID)"
say "keep this archive until the Arch system has run stably on the NVMe (ADR 0011: at least 14 days); never delete it by script."
