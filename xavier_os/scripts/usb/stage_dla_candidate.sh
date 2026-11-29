#!/usr/bin/env bash
# stage_dla_candidate.sh - stage / unstage the ADR 0019 DLA device-tree TEST entry: a non-default extlinux label `arch-mainline-L5` that boots the
# deployed xavier3 kernel Image with the DLA candidate DTB from /boot/omarchy/dla-xavier3/. Runs ON THE BOARD (booted arch-mainline-L4), as root.
# Why: ADR 0019 wants the first DLA experiment to be one undoable, non-default boot entry; apply_extlinux_label.sh (target mainline-l5) writes the
# block, this script adds everything around it: pinned inputs, refusals, ownership state and an exact rollback.
#
#   stage_dla_candidate.sh status [--root DIR]                    read only: what is staged / drifted / unowned, every label with its menu digit
#   stage_dla_candidate.sh stage  --candidate FILE [--root DIR] [--confirm] [--dry-run]
#   stage_dla_candidate.sh remove [--root DIR] [--confirm] [--dry-run]
#
# What `stage` does (and ONLY this): copies the deployed xavier3 Image and the candidate DTB (both sha256-pinned) into the NEW directory
# /boot/omarchy/dla-xavier3/ and has apply_extlinux_label.sh add the managed block `arch-mainline-L5` (cmdline copied from the L4 label, nothing
# else). DEFAULT, TIMEOUT and every existing label stay byte for byte as they are. It never boots, reboots, loads a module, installs a module,
# edits /boot/Image or the L4 files, or changes DEFAULT.
# What `remove` does: puts the exact previous extlinux.conf back (verified by sha256) and deletes only the files it created.
#
# THIS TOOL DOES NOT AUTHORIZE A BOOT. ADR 0019 / 0009 / 0013 need a snapshot of the board (extlinux.conf, /boot/omarchy, module and DT state) BEFORE
# and AFTER every real run, and a SEPARATE explicit approval for the single test boot (serial capture on <BUILD_HOST>, retry counter 3, physical power-cycle
# operator, rescue entries `primary` / `arch-usb`). A module load is yet another approval. Nothing here checks those: that is the operator's duty.
#
# Real root vs fixture:
#   no --root   the real root `/`: needs EUID 0, `--confirm` (stage/remove; "snapshots taken, I know this changes the board's extlinux.conf") and the board
#               itself: aarch64, running kernel 6.18.63-xavier3-gpu booted with the L4 root, /boot on the root filesystem, no DLA module loaded.
#   --root DIR  an offline fixture tree, ONLY as a non-root user (refused as root, refused when DIR is `/`); no live-system check is made. The expected
#               hashes can then be replaced for synthetic fixture files by the env variables STAGE_DLA_EXPECT_CANDIDATE_SHA256, _BASELINE_DTB_SHA256,
#               _KERNEL_SHA256 and _FIRMWARE_SHA256 (see below). On the real root any of them set is an error, never silently ignored.
#
# Pins (ADR 0019): candidate DTB 4a2eea72...cb41, deployed L4 DTB 5d730ef7...05b8, deployed xavier3 Image c0291061...95f5, firmware
# nvhost_nvdla010.fw 1fe7a14e...2482. The firmware variable is spelled STAGE_DLA_EXPECT_FIRMWARE_SHA256.
#
# Refuses (stage; everything is checked before the first write): DEFAULT != arch-mainline-L4, TIMEOUT != 30, CR in the file, the L4/primary/arch-usb
# labels missing or duplicated or with missing files, the L4 label not naming the pinned xavier3 files, L4 Image / L4 DTB / candidate / firmware hash
# differences, a candidate that is not a padded DTB, any existing `arch-mainline-L5` label or marker, any label using dla-xavier3, an existing
# /boot/omarchy/dla-xavier3 (file, directory or symlink), no free room, a DLA module installed, resolvable, listed in modules-load / modprobe config
# or loaded, DLA nodes already in the running device tree, a L4 APPEND that apply_extlinux_label.sh would not reproduce exactly, a lock held by another run.
# Idempotent: `stage` again with the same candidate prints `already staged` and changes nothing; `remove` with nothing staged changes nothing.
#
# State (all next to extlinux.conf, created before the first mutation, removed last by `remove`):
#   extlinux.conf.xavier-dla-stage       key=value state (phase staging|staged|removing, pins, sha256 of the extlinux.conf before and after, partuuid)
#   extlinux.conf.xavier-dla-stage.pre-extlinux   byte for byte copy of the extlinux.conf as it was before `stage`
#   extlinux.conf.xavier-dla-stage.lock  exists while a run is active
# apply_extlinux_label.sh's own backups (.xavier-orig, .xavier-prev-*) stay where they are; `remove` never deletes them.
#
# Failure and crash handling:
#   * A failed or interrupted `stage` examines the real state by sha256: extlinux.conf unchanged -> deletes exactly the files it created (each one hash
#     checked, directory removed with rmdir, never rm -r) and its state; extlinux.conf changed in any way other than the predicted one -> touches nothing
#     and keeps all state and prints what to do. It never restores the extlinux.conf on its own after apply_extlinux_label.sh finished.
#   * After a kill -9 / power loss the state file says phase=staging: `stage` then refuses and `remove` rolls back by the same sha256 rule
#     (extlinux.conf == recorded pre state -> only the files are cleaned; == recorded predicted post state -> label removed by apply_extlinux_label.sh and
#     verified equal to the saved original; anything else -> refused, nothing touched). A stale `.lock` after a crash is NOT broken automatically:
#     check that no stage_dla_candidate.sh runs, then delete that file by hand.
#   * `remove` refuses (and changes nothing) if extlinux.conf differs from what `stage` wrote (someone else edited it meanwhile), if the directory holds
#     anything it did not create, or if apply_extlinux_label.sh would not give back the exact saved original.
#
# Limitations: the extlinux.conf is shared with other tools and nothing but this script's lock excludes them, so a writer racing the few milliseconds
# between the final sha256 check and apply_extlinux_label.sh's own atomic mv would be detected afterwards (state kept, nothing auto-reverted) but not
# prevented; the DLA-module / autoload audit is a point-in-time check of known paths (modules dirs, depmod maps, modules-load.d, /etc/modules, modprobe.d,
# /etc/xavier, xavier-gpu-load) and must be repeated right before a boot; the menu digit of arch-mainline-L5 must be re-read on the board (`status`) and on
# the serial menu before the boot; the tool cannot know that the Image/DTB pair boots, only that they are the pinned bytes.
# Needs bash >= 4, GNU/BSD coreutils, sha256sum or shasum.
set -euo pipefail

