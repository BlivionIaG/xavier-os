#!/usr/bin/env bash
# set_default_label.sh - change ONLY the DEFAULT line of the board's extlinux.conf (and put it back byte for byte). Runs ON THE BOARD, as root.
# Why: the UEFI boot menu takes its digit from the serial console only, so a user without serial gets whatever DEFAULT names. Moving DEFAULT off
# `primary` is therefore a recovery-relevant act (ADR 0013, report 26 section 7); apply_extlinux_label.sh never touches DEFAULT, this script is
# the only tool that does, and it refuses unless every precondition of ADR 0013 holds.
#
#   set_default_label.sh status                         DEFAULT, TIMEOUT, every label with its menu digit and whether its files exist (read only)
#   set_default_label.sh set LABEL                      make LABEL the DEFAULT (needs --i-understand-recovery-needs-serial unless LABEL is the rescue label)
#   set_default_label.sh restore                        put the DEFAULT line back exactly as it was before the first `set` of this script
#
# Options: --extlinux FILE   operate on FILE (default /boot/extlinux/extlinux.conf)
#          --root DIR        the filesystem that LINUX/FDT/INITRD paths refer to (default: FILE minus /boot/extlinux/extlinux.conf; required for a
#                            FILE elsewhere). Paths are checked as DIR/<path>: this is what L4TLauncher reads from the APP partition.
#          --rescue LABEL    the label that must stay bootable as the way back (default primary)
#          --dry-run         run every check, show the unified diff, write nothing
#          --i-understand-recovery-needs-serial
#                            acknowledge that a DEFAULT which hangs can only be left through the serial menu key (e1_serial.sh pick 0 on the serial reader machine)
#
# Guards for `set LABEL` (each refuses with a reason; the flag check comes last so that the other reasons are always shown):
#   * exactly one DEFAULT line, no CR characters in the file, LABEL is one of the first 10 labels (L4TLauncher ignores the rest)
#   * LABEL has a LINUX line and every LINUX/FDT/INITRD file it names exists and is not empty under --root
#   * TIMEOUT > 0 (TIMEOUT 0 makes L4TLauncher boot DEFAULT without showing the menu: no key could ever select the rescue entry)
#   * the rescue label exists with its files and is one of the first 10 labels
#   * LABEL = the rescue label needs no flag (that is the safe direction); anything else needs --i-understand-recovery-needs-serial
# Guarantees: only the DEFAULT line changes (head/printf/tail, so a file without a final newline stays that way); backups next to the file:
# .xavier-orig (first state ever seen, kept; shared with apply_extlinux_label.sh) and .xavier-prev-<UTC timestamp>; the previous DEFAULT line
# is kept verbatim in <file>.xavier-default-orig until `restore` (or a `set` back to that label) removes it; atomic write (temp file, sync, mv);
# the written file is re-read and compared line by line, and on a mismatch the previous content is put back. Idempotent: setting the current
# DEFAULT is a no-op that writes nothing.
set -euo pipefail

PROG=set_default_label.sh
EXTLINUX=${EXTLINUX:-/boot/extlinux/extlinux.conf}
ROOT= RESCUE=primary DRY=0 ACK=0 MAX_LABELS=10   # edk2-nvidia L4TLauncher.h MAX_EXTLINUX_OPTIONS

die() { echo "$PROG: $*" >&2; exit 1; }
say() { echo "$PROG: $*"; }
usage() { sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//'; }

cmd=${1:-}
[[ -n $cmd ]] || { usage; exit 2; }
shift
TARGET=
case $cmd in
  set) (($# >= 1)) && [[ $1 != -* ]] || { echo "$PROG: set needs a LABEL" >&2; exit 2; }; TARGET=$1; shift ;;
  status | restore) ;;
  -h | --help) usage; exit 0 ;;
  *) echo "$PROG: unknown command '$cmd' (status|set LABEL|restore)" >&2; exit 2 ;;
