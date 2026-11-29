#!/usr/bin/env bash
# lib.sh - helpers for xavier-validate and its checks.d/*.sh (SOURCED, never run).
# Purpose: one place for result recording (ok/bad/warn/na/info), file and command access that works both on the live board
#   and on a fixture tree (XAVIER_VALIDATE_ROOT), baseline lookup (baselines/*.json) and allowlist matching (allowlists/*.allow).
# Why: the checks must be testable off-board (report 19). Every read goes through $R (empty on the board, the fixture directory
#   in tests) and every command goes through xrun, which answers from <fixture>/cmds/<key>.out in fixture mode, so the same check
#   code runs on both and a fixture can prove a passing and a failing case without hardware.
# Usage: sourced by xavier-validate after it sets PROFILE, XV_DIR, XV_WORK and _REC (the per-check record file).
# Owner: BaseValidation (report 19). Plain bash >= 4 (Arch 5.x, Ubuntu 20.04 5.0), coreutils, awk (mawk ok), grep; no jq/python.

# shellcheck disable=SC2034  # used by xavier-validate and the checks
XV_ALL_PROFILES="primary mainline-l1 mainline-l2 mainline-l3 mainline-l4 mainline-l5-736 rescue"

R=${XAVIER_VALIDATE_ROOT:-}
R=${R%/}
FIXTURE=0
[[ -n $R ]] && FIXTURE=1
: "${XV_DIR:=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
BASELINE_DIR=${XAVIER_VALIDATE_BASELINES:-$XV_DIR/baselines}
# shellcheck disable=SC2034
ALLOW_DIR=${XAVIER_VALIDATE_ALLOWLISTS:-$XV_DIR/allowlists}
# shellcheck disable=SC2034
DATA_DIR=$XV_DIR/data

# ---- profiles ------------------------------------------------------------------------------------------------------------
# prof_match LIST PROFILE: LIST is comma separated; tokens are profile ids or the aliases all, stock, ml, ml2, nvme
prof_match() {
  local list=$1 p=$2 t
  local IFS=,
  for t in $list; do
    case $t in
      all) return 0 ;;
      stock) [[ $p == primary || $p == rescue ]] && return 0 ;;
      ml) [[ $p == mainline-* ]] && return 0 ;;
      ml2) [[ $p == mainline-l2 || $p == mainline-l3 || $p == mainline-l4 || $p == mainline-l5-736 ]] && return 0 ;;
      nvme) [[ $p != rescue ]] && return 0 ;;
      "$p") return 0 ;;
    esac
  done
  return 1
}
is_ml() { [[ ${PROFILE:-} == mainline-* ]]; }
is_stock() { [[ ${PROFILE:-} == primary || ${PROFILE:-} == rescue ]]; }
# detect_profile: the boot entry this system runs, from the kernel release, the command line and (stock kernel) the stamp the key's rootfs carries; rc 1 = unknown
detect_profile() {
  local kv cmd
  kv=$(rv /proc/sys/kernel/osrelease) || return 1
  cmd=$(rv /proc/cmdline) || cmd=
  case $kv in
    5.10.*) [[ -s $R/etc/xavier-usb-release ]] && echo rescue || echo primary ;;   # the key rootfs carries the stamp prepare_usb.sh writes
    # L3 (headless) and L4 (display + CUDA) both hold the GPU stack back with modprobe.blacklist; only L4 also blacklists tegra_drm (the loader
    # orders it after nvgpu). video=HDMI-A-1:e is NOT the discriminator: the label drops it once the TV is on and reports a real EDID (report 25)
    7.3.6-xavier4k*-gpu) [[ $cmd == *modprobe.blacklist=*tegra_drm* ]] && echo mainline-l5-736 || echo mainline-l3 ;;
    6.*-gpu | 7.*-gpu) [[ $cmd == *modprobe.blacklist=*tegra_drm* ]] && echo mainline-l4 || echo mainline-l3 ;;
    6.* | 7.*) [[ $cmd == *modprobe.blacklist=tegra_drm* ]] && echo mainline-l1 || echo mainline-l2 ;;
    *) return 1 ;;
  esac
}

