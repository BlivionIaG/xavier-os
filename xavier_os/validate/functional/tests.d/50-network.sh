# shellcheck shell=bash
# 50-network.sh - LAN group (tier 2): link, gateway, DNS, NTP, HTTPS egress and a LAN HTTP transfer. iperf-free: the throughput test downloads a big
# file over plain HTTP from the LAN (run_on_board.sh serves one from the workstation and passes --lan-url; without a URL the test SKIPs).
# Read-only on the board: the only writes are to /dev/null.

lan_iface() { bl net.iface || printf 'eth0'; }
lan_addr() { ip -o -4 addr show dev "$1" 2>&1; }
lan_gateway() { ip route show default 2>&1; }
lan_ping() { ping -c 3 -W 2 -q "$1" 2>&1; }
lan_dns() { timeout 10 getent hosts "$1" 2>&1; }
lan_resolvectl() { timeout 10 resolvectl query "$1" 2>&1; }
lan_ntp() { timedatectl show -p NTPSynchronized -p NTP -p TimeUSec 2>&1; }
lan_https() { timeout 20 curl -s -o /dev/null -m 15 -w '%{http_code} %{time_total}' "$1" 2>&1; }
# download URL to /dev/null: "bytes_per_second size_bytes http_code"
lan_http() { timeout "${XV_TIMEOUT:-120}" curl -s -o /dev/null -m "${XV_TIMEOUT:-120}" -w '%{speed_download} %{size_download} %{http_code}' "$1" 2>&1; }

# LAN-01: the link is up at the expected speed with the expected address, the default gateway answers pings
ft_LAN_01() {
  local ifc a g gw p loss avg sp ip want_ip want_sp
  ifc=$(lan_iface)
  [[ $(rv "/sys/class/net/$ifc/operstate") == up ]] && ok "$ifc operstate up" || bad "$ifc is not up"
  sp=$(rv "/sys/class/net/$ifc/speed"); want_sp=$(bl net.speed_mbps) || want_sp=1000
  [[ $sp == "$want_sp" ]] && ok "link speed $sp Mb/s" || bad "link speed '${sp:-?}' Mb/s != $want_sp (cable, switch port or autoneg)"
  xrun a lan_addr "$ifc"
  ip=$(sed -n 's/.* inet \([0-9.]*\)\/.*/\1/p' <<<"$a" | head -n1); want_ip=$(bl net.ip) || want_ip=
  [[ -n $ip ]] && ok "$ifc has IPv4 $ip" || { bad "$ifc has no IPv4 address"; return 0; }
  [[ -z $want_ip || $ip == "$want_ip" ]] || info "address $ip differs from the recorded $want_ip (DHCP lease changed?)"
  xrun g lan_gateway
  gw=$(awk '/^default/{print $3; exit}' <<<"$g")
  [[ -n $gw ]] || { bad "no default route"; return 0; }
  xrun p lan_ping "$gw"
  loss=$(sed -n 's/.*[ ,]\([0-9.]*\)% packet loss.*/\1/p' <<<"$p"); avg=$(sed -n 's#^rtt [^=]*= [0-9.]*/\([0-9.]*\)/.*#\1#p' <<<"$p")
  [[ ${loss:-100} == 0 ]] && ok "gateway $gw: 0% loss, avg ${avg:-?} ms" || bad "gateway $gw: ${loss:-100}% packet loss"
  [[ -z $avg ]] || { lt "$avg" 20 && ok "gateway latency ${avg} ms (< 20 ms)" || bad "gateway latency ${avg} ms"; }
}

# LAN-02: DNS resolves through the stub resolver (getent and resolvectl agree)
ft_LAN_02() {
  local name o r
  name=$(bl func.dns_name) || name=archlinuxarm.org
  xrun o lan_dns "$name"
  [[ -n $o && $o == *"$name"* ]] && ok "getent resolves $name: ${o%% *}" || bad "getent cannot resolve $name: ${o:0:100}"
  XV_ERR=0 xrun r lan_resolvectl "$name"
  case $? in
    127) na "resolvectl not available" ;;
    *) [[ $r == *"link: "* || $r == *"-- link"* || $r == *"Information acquired"* ]] && ok "resolvectl query $name answered by systemd-resolved" || bad "resolvectl query failed: ${r:0:100}" ;;
  esac
}

# LAN-03: the clock is NTP synchronised and not before the recorded floor
ft_LAN_03() {
  local o s floor now
  xrun o lan_ntp
  s=$(kv_get "$o" NTPSynchronized)
  [[ $s == yes ]] && ok "NTPSynchronized=yes" || bad "NTPSynchronized=$s (systemd-timesyncd not synchronised: no network or UDP 123 blocked)"
  floor=$(bl identity.clock_floor_epoch) || floor=0
  now=$(date +%s)
  ((now > floor)) && ok "clock $(date -u -d "@$now" +%FT%TZ 2>/dev/null || date -u -r "$now" +%FT%TZ) is after the floor" || bad "clock $now is before the floor $floor"
}

# LAN-04: LAN HTTP download throughput sanity (needs --lan-url; run_on_board.sh serves a file from the workstation)
ft_LAN_04() {
  local url o bps size code mbit min
  url=${XV_LAN_URL:-$(bl func.lan_url || true)}
  [[ -n $url ]] || { na "no LAN http URL: pass --lan-url http://HOST/bigfile (run_on_board.sh starts a server on the workstation by default)"; return 0; }
  min=$(bl net.http_min_mbps) || min=300
  XV_TIMEOUT=100 xrun o lan_http "$url"
  read -r bps size code <<<"$o"
  [[ $code == 200 ]] || { bad "HTTP $code from $url (${o:0:100})"; return 0; }
  mbit=$(awk -v b="$bps" 'BEGIN { printf "%.0f", b * 8 / 1000000 }')
  info "downloaded $(awk -v s="$size" 'BEGIN { printf "%.0f", s / 1048576 }') MiB at $mbit Mbit/s"
  ((mbit >= min)) && ok "LAN HTTP download $mbit Mbit/s (>= $min Mbit/s sanity floor of a 1 Gbit link)" || bad "LAN HTTP download only $mbit Mbit/s (< $min): link, switch, workstation or board CPU limited"
}

# LAN-05: HTTPS egress to the package mirror host
ft_LAN_05() {
  local o code t
  XV_TIMEOUT=30 xrun o lan_https "https://$(bl func.dns_name || echo archlinuxarm.org)/"
  read -r code t <<<"$o"
  [[ $code =~ ^(200|301|302)$ ]] && ok "HTTPS egress: HTTP $code in ${t}s" || bad "HTTPS egress failed: '${o:0:100}'"
}