PROG=stage_dla_candidate.sh
HERE=$(cd "$(dirname "$0")" && pwd -P)
APPLY=$HERE/apply_extlinux_label.sh

PIN_CANDIDATE_SHA=4a2eea725c32472ae6bb4e59d341bb65e56df9feae78863e34709db220cdcb41
PIN_L4_DTB_SHA=5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8
PIN_IMAGE_SHA=c029106061f4f138ada9e6f03d7b59f5cae2ddf3d95d3bb2a25705f94b5195f5
PIN_FIRMWARE_SHA=1fe7a14e6c9a3a0fcd46d6be419c531aeeaa475097c5687f674172eaac7c2482
KREL=6.18.63-xavier3-gpu
L4_LABEL=arch-mainline-L4
L5_LABEL=arch-mainline-L5
L5_MARKER_RE='^# (BEGIN|END) xavier-arch-mainline-L5'
L4_KDIR=/boot/omarchy/mainline-6.18.63-xavier3-gpu
STAGE_DIR=/boot/omarchy/dla-xavier3
IMAGE_NAME=Image-$KREL
DTB_NAME=tegra194-p2972-0000.dtb
MAX_LABELS=10

die() { echo "$PROG: $*" >&2; exit 1; }
say() { echo "$PROG: $*"; }
usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; }

((BASH_VERSINFO[0] >= 4)) || die "needs bash >= 4"

cmd=${1:-}
[[ -n $cmd ]] || { usage; exit 2; }
shift
case $cmd in
  status | stage | remove) ;;
  -h | --help) usage; exit 0 ;;
  *) echo "$PROG: unknown command '$cmd' (status|stage|remove)" >&2; exit 2 ;;
esac
CANDIDATE= ROOT_ARG= CONFIRM=0 DRY=0
while (($#)); do
  case $1 in
    --candidate) (($# >= 2)) || die "--candidate needs a file"; CANDIDATE=$2; shift 2 ;;
    --root) (($# >= 2)) || die "--root needs a directory"; ROOT_ARG=$2; shift 2 ;;
    --confirm) CONFIRM=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[[ $cmd == stage || -z $CANDIDATE ]] || die "--candidate belongs to stage only"
{ [[ $cmd == stage ]] && [[ -z $CANDIDATE ]]; } && die "stage needs --candidate FILE"
{ [[ $cmd == status ]] && ((DRY || CONFIRM)); } && die "status takes no --dry-run/--confirm"

# --- root: real `/` (R empty) or an offline fixture tree ----------------------------------------------------------
R= FIXTURE=0
if [[ -n $ROOT_ARG ]]; then
  ((EUID != 0)) || die "--root is for non-root offline fixtures only; refused for root (the real root is always /, and needs --confirm)"
  [[ -d $ROOT_ARG ]] || die "--root $ROOT_ARG is not a directory"
  R=$(cd -P -- "$ROOT_ARG" && pwd -P)
  [[ $R != / ]] || die "--root resolves to /: omit --root for the real root"
  [[ $R != *[[:space:]]* ]] || die "--root must not contain blanks"
  FIXTURE=1
else
  if [[ $cmd != status ]]; then
    ((EUID == 0)) || die "run as root (sudo): $cmd changes the board's extlinux.conf"
    ((DRY || CONFIRM)) || die "refusing: the real root needs --confirm (after the before-snapshots of the board; it does not authorize any boot), or --dry-run"
  fi
fi

EXP_CAND=$PIN_CANDIDATE_SHA EXP_L4DTB=$PIN_L4_DTB_SHA EXP_IMAGE=$PIN_IMAGE_SHA EXP_FW=$PIN_FIRMWARE_SHA OVERRIDES=0
override() { # ENV VAR NAME -> sets the variable named $2
  local v=${!1:-}
  [[ -n $v ]] || return 0
  ((FIXTURE)) || die "$1 is set: expected-hash overrides exist only for --root fixtures run as non-root, never for the real root"
  [[ $v =~ ^[0-9a-f]{64}$ ]] || die "$1 must be 64 lowercase hex characters"
  printf -v "$2" '%s' "$v"; OVERRIDES=1
}
override STAGE_DLA_EXPECT_CANDIDATE_SHA256 EXP_CAND
override STAGE_DLA_EXPECT_BASELINE_DTB_SHA256 EXP_L4DTB
override STAGE_DLA_EXPECT_KERNEL_SHA256 EXP_IMAGE
override STAGE_DLA_EXPECT_FIRMWARE_SHA256 EXP_FW

EXT=$R/boot/extlinux/extlinux.conf
STATE=$EXT.xavier-dla-stage
PRE=$STATE.pre-extlinux
LOCK=$STATE.lock
D=$R$STAGE_DIR
L4_IMAGE_PATH=$L4_KDIR/Image-$KREL
L4_DTB_PATH=$L4_KDIR/$DTB_NAME

# --- small helpers -------------------------------------------------------------------------------------------------
trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }
sha() { # FILE -> sha256 hex (rc 1 when unreadable)
  if command -v sha256sum >/dev/null 2>&1; then sha256sum -- "$1" | cut -d' ' -f1; else shasum -a 256 -- "$1" | cut -d' ' -f1; fi
}
sha_or_none() { if [[ -f $1 ]]; then sha "$1" || printf none; else printf none; fi; }
fsize() { echo $(($(wc -c <"$1"))); }
be32() { local h; h=$(od -An -tx1 -j"$2" -N4 "$1" | tr -d ' \n'); echo $((16#$h)); }
PROBLEMS=()
bad() { PROBLEMS+=("$*"); }
die_problems() {
  local p
  echo "$PROG: refusing:" >&2
  for p in "${PROBLEMS[@]}"; do echo "  - $p" >&2; done
  exit 1
}
under_root() { local p=$1; printf '%s/%s' "$R" "${p#/}"; }

# --- extlinux parse (the way L4TLauncher reads it, like apply_extlinux_label.sh) ---------------------------------
D_DEFAULT= D_TIMEOUT= N_DEFAULT=0 N_TIMEOUT=0
LAB_NAMES=() LAB_LINUX=() LAB_FDT=() LAB_INITRD=() LAB_APPEND=()
parse_ext() { # FILE
  D_DEFAULT= D_TIMEOUT= N_DEFAULT=0 N_TIMEOUT=0
  LAB_NAMES=() LAB_LINUX=() LAB_FDT=() LAB_INITRD=() LAB_APPEND=()
  local i=-1 line
  while IFS= read -r line || [[ -n $line ]]; do
    line=$(trim "${line%%#*}")
    [[ -n $line ]] || continue
    case $line in
      DEFAULT | DEFAULT[[:space:]]*) D_DEFAULT=$(trim "${line#DEFAULT}"); N_DEFAULT=$((N_DEFAULT + 1)) ;;
      TIMEOUT | TIMEOUT[[:space:]]*) D_TIMEOUT=$(trim "${line#TIMEOUT}"); N_TIMEOUT=$((N_TIMEOUT + 1)) ;;
      LABEL[[:space:]]*) i=$((i + 1)); LAB_NAMES[i]=$(trim "${line#LABEL}"); LAB_LINUX[i]= LAB_FDT[i]= LAB_INITRD[i]= LAB_APPEND[i]= ;;
      LINUX[[:space:]]*) if ((i >= 0)); then LAB_LINUX[i]=$(trim "${line#LINUX}"); fi ;;
      FDT[[:space:]]*) if ((i >= 0)); then LAB_FDT[i]=$(trim "${line#FDT}"); fi ;;
      INITRD[[:space:]]*) if ((i >= 0)); then LAB_INITRD[i]=$(trim "${line#INITRD}"); fi ;;
      APPEND[[:space:]]*) if ((i >= 0)); then LAB_APPEND[i]=$(trim "${line#APPEND}"); fi ;;
    esac
  done <"$1"
}
label_count() { local i n=0; for i in "${!LAB_NAMES[@]}"; do if [[ ${LAB_NAMES[i]} == "$1" ]]; then n=$((n + 1)); fi; done; echo "$n"; }
label_index() { local i; for i in "${!LAB_NAMES[@]}"; do if [[ ${LAB_NAMES[i]} == "$1" ]]; then printf '%s' "$i"; return 0; fi; done; return 1; }
print_menu() {
  local i
  echo "--- menu (digit = label as L4TLauncher numbers it; re-read it on the board and on the serial menu before any boot)"
  for i in "${!LAB_NAMES[@]}"; do
    echo "  $i = ${LAB_NAMES[i]}$([[ ${LAB_NAMES[i]} == "$D_DEFAULT" ]] && echo '  [DEFAULT]')"
  done
}
# non-empty regular file under the root, for a LINUX/FDT/INITRD path
path_ok() { local f; f=$(under_root "$1"); [[ -f $f && -s $f ]]; }
label_files() { # label idx -> problems for its files
  local idx=$1 p
  [[ -n ${LAB_LINUX[idx]} ]] || { bad "label ${LAB_NAMES[idx]} has no LINUX line"; return 0; }
  for p in "${LAB_LINUX[idx]}" "${LAB_FDT[idx]}" "${LAB_INITRD[idx]}"; do
    [[ -n $p ]] || continue
    path_ok "$p" || bad "label ${LAB_NAMES[idx]}: $p is missing or empty under ${R:-/}"
  done
}
root_partuuids() { # APPEND string -> the root= tokens, one per line
  local t; local -a toks
  read -ra toks <<<"$1"
  for t in ${toks[@]+"${toks[@]}"}; do [[ $t != root=* ]] || printf '%s\n' "$t"; done
}