esac
CUSTOM=0
while (($#)); do
  case $1 in
    --extlinux) (($# >= 2)) || die "--extlinux needs a file"; EXTLINUX=$2; CUSTOM=1; shift 2 ;;
    --root) (($# >= 2)) || die "--root needs a directory"; ROOT=${2%/}; shift 2 ;;
    --rescue) (($# >= 2)) || die "--rescue needs a label"; RESCUE=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --i-understand-recovery-needs-serial) ACK=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
STATE=$EXTLINUX.xavier-default-orig

if [[ -z $ROOT ]]; then
  case $EXTLINUX in
    */boot/extlinux/extlinux.conf) ROOT=${EXTLINUX%/boot/extlinux/extlinux.conf} ;;
    *) die "--root DIR is required for an --extlinux file outside <root>/boot/extlinux/" ;;
  esac
fi

trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }

# --- parse (the way L4TLauncher reads it: key at the start of a trimmed line; '#' starts a comment) ----------------
lines=() default_idx=-1 ndefault=0 d_default= d_timeout=
lab_names=() lab_linux=() lab_fdt=() lab_initrd=()
parse() {
  [[ -f $EXTLINUX ]] || die "$EXTLINUX does not exist"
  mapfile -t lines <"$EXTLINUX"
  default_idx=-1 ndefault=0 d_default= d_timeout=
  lab_names=() lab_linux=() lab_fdt=() lab_initrd=()
  local n line i=-1
  for n in "${!lines[@]}"; do
    line=$(trim "${lines[n]%%#*}")
    [[ -n $line ]] || continue
    case $line in
      DEFAULT | DEFAULT[[:space:]]*) d_default=$(trim "${line#DEFAULT}"); default_idx=$n; ndefault=$((ndefault + 1)) ;;
      TIMEOUT | TIMEOUT[[:space:]]*) d_timeout=$(trim "${line#TIMEOUT}") ;;
      LABEL[[:space:]]*) i=$((i + 1)); lab_names[i]=$(trim "${line#LABEL}"); lab_linux[i]= lab_fdt[i]= lab_initrd[i]= ;;
      LINUX[[:space:]]*) if ((i >= 0)); then lab_linux[i]=$(trim "${line#LINUX}"); fi ;;
      FDT[[:space:]]*) if ((i >= 0)); then lab_fdt[i]=$(trim "${line#FDT}"); fi ;;
      INITRD[[:space:]]*) if ((i >= 0)); then lab_initrd[i]=$(trim "${line#INITRD}"); fi ;;
    esac
  done
}

label_index() { local i; for i in "${!lab_names[@]}"; do if [[ ${lab_names[i]} == "$1" ]]; then printf '%s' "$i"; return 0; fi; done; return 1; }

