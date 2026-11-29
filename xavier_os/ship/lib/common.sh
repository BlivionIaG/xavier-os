#!/usr/bin/env bash
# common.sh - shared helpers of the xavier-os CLI (SOURCED by ../xavier-os and the other lib/*.sh files; never run on its own).
# Purpose: one definition of output, exit codes, config loading, dry-run execution, hashing, ssh-to-the-board and the repository layout, so
#   every subcommand behaves the same way and no personal value (host, user, key, address, path) is hard-coded anywhere.
# Why: the pipeline this wraps (xavier_os/Makefile, scripts/, lock/) grew on one builder and one board; the CLI is the part a second person
#   runs, so everything it needs from the user comes from ~/.config/xavier-os/config or the environment (docs/ship/DEVELOPER.md section 1).
# Exit codes (all subcommands): 0 ok | 1 a check/step failed | 2 usage error | 3 refused (missing consent, unsupported host, missing
#   precondition) | 4 blocked on a pending design decision (explicit stub, never a silent no-op).
# Owner: ShipInstaller.
# shellcheck disable=SC2034  # the layout/config globals are consumed by the other sourced lib/*.sh files

# ---- layout --------------------------------------------------------------------------------------------------------------------------------
# XOS_SHIP = xavier_os/ship, XOS_DIR = xavier_os, XOS_ROOT = the checkout (or the exported tree) that contains xavier_os/.
XOS_PROG=${XOS_PROG:-xavier-os}
: "${XOS_SHIP:?common.sh needs XOS_SHIP (set by xavier-os)}"
XOS_DIR=$(cd "$XOS_SHIP/.." && pwd)
XOS_ROOT=$(cd "$XOS_DIR/.." && pwd)
XOS_LOCK=$XOS_DIR/lock
XOS_VERSION=$(tr -d '[:space:]' <"$XOS_SHIP/VERSION" 2>/dev/null || echo unknown)
# Some pipeline scripts probe "a second machine" (XOS_PEER_SSH) or read the board's serial console through another machine (XOS_SERIAL_SSH) with an ssh command taken from
# the user's config. Every call into such a script from this tool sets both to `false`, so nothing is ever sent to a machine the user did not name for that purpose (the
# script then reports the probe as "not exercised").

# ---- global state set by the dispatcher ---------------------------------------------------------------------------------------------------
DRY=${DRY:-0}
YES=${YES:-0}

# ---- output --------------------------------------------------------------------------------------------------------------------------------
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  C_OK=$'\033[32m' C_WARN=$'\033[33m' C_BAD=$'\033[31m' C_DIM=$'\033[2m' C_OFF=$'\033[0m'
else
  C_OK='' C_WARN='' C_BAD='' C_DIM='' C_OFF=''
fi
xos_info() { printf '%s\n' "$*"; }
xos_note() { printf '%s%s%s\n' "$C_DIM" "$*" "$C_OFF" >&2; }
xos_warn() { printf '%s: %swarning:%s %s\n' "$XOS_PROG" "$C_WARN" "$C_OFF" "$*" >&2; }
xos_die() { # xos_die [-c RC] MESSAGE...
  local rc=1
  if [[ ${1:-} == -c ]]; then rc=$2; shift 2; fi
  printf '%s: %serror:%s %s\n' "$XOS_PROG" "$C_BAD" "$C_OFF" "$*" >&2
  exit "$rc"
}
xos_usage_err() { printf '%s: %s\n' "$XOS_PROG" "$*" >&2; printf "try '%s --help'\n" "$XOS_PROG" >&2; exit 2; }

# Check-style result lines (doctor): counters are read by the caller.
CHK_PASS=0 CHK_WARN=0 CHK_FAIL=0 CHK_SKIP=0
chk_pass() { CHK_PASS=$((CHK_PASS + 1)); printf '  %sPASS%s  %s\n' "$C_OK" "$C_OFF" "$*"; }
chk_warn() { CHK_WARN=$((CHK_WARN + 1)); printf '  %sWARN%s  %s\n' "$C_WARN" "$C_OFF" "$*"; }
chk_fail() { CHK_FAIL=$((CHK_FAIL + 1)); printf '  %sFAIL%s  %s\n' "$C_BAD" "$C_OFF" "$*"; }
chk_skip() { CHK_SKIP=$((CHK_SKIP + 1)); printf '  %sSKIP%s  %s\n' "$C_DIM" "$C_OFF" "$*"; }
chk_info() { printf '  INFO  %s\n' "$*"; }
chk_hint() { printf '        %s-> %s%s\n' "$C_DIM" "$*" "$C_OFF"; }