# --- apply_extlinux_label.sh wrapper -------------------------------------------------------------------------------
run_apply() { env -u EXTLINUX LC_ALL=C bash "$APPLY" "$@"; }
apply_add_args() { # FILE EXTRA
  local -a a=(add --target mainline-l5 --partuuid "$L4_PARTUUID" --kdir "$STAGE_DIR" --krel "$KREL")
  [[ -z $2 ]] || a+=(--extra-args "$2")
  a+=(--extlinux "$1")
  printf '%s\0' "${a[@]}"
}

# --- state file ----------------------------------------------------------------------------------------------------
ST_PHASE= ST_CAND= ST_IMAGE= ST_PRE= ST_POST= ST_PARTUUID= ST_EXTRA= ST_APPLY= ST_DIGIT= ST_CREATED=
state_load() {
  local line k v
  ST_PHASE= ST_CAND= ST_IMAGE= ST_PRE= ST_POST= ST_PARTUUID= ST_EXTRA= ST_APPLY= ST_DIGIT= ST_CREATED=
  local have=" "
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ -z $line || $line == '#'* ]]; then continue; fi
    [[ $line == *=* ]] || die "state file $STATE is corrupt (line without '='): nothing touched; inspect it by hand"
    k=${line%%=*} v=${line#*=}
    [[ $have != *" $k "* ]] || die "$STATE: duplicate key '$k'; nothing touched"
    case $k in
      tool) [[ $v == stage_dla_candidate ]] || die "$STATE: foreign state file (tool=$v): nothing touched" ;;
      version) [[ $v == 1 ]] || die "$STATE: unknown state version '$v': nothing touched" ;;
      label) [[ $v == "$L5_LABEL" ]] || die "$STATE: label '$v' is not ours" ;;
      dir) [[ $v == "$STAGE_DIR" ]] || die "$STATE: dir '$v' is not ours" ;;
      krel) [[ $v == "$KREL" ]] || die "$STATE: krel '$v' is not ours" ;;
      phase) [[ $v == staging || $v == staged || $v == removing ]] || die "$STATE: bad phase '$v'"; ST_PHASE=$v ;;
      candidate_sha) [[ $v =~ ^[0-9a-f]{64}$ ]] || die "$STATE: bad $k"; ST_CAND=$v ;;
      image_sha) [[ $v =~ ^[0-9a-f]{64}$ ]] || die "$STATE: bad $k"; ST_IMAGE=$v ;;
      pre_sha) [[ $v =~ ^[0-9a-f]{64}$ ]] || die "$STATE: bad $k"; ST_PRE=$v ;;
      post_sha) [[ $v =~ ^[0-9a-f]{64}$ ]] || die "$STATE: bad $k"; ST_POST=$v ;;
      apply_sha) [[ $v =~ ^[0-9a-f]{64}$ ]] || die "$STATE: bad $k"; ST_APPLY=$v ;;
      partuuid) [[ $v =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "$STATE: bad $k"; ST_PARTUUID=$v ;;
      digit) [[ $v =~ ^[0-9]+$ ]] || die "$STATE: bad $k"; ST_DIGIT=$v ;;
      extra_args) ST_EXTRA=$v ;;
      created) ST_CREATED=$v ;;
      *) die "$STATE: unknown key '$k': nothing touched" ;;
    esac
    have+="$k "
  done <"$STATE"
  for k in tool version label dir krel phase candidate_sha image_sha pre_sha post_sha partuuid digit; do
    [[ $have == *" $k "* ]] || die "$STATE: key '$k' missing: state incomplete or hand-edited, nothing touched"
  done
  return 0
}
state_write() { # PHASE (rest from ST_*), atomic
  ST_PHASE=$1
  {
    echo "tool=stage_dla_candidate"
    echo "version=1"
    echo "phase=$ST_PHASE"
    echo "label=$L5_LABEL"
    echo "dir=$STAGE_DIR"
    echo "krel=$KREL"
    echo "candidate_sha=$ST_CAND"
    echo "image_sha=$ST_IMAGE"
    echo "pre_sha=$ST_PRE"
    echo "post_sha=$ST_POST"
    echo "apply_sha=$ST_APPLY"
    echo "partuuid=$ST_PARTUUID"
    echo "digit=$ST_DIGIT"
    echo "extra_args=$ST_EXTRA"
    echo "created=$ST_CREATED"
  } >"$STATE.new"
  sync
  mv -f -- "$STATE.new" "$STATE"
  sync
}