# prints one problem per line for the files label index $1 names (nothing when all exist and are not empty)
file_problems() {
  local idx=$1 p
  [[ -n ${lab_linux[idx]} ]] || { echo "label ${lab_names[idx]} has no LINUX line"; return 0; }
  for p in "${lab_linux[idx]}" "${lab_fdt[idx]}" "${lab_initrd[idx]}"; do
    [[ -n $p ]] || continue
    if [[ $p != /* ]]; then echo "label ${lab_names[idx]}: path '$p' is not absolute"; continue; fi
    [[ -s $ROOT$p ]] || echo "label ${lab_names[idx]}: $p missing or empty under ${ROOT:-/}"
  done
}

# --- write helpers -----------------------------------------------------------------------------------------------
# new_content N TEXT FILE: FILE with line N (1-based) replaced by TEXT; everything else byte for byte
replace_line() {
  local n=$1 text=$2 f=$3 nl last_unterminated=0
  nl=$(wc -l <"$f")
  if [[ -s $f && $(tail -c1 "$f" | od -An -tx1 | tr -d ' \n') != 0a ]]; then last_unterminated=1; fi
  head -n $((n - 1)) "$f"
  if ((last_unterminated && n == nl + 1)); then printf '%s' "$text"; else printf '%s\n' "$text"; fi
  tail -n +$((n + 1)) "$f"
}

default_prefix() { # the original "DEFAULT<ws>" so that indentation/spacing survives
  local l=${lines[default_idx]}
  if [[ $l =~ ^([[:space:]]*DEFAULT[[:space:]]+) ]]; then printf '%s' "${BASH_REMATCH[1]}"; else printf '%s ' "${l%%DEFAULT*}DEFAULT"; fi
}

NEW=$(mktemp)
trap 'rm -f "$NEW"' EXIT

# commit LABEL_AFTER NEWLINE: write the file with the DEFAULT line replaced, keep backups, verify, undo on failure
commit() {
  local want=$1 newline=$2 ts bak tmp i k=0 problems=0
  replace_line $((default_idx + 1)) "$newline" "$EXTLINUX" >"$NEW"
  if cmp -s "$EXTLINUX" "$NEW"; then say "no change: DEFAULT already '$want' in $EXTLINUX"; return 0; fi
  if ((DRY)); then say "dry run, all checks passed; would change $EXTLINUX:"; diff -u "$EXTLINUX" "$NEW" || true; return 0; fi
  ((EUID == 0 || CUSTOM)) || die "run as root (sudo), or use --dry-run / --extlinux FILE"
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  [[ -e $EXTLINUX.xavier-orig ]] || cp -p -- "$EXTLINUX" "$EXTLINUX.xavier-orig"
  bak=$EXTLINUX.xavier-prev-$ts
  while [[ -e $bak ]]; do k=$((k + 1)); bak=$EXTLINUX.xavier-prev-$ts.$k; done
  cp -p -- "$EXTLINUX" "$bak"
  if [[ ! -e $STATE ]]; then
    printf '%s\n# saved %s by %s before DEFAULT -> %s; `%s restore` puts this line back\n' "${lines[default_idx]}" "$ts" "$PROG" "$want" "$PROG" >"$STATE"
  fi
  tmp=$(mktemp "$EXTLINUX.tmp.XXXXXX")
  cat "$NEW" >"$tmp"
  chmod --reference="$EXTLINUX" "$tmp" 2>/dev/null || chmod 644 "$tmp"
  chown --reference="$EXTLINUX" "$tmp" 2>/dev/null || true
  sync "$tmp" 2>/dev/null || sync
  mv -f -- "$tmp" "$EXTLINUX"
  sync
  # verification: same number of lines, only the DEFAULT line differs, DEFAULT now names $want
  local before=("${lines[@]}") old_idx=$default_idx
  parse
  [[ $d_default == "$want" ]] || { echo "FAIL DEFAULT is '$d_default', wanted '$want'"; problems=1; }
  ((ndefault == 1)) || { echo "FAIL $ndefault DEFAULT lines after the write"; problems=1; }
  ((${#lines[@]} == ${#before[@]})) || { echo "FAIL line count ${#before[@]} -> ${#lines[@]}"; problems=1; }
  for i in "${!before[@]}"; do
    ((i != old_idx)) || continue
    [[ ${lines[i]:-} == "${before[i]}" ]] || { echo "FAIL line $((i + 1)) changed"; problems=1; break; }
  done
  if ((problems)); then
    cp -p -- "$bak" "$EXTLINUX.restore.$$" && mv -f -- "$EXTLINUX.restore.$$" "$EXTLINUX" && sync
    die "verification of the written file FAILED; the previous content was restored (backup $bak)"
  fi
  say "wrote $EXTLINUX: DEFAULT '$want' (backups: $EXTLINUX.xavier-orig = first state seen, $bak = before this change)"
}

# --- commands ----------------------------------------------------------------------------------------------------
cmd_status() {
  parse
  local i p bad
  echo "file:      $EXTLINUX   (paths resolved under ${ROOT:-/})"
  echo "DEFAULT:   $d_default   ($ndefault DEFAULT line(s))"
  echo "TIMEOUT:   $d_timeout (x 0.1 s)"
  echo "rescue:    $RESCUE"
  if [[ -e $STATE ]]; then echo "saved DEFAULT line (restore target): $(head -n1 "$STATE")"; else echo "saved DEFAULT line: none (this script has not moved DEFAULT)"; fi
  echo "--- menu (digit = label, as L4TLauncher numbers it; it reads the digit from the serial console only)"
  for i in "${!lab_names[@]}"; do
    bad=$(file_problems "$i" | tr '\n' ';')
    echo "  $i = ${lab_names[i]}$([[ ${lab_names[i]} == "$d_default" ]] && echo '  [DEFAULT]')$([[ -z $bad ]] && echo '  files ok' || echo "  PROBLEM: $bad")"
  done
  if [[ $d_default != "$RESCUE" ]]; then
    echo "NOTE: DEFAULT is not '$RESCUE': if it hangs, leaving it needs the serial menu key (on the serial reader: e1_serial.sh pick <digit of $RESCUE>) after a cold power cycle."
  fi
}

# the common checks; prints refusals and returns non-zero if any
check_target() { # $1 label; sets TIDX
  local label=$1 bad=0 ridx p
  ((ndefault == 1)) || { echo "refuse: $ndefault DEFAULT lines in $EXTLINUX (need exactly one)"; bad=1; }
  if grep -q $'\r' "$EXTLINUX"; then echo "refuse: $EXTLINUX contains CR characters (CRLF file): not guessing"; bad=1; fi
  if ! TIDX=$(label_index "$label"); then echo "refuse: no LABEL '$label' in $EXTLINUX (labels: ${lab_names[*]:-none})"; return 1; fi
  ((TIDX < MAX_LABELS)) || { echo "refuse: '$label' is label #$((TIDX + 1)); L4TLauncher reads at most $MAX_LABELS"; bad=1; }
  while IFS= read -r p; do [[ -z $p ]] || { echo "refuse: $p"; bad=1; }; done < <(file_problems "$TIDX")
  if [[ ! $d_timeout =~ ^[0-9]+$ ]] || ((d_timeout == 0)); then
    echo "refuse: TIMEOUT is '${d_timeout:-unset}': with 0 L4TLauncher boots DEFAULT without a menu and no key can select the rescue entry"; bad=1
  fi
  if ! ridx=$(label_index "$RESCUE"); then
    echo "refuse: the rescue label '$RESCUE' does not exist: the way back would be gone"; bad=1
  else
    ((ridx < MAX_LABELS)) || { echo "refuse: rescue label '$RESCUE' is label #$((ridx + 1)); L4TLauncher reads at most $MAX_LABELS"; bad=1; }
    while IFS= read -r p; do [[ -z $p ]] || { echo "refuse: rescue: $p"; bad=1; }; done < <(file_problems "$ridx")
  fi
  if [[ $label != "$RESCUE" ]] && ((!ACK)); then
    echo "refuse: moving DEFAULT away from '$RESCUE' needs --i-understand-recovery-needs-serial (if '$label' hangs, only the serial menu key gets back: ADR 0013)"; bad=1
  fi
  return $bad
}

cmd_set() {
  parse
  local label=$TARGET problems
  if [[ -n $d_default && $d_default == "$label" ]] && ((ndefault == 1)); then
    label_index "$label" >/dev/null || die "DEFAULT '$label' matches no LABEL (hand-edited?)"
    say "no change: DEFAULT is already '$label'"; return 0
  fi
  if ! problems=$(check_target "$label"); then
    printf '%s\n' "$problems" | sed "s/^/$PROG: /" >&2
    exit 1
  fi
  local newline
  newline="$(default_prefix)$label"
  commit "$label" "$newline"
  # back at the label that was DEFAULT before the first switch: nothing left to restore
  if ((!DRY)) && [[ -e $STATE && $(trim "$(head -n1 "$STATE" | sed 's/#.*//; s/^[[:space:]]*DEFAULT//')") == "$label" ]]; then rm -f -- "$STATE"; fi
}

cmd_restore() {
  parse
  [[ -e $STATE ]] || die "no $STATE: this script has not moved DEFAULT (nothing to restore); use 'set LABEL'"
  local saved want problems
  saved=$(head -n1 "$STATE")
  [[ $saved =~ ^[[:space:]]*DEFAULT([[:space:]]|$) ]] || die "$STATE does not hold a DEFAULT line: not guessing"
  want=$(trim "$(sed 's/#.*//; s/^[[:space:]]*DEFAULT//' <<<"$saved")")
  [[ -n $want ]] || die "$STATE holds an empty DEFAULT"
  ACK=1   # restoring is the user's explicit way back; the label is still checked like any target
  if ! problems=$(check_target "$want"); then
    printf '%s\n' "$problems" | sed "s/^/$PROG: /" >&2
    exit 1
  fi
  ((ndefault == 1)) || die "$ndefault DEFAULT lines"
  commit "$want" "$saved"
  if ((!DRY)); then rm -f -- "$STATE"; fi
}

case $cmd in
  status) cmd_status ;;
  set) cmd_set ;;
  restore) cmd_restore ;;
esac