# ---- running commands ----------------------------------------------------------------------------------------------------------------------
# xos_run CMD ARGS...: print the command (shell-quoted); execute it unless --dry-run. Never goes through eval.
xos_run() {
  local q
  printf -v q '%q ' "$@"
  if ((DRY)); then printf '[dry-run] %s\n' "${q% }"; return 0; fi
  printf '+ %s\n' "${q% }" >&2
  "$@"
}
# xos_have CMD: is CMD on PATH?
xos_have() { command -v "$1" >/dev/null 2>&1; }
# xos_timeout SECONDS CMD ARGS...: portable timeout (GNU timeout/gtimeout when present, else a watchdog).
xos_timeout() {
  local t=$1 rc=0
  shift
  if xos_have timeout; then timeout "$t" "$@" || rc=$?; return "$rc"; fi
  if xos_have gtimeout; then gtimeout "$t" "$@" || rc=$?; return "$rc"; fi
  "$@" &
  local p=$!
  ( sleep "$t"; kill "$p" 2>/dev/null ) >/dev/null 2>&1 &
  local w=$!
  wait "$p" 2>/dev/null || rc=$?
  kill "$w" 2>/dev/null || true
  wait "$w" 2>/dev/null || true
  return "$rc"
}

# ---- hashing / files -----------------------------------------------------------------------------------------------------------------------
xos_sha256() { # FILE -> hex digest
  if xos_have sha256sum; then sha256sum "$1" | cut -d' ' -f1
  elif xos_have shasum; then shasum -a 256 "$1" | cut -d' ' -f1
  elif xos_have openssl; then openssl dgst -sha256 "$1" | sed 's/^.*= //'
  else xos_die -c 3 "no sha256 tool (sha256sum, shasum or openssl) on PATH"; fi
}
xos_free_gb() { # DIR -> whole GiB available on the filesystem that holds DIR (or its nearest existing parent)
  local d=$1
  while [[ ! -d $d && $d != / && $d != . ]]; do d=$(dirname "$d"); done
  df -Pk "$d" 2>/dev/null | awk 'NR==2 { printf "%d", $4 / 1048576 }'
}
xos_abspath() { # PATH -> absolute, lexically normalised (no symlink resolution; the path need not exist)
  local p=$1
  [[ $p == /* ]] || p=$PWD/$p
  printf '%s\n' "$p" | awk -F/ '{ n = 0; for (i = 1; i <= NF; i++) { if ($i == "" || $i == ".") continue; if ($i == "..") { if (n) n--; continue } s[++n] = $i }
    out = ""; for (i = 1; i <= n; i++) out = out "/" s[i]; print (out == "" ? "/" : out) }'
}

# ---- configuration -------------------------------------------------------------------------------------------------------------------------
# Precedence: environment > config file > built-in default. The file is parsed, never sourced: only KEY=VALUE lines of known keys are read.
XOS_KEYS=(XOS_WORK XOS_HOSTNAME XOS_USER XOS_SSH_PUBKEY XOS_BOARD_HOST XOS_SSH_KEY XOS_SSH_OPTS XOS_USB_DEVICE XOS_L4T_DIR XOS_KERNEL
  XOS_PROFILE XOS_MIN_FREE_GB XOS_CPUS XOS_BOARD_CONF
  XOS_BOARD_IP XOS_BOARD_MAC XOS_BUILDER_HOST XOS_BUILDER_KEY XOS_BUILDER_DIR XOS_SERIAL_SSH XOS_SERIAL_DEVICE XOS_PEER_SSH XOS_LOCALVERSION
  XOS_TARGET_PARTUUID XOS_KEY_PARTUUID XOS_STOCK_IMAGE_SHA XOS_STOCK_INITRD_SHA XOS_HOSTKEY_FP XOS_MIN_TARGET_GIB XOS_USB_BYID XOS_USB_MIN_GIB XOS_USB_MAX_GIB
  XAVIER_VIDEO_ARGS XAVIER_BOARD_BASELINES)
XOS_CONFIG_FILE=${XOS_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/xavier-os/config}

xos_config_load() {
  local k v line n=0
  local -A from_env=()
  for k in "${XOS_KEYS[@]}"; do [[ -n ${!k+x} ]] && from_env[$k]=1; done
  if [[ -r $XOS_CONFIG_FILE ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      n=$((n + 1))
      [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
      if [[ ! $line =~ ^[[:space:]]*([A-Z][A-Z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]]; then
        xos_warn "$XOS_CONFIG_FILE:$n: not KEY=VALUE, ignored"
        continue
      fi
      k=${BASH_REMATCH[1]} v=${BASH_REMATCH[2]}
      # strip one pair of quotes and trailing whitespace; expand a leading ~/ or $HOME/ (the only expansions: the file is data, not code)
      v=${v%"${v##*[![:space:]]}"}
      if [[ $v =~ ^\"(.*)\"$ || $v =~ ^\'(.*)\'$ ]]; then v=${BASH_REMATCH[1]}; fi
      # shellcheck disable=SC2088,SC2016
      case $v in '~/'*) v=$HOME/${v#'~/'} ;; '$HOME/'*) v=$HOME/${v#'$HOME/'} ;; esac
      if [[ " ${XOS_KEYS[*]} " != *" $k "* ]]; then
        xos_warn "$XOS_CONFIG_FILE:$n: unknown key $k, ignored"
        continue
      fi
      [[ -z ${from_env[$k]:-} ]] || continue
      printf -v "$k" '%s' "$v"
    done <"$XOS_CONFIG_FILE"
  fi
  # defaults: nothing personal. The work area holds the download cache, the package repository and the rootfs (Makefile BUILD_ROOT).
  : "${XOS_WORK:=${XDG_DATA_HOME:-$HOME/.local/share}/xavier-os}"
  : "${XOS_HOSTNAME:=xavier}"
  : "${XOS_USER:=xavier}"
  : "${XOS_SSH_PUBKEY:=}"
  : "${XOS_BOARD_HOST:=}"
  : "${XOS_SSH_KEY:=}"
  : "${XOS_SSH_OPTS:=}"
  : "${XOS_USB_DEVICE:=}"
  : "${XOS_L4T_DIR:=$XOS_WORK/l4t}"
  : "${XOS_KERNEL:=}"
  : "${XOS_PROFILE:=gpu}"
  : "${XOS_MIN_FREE_GB:=80}"
  : "${XOS_CPUS:=4}"
  : "${XOS_BOARD_CONF:=jetson-xavier}"
  : "${XOS_BOARD_IP:=}"
  : "${XOS_BUILDER_HOST:=}"
  : "${XOS_BUILDER_KEY:=}"
  : "${XOS_BUILDER_DIR:=xavier-build}"
  : "${XOS_SERIAL_SSH:=}"
  : "${XOS_SERIAL_DEVICE:=}"
  : "${XOS_PEER_SSH:=}"
  : "${XOS_LOCALVERSION:=-xavier1}"
  : "${XAVIER_BOARD_BASELINES:=$(dirname "$XOS_CONFIG_FILE")/baselines}"
  # derived locations (same layout as the Makefile: BUILD_ROOT=$XOS_WORK, XB=$BUILD_ROOT/rootfs)
  XOS_XB=$XOS_WORK/rootfs
  XOS_CACHE=$XOS_XB/dl
  XOS_REPO=$XOS_XB/repo
  XOS_SNAP=$XOS_XB/alarm-snapshot
  XOS_ACK_FILE=$XOS_CACHE/.xavier-os/nvidia-eula-accepted
}

# ---- the board over ssh (read-only helpers; callers decide whether they may mutate) -------------------------------------------------------
# XOS_SSH_CMD / XOS_SCP are test hooks (a stub that records the call); a user never needs them.
xos_need_board() { [[ -n $XOS_BOARD_HOST ]] || xos_die -c 2 "no board address: set XOS_BOARD_HOST (an ssh alias or user@host) in $XOS_CONFIG_FILE or the environment ('$XOS_PROG init' writes a template)"; }
xos_ssh_build() { # fills XOS_SSH_ARGV
  XOS_SSH_ARGV=("${XOS_SSH_CMD:-ssh}" -o BatchMode=yes -o ConnectTimeout=8)
  [[ -z $XOS_SSH_KEY ]] || XOS_SSH_ARGV+=(-i "$XOS_SSH_KEY")
  if [[ -n $XOS_SSH_OPTS ]]; then
    local -a extra
    read -ra extra <<<"$XOS_SSH_OPTS"
    XOS_SSH_ARGV+=("${extra[@]}")
  fi
}
xos_board() { # xos_board REMOTE-COMMAND...   (stdin is passed through)
  xos_need_board
  xos_ssh_build
  "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" "$@"
}

# ---- the lock files ------------------------------------------------------------------------------------------------------------------------
# xos_lock_rows [KIND-REGEX]: TSV rows of inputs.lock that carry a sha256 pin and an http(s)/file URL, as
#   id kind version sha256hex size url dest redistributable license pin where
xos_lock_file() { printf '%s\n' "${XOS_LOCK_FILE:-$XOS_LOCK/inputs.lock}"; }
xos_lock_rows() {
  local f
  f=$(xos_lock_file)
  [[ -r $f ]] || xos_die -c 3 "cannot read $f (is this a complete xavier-os tree?)"
  awk -F'\t' -v kinds="${1:-.}" '
    /^#/ || $1 == "id" || NF < 11 { next }
    $4 ~ /^sha256:[0-9a-f]{64}$/ && $6 ~ /^(https?|file):/ && $2 ~ kinds {
      h = $4; sub(/^sha256:/, "", h)
      printf "%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n", $1, $2, $3, h, $5, $6, $7, $8, $9, $10, $11 }' "$f"
}
# is_nvidia_row URL REDISTRIBUTABLE: does the row come from NVIDIA's servers under NVIDIA's terms?
xos_is_nvidia_url() { [[ $1 =~ ^https?://([a-z0-9.-]+\.)?nvidia\.com/ ]]; }

# Does the cache hold the recorded licence acknowledgement for the NVIDIA downloads? (fetch writes it, build/status read it)
xos_nvidia_ack_ok() { [[ -s $XOS_ACK_FILE ]]; }

# ---- misc ----------------------------------------------------------------------------------------------------------------------------------
xos_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
xos_confirm_phrase() { # PHRASE PROMPT -> 0 when the user types PHRASE exactly (stdin must be a terminal)
  local phrase=$1 prompt=$2 ans
  [[ -t 0 ]] || return 1
  printf '%s ' "$prompt" >&2
  IFS= read -r ans || return 1
  [[ $ans == "$phrase" ]]
}
