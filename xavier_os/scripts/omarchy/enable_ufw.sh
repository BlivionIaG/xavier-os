#!/usr/bin/env bash
# enable_ufw.sh - turn the host firewall (ufw) on, on the Xavier, WITHOUT locking ssh out. Runs on the WORKSTATION and drives the board over ssh.
# Purpose: Omarchy's own firewall step (/usr/share/omarchy/install/config/firewall.sh on the board: default deny incoming / allow outgoing,
#   LocalSend 53317, the allow-docker-dns rules, `ufw-docker install`, ENABLED=yes, `systemctl enable ufw`) does NOT allow ssh (a desktop
#   assumption). Applied as is it would lock this headless board out (ssh is the only management path besides the serial console on the serial host).
#   This script applies exactly Omarchy's rule set plus `ufw allow 22/tcp comment 'xavier-ssh'` (IPv4 and IPv6, NOT `ufw limit`: rate
#   limiting breaks automation that opens many ssh sessions) and proves the result before it commits to it.
# Why: user directive 2026-11-13 ("if ufw is something default on omarchy we get that but dont forget to first ensure ssh isnt blocked");
#   report 34 (design, measurements, rule set), report 30 section 10 (the kernel loads ufw's real rules), report 27 (Docker on this kernel).
# Usage: enable_ufw.sh [plan|apply|rollback|status] [--dry-run] [--host H] [--guard-seconds N] [--snapshot DIR] [--no-docker-tests]
#   plan      (default) READ-ONLY. Current state, the kernel capability test (iptables_probe.sh in a throw-away netns), reachability of port 22
#             from this machine over IPv4/IPv6 and from the second machine (XOS_PEER_SSH), and the exact steps `apply` would run. Changes nothing on the board.
#   apply     1 snapshot to /var/lib/xavier-ufw/<UTC>/ (copies of /etc/ufw, /etc/default/ufw, iptables-save, sysctls, listeners);
#             2 LOCKOUT GUARD FIRST: `systemd-run --unit=xavier-ufw-guard --on-active=N --collect /usr/bin/ufw --force disable`
#               (a transient timer that disables the firewall after N s, default 300, unless cancelled) and verify that the timer exists;
#             3 on the board, as a detached systemd unit (it finishes even when this ssh connection is cut): `ufw allow 22/tcp` FIRST, then
#               Omarchy's real firewall.sh minus its last two lines (the ENABLED=yes edit and `systemctl enable ufw`, which must not happen
#               before the verification), then `ufw --force enable`;
#             4 verify from THIS machine over brand-new ssh connections (no ControlMaster): ssh over IPv4, over IPv6 (when this machine
#               reaches the board's global address), TCP/22 banner from the second machine, a closed port still times out (DROP, not RST), the IPv6
#               default route, gateway pings and IPv6 internet ping unchanged, a DHCP renew (the lease must refresh), docker DNS + egress, a published
#               container port (reachable from the board; a client with a PUBLIC source address blocked until `ufw-docker allow`, open after it, blocked again after the delete);
#             5 ONLY if every check passed: cancel the guard (stop xavier-ufw-guard.timer), `systemctl enable ufw`, one more fresh ssh;
#             if ANY check fails: rollback immediately (and the guard stays armed until the rollback has run).
#   rollback  `ufw --force disable`, restore /etc/ufw/* and /etc/default/ufw from the pre-state snapshot (/var/lib/xavier-ufw/pre-state, or
#             --snapshot DIR), `systemctl disable ufw`, remove ufw's residue (ufw stop leaves the ufw-* chains, the DOCKER-USER rules and
#             FORWARD policy ACCEPT behind: measured, report 34), restore the FORWARD policy, stop the guard timer, check ssh.
#   status    READ-ONLY. ufw state, persistence, guard timer, snapshots, listeners, and a fresh ssh + port probes from this machine.
#   --dry-run (apply, rollback) print every step and the board-side commands; run only the read-only preflight; change nothing.
#   --no-docker-tests  skip the container egress / published-port checks (the board without Docker)
#   show-remote NAME   print one of the board-side scripts (preflight snapshot guard enable cancel rollback netstate renew docker_egress docker_pub)
# Environment (environment first, then ~/.config/xavier-os/config): XAVIER_HOST | XOS_BOARD_HOST (the board's ssh alias or user@host; no default, the script stops and
#   names the key), XOS_PEER_SSH (optional: the ssh command prefix that reaches a SECOND machine on the board's network, e.g. `ssh -T -o BatchMode=yes user@host`; it
#   opens TCP/22 to the board from there. Unset: that probe is reported 'not exercised' and nothing is contacted; `false`: it fails at once, i.e. also 'not exercised').
# Refuses to apply (exit 4) when the kernel cannot load the xtables modules ufw needs (iptables_probe.sh must exit 0: the stock 5.10 `primary`
#   kernel is the case this protects), when ufw/ufw-docker/firewall.sh are missing, when sshd does not listen on 22, or when IPV6 != yes.
# Idempotent: re-running apply on an active firewall re-asserts the same rules (ufw skips existing ones), keeps the first pre-state snapshot.
# Exit: 0 ok, 1 a verification failed (rollback ran), 2 usage, 3 board unreachable, 4 refused (preconditions).
# Board-side mutations (complete list): /etc/ufw/* (ufw's own rule files, ufw.conf ENABLED), /etc/default/ufw untouched, kernel netfilter
#   state, sysctls from /etc/ufw/sysctl.conf (rp_filter, accept_redirects, ...: ufw-init applies them), ufw.service enabled, /var/lib/xavier-ufw/,
#   the transient units xavier-ufw-guard.{timer,service} and xavier-ufw-apply.service, throw-away containers xufw-* (removed again).
set -euo pipefail
export LC_ALL=C
PROG=enable_ufw.sh
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
PROBE=$HERE/../usb/iptables_probe.sh

HOST=${XAVIER_HOST:-}   # resolved after the arguments (--host) are read: no built-in default
# shellcheck source=../../ship/lib/xos-env.sh
. "$HERE/../../ship/lib/xos-env.sh"
PEER_SSH=$(xos_cfg XOS_PEER_SSH || true)   # a command prefix, deliberately word-split at use; empty = no second machine
MODE=plan DRY=0 GUARD_SECONDS=300 SNAP='' DOCKER_TESTS=1
STATE=/var/lib/xavier-ufw
PUB_PORT=18095 CLOSED_PORT=18096 LOCALSEND_PORT=53317
SSH_OPTS=(-T -n -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none -o ServerAliveInterval=5 -o ServerAliveCountMax=3)

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
log() { printf '%s %s: %s\n' "$(date -u +%FT%TZ)" "$PROG" "$*"; }
die() { log "ERROR: $*" >&2; exit "${2:-1}"; }