# --- lock, cleanup, exit handling ----------------------------------------------------------------------------------
LOCK_HELD=0 TMPD= MUTATING=0 MODE= DIR_MADE=0
acquire_lock() {
  if ! (set -o noclobber; printf '%s %s\n' "$$" "$(hostname)" >"$LOCK") 2>/dev/null; then
    die "$LOCK exists (held by: $(cat "$LOCK" 2>/dev/null || echo unknown)). If no $PROG is running, delete that file by hand and re-run; nothing was changed"
  fi
  LOCK_HELD=1
}

# own files in the staging directory; fills OWN_FILES, returns non-zero (with problems) if the directory holds anything else
OWN_FILES=()
inventory_dir() {
  OWN_FILES=()
  local e n rc=0
  [[ -e $D || -L $D ]] || return 0
  if [[ -L $D || ! -d $D ]]; then bad "$STAGE_DIR is not a plain directory"; return 1; fi
  while IFS= read -r e; do
    n=${e##*/}
    if [[ -L $e || ! -f $e ]]; then bad "$STAGE_DIR/$n is not a regular file we created"; rc=1; continue; fi
    case $n in
      "$IMAGE_NAME") [[ $(sha "$e") == "$ST_IMAGE" ]] || { bad "$STAGE_DIR/$n differs from the staged hash"; rc=1; continue; } ;;
      "$DTB_NAME") [[ $(sha "$e") == "$ST_CAND" ]] || { bad "$STAGE_DIR/$n differs from the staged hash"; rc=1; continue; } ;;
      "$IMAGE_NAME.part") [[ $(sha "$e") == "$ST_IMAGE" ]] || { bad "$STAGE_DIR/$n is incomplete or changed; retain for manual inspection"; rc=1; continue; } ;;
      "$DTB_NAME.part") [[ $(sha "$e") == "$ST_CAND" ]] || { bad "$STAGE_DIR/$n is incomplete or changed; retain for manual inspection"; rc=1; continue; } ;;
      *) bad "$STAGE_DIR/$n is not ours"; rc=1; continue ;;
    esac
    OWN_FILES+=("$e")
  done < <(find "$D" -mindepth 1 -maxdepth 1 2>/dev/null)
  return $rc
}
# delete the inventoried files and the directory (rmdir only); non-zero if anything is left
unlink_owned() {
  local f
  for f in ${OWN_FILES[@]+"${OWN_FILES[@]}"}; do rm -f -- "$f"; done
  [[ ! -e $D ]] || rmdir -- "$D"
}

recover_stage() { # a stage run failed after the state was written: classify by sha256, act only when provably safe
  local cur
  cur=$(sha_or_none "$EXT")
  if [[ $cur == "$ST_PRE" ]]; then
    PROBLEMS=()
    if ((!DIR_MADE)); then
      rm -f -- "$STATE" "$STATE.new" "$PRE" "$PRE.new"
      echo "$PROG: stage aborted before the directory was created; extlinux.conf unchanged; state removed" >&2
    elif inventory_dir && unlink_owned; then
      rm -f -- "$STATE" "$STATE.new" "$PRE" "$PRE.new"
      echo "$PROG: stage failed; ROLLED BACK: extlinux.conf unchanged (sha256 matches the saved state), the files created by this run and the state were removed" >&2
    else
      echo "$PROG: stage failed; extlinux.conf unchanged but the cleanup stopped (${PROBLEMS[*]:-see above}); state RETAINED ($STATE, phase=staging): inspect, then run '$PROG remove'" >&2
    fi
  elif [[ $cur == "$ST_POST" ]]; then
    echo "$PROG: stage failed AFTER the label was written (extlinux.conf equals the predicted post state). Nothing was reverted. State retained (phase=$ST_PHASE): run '$PROG status', then either '$PROG remove' to roll back, or leave it" >&2
  else
    echo "$PROG: stage failed and extlinux.conf (sha256 $cur) is neither the saved original ($ST_PRE) nor the predicted result ($ST_POST): someone else changed it, or apply_extlinux_label.sh was interrupted. NOTHING touched; state and saved original retained: $STATE, $PRE" >&2
  fi
}