# ---- result recording (one record file per check; the runner turns it into PASS/FAIL/WARN/SKIP) ------------------------------
_rec() { local k=$1; shift; local m="$*"; m=${m//$'\n'/ }; m=${m//$'\t'/ }; printf '%s\t%s\n' "$k" "$m" >>"$_REC"; }
ok() { _rec ok "$@"; }        # evidence that the thing is right
bad() { _rec bad "$@"; }      # deviation: FAIL for a blocker check, WARN for a warn check
warn() { _rec warn "$@"; }    # deviation that is only ever a WARN (accepted or known risk) whatever the catalogue severity
na() { _rec na "$@"; }        # cannot be evaluated here (tool or privilege missing, board-only): SKIP unless something else was recorded
info() { _rec info "$@"; }    # extra fact, shown in the JSON "notes"
settle() { grep -q '^bad' "$_REC" || ok "$@"; }   # settle MSG: record ok MSG when no bad was recorded so far
eq() { if [[ $2 == "$3" ]]; then ok "$1: $2"; else bad "$1: '$2' != expected '$3'"; fi; }   # eq DESC GOT WANT

# ---- reading the system (live or fixture) ----------------------------------------------------------------------------------
have_path() { [[ -e $R$1 ]]; }
rf() { [[ -r $R$1 ]] || return 1; cat -- "$R$1" 2>/dev/null; }       # print a file
rv() { local v; v=$(rf "$1" 2>/dev/null | tr -d '\0') || return 1; v=${v%%$'\n'*}; printf '%s' "$v"; }   # first line of a file, NULs dropped
sha_of() { sha256sum -- "$1" 2>/dev/null | cut -d' ' -f1; }

# xkey ARGS...: file name stem a fixture uses to answer this command (non-alphanumerics -> _, fixture root and the per-run work directory stripped)
xkey() {
  local s="$*"
  [[ -z $R ]] || { s=${s//"$R"/}; [[ -z ${XV_WORK:-} ]] || s=${s//"$XV_WORK"/}; }
  s=$(printf '%s' "$s" | tr -c 'A-Za-z0-9' '_' | tr -s '_')
  s=${s#_}; s=${s%_}
  printf '%s' "${s:0:160}"
}
# xrun VAR CMD ARGS...: stdout+stderr of CMD into VAR, returns CMD's rc; rc 127 = not available (missing tool / no fixture).
#   XV_ERR=0 drops stderr, XV_TIMEOUT=N sets the timeout (default 30 s). Shell functions run without timeout.
xrun() {
  local __var=$1 __o='' __rc=0 __k
  shift
  if ((FIXTURE)); then
    __k=$R/cmds/$(xkey "$@")
    if [[ -e $__k.out ]]; then
      __o=$(<"$__k.out")
      [[ ! -e $__k.rc ]] || __rc=$(<"$__k.rc")
    else
      __rc=127
    fi
  elif [[ $(type -t "$1") == function ]]; then
    if [[ ${XV_ERR:-1} == 0 ]]; then __o=$("$@" 2>/dev/null); else __o=$("$@" 2>&1); fi
    __rc=$?
  elif ! command -v "$1" >/dev/null 2>&1; then
    __rc=127
  elif [[ ${XV_ERR:-1} == 0 ]]; then
    __o=$(LC_ALL=C timeout "${XV_TIMEOUT:-30}" "$@" 2>/dev/null)
    __rc=$?
  else
    __o=$(LC_ALL=C timeout "${XV_TIMEOUT:-30}" "$@" 2>&1)
    __rc=$?
  fi
  printf -v "$__var" '%s' "$__o"
  return "$__rc"
}
# xcache VAR CMD ARGS...: like xrun, but the answer is kept for the other checks of this run (dmesg, journal, dumpe2fs, pacman -Q)
xcache() {
  local __var=$1 __f __rc __xo
  shift
  __f=$XV_WORK/cache.$(xkey "$@")
  if [[ -e $__f.out ]]; then
    printf -v "$__var" '%s' "$(<"$__f.out")"
    return "$(<"$__f.rc")"
  fi
  xrun __xo "$@"
  __rc=$?
  printf '%s' "$__xo" >"$__f.out"
  printf '%s' "$__rc" >"$__f.rc"
  printf -v "$__var" '%s' "$__xo"
  return "$__rc"
}
need_root() { ((FIXTURE || EUID == 0)) || { na "needs root (run through sudo)"; return 1; }; }
# kv_get TEXT KEY: value of KEY=value in `systemctl show` style output
kv_get() { printf '%s\n' "$1" | awk -F= -v k="$2" '$1==k{sub(/^[^=]*=/,""); print; exit}'; }
# count_matches TEXT ERE: number of lines of TEXT matching ERE (case sensitive)
count_matches() { printf '%s\n' "$1" | grep -Ec -- "$2" || true; }
# fmax A B / ge A B (floating point)
ge() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 >= b+0)}'; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN{exit !(a+0 < b+0)}'; }
# pct_within VAL REF TOL: VAL >= REF*(1-TOL/100)
pct_within() { awk -v v="$1" -v r="$2" -v t="$3" 'BEGIN{exit !(v+0 >= r*(1-t/100))}'; }
# word_in WORD "LIST OF WORDS"
word_in() { [[ " $2 " == *" $1 "* ]]; }

# ---- baselines ---------------------------------------------------------------------------------------------------------------------
# Two kinds of source, looked up in this order (first file that has the key wins):
#   1. XAVIER_VALIDATE_BASELINE_OVERRIDE   one flat JSON file (tests, one-off overrides)
#   2. <board dir>/<profile>.env, <board dir>/common.env   the PER-BOARD baseline of one machine: identity (hostname, host key, machine-id, disk and
#      partition ids, MAC, IP, NVMe model, USB key id, kernel hashes of the user's own build, benchmark numbers). One `dotted.key=value` per line.
#      Written by capture_baseline.sh from the user's own board, kept OUTSIDE the repository; never committed. The board dir is
#      $XAVIER_BOARD_BASELINES, else ~/.config/xavier-os/baselines, else /etc/xavier-validate/baselines (fixture mode reads only $XAVIER_BOARD_BASELINES).
#   3. baselines/<profile>.json, baselines/common.json   the tracked, board-independent expectations (flat JSON, one "dotted.key": value per line)
# A value may refer to another key as @{other.key} (the tracked files use this to say "root=PARTUUID=<this board's root partition>"); a reference that
# cannot be resolved makes the key missing. A key that is missing makes a blr-based check SKIP with a pointer to capture_baseline.sh: an identity check
# without its baseline is neither a PASS nor a FAIL.
BOARD_BASELINE_DIR=${XAVIER_BOARD_BASELINES:-}
if [[ -z $BOARD_BASELINE_DIR ]] && ((!FIXTURE)); then
  for _d in "${XDG_CONFIG_HOME:-${HOME:-/nonexistent}/.config}/xavier-os/baselines" /etc/xavier-validate/baselines; do
    [[ -d $_d ]] && { BOARD_BASELINE_DIR=$_d; break; }
  done
fi
unset _d
# _bl_file FILE KEY: raw value of KEY in FILE (.env: key=value; otherwise flat JSON); rc 1 = absent
_bl_file() {
  case $1 in
    *.env) awk -v k="$2" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); found = 1; exit } END { exit !found }' "$1" ;;
    *) awk -v k="$2" '
      { line = $0; sub(/^[ \t]*"/, "", line); i = index(line, "\""); if (i == 0) next
        key = substr(line, 1, i - 1); if (key != k) next
        rest = substr(line, i + 1); sub(/^[ \t]*:[ \t]*/, "", rest); sub(/[ \t]*,?[ \t]*$/, "", rest)
        if (substr(rest, 1, 1) == "\"") { rest = substr(rest, 2); sub(/"$/, "", rest) }
        print rest; found = 1; exit }
      END { exit !found }' "$1" ;;
  esac
}
# bl_have_board: is there any per-board baseline (override file, <profile>.env or common.env) for this run?
bl_have_board() {
  local f
  for f in "${XAVIER_VALIDATE_BASELINE_OVERRIDE:-/nonexistent}" "${BOARD_BASELINE_DIR:-/nonexistent}/${PROFILE:-none}.env" "${BOARD_BASELINE_DIR:-/nonexistent}/common.env"; do
    [[ -r $f ]] && return 0
  done
  return 1
}
# _bl_raw KEY: the unexpanded value from the first source that has KEY
_bl_raw() {
  local f
  for f in "${XAVIER_VALIDATE_BASELINE_OVERRIDE:-/nonexistent}" \
    "${BOARD_BASELINE_DIR:-/nonexistent}/${PROFILE:-none}.env" "${BOARD_BASELINE_DIR:-/nonexistent}/common.env" \
    "$BASELINE_DIR/${PROFILE:-none}.json" "$BASELINE_DIR/common.json"; do
    [[ -r $f ]] || continue
    _bl_file "$f" "$1" && return 0
  done
  return 1
}
# bl KEY [DEPTH]: value of KEY with @{ref} expanded; rc 1 when KEY or a reference is missing
bl() {
  local v ref out depth=${2:-0}
  local re='@\{([a-z0-9_.]+)\}'
  v=$(_bl_raw "$1") || return 1
  while [[ $v =~ $re ]]; do
    ref=${BASH_REMATCH[1]}
    ((depth < 4)) || return 1
    out=$(bl "$ref" $((depth + 1))) || return 1
    v=${v//"@{$ref}"/$out}
  done
  printf '%s' "$v"
}
# bl_missing KEY [DEPTH]: the name of the key that makes KEY unresolvable (KEY itself, or the first reference that cannot be resolved; bounded like bl)
bl_missing() {
  local v ref rest depth=${2:-0}
  local re='@\{([a-z0-9_.]+)\}'
  v=$(_bl_raw "$1") || { printf '%s' "$1"; return 0; }
  ((depth < 4)) || { printf '%s' "$1"; return 0; }
  rest=$v
  while [[ $rest =~ $re ]]; do
    ref=${BASH_REMATCH[1]}
    if ! bl "$ref" >/dev/null; then bl_missing "$ref" $((depth + 1)); return 0; fi
    rest=${rest//"@{$ref}"/}
  done
  printf '%s' "$1"
}
# blr KEY: like bl but records na and returns 1 when the key is missing (a check without its baseline cannot judge)
blr() {
  local v
  if v=$(bl "$1"); then printf '%s' "$v"; else na "no baseline for $(bl_missing "$1") (profile ${PROFILE:-?}): run capture_baseline.sh from the workstation (xavier-os validate --capture-baseline), see validate/README.md"; return 1; fi
}

# ---- allowlists: <profiles>TAB<max>TAB<ERE>TAB<reason>; lines starting with # are comments -----------------------------------------
# allow_filter RULEFILE: stdin = log lines, stdout = the lines NOT covered by a rule of this profile (or exceeding the rule's max count)
allow_filter() {
  local rules=$XV_WORK/rules.$$ prof max re
  : >"$rules"
  while IFS=$'\t' read -r prof max re _; do
    [[ -z $prof || $prof == \#* ]] && continue
    prof_match "$prof" "$PROFILE" && printf '%s\t%s\n' "$max" "$re" >>"$rules"
  done <"$1"
  awk -F'\t' -v rf="$rules" '
    BEGIN { n = 0; while ((getline l < rf) > 0) { split(l, p, "\t"); n++; max[n] = p[1]; re[n] = substr(l, length(p[1]) + 2) } }
    { hit = 0
      for (i = 1; i <= n; i++) if ($0 ~ re[i]) { cnt[i]++; hit = i; break }
      if (!hit) print $0
      else if (cnt[hit] > max[hit]) print $0 "   [seen " cnt[hit] "x, allowed " max[hit] "x]" }' 
  rm -f "$rules"
}

# ---- extlinux.conf parsing (awk, no intervals: mawk-safe) -------------------------------------------------------------------------
ext_labels() { awk '/^[ \t]*LABEL[ \t]/{print $2}' "$1"; }
ext_default() { awk '/^[ \t]*DEFAULT[ \t]/{print $2; exit}' "$1"; }
ext_get() { awk -v l="$2" -v k="$3" '/^[ \t]*LABEL[ \t]/{c=($2==l)} c && $1==k {v=$0; sub(/^[ \t]*[A-Za-z]+[ \t]+/,"",v); sub(/[ \t]+$/,"",v); print v; exit}' "$1"; }
# need_boot VAR: VAR = directory that holds /boot/extlinux (the NVMe APP: "/" when booted from it, the APP mount while on the rescue key)
need_boot() {
  local __b=$R
  [[ ${PROFILE:-} != rescue ]] || __b=$R${XAVIER_APP_ROOT:-/mnt/xavier-nvme-app}
  if [[ ! -f $__b/boot/extlinux/extlinux.conf ]]; then
    na "no $__b/boot/extlinux/extlinux.conf (on the rescue key mount the NVMe APP read-only at ${XAVIER_APP_ROOT:-/mnt/xavier-nvme-app})"
    return 1
  fi
  printf -v "$1" '%s' "$__b"
}
# cmdline helpers
cmdline() { rv /proc/cmdline; }
cmdline_has() { [[ " $(cmdline) " == *" $1 "* ]]; }
cmdline_val() { local t; for t in $(cmdline); do [[ $t == "$1="* ]] && { printf '%s' "${t#*=}"; return 0; }; done; return 1; }
# root_info: sets ROOT_SRC ROOT_FSTYPE ROOT_OPTS from mountinfo (last entry mounted on /)
# A mainline kernel without initramfs mounts root=PARTUUID=... as the pseudo source "/dev/root" (measured on L4): its major:minor names the real device.
root_info() {
  local l mm real
  l=$(rf /proc/self/mountinfo | awk '$5=="/" { for (i = 1; i <= NF; i++) if ($i == "-") { print $6 "\t" $(i+1) "\t" $(i+2) "\t" $3 } }' | tail -n1)
  # shellcheck disable=SC2034  # ROOT_* are read by the checks
  IFS=$'\t' read -r ROOT_OPTS ROOT_FSTYPE ROOT_SRC mm <<<"$l"
  if [[ ${ROOT_SRC:-} == /dev/root && -L $R/sys/dev/block/$mm ]]; then real=$(readlink "$R/sys/dev/block/$mm"); ROOT_SRC=/dev/${real##*/}; fi   # the link text ends in the device name
}
# partuuid_of_dev NAME (e.g. nvme0n1p1): PARTUUID whose /dev/disk/by-partuuid link points at it
partuuid_of_dev() {
  local l t
  [[ -n ${1:-} ]] || return 1
  for l in "$R"/dev/disk/by-partuuid/*; do
    [[ -e $l || -L $l ]] || continue
    t=$(readlink -- "$l"); [[ ${t##*/} == "$1" ]] && { printf '%s' "${l##*/}"; return 0; }   # the link text ends in the device name (BSD readlink has no -m)
  done
  return 1
}

# ---- JSON text escaping (the runner writes JSON by hand: no jq needed) --------------------------------------------------------------
json_esc() {
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\r'/ }
  s=${s//$'\n'/ }
  s=${s//$'\t'/ }
  printf '%s' "$s" | LC_ALL=C tr -d '\000-\037'
}