# ---- board-side scripts (each runs as root on the board via `bash -c`; positional args as documented) ----------------------------
remote_preflight() { cat <<'EOF'
# read-only; prints KEY=value lines, then the listener table
kv() { printf '%s=%s\n' "$1" "$2"; }
kv kernel "$(uname -r)"
kv now_utc "$(date -u +%FT%TZ)"
kv ufw_pkg "$(pacman -Q ufw 2>/dev/null | cut -d' ' -f2)"
kv ufwdocker_pkg "$(pacman -Q ufw-docker 2>/dev/null | cut -d' ' -f2)"
[ -r /usr/share/omarchy/install/config/firewall.sh ] && kv firewall_sh present || kv firewall_sh missing
kv ipv6_setting "$(sed -n 's/^IPV6=//p' /etc/default/ufw)"
kv ufw_status "$(ufw status 2>&1 | head -1)"
kv ufw_conf_enabled "$(sed -n 's/^ENABLED=//p' /etc/ufw/ufw.conf)"
kv ufw_unit_enabled "$(systemctl is-enabled ufw 2>&1)"
kv ufw_ssh_rule "$(ufw status 2>/dev/null | grep -cE '^22(/tcp)?[[:space:]]+ALLOW' || true)"
ss -H -ltn 2>/dev/null | awk '$4 ~ /:22$/ {print $4}' >/tmp/.xufw-ssh.$$
kv sshd_v4 "$(grep -cE '^(0\.0\.0\.0|\*):22$' /tmp/.xufw-ssh.$$ || true)"
kv sshd_v6 "$(grep -cE '^(\[::\]|\*):22$' /tmp/.xufw-ssh.$$ || true)"
rm -f /tmp/.xufw-ssh.$$
IF=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
kv iface "$IF"
kv v4_addr "$(ip -4 -o addr show dev "$IF" scope global | awk '{sub("/.*","",$4); print $4; exit}')"
kv v6_global "$(ip -6 -o addr show dev "$IF" scope global -deprecated 2>/dev/null | grep -v temporary | awk '{sub("/.*","",$4); print $4; exit}')"
kv v6_default "$(ip -6 route show default dev "$IF" | head -1)"
kv docker_active "$(systemctl is-active docker 2>&1)"
kv docker_backend "$(docker info 2>/dev/null | sed -n 's/^ *Firewall Backend: //p')"
kv docker_images "$(docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null | grep -E '^busybox' | head -1)"
kv guard_timer "$(systemctl is-active xavier-ufw-guard.timer 2>&1)"
kv pre_state "$(readlink "$STATE_DIR/pre-state" 2>/dev/null)"
kv forward_policy_v4 "$(iptables-save 2>/dev/null | sed -n 's/^:FORWARD \([A-Z]*\) .*/\1/p')"
kv forward_policy_v6 "$(ip6tables-save 2>/dev/null | sed -n 's/^:FORWARD \([A-Z]*\) .*/\1/p')"
kv docker_user_rules_v4 "$(iptables-save 2>/dev/null | grep -c '^-A DOCKER-USER' || true)"
kv rp_filter_all "$(sysctl -n net.ipv4.conf.all.rp_filter)"
kv rp_filter_default "$(sysctl -n net.ipv4.conf.default.rp_filter)"
kv ip_forward "$(sysctl -n net.ipv4.ip_forward)"
echo "--- listeners (ss -tulnp)"
ss -tulnp 2>&1
EOF
}

remote_snapshot() { cat <<'EOF'
# $1 = UTC stamp. Writes /var/lib/xavier-ufw/<stamp>/ ; the first snapshot taken while ufw is inactive becomes pre-state.
set -eu
D=$STATE_DIR/$1; install -d -m 700 "$STATE_DIR" "$D"
cp -a /etc/ufw "$D/etc-ufw"; cp -a /etc/default/ufw "$D/default-ufw"
iptables-save >"$D/iptables-save.txt"; ip6tables-save >"$D/ip6tables-save.txt"
ufw status verbose >"$D/ufw-status.txt" 2>&1 || true
ss -tulnp >"$D/ss-tulnp.txt" 2>&1 || true
{ for k in net.ipv4.ip_forward net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter net.ipv4.conf.all.accept_redirects net.ipv6.conf.all.accept_redirects \
    net.ipv4.conf.all.accept_source_route net.ipv6.conf.all.accept_source_route net.ipv4.icmp_echo_ignore_broadcasts net.ipv4.conf.all.log_martians; do
    echo "$k = $(sysctl -n $k 2>&1)"; done; } >"$D/sysctl.txt"
{ echo "== ip -br addr"; ip -br addr; echo "== ip route"; ip route; echo "== ip -6 route"; ip -6 route; echo "== networkctl"; networkctl status 2>&1 | head -40; } >"$D/network.txt"
docker info 2>&1 | grep -iE 'firewall|server version|running|images' >"$D/docker-info.txt" || true
{ echo "kernel=$(uname -r)"; echo "utc=$1"; echo "ufw_status=$(ufw status 2>&1 | head -1)"; echo "ufw_unit_enabled=$(systemctl is-enabled ufw 2>&1)"
  echo "ufw_conf_enabled=$(sed -n 's/^ENABLED=//p' /etc/ufw/ufw.conf)"
  echo "forward_policy_v4=$(sed -n 's/^:FORWARD \([A-Z]*\) .*/\1/p' "$D/iptables-save.txt")"
  echo "forward_policy_v6=$(sed -n 's/^:FORWARD \([A-Z]*\) .*/\1/p' "$D/ip6tables-save.txt")"
  echo "docker_user_rules_v4=$(grep -c '^-A DOCKER-USER' "$D/iptables-save.txt" || true)"
  echo "docker_user_rules_v6=$(grep -c '^-A DOCKER-USER' "$D/ip6tables-save.txt" || true)"; } >"$D/meta.env"
if [ "$(ufw status 2>&1 | head -1)" = "Status: inactive" ] && [ ! -e "$STATE_DIR/pre-state" ]; then ln -sfn "$D" "$STATE_DIR/pre-state"; echo "pre-state -> $D"; fi
ln -sfn "$D" "$STATE_DIR/latest"
echo "snapshot $D ($(du -sk "$D" | cut -f1) KiB)"
EOF
}

remote_guard() { cat <<'EOF'
# $1 = seconds, $2/$3 = the FORWARD policy (v4/v6) before ufw: ufw's stop sets every built-in policy to ACCEPT, so the guard restores a DROP afterwards
set -u
systemctl stop xavier-ufw-guard.timer xavier-ufw-guard.service >/dev/null 2>&1 || true
systemctl reset-failed xavier-ufw-guard.timer xavier-ufw-guard.service >/dev/null 2>&1 || true
props=()
if [ "$2" = DROP ]; then props+=(-p 'ExecStartPost=/usr/bin/iptables -P FORWARD DROP'); fi
if [ "$3" = DROP ]; then props+=(-p 'ExecStartPost=/usr/bin/ip6tables -P FORWARD DROP'); fi
systemd-run --unit=xavier-ufw-guard --on-active="$1" --collect -p Type=oneshot "${props[@]}" /usr/bin/ufw --force disable || exit 1
[ "$(systemctl is-active xavier-ufw-guard.timer)" = active ] || { echo "guard timer is not active"; exit 1; }
systemctl list-timers --all --no-pager xavier-ufw-guard.timer | grep -q xavier-ufw-guard || { echo "guard timer not listed"; exit 1; }
systemctl list-timers --all --no-pager xavier-ufw-guard.timer
EOF
}

