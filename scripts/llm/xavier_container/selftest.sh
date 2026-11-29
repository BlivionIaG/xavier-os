#   * the generated network-namespace guard (exec()s dockerd only from a namespace that differs from PID 1's and holds only lo; refuses
#     the host namespace, docker0, extra interfaces and unreadable or malformed namespace links, and runs nothing then), against a fixture procfs;
#   * netns_pids_private (a daemon or slice process in the host network namespace, or one whose namespace is unreadable, is a failure);
# --- network namespace guard (host docker0 / system dockerd / firewall isolation) -------------------------------------------------------
HOSTNS='net:[4026531840]'
PRIVNS='net:[4026532600]'
mkproc() { # DIR HOST_LINK SELF_LINK INTERFACE...: a fixture procfs (an empty link argument leaves that link out)
  local d=$1 h=$2 s=$3 i
  shift 3
  rm -rf "$d"
  mkdir -p "$d/1/ns" "$d/self/ns" "$d/self/net"
  [[ -z $h ]] || ln -s "$h" "$d/1/ns/net"
  [[ -z $s ]] || ln -s "$s" "$d/self/ns/net"
  {
    echo 'Inter-|   Receive                                                |  Transmit'
    echo ' face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed'
    for i; do printf '%6s: 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0\n' "$i"; done
  } >"$d/self/net/dev"
}
guard_runs() { # PROC_FIXTURE_DIR [COMMAND...]: generates the guard for that fixture and runs it
  local d=$1
  shift
  write_netns_guard "$T/guard" "$d" && "$T/guard" "$@" >/dev/null 2>&1
}
mkproc "$T/p1" "$HOSTNS" "$PRIVNS" lo
check 'netns guard: private namespace with only lo passes' guard_runs "$T/p1"
mkproc "$T/p2" "$HOSTNS" "$HOSTNS" lo eth0 docker0
refuse 'netns guard: host namespace (PrivateNetwork not in effect) is refused' guard_runs "$T/p2"
mkproc "$T/p3" "$HOSTNS" "$PRIVNS" lo docker0
refuse 'netns guard: docker0 visible in the private namespace is refused' guard_runs "$T/p3"
mkproc "$T/p4" "$HOSTNS" "$PRIVNS" lo eth0
refuse 'netns guard: extra interface is refused' guard_runs "$T/p4"
mkproc "$T/p5" "$HOSTNS" "$PRIVNS"
refuse 'netns guard: no interface at all (no lo) is refused' guard_runs "$T/p5"
mkproc "$T/p6" "$HOSTNS" ''
refuse 'netns guard: unreadable own namespace is refused' guard_runs "$T/p6"
mkproc "$T/p7" '' "$PRIVNS" lo
refuse 'netns guard: unreadable host namespace is refused' guard_runs "$T/p7"
mkproc "$T/p8" "$HOSTNS" 'mnt:[4026532600]' lo
refuse 'netns guard: a non-net namespace link is refused' guard_runs "$T/p8"
mkproc "$T/p9" 'net:[]' "$PRIVNS" lo
refuse 'netns guard: a malformed host namespace link is refused' guard_runs "$T/p9"
mkproc "$T/p1" "$HOSTNS" "$PRIVNS" lo
rm -f "$T/ran"
guard_runs "$T/p1" touch "$T/ran"
check 'netns guard: exec()s the command once isolated' test -e "$T/ran"
rm -f "$T/ran"
mkproc "$T/p2" "$HOSTNS" "$HOSTNS" lo
guard_runs "$T/p2" touch "$T/ran"
refuse 'netns guard: runs nothing when not isolated' test -e "$T/ran"
refuse 'netns guard: a proc root containing a quote is rejected' bash -c 'XAVIER_DOCKER_GPU_SOURCE_ONLY=1 . "$1"; write_netns_guard "$2" "/x'"'"'y"' _ "$BOARD" "$T/guard2"

PROC_ROOT=$T/pids
rm -rf "$PROC_ROOT"
mkdir -p "$PROC_ROOT"/{1,100,101,102,103}/ns
ln -s "$HOSTNS" "$PROC_ROOT/1/ns/net"
ln -s "$PRIVNS" "$PROC_ROOT/100/ns/net"
ln -s 'net:[4026532700]' "$PROC_ROOT/101/ns/net"
ln -s "$HOSTNS" "$PROC_ROOT/102/ns/net"
check 'netns pids: all outside the host namespace' netns_pids_private "$HOSTNS" 100 101
refuse 'netns pids: one in the host namespace' netns_pids_private "$HOSTNS" 100 102 101
refuse 'netns pids: one with an unreadable namespace' netns_pids_private "$HOSTNS" 100 103
check 'netns pids: an exited pid is skipped' netns_pids_private "$HOSTNS" 100 999
refuse 'netns pids: nothing is accepted for the host link itself' netns_pids_private "$HOSTNS" 102
PROC_ROOT=/proc

# The daemon must be started through the guard inside a private network namespace; the old unconditional refusals are replaced by it.
start_src=$(declare -f start_daemon)
check 'netns: the daemon unit sets PrivateNetwork=yes' contains "$start_src" 'PrivateNetwork=yes'
check 'netns: the daemon unit starts dockerd through the guard' contains "$start_src" '"\$STAGE/netns-guard" /usr/bin/dockerd'
check 'netns: the daemon namespace is verified before any docker command' contains "$start_src" 'check_private_netns \|\| die'
check 'netns: the preflight runs a transient PrivateNetwork=yes unit' contains "$(declare -f netns_preflight)" 'PrivateNetwork=yes'
check 'netns: docker0 ifindex is part of the host state comparison' contains "$(declare -f host_state)" 'docker0'

# Cleanup must still run with a closed output pipe, and a failed stop must never remove a live daemon's files.
(
  set -e
  UNIT_STARTED=1 UNIT=fixture STAGE="$T/cleanup-stage" RUN=''
  unit_loaded() { return 0; }
  journalctl() { :; }
  cleanup() { touch "$T/cleanup-ran"; }
  trap on_exit EXIT
  false
) >&- 2>/dev/null || true
check 'cleanup: closed output does not skip cleanup' test -e "$T/cleanup-ran"
mkdir -p "$T/cleanup-stage"
(
  # Variables consumed by the sourced cleanup function.
  # shellcheck disable=SC2034
  UNIT_STARTED=1 NETNS_PROBE_STARTED=0 UNIT=fixture SLICE=fixture.slice STAGE="$T/cleanup-stage" RUN=''
  unit_loaded() { return 0; }
  systemctl() { if [[ $1 == show ]]; then printf '%s\n' "$STAGE/daemon.json"; else return 1; fi; }
  cleanup || true
) >/dev/null 2>&1 || true
check 'cleanup: failed daemon stop preserves its directory' test -d "$T/cleanup-stage"
