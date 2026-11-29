#!/usr/bin/env bash
# xos-env.sh - the user's own values for pipeline scripts that are run by hand (SOURCED; never run on its own). bash 3.2 compatible.
# Purpose: one way for scripts outside the xavier-os CLI (validate/run_on_board.sh, soak.sh, scripts/*) to read the SAME keys as the CLI
#   (xavier_os/ship/lib/common.sh): environment first, then ~/.config/xavier-os/config, then nothing. There is no built-in value of any
#   person, host, account, address or key file: a script that needs one and finds none stops with a message that names the key.
# Why: the repository used to default to its authors' board and build host. Those values now live in the user's config file OUTSIDE the
#   repository (docs/ship/DEVELOPER.md, section 'Config keys'); a script never falls back to somebody's identity.
# API:  xos_cfg KEY               print the value (environment wins, even when empty; then the config file, last assignment wins); rc 1 = unset or empty
#       xos_cfg_any KEY...        first KEY that has a value (e.g. xos_cfg_any XAVIER_HOST XOS_BOARD_HOST)
#       xos_need_cfg WHAT KEY...  like xos_cfg_any, but prints "set KEY in <config file> or the environment (WHAT)" to stderr and returns 2 when none is set;
#                                 use:  HOST=$(xos_need_cfg "the board's ssh alias or user@host" XAVIER_HOST XOS_BOARD_HOST) || exit 2
#       XOS_CONFIG_FILE           the file read (override with XOS_CONFIG=FILE)
# The file is parsed, never sourced: KEY=VALUE lines, '#' comments, one pair of quotes stripped, a leading ~/ or $HOME/ expanded, nothing else.

XOS_CONFIG_FILE=${XOS_CONFIG_FILE:-${XOS_CONFIG:-${XDG_CONFIG_HOME:-$HOME/.config}/xavier-os/config}}

xos_cfg() {
  local k=$1 line v='' seen=0
  local re='^[[:space:]]*([A-Z][A-Z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$'
  if [[ -n ${!k+x} ]]; then
    [[ -n ${!k} ]] || return 1
    printf '%s' "${!k}"
    return 0
  fi
  [[ -r $XOS_CONFIG_FILE ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ $line =~ $re ]] || continue
    [[ ${BASH_REMATCH[1]} == "$k" ]] || continue
    v=${BASH_REMATCH[2]}
    seen=1
  done <"$XOS_CONFIG_FILE"
  ((seen)) || return 1
  v=${v%"${v##*[![:space:]]}"}
  case $v in
    \"*\") v=${v#\"}; v=${v%\"} ;;
    \'*\') v=${v#\'}; v=${v%\'} ;;
  esac
  # shellcheck disable=SC2088,SC2016
  case $v in '~/'*) v=$HOME/${v#'~/'} ;; '$HOME/'*) v=$HOME/${v#'$HOME/'} ;; esac
  [[ -n $v ]] || return 1
  printf '%s' "$v"
}

xos_cfg_any() {
  local k
  for k in "$@"; do xos_cfg "$k" && return 0; done
  return 1
}

xos_need_cfg() {
  local what=$1 k
  shift
  xos_cfg_any "$@" && return 0
  k=$1
  printf '%s: set %s in %s or the environment (%s)\n' "${0##*/}" "$k" "$XOS_CONFIG_FILE" "$what" >&2
  return 2
}