remote_enable_launch() { cat <<'EOF'
# $1 = snapshot dir, $2 = the enable script text, $3 = ufw was active before (yes|no). Starts it as a detached transient unit and returns at once.
set -eu
D=$1
printf '%s\n' "$2" >"$D/enable.sh"; chmod 700 "$D/enable.sh"; rm -f "$D/apply.done"; : >"$D/apply.log"
systemctl reset-failed xavier-ufw-apply.service >/dev/null 2>&1 || true
systemd-run --unit=xavier-ufw-apply --collect --no-block /bin/bash "$D/enable.sh" "$D" "$3"
EOF
}

remote_enable() { cat <<'EOF'
# the detached apply unit: $1 = snapshot dir, $2 = ufw active before. Writes $1/apply.log and $1/apply.done (the exit code).
D=$1; WAS=$2
exec >>"$D/apply.log" 2>&1
main() {
  set -eu
  echo "== $(date -u +%FT%TZ) apply start (ufw active before: $WAS)"
  FW=/usr/share/omarchy/install/config/firewall.sh
  # 1. ssh FIRST (IPv4 + IPv6 with IPV6=yes). No `limit`: a rate limit would break tooling that opens many ssh sessions.
  ufw allow 22/tcp comment 'xavier-ssh'
  # 2. Omarchy's own firewall.sh, minus the two lines that persist/enable it before the verification (they come after, from the driver).
  tmp=$(mktemp)
  grep -vxF -e "sed -i 's/^ENABLED=.*/ENABLED=yes/' /etc/ufw/ufw.conf" -e 'systemctl enable ufw' "$FW" >"$tmp" || true
  removed=$(( $(wc -l <"$FW") - $(wc -l <"$tmp") ))
  if [ "$removed" != 2 ]; then echo "firewall.sh changed upstream: expected to drop 2 lines, dropped $removed: refusing (review it, update enable_ufw.sh)"; exit 3; fi
  bash "$tmp"; rm -f "$tmp"
  # 3. on. `ufw enable` writes ENABLED=yes into ufw.conf, so a ufw that is on is also what the next boot would start if the unit is enabled.
  ufw --force enable
  if [ "$WAS" = yes ]; then ufw --force reload; fi
  echo "== $(date -u +%FT%TZ) enabled"
  ufw status verbose
  iptables -S | sed -n 's/^-P /policy v4 /p'; ip6tables -S | sed -n 's/^-P /policy v6 /p'
  for k in net.ipv4.ip_forward net.ipv4.conf.all.rp_filter net.ipv4.conf.default.rp_filter net.ipv4.conf.all.accept_redirects net.ipv6.conf.all.accept_redirects; do echo "sysctl $k = $(sysctl -n $k)"; done
}
( main ); rc=$?
echo "== $(date -u +%FT%TZ) apply rc=$rc"
echo "$rc" >"$D/apply.done"
EOF
}

remote_cancel() { cat <<'EOF'
# after a fully successful verification: cancel the guard, persist ufw across reboots, print the ordering facts
set -u
systemctl stop xavier-ufw-guard.timer; systemctl stop xavier-ufw-guard.service >/dev/null 2>&1 || true
if systemctl list-timers --all --no-pager | grep -q xavier-ufw-guard; then echo "guard timer still listed"; exit 1; fi
[ "$(ufw status | head -1)" = "Status: active" ] || { echo "ufw is not active"; exit 1; }
systemctl enable ufw 2>&1
[ "$(systemctl is-enabled ufw)" = enabled ] || { echo "ufw.service not enabled"; exit 1; }
[ "$(sed -n 's/^ENABLED=//p' /etc/ufw/ufw.conf)" = yes ] || { echo "ufw.conf ENABLED is not yes"; exit 1; }
echo "ufw.conf ENABLED=yes; ufw.service: $(systemctl is-enabled ufw)"
# the stock 5.10 kernel (menu 0, `primary`) may not load ufw's xtables rules: skip the unit there (no failed unit, no half-loaded rules). Same file the
# installer's firewall step writes (identical content, so install_omarchy_desktop.sh keeps it).
install -d /etc/systemd/system/ufw.service.d
cat >/etc/systemd/system/ufw.service.d/10-xavier-kernel.conf <<'DROPIN'
# managed by install_omarchy_desktop.sh (report 34). ufw loads its rules from the xtables modules of the mainline xavier kernels; on the stock 5.10 kernel the unit is skipped
# (no failed unit, no half-loaded rule set) instead of failing at boot.
[Unit]
ConditionKernelVersion=*xavier*
DROPIN
systemctl daemon-reload
echo "drop-in /etc/systemd/system/ufw.service.d/10-xavier-kernel.conf: ConditionKernelVersion=*xavier* (kernel now $(uname -r))"
systemctl show ufw -p Type -p DefaultDependencies -p Before -p After -p WantedBy -p RequiredBy -p ConditionResult 2>&1
echo "reverse dependencies:"; systemctl list-dependencies --reverse ufw --no-pager 2>&1 | head -8
systemd-analyze verify ufw.service 2>&1 | head -5 || true
EOF
}

