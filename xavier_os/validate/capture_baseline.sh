#!/usr/bin/env bash
# capture_baseline.sh - record THIS board's identity as the per-board baseline of xavier-validate (read-only on the board, writes only on this workstation).
# Purpose: the identity checks of the validation suite (IDENT-*, BOOT-04/05/07/08/10/12/13, NET-03/04, STOR-01/09, KERN-04, GPU-06, CUDX-20 ...) compare the
#   board with values that belong to ONE machine: hostname, login, ssh host-key fingerprint, machine-id, root and rescue-key PARTUUIDs, filesystem UUID, MAC, IP,
#   NVMe model, USB key id, hashes of the boot files and of your own kernel build, benchmark numbers. They are not in the repository (a stranger's board has
#   other ones): this command reads them from the board you trust and writes them to ~/.config/xavier-os/baselines/ (mode 600, outside the repo, never committed).
# Why: without that file the identity checks report SKIP "run capture_baseline.sh" (not PASS, not FAIL). Capture once from a boot you consider good, again after
#   a re-flash, a new kernel build or a new disk; the next run of validate compares against it.
# Usage: capture_baseline.sh [--host HOST] [--profile auto|primary|rescue|mainline-l1..l4] [--out DIR] [--user NAME] [--app-dev /dev/nvme0n1p1]
#          [--iface eth0] [--key-label ARCH-ROOT] [--bench-pp512 N --bench-tg128 N] [--no-probe] [--dry-run]
#   HOST      --host, else XAVIER_HOST, else XOS_BOARD_HOST (~/.config/xavier-os/config); no built-in board. ssh key/options: XOS_SSH_KEY, XOS_SSH_OPTS (or XV_SSH_OPTS).
#   --profile the boot entry that is running (default auto = detected on the board). Run it once per entry you validate; the board-wide values are shared.
#   --out     where the baselines go: $XAVIER_BOARD_BASELINES, else ~/.config/xavier-os/baselines (directory mode 700).
#   --user    the desktop/login user whose home and sudoers rule are checked (default: the account of the ssh login on the board).
#   --bench-pp512 / --bench-tg128   your own llama-bench reference (Qwen3-8B Q4_K_M, -fa 1 -p 512 -n 128 -r 3) for GPU-06 and CUDX-20; stored in <profile>.env. Measuring is not
#             done here (it loads the GPU): run `run_on_board.sh --bench MODEL` first and pass the numbers you accept.
#   --no-probe  do not contact the board: only write the --bench-* numbers.   --dry-run  show the plan, contact nothing, write nothing.
# Writes: <out>/common.env       board-wide: identity.*, boot.app_dev/app_partuuid/key_partuuid/fs_uuid, boot.stock_*_sha256, boot.mainline_*_sha256, net.mac, net.ip,
#                                nvme.model_contains, nvme.unsafe_shutdowns_seen, usb.key_id   (keys captured now replace the old values; others stay)
#         <out>/<profile>.env    per entry: boot.default, boot.known_labels, boot.root_dev, kernel.release, kernel.modules_dirs, bench.pp512, bench.tg128
#   Format: one `dotted.key=value` per line, `#` comments. Values are never printed by this script; serial numbers, passwords and keys are never read.
# What the board sees: one ssh session that runs a read-only probe (capture_probe.sh + lib.sh, text sent over the connection, nothing installed); `sudo -n` only for
#   `nvme smart-log` and for boot files the login user cannot read.
# Exit: 0 written, 2 usage / no host, 3 ssh problem or nothing captured. Owner: BaseValidation.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../ship/lib/xos-env.sh
source "$HERE/../ship/lib/xos-env.sh" || { echo "capture_baseline: cannot read $HERE/../ship/lib/xos-env.sh (incomplete tree)" >&2; exit 3; }
# shellcheck source=lib.sh
XV_DIR=$HERE source "$HERE/lib.sh"
usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "capture_baseline: $*" >&2; exit "${2:-2}"; }

HOST='' PROFILE_ARG=auto OUT='' CUSER='' APPDEV=/dev/nvme0n1p1 IFACE=eth0 KEYLABEL=ARCH-ROOT BPP='' BTG='' NOPROBE=0 DRY=0
while (($#)); do
  case $1 in
    --host) HOST=${2:?--host needs a value}; shift ;;
    --profile) PROFILE_ARG=${2:?--profile needs a value}; shift ;;
    --out) OUT=${2:?--out needs a directory}; shift ;;
    --user) CUSER=${2:?--user needs a name}; shift ;;
    --app-dev) APPDEV=${2:?--app-dev needs a device}; shift ;;
    --iface) IFACE=${2:?--iface needs a name}; shift ;;
    --key-label) KEYLABEL=${2:?--key-label needs a label}; shift ;;
    --bench-pp512) BPP=${2:?--bench-pp512 needs a number}; shift ;;
    --bench-tg128) BTG=${2:?--bench-tg128 needs a number}; shift ;;
    --no-probe) NOPROBE=1 ;;
    --dry-run) DRY=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "capture_baseline: unknown argument $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done
