#!/usr/bin/env bash
# iptables_probe.sh - which iptables(-nft)/ip6tables rules does THIS kernel accept? One rule shape per xtables extension that Docker, ufw, ufw-docker and
# Omarchy use, each tried in a throw-away network namespace (nothing on the host firewall is touched). Report 27 section 2 / report 28.
# Runs ON THE BOARD as root (or with sudo). `iptables` must be the nf_tables flavour (iptables 1.8.x on Arch): the failures are the missing xt_* modules.
# Usage: iptables_probe.sh [--quiet]
#   output: `ok    NAME` / `FAIL  NAME: <last line of the iptables error>` / `skip  NAME` (optional probes), then `# N ok, M FAIL, K skipped`
#   exit 0 = every required probe passed, 1 = at least one required probe failed, 2 = cannot run (no root, no ip/iptables)
# Optional probes (ipset's xt_set) are reported but never fail the run.
set -uo pipefail
QUIET=0
[[ ${1:-} == --quiet ]] && QUIET=1
[[ ${1:-} == -h || ${1:-} == --help ]] && { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }
((EUID == 0)) || { echo "iptables_probe.sh: run as root (sudo)" >&2; exit 2; }
command -v ip >/dev/null && command -v iptables >/dev/null && command -v ip6tables >/dev/null || { echo "iptables_probe.sh: ip/iptables/ip6tables missing" >&2; exit 2; }
NS=xprobe$$
ip netns add "$NS" || { echo "iptables_probe.sh: cannot create a netns" >&2; exit 2; }
trap 'ip netns del "$NS" 2>/dev/null' EXIT
ok=0 fail=0 skip=0
t() { # t NAME [optional] -- COMMAND...   (optional = a literal word before --)
  local name=$1 opt=0; shift
  [[ $1 == optional ]] && { opt=1; shift; }
  shift   # --
  local out
  if out=$(ip netns exec "$NS" "$@" 2>&1); then ok=$((ok + 1)); ((QUIET)) || printf 'ok    %s\n' "$name"
  elif ((opt)); then skip=$((skip + 1)); printf 'skip  %s: %s\n' "$name" "$(tail -n1 <<<"$out" | cut -c1-110)"
  else fail=$((fail + 1)); printf 'FAIL  %s: %s\n' "$name" "$(tail -n1 <<<"$out" | cut -c1-110)"; fi
}
t "filter ACCEPT"            -- iptables -A INPUT -j ACCEPT
t "tcp dport"                -- iptables -A INPUT -p tcp --dport 22 -j ACCEPT
t "conntrack ctstate"        -- iptables -A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
t "state"                    -- iptables -A INPUT -m state --state NEW -j ACCEPT
t "comment"                  -- iptables -A INPUT -p tcp --dport 80 -m comment --comment x -j ACCEPT
t "limit"                    -- iptables -A INPUT -m limit --limit 3/min -j ACCEPT
t "multiport"                -- iptables -A INPUT -p tcp -m multiport --dports 80,443 -j ACCEPT
t "recent"                   -- iptables -A INPUT -m recent --name x --set
t "addrtype"                 -- iptables -A INPUT -m addrtype --dst-type LOCAL -j ACCEPT
t "mark match"               -- iptables -A INPUT -m mark --mark 1 -j ACCEPT
t "MARK target"              -- iptables -t mangle -A PREROUTING -j MARK --set-mark 1
t "LOG"                      -- iptables -A INPUT -j LOG
t "REJECT tcp-reset"         -- iptables -A INPUT -p tcp -j REJECT --reject-with tcp-reset
t "REJECT"                   -- iptables -A INPUT -j REJECT
t "nat MASQUERADE"           -- iptables -t nat -A POSTROUTING -s 10.0.0.0/8 -j MASQUERADE
t "nat DNAT"                 -- iptables -t nat -A PREROUTING -p tcp --dport 80 -j DNAT --to-destination 192.0.2.2:80
t "nat SNAT"                 -- iptables -t nat -A POSTROUTING -j SNAT --to-source 1.2.3.4
t "nat REDIRECT"             -- iptables -t nat -A PREROUTING -p tcp --dport 80 -j REDIRECT --to-ports 8080
t "TCPMSS"                   -- iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
t "CHECKSUM"                 -- iptables -t mangle -A POSTROUTING -p udp --dport 68 -j CHECKSUM --checksum-fill
t "owner"                    -- iptables -A OUTPUT -m owner --uid-owner 0 -j ACCEPT
t "hashlimit"                -- iptables -A INPUT -m hashlimit --hashlimit-above 1/second --hashlimit-mode srcip --hashlimit-name h -j DROP
t "iprange"                  -- iptables -A INPUT -m iprange --src-range 1.1.1.1-1.1.1.9 -j DROP
t "physdev"                  -- iptables -A FORWARD -m physdev --physdev-is-bridged -j ACCEPT
t "bpf"                      -- iptables -A INPUT -m bpf --bytecode "1,6 0 0 1" -j ACCEPT
t "ipvs"                     -- iptables -A INPUT -m ipvs --ipvs -j ACCEPT
t "ip6 conntrack"            -- ip6tables -A INPUT -m conntrack --ctstate ESTABLISHED -j ACCEPT
t "ip6 comment"              -- ip6tables -A INPUT -m comment --comment x -j ACCEPT
t "ip6 icmpv6"               -- ip6tables -A INPUT -p ipv6-icmp --icmpv6-type echo-request -j ACCEPT
t "ip6 REJECT"               -- ip6tables -A INPUT -j REJECT
t "ip6 nat MASQUERADE"       -- ip6tables -t nat -A POSTROUTING -j MASQUERADE
t "ip6 hl (ufw before6.rules)"  -- ip6tables -A INPUT -p ipv6-icmp --icmpv6-type neighbor-solicitation -m hl --hl-eq 255 -j ACCEPT
t "ip6 rt (ufw before6.rules)"  -- ip6tables -A INPUT -m rt --rt-type 0 -j DROP
t "set (ipset)" optional     -- iptables -A INPUT -m set --match-set x src -j DROP
printf '# %d ok, %d FAIL, %d skipped (optional)\n' "$ok" "$fail" "$skip"
((fail == 0))