remote_rollback() { cat <<'EOF'
# $1 = snapshot dir (pre-state). Disable ufw, restore its files, remove its residue, restore the FORWARD policy, stop the guard.
set -u
SNAP=$(readlink -f "$1") || exit 1
[ -d "$SNAP/etc-ufw" ] || { echo "no snapshot at $1"; exit 1; }
meta() { sed -n "s/^$1=//p" "$SNAP/meta.env" | head -1; }   # parsed, not sourced: values hold spaces
ufw_status=$(meta ufw_status); ufw_unit_enabled=$(meta ufw_unit_enabled); forward_policy_v4=$(meta forward_policy_v4); forward_policy_v6=$(meta forward_policy_v6)
docker_user_rules_v4=$(meta docker_user_rules_v4); docker_user_rules_v6=$(meta docker_user_rules_v6)
echo "rollback to $SNAP (ufw was: $ufw_status, unit $ufw_unit_enabled, forward policy v4 $forward_policy_v4 / v6 $forward_policy_v6)"
ufw --force disable
cp -a "$SNAP/etc-ufw/." /etc/ufw/
cp -a "$SNAP/default-ufw" /etc/default/ufw
if [ "$ufw_unit_enabled" != enabled ]; then systemctl disable ufw 2>&1 || true; fi
if [ -f /etc/systemd/system/ufw.service.d/10-xavier-kernel.conf ] && grep -q 'managed by install_omarchy_desktop.sh' /etc/systemd/system/ufw.service.d/10-xavier-kernel.conf; then
  rm -f /etc/systemd/system/ufw.service.d/10-xavier-kernel.conf; rmdir /etc/systemd/system/ufw.service.d 2>/dev/null || true; systemctl daemon-reload
fi
clean_family() { # $1 iptables|ip6tables  $2 snapshot DOCKER-USER rule count  $3 FORWARD policy
  ipt=$1
  # jumps into ufw chains from the built-ins and from DOCKER-USER, so that the chains can be deleted
  for ch in INPUT FORWARD OUTPUT DOCKER-USER; do
    $ipt -S "$ch" 2>/dev/null | grep -E -- '-j ufw6?-' | while IFS= read -r rule; do
      read -r -a parts <<<"${rule/#-A/-D}"; $ipt "${parts[@]}" 2>/dev/null || true
    done
  done
  # ufw-docker's own DOCKER-USER block: gone with ufw; Docker itself leaves DOCKER-USER empty
  if [ "$2" = 0 ] && $ipt -S DOCKER-USER >/dev/null 2>&1; then $ipt -F DOCKER-USER; fi
  chains=$($ipt -S 2>/dev/null | awk '$1=="-N" && $2 ~ /^ufw6?-/ {print $2}')
  for c in $chains; do $ipt -F "$c" 2>/dev/null || true; done
  for c in $chains; do $ipt -X "$c" 2>/dev/null || true; done
  $ipt -P INPUT ACCEPT; $ipt -P OUTPUT ACCEPT
  if [ -n "$3" ]; then $ipt -P FORWARD "$3"; fi
}
clean_family iptables "$docker_user_rules_v4" "$forward_policy_v4"
clean_family ip6tables "$docker_user_rules_v6" "$forward_policy_v6"
systemctl stop xavier-ufw-guard.timer xavier-ufw-guard.service >/dev/null 2>&1 || true
systemctl reset-failed xavier-ufw-guard.timer xavier-ufw-guard.service xavier-ufw-apply.service >/dev/null 2>&1 || true
echo "ufw: $(ufw status | head -1); ufw.conf ENABLED=$(sed -n 's/^ENABLED=//p' /etc/ufw/ufw.conf); unit $(systemctl is-enabled ufw 2>&1)"
echo "leftover ufw rules/chains: v4 $(iptables-save | grep -c ufw) v6 $(ip6tables-save | grep -c ufw)"
echo "policies: $(iptables -S | sed -n 's/^-P //p' | tr '\n' ';') v6 $(ip6tables -S | sed -n 's/^-P //p' | tr '\n' ';')"
norm() { grep -vE '^#|^:|^COMMIT' "$1" | sort; }
iptables-save >/tmp/.xufw-now4.$$; ip6tables-save >/tmp/.xufw-now6.$$
echo "rule diff vs snapshot (v4, '<' only in snapshot, '>' new): $(diff <(norm "$SNAP/iptables-save.txt") <(norm /tmp/.xufw-now4.$$) | grep -c '^[<>]')"
echo "rule diff vs snapshot (v6): $(diff <(norm "$SNAP/ip6tables-save.txt") <(norm /tmp/.xufw-now6.$$) | grep -c '^[<>]')"
rm -f /tmp/.xufw-now4.$$ /tmp/.xufw-now6.$$
EOF
}

remote_netstate() { cat <<'EOF'
# $1 = iface. Prints the v4/v6 facts that must survive the firewall: lease time, default routes, gateway pings.
IF=$1
valid() { ip -4 -o addr show dev "$IF" scope global | grep -o 'valid_lft [0-9]*' | head -1 | cut -d' ' -f2; }
echo "v4_valid_lft=$(valid)"
echo "v4_default=$(ip -4 route show default | head -1)"
echo "v6_default=$(ip -6 route show default dev "$IF" | head -1)"
GW6=$(ip -6 route show default dev "$IF" | awk '{print $3; exit}')
GW4=$(ip -4 route show default dev "$IF" | awk '{print $3; exit}')
if [ -n "$GW6" ]; then if ping -6 -c 2 -W 2 "$GW6%$IF" >/dev/null 2>&1; then echo "v6_gw_ping=ok"; else echo "v6_gw_ping=noreply"; fi; else echo "v6_gw_ping=none"; fi
if [ -n "$GW4" ]; then if ping -4 -c 2 -W 2 "$GW4" >/dev/null 2>&1; then echo "v4_gw_ping=ok"; else echo "v4_gw_ping=noreply"; fi; fi
if ping -6 -c 1 -W 3 2606:4700:4700::1111 >/dev/null 2>&1; then echo "v6_internet_ping=ok"; else echo "v6_internet_ping=FAIL"; fi
echo "v6_ra_expires=$(ip -6 route show default dev "$IF" | grep -o 'expires [0-9]*' | head -1)"
EOF
}

remote_renew() { cat <<'EOF'
# $1 = iface. DHCPv4 renew through systemd-networkd; the lease (valid_lft) must refresh: the server's unicast reply (udp 67 -> 68) passes the firewall.
IF=$1
valid() { ip -4 -o addr show dev "$IF" scope global | grep -o 'valid_lft [0-9]*' | head -1 | cut -d' ' -f2; }
before=$(valid); addr=$(ip -4 -o addr show dev "$IF" scope global | awk '{print $4; exit}')
networkctl renew "$IF" >/dev/null 2>&1 || { echo "renew_rc=FAIL networkctl renew failed"; exit 1; }
for i in $(seq 1 20); do
  sleep 1; after=$(valid)
  if [ -n "$after" ] && [ "$after" -gt "$before" ]; then
    [ "$(ip -4 -o addr show dev "$IF" scope global | awk '{print $4; exit}')" = "$addr" ] || { echo "renew_rc=FAIL address changed"; exit 1; }
    echo "renew_rc=ok valid_lft $before -> $after after ${i}s, address $addr unchanged"; exit 0
  fi
done
echo "renew_rc=FAIL valid_lft $before -> ${after:-?} after 20 s (no refreshed lease)"; exit 1
EOF
}

remote_docker_egress() { cat <<'EOF'
# $1 = image. Container DNS (host resolver upstream through NAT) + HTTP egress through MASQUERADE with ufw + the DOCKER-USER block active.
out=$(docker run --rm --name xufw-egress --label xavier-ufw-check=1 "$1" sh -c 'nslookup archlinuxarm.org >/dev/null 2>&1 && echo dns-ok; wget -q -T 8 -O /dev/null http://connectivitycheck.gstatic.com/generate_204 && echo egress-ok' 2>&1)
echo "$out"
echo "$out" | grep -q dns-ok && echo "$out" | grep -q egress-ok
EOF
}