on_exit() {
  local rc=$?
  trap - EXIT INT TERM HUP
  set +e
  if ((rc != 0 && MUTATING)); then
    if [[ $MODE == stage ]]; then recover_stage
    else echo "$PROG: remove did not finish; state RETAINED (phase=removing); nothing further was touched. Inspect with '$PROG status' and re-run '$PROG remove'" >&2; fi
  fi
  if ((LOCK_HELD)); then rm -f -- "$LOCK"; fi
  if [[ -n $TMPD && -d $TMPD ]]; then rm -rf -- "$TMPD"; fi
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# --- checks (read only; each appends to PROBLEMS) ------------------------------------------------------------------
L4_IDX= L4_APPEND= L4_PARTUUID=
check_baseline() {
  local i n toks f
  if [[ ! -f $EXT ]]; then bad "$EXT does not exist"; return 0; fi
  if grep -q $'\r' "$EXT"; then bad "$EXT contains CR characters (CRLF): not guessing"; return 0; fi
  parse_ext "$EXT"
  ((N_DEFAULT == 1)) || bad "$N_DEFAULT DEFAULT lines (need exactly one)"
  ((N_TIMEOUT == 1)) || bad "$N_TIMEOUT TIMEOUT lines (need exactly one)"
  [[ $D_DEFAULT == "$L4_LABEL" ]] || bad "DEFAULT is '$D_DEFAULT', required $L4_LABEL"
  [[ $D_TIMEOUT == 30 ]] || bad "TIMEOUT is '$D_TIMEOUT', required 30"
  for n in "$L4_LABEL" primary arch-usb; do
    [[ $(label_count "$n") == 1 ]] || bad "label '$n' must exist exactly once (found $(label_count "$n"))"
  done
  for n in primary arch-usb; do
    if i=$(label_index "$n"); then label_files "$i"; fi
  done
  if i=$(label_index "$L4_LABEL"); then
    L4_IDX=$i L4_APPEND=${LAB_APPEND[i]}
    [[ ${LAB_LINUX[i]} == "$L4_IMAGE_PATH" ]] || bad "$L4_LABEL LINUX is '${LAB_LINUX[i]}', expected $L4_IMAGE_PATH"
    [[ ${LAB_FDT[i]} == "$L4_DTB_PATH" ]] || bad "$L4_LABEL FDT is '${LAB_FDT[i]}', expected $L4_DTB_PATH"
    [[ -z ${LAB_INITRD[i]} ]] || bad "$L4_LABEL has an INITRD"
    toks=$(root_partuuids "$L4_APPEND")
    if [[ $toks =~ ^root=PARTUUID=([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})$ ]]; then
      L4_PARTUUID=${BASH_REMATCH[1]}
    else
      bad "$L4_LABEL APPEND must have exactly one root=PARTUUID=<lowercase guid> (found: ${toks//$'\n'/ })"
    fi
    f=$(under_root "$L4_IMAGE_PATH")
    [[ $(sha_or_none "$f") == "$EXP_IMAGE" ]] || bad "deployed xavier3 Image $L4_IMAGE_PATH sha256 is $(sha_or_none "$f"), pinned $EXP_IMAGE"
    f=$(under_root "$L4_DTB_PATH")
    [[ $(sha_or_none "$f") == "$EXP_L4DTB" ]] || bad "deployed L4 DTB $L4_DTB_PATH sha256 is $(sha_or_none "$f"), pinned $EXP_L4DTB"
  fi
}

check_firmware() {
  local fw=$R/usr/lib/firmware/nvhost_nvdla010.fw link=$R/usr/lib/firmware/nvidia/tegra194/nvdla.bin t
  if [[ ! -f $fw ]]; then bad "firmware /usr/lib/firmware/nvhost_nvdla010.fw missing"
  elif [[ $(sha "$fw") != "$EXP_FW" ]]; then bad "firmware nvhost_nvdla010.fw sha256 $(sha "$fw"), pinned $EXP_FW"; fi
  if [[ -L $link ]]; then
    t=$(readlink -f "$link" 2>/dev/null || true)
    [[ -n $t && $t == "$(readlink -f "$fw" 2>/dev/null || true)" ]] || bad "nvdla.bin does not resolve to the pinned firmware"
  else
    bad "/usr/lib/firmware/nvidia/tegra194/nvdla.bin is not the expected symlink to nvhost_nvdla010.fw"
  fi
}

check_no_dla_module() {
  local d f hit
  # live state (real root only; a fixture tree has no running system)
  if ((!FIXTURE)); then
    if [[ -r /proc/modules ]] && grep -qi nvdla /proc/modules; then bad "a DLA module is LOADED (/proc/modules)"; fi
    if command -v modinfo >/dev/null 2>&1 && modinfo nvhost-nvdla >/dev/null 2>&1; then bad "nvhost-nvdla is resolvable by modinfo"; fi
    if [[ -e /sys/module/nvhost_nvdla || -e /sys/module/nvhost-nvdla ]]; then bad "/sys/module/nvhost_nvdla exists: DLA driver loaded or built in"; fi
    if [[ -d /proc/device-tree ]] && [[ -n $(find /proc/device-tree -iname '*dla*' 2>/dev/null | head -n1 || true) ]]; then
      bad "the RUNNING device tree already has DLA nodes: not the expected L4 baseline"
    fi
  fi
  # installed or resolvable
  for d in usr/lib/modules lib/modules usr/local/lib/modules; do
    [[ -d $R/$d/$KREL ]] || continue
    hit=$(find "$R/$d/$KREL" -iname '*nvdla*' 2>/dev/null | head -n1 || true)
    [[ -z $hit ]] || bad "a DLA module file is installed for $KREL: ${hit#"$R"}"
    for f in "$R/$d/$KREL"/modules.*; do
      [[ -f $f ]] || continue
      if grep -aqi nvdla "$f"; then bad "${f#"$R"} names a DLA module for $KREL"; fi
    done
  done
  # autoload configuration
  for d in etc/modules-load.d usr/lib/modules-load.d usr/local/lib/modules-load.d run/modules-load.d; do
    [[ -d $R/$d ]] || continue
    for f in "$R/$d"/*; do
      [[ -f $f ]] || continue
      if grep -Ev '^[[:space:]]*([#;]|$)' "$f" | grep -qi nvdla; then bad "${f#"$R"} loads a DLA module at boot"; fi
    done
  done
  if [[ -f $R/etc/modules ]] && grep -Ev '^[[:space:]]*([#;]|$)' "$R/etc/modules" | grep -qi nvdla; then bad "/etc/modules lists a DLA module"; fi
  for d in etc/modprobe.d usr/lib/modprobe.d usr/local/lib/modprobe.d run/modprobe.d; do
    [[ -d $R/$d ]] || continue
    for f in "$R/$d"/*; do
      [[ -f $f ]] || continue
      if grep -Ev '^[[:space:]]*([#;]|$)' "$f" | grep -i nvdla | grep -qvE '^[[:space:]]*blacklist[[:space:]]'; then
        bad "${f#"$R"} has a non-blacklist modprobe rule for a DLA module"
      fi
    done
  done
  for f in "$R/etc/xavier/gpu.conf" "$R/usr/local/sbin/xavier-gpu-load"; do
    if [[ -f $f ]] && grep -qi nvdla "$f"; then bad "${f#"$R"} mentions a DLA module (GPU loader would load it)"; fi
  done
}

check_runtime() { # real root only
  local m
  ((!FIXTURE)) || return 0
  [[ $(uname -s) == Linux && $(uname -m) == aarch64 ]] || bad "not an aarch64 Linux board ($(uname -sm))"
  [[ $(uname -r) == "$KREL" ]] || bad "running kernel is $(uname -r), required $KREL (the kernel this experiment's module/ABI assumptions are about)"
  if [[ -r /proc/cmdline ]]; then
    [[ -z $L4_PARTUUID || " $(cat /proc/cmdline) " == *" root=PARTUUID=$L4_PARTUUID "* ]] \
      || bad "/proc/cmdline does not carry root=PARTUUID=$L4_PARTUUID: not booted from the L4 label of this extlinux.conf"
  else
    bad "/proc/cmdline unreadable"
  fi
  if command -v findmnt >/dev/null 2>&1; then
    m=$(findmnt -n -o TARGET -T /boot/extlinux/extlinux.conf 2>/dev/null || true)
    [[ $m == / ]] || bad "/boot is on '$m', not on the root filesystem: L4TLauncher reads the APP partition"
  else
    bad "findmnt missing: cannot confirm /boot is on the root filesystem"
  fi
}

check_candidate() {
  local tot used size avail need
  if [[ ! -f $CANDIDATE ]]; then bad "candidate '$CANDIDATE' is not a file"; return 0; fi
  [[ $(sha "$CANDIDATE") == "$EXP_CAND" ]] || bad "candidate sha256 is $(sha "$CANDIDATE"), pinned $EXP_CAND"
  [[ $EXP_CAND != "$EXP_L4DTB" ]] || bad "candidate pin equals the baseline DTB pin"
  size=$(fsize "$CANDIDATE")
  if ((size < 40)) || [[ $(od -An -tx1 -N4 "$CANDIDATE" | tr -d ' \n') != d00dfeed ]]; then bad "candidate is not a flattened device tree"; return 0; fi
  tot=$(be32 "$CANDIDATE" 4); used=$(($(be32 "$CANDIDATE" 12) + $(be32 "$CANDIDATE" 32)))
  ((size >= tot)) || bad "candidate ($size B) is shorter than its totalsize ($tot B): truncated"
  ((tot - used >= 32768)) || bad "candidate has only $((tot - used)) free bytes inside totalsize: needs the 64 KiB padded DTB"
  # room: two copies of the files plus a margin
  need=$((($(fsize "$(under_root "$L4_IMAGE_PATH")") + size) / 1024 + 32768))
  if [[ -d $R/boot/omarchy ]]; then
    avail=$(df -Pk "$R/boot/omarchy" 2>/dev/null | awk 'NR == 2 { print $4 }')
    [[ $avail =~ ^[0-9]+$ ]] && ((avail >= need)) || bad "free space under /boot/omarchy is '${avail:-unknown}' KiB, need $need KiB"
  fi
}

check_no_l5() { # nothing of ours or anybody's named like our test entry exists
  local i
  [[ -d $R/boot/omarchy && -w $R/boot/omarchy ]] || bad "/boot/omarchy is not a writable directory"
  [[ ! -e $D && ! -L $D ]] || bad "$STAGE_DIR already exists and no state of ours owns it: refusing to touch it"
  :
  if grep -Eq "$L5_MARKER_RE" "$EXT"; then bad "extlinux.conf already has xavier-arch-mainline-L5 markers (not ours: no state)"; fi
  [[ $(label_count "$L5_LABEL") == 0 ]] || bad "label $L5_LABEL already exists"
  for i in "${!LAB_NAMES[@]}"; do
    if [[ ${LAB_LINUX[i]} == *dla-xavier3* || ${LAB_FDT[i]} == *dla-xavier3* ]]; then bad "label ${LAB_NAMES[i]} already uses dla-xavier3"; fi
  done
  ((${#LAB_NAMES[@]} < MAX_LABELS)) || bad "already ${#LAB_NAMES[@]} labels: L4TLauncher honours at most $MAX_LABELS"
}

# --- predicted result: apply_extlinux_label.sh on a PRIVATE copy ---------------------------------------------------
EXTRA= PRED_POST= PRED_DIGIT=
private_roundtrip() {
  local priv base_append rendered pre_sha i
  TMPD=$(mktemp -d "${TMPDIR:-/tmp}/dla-stage.XXXXXX")
  priv=$TMPD/extlinux.conf
  cp -p -- "$EXT" "$priv"
  pre_sha=$(sha "$EXT")
  rendered=$(run_apply render --target mainline-l5 --partuuid "$L4_PARTUUID" --kdir "$STAGE_DIR" --krel "$KREL" --extlinux "$priv" 2>&1) \
    || { PROBLEMS=("apply_extlinux_label.sh render failed: $rendered"); die_problems; }
  base_append=$(printf '%s\n' "$rendered" | sed -n 's/^ *APPEND //p' | head -n1)
  if [[ $L4_APPEND == "$base_append" ]]; then EXTRA=
  elif [[ $L4_APPEND == "$base_append "* ]]; then EXTRA=${L4_APPEND#"$base_append "}
  else
    PROBLEMS=("the L4 APPEND is not what apply_extlinux_label.sh renders for mainline-l5 (+ extra args): its cmdline would differ from L4. L4: $L4_APPEND  rendered: $base_append"); die_problems
  fi
  local -a args
  mapfile -d '' -t args < <(apply_add_args "$priv" "$EXTRA")
  run_apply "${args[@]}" >"$TMPD/add.log" 2>&1 || { PROBLEMS=("private apply add failed: $(tail -n 5 "$TMPD/add.log")"); die_problems; }
  PRED_POST=$(sha "$priv")
  parse_ext "$priv"
  PROBLEMS=()
  [[ $D_DEFAULT == "$L4_LABEL" && $D_TIMEOUT == 30 ]] || bad "predicted file changes DEFAULT/TIMEOUT"
  i=$(label_index "$L5_LABEL") || { bad "predicted file has no $L5_LABEL"; die_problems; }
  PRED_DIGIT=$i
  [[ ${LAB_APPEND[i]} == "$L4_APPEND" ]] || bad "predicted $L5_LABEL APPEND differs from L4's"
  [[ ${LAB_LINUX[i]} == "$STAGE_DIR/$IMAGE_NAME" && ${LAB_FDT[i]} == "$STAGE_DIR/$DTB_NAME" && -z ${LAB_INITRD[i]} ]] || bad "predicted $L5_LABEL files are not the staged ones"
  [[ ${D_DEFAULT} != "$L5_LABEL" ]] || bad "DEFAULT would be $L5_LABEL"
  ((${#PROBLEMS[@]} == 0)) || die_problems
  run_apply remove --target mainline-l5 --extlinux "$priv" >"$TMPD/rm.log" 2>&1 || { PROBLEMS=("private apply remove failed: $(tail -n 5 "$TMPD/rm.log")"); die_problems; }
  [[ $(sha "$priv") == "$pre_sha" ]] || { PROBLEMS=("add+remove by apply_extlinux_label.sh is not byte-identical on this extlinux.conf (trailing blank lines / missing final newline?): refusing to stage"); die_problems; }
  parse_ext "$EXT"   # restore the parse of the real file for the callers
}

# --- status / verification of an owned staging ---------------------------------------------------------------------
verify_staged() { # state loaded; problems appended
  local cur f
  cur=$(sha_or_none "$EXT")
  [[ $cur == "$ST_POST" ]] || bad "extlinux.conf sha256 is $cur, recorded after-stage $ST_POST (someone changed it)"
  inventory_dir || true
  [[ -f $D/$IMAGE_NAME && -f $D/$DTB_NAME ]] || bad "staging directory lacks Image or DTB"
  for f in "$IMAGE_NAME:$ST_IMAGE" "$DTB_NAME:$ST_CAND"; do
    [[ ! -f $D/${f%%:*} || $(sha "$D/${f%%:*}") == "${f##*:}" ]] || bad "${f%%:*} hash differs from the staged one"
  done
  grep -Eq "$L5_MARKER_RE" "$EXT" || bad "managed $L5_LABEL block not in extlinux.conf"
  [[ ! -f $PRE || $(sha "$PRE") == "$ST_PRE" ]] || bad "saved original extlinux copy changed"
  [[ -f $PRE ]] || bad "saved original extlinux copy missing"
}

describe_state() { # prints state line; sets STATE_RC
  STATE_RC=0
  PROBLEMS=()
  if [[ -e $STATE ]]; then
    state_load
    case $ST_PHASE in
      staged)
        verify_staged
        if ((${#PROBLEMS[@]})); then echo "state: DRIFT (staged by this tool, but): ${PROBLEMS[*]}"; STATE_RC=1
        else echo "state: staged ($L5_LABEL, menu digit $ST_DIGIT at staging time; candidate $ST_CAND)"; fi ;;
      *) echo "state: INCOMPLETE (phase=$ST_PHASE): an earlier run did not finish; 'remove' rolls it back by the sha256 rule"; STATE_RC=1 ;;
    esac
  else
    local what=()
    [[ ! -e $D && ! -L $D ]] || what+=("$STAGE_DIR exists")
    ! grep -Eq "$L5_MARKER_RE" "$EXT" 2>/dev/null || what+=("L5 markers in extlinux.conf")
    [[ $(label_count "$L5_LABEL") == 0 ]] || what+=("label $L5_LABEL")
    [[ ! -e $PRE ]] || what+=("leftover $(basename "$PRE")")
    if ((${#what[@]})); then echo "state: UNOWNED (no state file but: ${what[*]}); this tool will not touch them"; STATE_RC=1
    else echo "state: not staged"; fi
  fi
}

cmd_status() {
  local p
  echo "root:      ${R:-/}$( ((FIXTURE)) && echo ' (offline fixture)' || echo ' (real root)')$( ((OVERRIDES)) && echo '  [TEST HASH OVERRIDES ACTIVE]')"
  [[ -f $EXT ]] || die "$EXT does not exist"
  parse_ext "$EXT"
  echo "file:      $EXT  sha256 $(sha "$EXT")"
  echo "DEFAULT:   $D_DEFAULT   TIMEOUT: $D_TIMEOUT"
  PROBLEMS=()
  describe_state
  parse_ext "$EXT"
  print_menu
  PROBLEMS=()
  check_baseline; check_firmware; check_no_dla_module; check_runtime
  if ((${#PROBLEMS[@]})); then echo "baseline checks: FAIL"; for p in "${PROBLEMS[@]}"; do echo "  - $p"; done; return 1
  else echo "baseline checks: ok (DEFAULT/TIMEOUT, pinned L4 files, rescue labels, firmware, no DLA module)"; fi
  return "$STATE_RC"
}

next_steps() {
  cat <<EOF
$PROG: NEXT (this tool never boots):
  - take the AFTER snapshot (extlinux.conf, /boot/omarchy, module and device-tree state) before anything else;
  - re-read the menu digit of $L5_LABEL with '$PROG status' (staged digit: $1) and on the serial menu;
  - re-run the autoload audit right before any boot; booting needs its OWN explicit approval (ADR 0019, 0013), a module load another;
  - roll back with: $PROG remove --confirm
EOF
}

# --- stage ---------------------------------------------------------------------------------------------------------
cmd_stage() {
  local cand_sha p
  [[ -f $EXT ]] || die "$EXT does not exist"
  ((DRY)) || acquire_lock
  if [[ -e $STATE ]]; then
    state_load
    cand_sha=$(sha_or_none "$CANDIDATE")
    if [[ $ST_PHASE == staged ]]; then
      [[ $cand_sha == "$ST_CAND" ]] || die "a different candidate ($ST_CAND) is staged: remove it first"
      PROBLEMS=(); verify_staged
      ((${#PROBLEMS[@]} == 0)) || die_problems
      say "already staged (no change): $L5_LABEL, digit $ST_DIGIT"
      return 0
    fi
    die "an earlier run did not finish (phase=$ST_PHASE): '$PROG status' to inspect, '$PROG remove' to roll back; nothing touched"
  fi
  for p in "$PRE" "$PRE.new" "$STATE.new"; do
    [[ ! -e $p && ! -L $p ]] || die "unowned or incomplete state path exists: $p; refusing to overwrite it"
  done
  PROBLEMS=()
  check_baseline
  check_firmware
  check_no_dla_module
  check_runtime
  if ((${#PROBLEMS[@]} == 0)); then
    check_no_l5
    check_candidate
  fi
  ((${#PROBLEMS[@]} == 0)) || die_problems
  # a leftover saved copy without a state file (crash between the two writes) is ours alone by name; the checks above show nothing else exists
  private_roundtrip
  local img_src
  img_src=$(under_root "$L4_IMAGE_PATH")
  say "plan: copy xavier3 Image + candidate DTB into $STAGE_DIR, add block $L5_LABEL (menu digit $PRED_DIGIT, cmdline identical to $L4_LABEL${EXTRA:+, extra args: $EXTRA}); DEFAULT stays $L4_LABEL, TIMEOUT 30"
  if ((DRY)); then say "dry run: all checks passed, nothing written"; return 0; fi

  # ---- mutation begins: first the saved original and the state, so that every later step is recoverable
  ST_PRE=$(sha "$EXT") ST_POST=$PRED_POST ST_CAND=$EXP_CAND ST_IMAGE=$EXP_IMAGE ST_PARTUUID=$L4_PARTUUID ST_EXTRA=$EXTRA
  ST_APPLY=$(sha "$APPLY") ST_DIGIT=$PRED_DIGIT ST_CREATED=$(date -u +%Y%m%dT%H%M%SZ)
  cp -p -- "$EXT" "$PRE.new"
  [[ $(sha "$PRE.new") == "$ST_PRE" ]] || { rm -f -- "$PRE.new"; die "could not save the original extlinux.conf; nothing changed"; }
  sync
  mv -f -- "$PRE.new" "$PRE"
  state_write staging
  MODE=stage MUTATING=1
  mkdir -- "$D" || die "cannot create $STAGE_DIR"
  DIR_MADE=1
  cp -- "$img_src" "$D/$IMAGE_NAME.part"
  [[ $(sha "$D/$IMAGE_NAME.part") == "$ST_IMAGE" ]] || die "copied Image hash differs from the pin"
  chmod 644 "$D/$IMAGE_NAME.part"
  mv -f -- "$D/$IMAGE_NAME.part" "$D/$IMAGE_NAME"
  cp -- "$CANDIDATE" "$D/$DTB_NAME.part"
  [[ $(sha "$D/$DTB_NAME.part") == "$ST_CAND" ]] || die "copied candidate hash differs from the pin"
  chmod 644 "$D/$DTB_NAME.part"
  mv -f -- "$D/$DTB_NAME.part" "$D/$DTB_NAME"
  sync
  inventory_dir || die_problems
  [[ ${#OWN_FILES[@]} == 2 ]] || die "unexpected staging directory content"
  # last look before the one write: nobody changed the file since the checks
  [[ $(sha "$EXT") == "$ST_PRE" ]] || die "extlinux.conf changed while staging (concurrent edit): aborting before writing it"
  local -a args
  mapfile -d '' -t args < <(apply_add_args "$EXT" "$EXTRA")
  run_apply "${args[@]}" || die "apply_extlinux_label.sh add failed"
  [[ $(sha "$EXT") == "$ST_POST" ]] || die "extlinux.conf after apply_extlinux_label.sh is not the predicted file"
  state_write staged
  PROBLEMS=(); verify_staged
  ((${#PROBLEMS[@]} == 0)) || { for p in "${PROBLEMS[@]}"; do echo "$PROG: post-check: $p" >&2; done; die "post-stage verification failed (state retained)"; }
  MUTATING=0
  parse_ext "$EXT"
  say "staged: $L5_LABEL = menu digit $(label_index "$L5_LABEL") of: ${LAB_NAMES[*]}; DEFAULT $D_DEFAULT, TIMEOUT $D_TIMEOUT unchanged"
  next_steps "$ST_DIGIT"
}

# --- remove --------------------------------------------------------------------------------------------------------
cmd_remove() {
  local cur apply_needed=0 what=()
  [[ -f $EXT ]] || die "$EXT does not exist"
  ((DRY)) || acquire_lock
  if [[ ! -e $STATE ]]; then
    [[ ! -e $D && ! -L $D ]] || what+=("$STAGE_DIR")
    ! grep -Eq "$L5_MARKER_RE" "$EXT" || what+=("L5 markers in extlinux.conf")
    parse_ext "$EXT"
    [[ $(label_count "$L5_LABEL") == 0 ]] || what+=("label $L5_LABEL")
    [[ ! -e $PRE ]] || what+=("$(basename "$PRE")")
    if ((${#what[@]})); then die "no state file: ${what[*]} exist but are not ours (or their state was lost): refusing to remove anything"; fi
    say "nothing to remove (not staged)"
    return 0
  fi
  state_load
  cur=$(sha_or_none "$EXT")
  PROBLEMS=()
  if [[ $cur == "$ST_POST" ]]; then apply_needed=1
  elif [[ $cur == "$ST_PRE" ]]; then apply_needed=0
  else
    bad "extlinux.conf sha256 $cur is neither the state written by stage ($ST_POST) nor the saved original ($ST_PRE): it was changed meanwhile; nothing touched. To undo by hand: apply_extlinux_label.sh remove --target mainline-l5, then compare with $PRE, then delete the staged files and this state"
  fi
  inventory_dir || true
  [[ ! -f $PRE || $(sha "$PRE") == "$ST_PRE" ]] || bad "saved original $PRE changed"
  ((${#PROBLEMS[@]} == 0)) || die_problems
  if ((apply_needed)); then
    # private dry run: the tool must give back the saved original exactly
    TMPD=$(mktemp -d "${TMPDIR:-/tmp}/dla-stage.XXXXXX")
    cp -p -- "$EXT" "$TMPD/extlinux.conf"
    run_apply remove --target mainline-l5 --extlinux "$TMPD/extlinux.conf" >"$TMPD/rm.log" 2>&1 || { PROBLEMS=("private apply remove failed: $(tail -n 5 "$TMPD/rm.log")"); die_problems; }
    [[ $(sha "$TMPD/extlinux.conf") == "$ST_PRE" ]] || { PROBLEMS=("apply_extlinux_label.sh would not restore the saved original byte for byte; nothing touched (saved original: $PRE)"); die_problems; }
  fi
  say "plan: $( ((apply_needed)) && echo 'restore extlinux.conf to the saved original (sha256 '"$ST_PRE"'), ')delete ${#OWN_FILES[@]} file(s) in $STAGE_DIR and the directory, then the state"
  if ((DRY)); then say "dry run: all checks passed, nothing changed"; return 0; fi
  state_write removing
  MODE=remove MUTATING=1
  if ((apply_needed)); then
    [[ $(sha "$EXT") == "$ST_POST" ]] || die "extlinux.conf changed during remove: nothing further touched"
    run_apply remove --target mainline-l5 --extlinux "$EXT" || die "apply_extlinux_label.sh remove failed"
    [[ $(sha "$EXT") == "$ST_PRE" ]] || die "extlinux.conf after remove is not the saved original: kept $PRE for a manual restore"
  fi
  PROBLEMS=(); inventory_dir || die_problems
  unlink_owned
  rm -f -- "$STATE" "$STATE.new" "$PRE" "$PRE.new"
  sync
  MUTATING=0
  say "removed: extlinux.conf is the saved original again, staged files deleted (apply_extlinux_label.sh's .xavier-orig/.xavier-prev-* backups kept). Take the AFTER snapshot."
}

case $cmd in
  status) cmd_status ;;
  stage) cmd_stage ;;
  remove) cmd_remove ;;
esac
