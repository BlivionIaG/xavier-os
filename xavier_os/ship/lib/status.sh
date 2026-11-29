#!/usr/bin/env bash
# status.sh - `xavier-os status`: where am I in the install? Read-only. SOURCED.
# Purpose: one screen: config, fetch cache, NVIDIA licence record, build outputs, kernel artifacts, and (when a board address is set) the board's identity.
# Why: the install is long and spans machines; "what is done, what is next" must not depend on memory.
# Owner: ShipInstaller.

help_status() {
  cat <<EOF
Usage: $XOS_PROG status [--no-board] [--dry-run]

Show the state of this installation: config, cache, licence acknowledgement, build outputs and, if XOS_BOARD_HOST is set, a short read-only board summary
(the same probe as 'doctor'). Nothing is modified. --dry-run prints the ssh command instead of connecting. Exit 0.
EOF
}

status_line() { printf '  %-14s %s\n' "$1" "$2"; }

cmd_status() {
  local board=1
  while (($#)); do
    case $1 in
      -h | --help) help_status; return 0 ;;
      --no-board) board=0 ;;
      *) xos_usage_err "status: unknown argument $1" ;;
    esac
    shift
  done
  echo "xavier-os $XOS_VERSION"
  echo "== config"
  status_line file "$XOS_CONFIG_FILE$([[ -f $XOS_CONFIG_FILE ]] || echo ' (missing: run init)')"
  status_line work "$XOS_WORK"
  status_line identity "hostname $XOS_HOSTNAME, user $XOS_USER, ssh key ${XOS_SSH_PUBKEY:-<none>}"
  status_line board "${XOS_BOARD_HOST:-<not set>}"
  echo "== inputs"
  local line
  line=$(cmd_fetch --check --group build 2>/dev/null | tail -n1) || true
  status_line "cache (build)" "${line:-unknown}"
  if xos_nvidia_ack_ok; then status_line "NVIDIA licence" "acknowledged: $(sed -n 's/^accepted_utc=//p' "$XOS_ACK_FILE")"
  else status_line "NVIDIA licence" "not acknowledged (fetch asks)"; fi
  echo "== build outputs"
  local n
  n=$({ find "$XOS_REPO" -maxdepth 1 -name '*.pkg.tar.*' 2>/dev/null || true; } | wc -l | tr -d ' ')
  status_line packages "$n package file(s) in $XOS_REPO"
  local tar=$XOS_XB/rootfs-$XOS_HOSTNAME.tar.zst
  if [[ -s $tar ]]; then status_line rootfs "$tar ($(du -h "$tar" | cut -f1))"; else status_line rootfs "not built"; fi
  local k
  k=$({ find "$XOS_WORK/mainline/out" -maxdepth 2 -name 'xavier-mainline-*-modules-*.tar.zst' 2>/dev/null || true; } | LC_ALL=C sort | sed -n 1p)
  if [[ -n $k ]]; then status_line kernel "$k"; else status_line kernel "not built (build --target kernel --kernel build)"; fi
  if ((board)); then
    echo "== board"
    if [[ -z $XOS_BOARD_HOST ]]; then status_line board "no XOS_BOARD_HOST"
    elif ((DRY)); then
      xos_ssh_build
      printf '[dry-run] '
      printf '%q ' "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" 'sh -s'
      printf '< %s\n' "$XOS_SHIP/lib/board-probe.sh"
    else
      local out rc=0
      xos_ssh_build
      out=$(xos_timeout 60 "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" 'sh -s' <"$XOS_SHIP/lib/board-probe.sh" 2>&1) || rc=$?
      if grep -q '^probe_version=' <<<"$out"; then
        local k2
        for k2 in hostname model os kernel l4t_release root_source extlinux_default xavier_os_release; do
          status_line "$k2" "$(sed -n "s/^$k2=//p" <<<"$out" | sed -n 1p)"
        done
      else
        status_line board "unreachable (exit $rc): $(tail -n1 <<<"$out")"
      fi
    fi
  fi
}