remote_docker_pub() { cat <<'EOF'
# $1 = start|sim|allow|deny|cleanup  $2 = image  $3 = host port.  A busybox httpd container with a published port. `sim` = a client with a PUBLIC source
# address (198.51.100.2, TEST-NET-2, in a throw-away netns behind a veth): ufw-docker's DOCKER-USER block trusts RFC1918 sources, so the LAN workstation is no proof.
N=xufw-pub
case "$1" in
  start)
    docker rm -f $N >/dev/null 2>&1 || true
    docker run -d --name $N --label xavier-ufw-check=1 -p "$3:80" "$2" sh -c 'mkdir -p /www && echo xavier-ufw-ok >/www/index.html && exec httpd -f -p 80 -h /www' >/dev/null || exit 1
    IP=$(ip -4 -o addr show scope global | awk '{sub("/.*","",$4); print $4; exit}')
    ok_lo=no; ok_lan=no
    for i in 1 2 3 4 5 6 7 8; do
      curl -fsS --max-time 2 "http://127.0.0.1:$3/" 2>/dev/null | grep -q xavier-ufw-ok && ok_lo=yes && break; sleep 1
    done
    curl -fsS --max-time 4 "http://$IP:$3/" 2>/dev/null | grep -q xavier-ufw-ok && ok_lan=yes
    echo "board_localhost=$ok_lo board_own_lan_address=$ok_lan lan_ip=$IP"
    [ "$ok_lo" = yes ] ;;
  sim)
    ip netns del xufwcli >/dev/null 2>&1 || true; ip link del xufwh >/dev/null 2>&1 || true
    ip netns add xufwcli && ip link add xufwh type veth peer name xufwc && ip link set xufwc netns xufwcli || { echo "sim=error (netns/veth setup failed)"; exit 2; }
    ip addr add 198.51.100.1/24 dev xufwh && ip link set xufwh up
    ip netns exec xufwcli sh -c 'ip link set lo up; ip addr add 198.51.100.2/24 dev xufwc; ip link set xufwc up; ip route add default via 198.51.100.1'
    if ip netns exec xufwcli curl -fsS --max-time 4 "http://198.51.100.1:$3/" 2>/dev/null | grep -q xavier-ufw-ok; then echo sim=reachable; else echo sim=blocked; fi
    ip netns del xufwcli >/dev/null 2>&1 || true; ip link del xufwh >/dev/null 2>&1 || true ;;
  allow) ufw-docker allow $N 80/tcp 2>&1 | tail -3 ;;
  deny) ufw-docker delete allow $N 80/tcp 2>&1 | tail -3 ;;
  cleanup)
    ip netns del xufwcli >/dev/null 2>&1 || true; ip link del xufwh >/dev/null 2>&1 || true
    ufw-docker delete allow $N 80/tcp >/dev/null 2>&1 || true
    docker rm -f $N >/dev/null 2>&1 || true
    ufw status numbered 2>/dev/null | grep -c "$N" || true ;;
esac
EOF
}

remote_preview() { cat <<'EOF'
# $1 = guard seconds. Read-only preview of what apply runs (ufw --dry-run changes nothing).
echo "--- ufw --dry-run allow 22/tcp comment xavier-ssh (the tuple lines are what lands in user.rules/user6.rules)"; ufw --dry-run allow 22/tcp comment xavier-ssh 2>&1 | grep -E '^### tuple|^Skipping|^Rules updated|^ERROR' | head -6
echo "--- Omarchy firewall.sh as it would run (its last 2 lines dropped):"
grep -vxF -e "sed -i 's/^ENABLED=.*/ENABLED=yes/' /etc/ufw/ufw.conf" -e 'systemctl enable ufw' /usr/share/omarchy/install/config/firewall.sh | grep -E '^ufw |^install_ufw_docker_rules$'
echo "--- guard: systemd-run --unit=xavier-ufw-guard --on-active=$1 --collect /usr/bin/ufw --force disable"
echo "--- ufw.service unit (ordering/failure facts):"; systemctl cat ufw.service | grep -E '^(Description|DefaultDependencies|After|Before|WantedBy|Type|ExecStart)'
EOF
}

REMOTE_NAMES=(preflight snapshot guard enable_launch enable cancel rollback netstate renew docker_egress docker_pub preview)