case $PROFILE_ARG in auto | primary | rescue | mainline-l1 | mainline-l2 | mainline-l3 | mainline-l4) ;; *) die "unknown profile '$PROFILE_ARG'" ;; esac
[[ -z $BPP || $BPP =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--bench-pp512 needs a number"
[[ -z $BTG || $BTG =~ ^[0-9]+(\.[0-9]+)?$ ]] || die "--bench-tg128 needs a number"
[[ -z $BPP && -z $BTG ]] || { [[ -n $BPP && -n $BTG ]] || die "give both --bench-pp512 and --bench-tg128"; }
((!NOPROBE)) || [[ -n $BPP ]] || die "--no-probe without --bench-* has nothing to write"
((!NOPROBE)) || [[ $PROFILE_ARG != auto ]] || die "--no-probe needs an explicit --profile (nothing detects it)"
[[ $APPDEV =~ ^/dev/[A-Za-z0-9]+$ ]] || die "--app-dev must look like /dev/nvme0n1p1"
[[ $IFACE =~ ^[A-Za-z0-9._-]+$ ]] || die "--iface must be a plain interface name"
[[ $KEYLABEL =~ ^[A-Za-z0-9._-]+$ ]] || die "--key-label must be a plain label"
[[ -z $CUSER || $CUSER =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || die "--user must be a plain account name"
if [[ -z $OUT ]]; then OUT=$(xos_cfg XAVIER_BOARD_BASELINES || printf '%s' "$(dirname "$XOS_CONFIG_FILE")/baselines"); fi

# the whitelist: only these keys are ever written, whatever the board prints
COMMON_KEYS=" identity.hostname identity.user identity.uid identity.hostkey_fp identity.machine_id boot.app_dev boot.app_partuuid boot.key_partuuid boot.fs_uuid boot.stock_image_sha256 boot.stock_initrd_sha256 boot.mainline_image_sha256 boot.mainline_dtb_sha256 net.mac net.ip nvme.model_contains nvme.unsafe_shutdowns_seen usb.key_id "
PROFILE_KEYS=" boot.default boot.known_labels boot.root_dev kernel.release kernel.modules_dirs "

# ---- the probe text: preamble + lib.sh + capture_probe.sh ----------------------------------------------------------------------------------
build_probe() {
  # tracked, board-independent facts the probe needs (paths of the mainline files, labels that are already known)
  local mlimg mldtb known
  mlimg=$(bl boot.mainline_image || true) mldtb=$(bl boot.mainline_dtb || true) known=$(bl boot.known_labels || true)
  {
    # shellcheck disable=SC2016  # the preamble is text for the board's shell: $() and $XV_WORK must not expand here
    printf 'XV_DIR=/nonexistent\nXV_WORK=$(mktemp -d "${TMPDIR:-/tmp}/xv-capture.XXXXXX")\ntrap '"'"'rm -rf "$XV_WORK"'"'"' EXIT\n'
    printf 'CAP_PROFILE=%q\nCAP_USER=%q\nCAP_APPDEV=%q\nCAP_IFACE=%q\nCAP_KEYLABEL=%q\nCAP_MLIMG=%q\nCAP_MLDTB=%q\nCAP_KNOWN=%q\n' \
      "$PROFILE_ARG" "$CUSER" "$APPDEV" "$IFACE" "$KEYLABEL" "$mlimg" "$mldtb" "$known"
    cat "$HERE/lib.sh"
    printf '\n'
    cat "$HERE/capture_probe.sh"
  }
}

# ---- ssh ---------------------------------------------------------------------------------------------------------------------------------
SSH=("${XV_SSH_CMD:-ssh}" -o BatchMode=yes -o ConnectTimeout=10)
if [[ -n ${XV_SSH_OPTS:-} ]]; then
  # shellcheck disable=SC2206
  SSH+=($XV_SSH_OPTS)
else
  _k=$(xos_cfg XOS_SSH_KEY || true)
  [[ -z $_k ]] || SSH+=(-i "$_k")
  _o=$(xos_cfg XOS_SSH_OPTS || true)
  # shellcheck disable=SC2206
  [[ -z $_o ]] || SSH+=($_o)
fi
# shellcheck disable=SC2016  # the board's shell expands $(cat)
REMOTE='bash -c '"'"'eval "$(cat)"'"'"

if ((DRY)); then
  ((NOPROBE)) || echo "would: ssh ${HOST:-<board host>} $REMOTE   (stdin: a read-only probe of $(build_probe | wc -c | tr -d ' ') bytes; profile $PROFILE_ARG)"
  echo "would: write board-wide keys to $OUT/common.env and per-entry keys to $OUT/<profile>.env (mode 600, directory 700); contacting nothing now"
  exit 0
fi

umask 077
RAW=$(mktemp "${TMPDIR:-/tmp}/xv-capture.XXXXXX")
trap 'rm -f "$RAW" "$RAW".*' EXIT
if ((NOPROBE)); then
  : >"$RAW"
else
  [[ -n $HOST ]] || HOST=$(xos_cfg XAVIER_HOST || xos_need_cfg "the board's ssh alias or user@host; XAVIER_HOST overrides it per run" XOS_BOARD_HOST) || exit 2
  build_probe | "${SSH[@]}" "$HOST" "$REMOTE" >"$RAW" 2>"$RAW.err" || { echo "capture_baseline: the probe on $HOST failed (ssh or remote error: $(head -c 300 "$RAW.err" | tr '\n' ' '))" >&2; exit 3; }
fi

# ---- sort the answer into the two files -----------------------------------------------------------------------------------------------------
PROF=$PROFILE_ARG
if ((!NOPROBE)); then
  PROF=$(awk -F= '$1 == "capture.profile" { print substr($0, index($0, "=") + 1); exit }' "$RAW")
  [[ $PROF =~ ^(primary|rescue|mainline-l[1-4])$ ]] || { grep '^# ' "$RAW" >&2 || true; die "the board did not report a profile (is it one of the supported boot entries? pass --profile)" 3; }
  [[ $PROFILE_ARG == auto || $PROFILE_ARG == "$PROF" ]] || die "--profile $PROFILE_ARG but the board runs $PROF: nothing written" 3
fi
: >"$RAW.common"
: >"$RAW.prof"
n_common=0 n_prof=0
while IFS= read -r line; do
  case $line in
    '# '*) echo "note: ${line#'# '}" >&2; continue ;;
    *=*) ;;
    *) continue ;;
  esac
  k=${line%%=*} v=${line#*=}
  [[ $v =~ ^[[:print:]]+$ ]] || continue
  if [[ $COMMON_KEYS == *" $k "* ]]; then printf '%s=%s\n' "$k" "$v" >>"$RAW.common"; n_common=$((n_common + 1))
  elif [[ $PROFILE_KEYS == *" $k "* ]]; then printf '%s=%s\n' "$k" "$v" >>"$RAW.prof"; n_prof=$((n_prof + 1))
  fi
done <"$RAW"
if [[ -n $BPP ]]; then printf 'bench.pp512=%s\nbench.tg128=%s\n' "$BPP" "$BTG" >>"$RAW.prof"; n_prof=$((n_prof + 2)); fi
((n_common + n_prof > 0)) || die "nothing was captured from the board (see the notes above)" 3

# merge_env FILE NEWPAIRS HEADER: keys of NEWPAIRS replace the same keys of FILE, other lines stay, new keys are appended; atomic, mode 600
merge_env() {
  local f=$1 new=$2 hdr=$3 tmp
  [[ -s $new ]] || return 0
  mkdir -p "$(dirname "$f")"
  chmod 700 "$(dirname "$f")" 2>/dev/null || true
  tmp=$f.tmp.$$
  {
    [[ -e $f ]] || printf '# %s\n# Per-board baseline of xavier-validate: this machine only, never commit or share. Format: dotted.key=value. Written by capture_baseline.sh.\n' "$hdr"
    awk '
      NR == FNR { i = index($0, "="); k = substr($0, 1, i - 1); if (!(k in v)) order[++n] = k; v[k] = substr($0, i + 1); next }
      /^#/ || index($0, "=") == 0 { print; next }
      { i = index($0, "="); k = substr($0, 1, i - 1); if (k in v) { print k "=" v[k]; done[k] = 1 } else print }
      END { for (j = 1; j <= n; j++) if (!(order[j] in done)) print order[j] "=" v[order[j]] }' "$new" "$( [[ -e $f ]] && echo "$f" || echo /dev/null)"
  } >"$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$f"
}
stamp=$(date -u +%Y-%m-%dT%H:%M:%SZ)
merge_env "$OUT/common.env" "$RAW.common" "board-wide values, first written $stamp"
merge_env "$OUT/$PROF.env" "$RAW.prof" "values of the boot entry $PROF, first written $stamp"
echo "capture_baseline: profile $PROF: $n_common board-wide and $n_prof per-entry values written (mode 600) to $OUT/common.env and $OUT/$PROF.env"
echo "  keys: $(cut -d= -f1 "$RAW.common" "$RAW.prof" | tr '\n' ' ')"
echo "  (values are not printed; serial numbers, passwords and keys are never read) Next: run_on_board.sh --profile $PROF"