# ---- plumbing -----------------------------------------------------------------------------------------------------------------
rsh() { ssh "${SSH_OPTS[@]}" "$HOST" "$@"; }
# rexec NAME [args...]: run board script NAME as root. The script travels base64 in the command line (stdin stays free for the commands in it).
rexec() {
  local name=$1 b64 args=''
  shift
  b64=$("remote_$name" | base64 | tr -d '\n')
  if (($#)); then args=$(printf ' %q' "$@"); fi
  rsh "sudo -n bash -c \"export STATE_DIR=$STATE; \$(printf %s $b64 | base64 -d)\" xufw-$name$args"
}
rexec_text() { # BODY-TEXT name [args...]  (a script that is not one of the remote_* functions: the iptables probe)
  local body=$1 name=$2 b64 args=''
  shift 2
  b64=$(printf '%s\n' "$body" | base64 | tr -d '\n')
  if (($#)); then args=$(printf ' %q' "$@"); fi
  rsh "sudo -n bash -c \"export STATE_DIR=$STATE; \$(printf %s $b64 | base64 -d)\" $name$args"
}
val() { sed -n "s/^$1=//p" <<<"$2" | head -1; } # val KEY TEXT
fresh_ssh() { ssh "${SSH_OPTS[@]}" "$@" 'echo ssh-ok' 2>&1; }

PASSED=0 FAILED=0 SKIPPED=0
pass() { PASSED=$((PASSED + 1)); log "PASS  $1"; }
fail() { FAILED=$((FAILED + 1)); log "FAIL  $1"; }
skip() { SKIPPED=$((SKIPPED + 1)); log "SKIP  $1 (not exercised)"; }
check() { local name=$1 rc=0; shift; "$@" >/tmp/.xufw-check.$$ 2>&1 || rc=$?; if ((rc == 0)); then pass "$name: $(tr '\n' ' ' </tmp/.xufw-check.$$ | cut -c1-200)"; else fail "$name (rc $rc): $(tr '\n' ' ' </tmp/.xufw-check.$$ | cut -c1-300)"; fi; rm -f /tmp/.xufw-check.$$; return "$rc"; }

# ---- reachability from the workstation / the second machine --------------------------------------------------------------------
HOST_IP=''
host_ip() { [[ -n $HOST_IP ]] || HOST_IP=$(ssh -G "$HOST" 2>/dev/null | awk '$1=="hostname"{print $2; exit}'); printf '%s' "$HOST_IP"; }
ssh_v4() { fresh_ssh -4 "$HOST" | grep -q '^ssh-ok$'; }
ssh_v6() { fresh_ssh -6 -o "HostName=$V6" -o "HostKeyAlias=$(host_ip)" "$HOST" | grep -q '^ssh-ok$'; }
tcp_probe() { # tcp_probe ADDR PORT -> prints open|refused|timeout (from this machine)
  local out rc=0
  out=$(nc -vz -w 3 "$@" 2>&1) || rc=$?
  if ((rc == 0)); then echo open; elif grep -qi 'refused' <<<"$out"; then echo refused; else echo timeout; fi
}
peer_banner() { [[ -n $PEER_SSH ]] || return 1; $PEER_SSH "timeout 8 bash -c 'exec 3<>/dev/tcp/$(host_ip)/22; read -r -t 5 l <&3; echo banner=\$l'" 2>&1 | grep -o 'banner=SSH-2.0[^ ]*'; }

# ---- preflight ---------------------------------------------------------------------------------------------------------------
PF=''
V6='' IFACE='' V6_BEFORE=0 PEER_BEFORE=0 BB_IMAGE=''
preflight() {
  log "board $HOST: reading state (read-only)"
  PF=$(rexec preflight) || die "cannot reach $HOST over ssh (or sudo -n failed)" 3
  sed -n '/^--- listeners/,$p' <<<"$PF" >/tmp/.xufw-listeners.$$ || true
  sed -n '/^--- listeners/q;p' <<<"$PF"
  IFACE=$(val iface "$PF"); V6=$(val v6_global "$PF"); BB_IMAGE=$(val docker_images "$PF")
  log "listeners on the board (the firewall decision per port: 22 allow (xavier-ssh); 53317 allow (LocalSend, Omarchy; nothing listens); 127.0.0.x:53/33917 loopback: unaffected)"
  sed 1d /tmp/.xufw-listeners.$$ | sed 's/^/    /'; rm -f /tmp/.xufw-listeners.$$
  log "kernel capability test (iptables_probe.sh in a throw-away netns on the board)"
  local probe_out probe_rc=0
  probe_out=$(rexec_text "$(cat "$PROBE")" iptables_probe.sh --quiet 2>&1) || probe_rc=$?
  printf '%s\n' "$probe_out" | sed 's/^/    /'
  PROBE_RC=$probe_rc
  if [[ -n $V6 ]] && [[ $(tcp_probe -6 "$V6" 22) == open ]] && ssh_v6; then V6_BEFORE=1; fi
  if [[ -n $(peer_banner || true) ]]; then PEER_BEFORE=1; fi
  log "reachability BEFORE: ssh/IPv4 $(ssh_v4 && echo ok || echo FAIL); ssh/IPv6 ${V6:+$V6 }$([[ $V6_BEFORE == 1 ]] && echo ok || echo 'not reachable from this machine (not exercised)'); second machine->$(host_ip):22 $([[ $PEER_BEFORE == 1 ]] && echo 'banner ok' || echo 'no banner (not exercised)')"
}

refuse_unless_safe() {
  local k=''
  [[ $PROBE_RC == 0 ]] || k+="the kernel cannot load the xtables modules ufw needs (iptables_probe.sh rc $PROBE_RC); "
  [[ $(val ufw_pkg "$PF") != '' ]] || k+="ufw is not installed; "
  [[ $(val ufwdocker_pkg "$PF") != '' ]] || k+="ufw-docker is not installed; "
  [[ $(val firewall_sh "$PF") == present ]] || k+="/usr/share/omarchy/install/config/firewall.sh is missing; "
  [[ $(val sshd_v4 "$PF") != 0 ]] || k+="sshd does not listen on 0.0.0.0:22 (nothing to protect, or a different port: read the report first); "
  [[ $(val ipv6_setting "$PF") == yes ]] || k+="/etc/default/ufw IPV6 is not yes (global IPv6 addresses would stay unfiltered); "
  [[ $(val docker_active "$PF") == active || $DOCKER_TESTS == 0 ]] || k+="docker is not active (use --no-docker-tests if it is not wanted); "
  [[ -z $k ]] || die "refusing: $k" 4
}

describe_steps() {
  cat <<EOF
  1. snapshot  : $STATE/<UTC>/ = /etc/ufw, /etc/default/ufw, iptables-save, ip6tables-save, sysctls, listeners (pre-state link kept from the first run)
  2. guard     : systemd-run --unit=xavier-ufw-guard --on-active=$GUARD_SECONDS --collect /usr/bin/ufw --force disable  (+ FORWARD policy DROP restored after it); timer verified with systemctl list-timers
  3. enable    : (detached unit xavier-ufw-apply) ufw allow 22/tcp comment 'xavier-ssh'  ->  Omarchy firewall.sh without its last 2 lines  ->  ufw --force enable
                 Omarchy's rules: default deny incoming / allow outgoing; allow 53317/udp,tcp (LocalSend); allow in udp from 172.16.0.0/12 and 192.168.0.0/16 to 172.17.0.1:53 (allow-docker-dns);
                 ufw-docker install (DOCKER-USER block in /etc/ufw/after.rules and after6.rules: published container ports are blocked for non-private source addresses until \`ufw-docker allow NAME PORT\`; RFC1918 LAN clients stay trusted)
  4. verify    : fresh ssh IPv4$([[ $V6_BEFORE == 1 ]] && echo ", fresh ssh IPv6 $V6"), second-machine TCP/22 banner$([[ $PEER_BEFORE == 1 ]] || echo ' (not reachable now: skipped)'), closed port $CLOSED_PORT must time out, allowed 53317 must answer RST,
                 v6 default route + gateway pings + v6 internet ping unchanged, DHCP renew refreshes the lease, $([[ $DOCKER_TESTS == 1 ]] && echo "docker DNS+egress, published port $PUB_PORT (localhost ok; public-source client blocked, open after ufw-docker allow, blocked after delete)" || echo 'docker tests skipped')
  5. commit    : only when all of 4 passed: systemctl stop xavier-ufw-guard.timer; systemctl enable ufw; one more fresh ssh.  Any failure: rollback (guard stays armed until it ran).
EOF
}

# ---- modes -----------------------------------------------------------------------------------------------------------------------
do_plan() {
  preflight
  echo
  log "state: kernel $(val kernel "$PF"), ufw $(val ufw_pkg "$PF") + ufw-docker $(val ufwdocker_pkg "$PF"), $(val ufw_status "$PF"), ufw.conf ENABLED=$(val ufw_conf_enabled "$PF"), ufw.service $(val ufw_unit_enabled "$PF"), IPV6=$(val ipv6_setting "$PF"), docker $(val docker_active "$PF") (firewall backend $(val docker_backend "$PF")), image for tests: ${BB_IMAGE:-none (apply would pull busybox:1.37)}"
  log "sysctls ufw-init will apply from /etc/ufw/sysctl.conf: rp_filter all/default now $(val rp_filter_all "$PF")/$(val rp_filter_default "$PF") (ufw sets 1/1), accept_redirects 0, source_route 0; ip_forward $(val ip_forward "$PF") is not in ufw's list (Docker keeps it)"
  log "FORWARD policy now v4 $(val forward_policy_v4 "$PF") / v6 $(val forward_policy_v6 "$PF"), DOCKER-USER rules now $(val docker_user_rules_v4 "$PF"), guard timer: $(val guard_timer "$PF"), pre-state: ${PF:+$(val pre_state "$PF")}"
  local k=''
  [[ $PROBE_RC == 0 ]] || k+="kernel cannot load the xtables modules (rc $PROBE_RC); "
  [[ $(val sshd_v4 "$PF") != 0 ]] || k+="sshd not on 0.0.0.0:22; "
  [[ $(val ipv6_setting "$PF") == yes ]] || k+="IPV6 != yes; "
  [[ $(val firewall_sh "$PF") == present ]] || k+="firewall.sh missing; "
  if [[ -n $k ]]; then log "apply would REFUSE: $k"; else log "apply preconditions: all met"; fi
  echo; log "apply would run:"; describe_steps
}

do_status() {
  local st
  st=$(rexec preflight) || die "cannot reach $HOST over ssh" 3
  PF=$st
  sed -n '/^--- listeners/q;p' <<<"$st" | grep -E '^(kernel|ufw_|sshd_|guard_timer|pre_state|forward_policy|docker_)'
  rexec_text 'ufw status verbose 2>&1; echo; ls -1 "$STATE_DIR" 2>&1; echo; systemctl list-timers --all --no-pager | grep -E "xavier-ufw|NEXT" || echo "no guard timer"' status 2>&1 || true
  log "from this machine: ssh/IPv4 $(ssh_v4 && echo ok || echo FAIL); TCP/22 $(tcp_probe "$(host_ip)" 22); closed port $CLOSED_PORT $(tcp_probe "$(host_ip)" "$CLOSED_PORT") (timeout = DROP by ufw, refused = no firewall)"
}

SNAPDIR='' WINDOW_START='' WAS_ACTIVE=no
rollback_now() { # rollback_now [SNAPSHOT]: when ssh is down (rc 255) wait for the guard and retry; when the rollback script itself fails, stop and say so
  local snap=${1:-$STATE/pre-state} i rc
  log "ROLLBACK: $snap"
  for i in 1 2 3; do
    rc=0; rexec rollback "$snap" || rc=$?
    ((rc == 0)) && break
    ((rc != 255)) && die "the rollback script failed on the board (rc $rc): the guard timer (if still armed) disables ufw at its deadline; fix and run '$PROG rollback'" 3
    if ((i == 3)); then
      log "the board does not answer ssh: the guard timer disables ufw by itself ${GUARD_SECONDS}s after it was armed; waiting for it, then retrying the rollback"
      sleep "$((GUARD_SECONDS + 20))"; rexec rollback "$snap" || die "rollback did not run: reach the board (serial console on the serial host) and run $PROG rollback" 3
    fi
    sleep 4
  done
  if ssh_v4; then log "ssh over IPv4 works after the rollback"; else log "WARNING: ssh over IPv4 does not answer after the rollback"; fi
}

do_rollback() {
  [[ -n $SNAP ]] || SNAP=$STATE/pre-state
  if ((DRY)); then
    log "DRY-RUN rollback: would run on the board: ufw --force disable; restore /etc/ufw/* and /etc/default/ufw from $SNAP; systemctl disable ufw (if it was disabled);"
    log "  remove ufw chains/jumps/DOCKER-USER block, restore FORWARD policy from the snapshot's iptables-save; stop xavier-ufw-guard.timer; then a fresh ssh check"
    rexec_text "ls -l $SNAP/ 2>&1 | head -20; cat $SNAP/meta.env 2>&1" snapshot-listing 2>&1 || true
    return 0
  fi
  rollback_now "$SNAP"
}

verify_all() { # the checks of step 4; the number of failures lands in $FAILED
  local ws_ip n pub_state ns_before=$1 ns_after
  ws_ip=$(host_ip)
  check "fresh ssh IPv4 (new connection, ControlMaster=no)" ssh_v4 || true
  if [[ $V6_BEFORE == 1 ]]; then check "fresh ssh IPv6 $V6" ssh_v6 || true; else skip "ssh over IPv6 (board global address ${V6:-none} is not reachable from this machine)"; fi
  if [[ $PEER_BEFORE == 1 ]]; then check "second source: second-machine TCP/22 banner" peer_banner || true; else skip "second machine -> board TCP/22"; fi
  n=$(tcp_probe "$ws_ip" "$CLOSED_PORT"); [[ $n == timeout ]] && pass "unused port $CLOSED_PORT times out (silent DROP = default deny incoming is in force)" || fail "unused port $CLOSED_PORT answered '$n' (expected timeout)"
  n=$(tcp_probe "$ws_ip" "$LOCALSEND_PORT"); [[ $n == refused ]] && pass "LocalSend port $LOCALSEND_PORT passes the firewall (nothing listens: RST)" || fail "port $LOCALSEND_PORT is '$n' (expected refused = allowed by the firewall, no listener)"
  ping -c 2 -t 4 "$ws_ip" >/dev/null 2>&1 && pass "ICMP echo from this machine still answered (ufw's before.rules allows it)" || fail "ICMP echo from this machine unanswered"
  ns_after=$(rexec netstate "$IFACE" 2>&1) || true
  log "network state after:"; sed 's/^/    /' <<<"$ns_after"
  [[ $(val v6_gw_ping "$ns_after") == "$(val v6_gw_ping "$ns_before")" ]] && pass "IPv6 gateway ping: $(val v6_gw_ping "$ns_after") (before: $(val v6_gw_ping "$ns_before"))" || fail "IPv6 gateway ping changed: before $(val v6_gw_ping "$ns_before"), after $(val v6_gw_ping "$ns_after")"
  [[ -n $(val v6_default "$ns_after") || -z $(val v6_default "$ns_before") ]] && pass "IPv6 default route present" || fail "IPv6 default route lost"
  [[ $(val v6_internet_ping "$ns_after") == "$(val v6_internet_ping "$ns_before")" ]] && pass "IPv6 internet ping (2606:4700:4700::1111): $(val v6_internet_ping "$ns_after") (before: $(val v6_internet_ping "$ns_before"))" || fail "IPv6 internet ping changed: before $(val v6_internet_ping "$ns_before"), after $(val v6_internet_ping "$ns_after")"
  [[ $(val v4_gw_ping "$ns_after") == ok ]] && pass "IPv4 gateway ping ok" || fail "IPv4 gateway ping $(val v4_gw_ping "$ns_after")"
  check "DHCPv4 renew (networkctl renew $IFACE)" rexec renew "$IFACE" || true
  if ((DOCKER_TESTS)); then
    local img=${BB_IMAGE:-busybox:1.37}
    check "docker DNS + egress (container -> host resolver upstream, NAT MASQUERADE)" rexec docker_egress "$img" || true
    pub_state=$(rexec docker_pub start "$img" "$PUB_PORT" 2>&1) || true
    log "  published port: $pub_state"
    if grep -q 'board_localhost=yes' <<<"$pub_state"; then
      local sim
      pass "published container port reachable from the board (localhost)"
      if curl -fsS --max-time 5 "http://$ws_ip:$PUB_PORT/" 2>/dev/null | grep -q xavier-ufw-ok; then
        log "  INFO a private (RFC1918) LAN client (this machine, $ws_ip's neighbour) REACHES the published port: ufw-docker's default DOCKER-USER block trusts 10/8, 172.16/12 and 192.168/16 sources"
      else
        log "  INFO a private (RFC1918) LAN client does NOT reach the published port"
      fi
      sim=$(rexec docker_pub sim "$img" "$PUB_PORT" 2>&1 | tail -1)
      [[ $sim == sim=blocked ]] && pass "client with a PUBLIC source address is BLOCKED from the published port by default (ufw-docker DOCKER-USER block)" || fail "public-source client: $sim (expected sim=blocked)"
      rexec docker_pub allow "$img" "$PUB_PORT" 2>&1 | sed 's/^/    /' || true
      sleep 1
      sim=$(rexec docker_pub sim "$img" "$PUB_PORT" 2>&1 | tail -1)
      [[ $sim == sim=reachable ]] && pass "after 'ufw-docker allow xufw-pub 80': the public-source client reaches the port" || fail "after 'ufw-docker allow': $sim (expected sim=reachable)"
      rexec docker_pub deny "$img" "$PUB_PORT" 2>&1 | sed 's/^/    /' || true
      sleep 1
      sim=$(rexec docker_pub sim "$img" "$PUB_PORT" 2>&1 | tail -1)
      [[ $sim == sim=blocked ]] && pass "after 'ufw-docker delete allow': blocked again" || fail "after 'ufw-docker delete allow': $sim (expected sim=blocked)"
    else
      fail "published container port is not reachable even from the board itself"
    fi
    rexec docker_pub cleanup "$img" "$PUB_PORT" 2>&1 | sed 's/^/    leftover xufw-pub ufw rules: /' || true
  else
    skip "docker egress / published port (--no-docker-tests)"
  fi
}

on_signal() {
  log "INTERRUPTED: the board keeps whatever state it reached; the guard timer (if armed) disables ufw at its deadline. Run '$PROG rollback' to clean up, or '$PROG status'."
  exit 130
}

do_apply() {
  preflight
  refuse_unless_safe
  echo; describe_steps; echo
  if ((DRY)); then
    log "DRY-RUN: read-only preview of what ufw would add (ufw --dry-run):"
    rexec preview "$GUARD_SECONDS" 2>&1 | sed 's/^/    /'
    log "DRY-RUN: nothing was changed"
    return 0
  fi
  trap on_signal INT TERM
  WINDOW_START=$(date -u +%FT%TZ)
  [[ $(val ufw_status "$PF") == 'Status: active' ]] && WAS_ACTIVE=yes
  local ts ns_before
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  SNAPDIR=$STATE/$ts
  log "WINDOW START $WINDOW_START (attribute any effect during the soak to this window)"
  log "1/5 snapshot"
  rexec snapshot "$ts" | sed 's/^/    /' || die "snapshot failed: nothing changed" 3
  ns_before=$(rexec netstate "$IFACE" 2>&1) || true
  log "network state before:"; sed 's/^/    /' <<<"$ns_before"
  log "2/5 lockout guard"
  rexec guard "$GUARD_SECONDS" "$(val forward_policy_v4 "$PF")" "$(val forward_policy_v6 "$PF")" | sed 's/^/    /' || die "the guard timer could not be armed: NOT enabling the firewall (nothing changed except the snapshot)" 3
  local guard_armed_at; guard_armed_at=$(date +%s)
  log "guard armed: ufw is disabled automatically in ${GUARD_SECONDS}s unless this run cancels it"
  log "3/5 enable (detached unit on the board)"
  local script; script=$(remote_enable)
  rexec enable_launch "$SNAPDIR" "$script" "$WAS_ACTIVE" 2>&1 | sed 's/^/    /' || { fail "could not launch the apply unit"; rollback_now; return 1; }
  local i done_rc='' down=0 rc
  for ((i = 0; i < 60; i++)); do
    sleep 2
    rc=0; done_rc=$(rsh "sudo -n cat $SNAPDIR/apply.done 2>/dev/null") || rc=$?
    if ((rc == 255)); then down=$((down + 1)); else down=0; fi
    [[ -n $done_rc ]] && break
    ((down >= 3)) && break   # ssh itself stopped answering: go to the rollback path (it waits for the guard)
  done
  rsh "sudo -n cat $SNAPDIR/apply.log" 2>/dev/null | sed 's/^/    board: /' || true
  if [[ -z $done_rc ]]; then fail "the apply unit did not finish (or the board stopped answering ssh)"; rollback_now "$STATE/pre-state"; return 1; fi
  if [[ $done_rc != 0 ]]; then fail "the apply unit failed (rc $done_rc)"; rollback_now "$STATE/pre-state"; return 1; fi
  log "ufw is enabled; guard still armed ($(( GUARD_SECONDS - ($(date +%s) - guard_armed_at) )) s left)"
  log "4/5 verification from this machine (fresh connections)"
  verify_all "$ns_before"
  if ((FAILED > 0)); then
    log "$FAILED check(s) FAILED: rolling back"
    rollback_now "$STATE/pre-state"
    log "WINDOW END $(date -u +%FT%TZ): ROLLED BACK; $PASSED pass / $FAILED fail / $SKIPPED not exercised"
    return 1
  fi
  local left=$(( GUARD_SECONDS - ($(date +%s) - guard_armed_at) ))
  if ((left < 10)); then
    log "the guard has $left s left: too close; letting it fire is the safe outcome. Re-run apply (idempotent) with a larger --guard-seconds"
    rollback_now "$STATE/pre-state"; return 1
  fi
  log "5/5 commit: cancel the guard ($left s left), persist ufw across reboots"
  if ! rexec cancel | sed 's/^/    /'; then fail "cancel/persist failed"; rollback_now "$STATE/pre-state"; return 1; fi
  check "fresh ssh IPv4 after the guard was cancelled" ssh_v4 || { rollback_now "$STATE/pre-state"; return 1; }
  rexec_text 'ufw status verbose; echo; iptables -S DOCKER-USER; echo; ip6tables -S DOCKER-USER' final-state 2>&1 | sed 's/^/    /' || true
  log "WINDOW END $(date -u +%FT%TZ): ufw ACTIVE, persistent, guard cancelled; $PASSED pass / $FAILED fail / $SKIPPED not exercised; snapshot $SNAPDIR"
  cat <<EOF

After the next reboot check (from the workstation, fresh connection):
  ssh $HOST 'systemctl is-enabled ufw; sudo ufw status | head -3; systemctl is-active ufw; systemctl list-units --failed --no-legend'
  - ssh must come up in ~60 s (an unreachable board = ufw failed closed: serial console on the serial host, 'sudo ufw --force disable');
  - 'ufw status' = active with 22/tcp (xavier-ssh), 53317 and the two allow-docker-dns rules; 'iptables -S DOCKER-USER' shows the ufw-docker block;
  - 'ufw.service' active (exited), no failed unit, docker egress works (run xavier_os/scripts/usb/docker_check.sh), $PROG status from here.
EOF
}

# ---- main -----------------------------------------------------------------------------------------------------------------------
while (($#)); do
  case $1 in
    plan | apply | rollback | status) MODE=$1 ;;
    show-remote) MODE=show-remote; REMOTE_WHICH=${2:?show-remote needs a name}; shift ;;
    --dry-run) DRY=1 ;;
    --host) HOST=${2:?--host needs a name}; shift ;;
    --guard-seconds) GUARD_SECONDS=${2:?--guard-seconds needs a number}; shift ;;
    --snapshot) SNAP=${2:?--snapshot needs a directory on the board}; shift ;;
    --no-docker-tests) DOCKER_TESTS=0 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "$PROG: unknown argument $1 (see --help)" >&2; exit 2 ;;
  esac
  shift
done
[[ $GUARD_SECONDS =~ ^[0-9]+$ ]] && ((GUARD_SECONDS >= 60)) || { echo "$PROG: --guard-seconds must be a number >= 60" >&2; exit 2; }
if [[ $MODE != show-remote && -z $HOST ]]; then HOST=$(xos_need_cfg "the board's ssh alias or user@host; or pass --host, or set XAVIER_HOST" XOS_BOARD_HOST) || exit 2; fi
if [[ $MODE == show-remote ]]; then
  [[ " ${REMOTE_NAMES[*]} " == *" $REMOTE_WHICH "* ]] || { echo "$PROG: unknown remote script $REMOTE_WHICH" >&2; exit 2; }
  "remote_$REMOTE_WHICH"; exit 0
fi
command -v ssh >/dev/null && command -v nc >/dev/null && command -v curl >/dev/null || die "ssh, nc and curl are needed on this machine" 2
[[ -r $PROBE ]] || die "iptables_probe.sh not found at $PROBE" 2
PROBE_RC=1
case $MODE in
  plan) do_plan ;;
  status) do_status ;;
  apply) do_apply ;;
  rollback) do_rollback ;;
esac
