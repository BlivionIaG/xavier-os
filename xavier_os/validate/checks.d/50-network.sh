# shellcheck shell=bash
# 50-network.sh - NET group: eth0 (1 Gbps, the board MAC, the reserved IP), route, DNS, device-mode bridges, listeners.

_nic() { printf '/sys/class/net/%s' "$(bl net.iface || echo eth0)"; }

chk_NET_01() {
  local n op ca
  n=$(_nic)
  op=$(rv "$n/operstate") || { bad "no eth0 (driver not bound?)"; return 0; }
  ca=$(rv "$n/carrier") || ca=
  [[ $op == up ]] && ok "eth0 operstate up" || bad "eth0 operstate '$op'"
  [[ $ca == 1 ]] && ok "carrier 1" || bad "eth0 carrier '$ca'"
}

chk_NET_02() {
  local n sp du
  n=$(_nic)
  sp=$(rv "$n/speed") || { bad "no speed attribute (link down?)"; return 0; }
  du=$(rv "$n/duplex") || du=
  [[ $sp == "$(bl net.speed_mbps)" ]] && ok "link speed ${sp} Mb/s" || bad "link speed '$sp' != $(bl net.speed_mbps) (cable or PHY negotiation)"
  [[ $du == full ]] && ok "duplex full" || bad "duplex '$du'"
}

chk_NET_03() {
  local n mac t allowed wmac
  n=$(_nic)
  mac=$(rv "$n/address") || { bad "no eth0 address"; return 0; }
  t=$(rv "$n/addr_assign_type") || t=
  allowed=$(blr net.addr_assign_type) || return 0
  word_in "$t" "$allowed" && ok "addr_assign_type $t" || bad "addr_assign_type '$t' not in '$allowed' (1 = random)"
  wmac=$(blr net.mac) || return 0
  [[ $mac == "$wmac" ]] && ok "MAC $mac" || bad "MAC '$mac' != $wmac (random MAC: the 10-eth0.link pin or the stmmac patch is not applied, report 15 section 3)"
}

chk_NET_04() {
  local o ip want
  XV_ERR=0 xrun o ip -4 -o addr show dev eth0 || { na "ip not available"; return 0; }
  ip=$(printf '%s\n' "$o" | awk '{for(i=1;i<=NF;i++) if($i=="inet"){sub(/\/.*/,"",$(i+1)); print $(i+1); exit}}')
  want=$(blr net.ip) || return 0
  [[ $ip == "$want" ]] && ok "IPv4 $ip" || bad "eth0 IPv4 '$ip' != $want (DHCP reservation by MAC)"
}

chk_NET_05() {
  local o gw dev p
  XV_ERR=0 xrun o ip -4 route show default || { na "ip not available"; return 0; }
  gw=$(printf '%s\n' "$o" | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')
  dev=$(printf '%s\n' "$o" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  [[ -n $gw ]] || { bad "no default route"; return 0; }
  [[ $dev == eth0 ]] && ok "default via $gw dev eth0" || bad "default route is via dev '$dev', not eth0"
  XV_ERR=0 xrun p ping -c1 -W2 "$gw" && ok "gateway $gw answers" || { (($? == 127)) && na "ping not installed" || bad "gateway $gw does not answer ping"; }
}

chk_NET_06() {
  local ns o
  ns=$(grep -c '^nameserver' "$R/etc/resolv.conf" 2>/dev/null || true)
  ((ns > 0)) && ok "resolv.conf has $ns nameserver line(s)" || { bad "no nameserver in /etc/resolv.conf"; return 0; }
  XV_ERR=0 xrun o getent hosts archlinuxarm.org
  case $? in
    0) ok "archlinuxarm.org resolves" ;;
    127) na "getent not available" ;;
    *) warn "archlinuxarm.org does not resolve (offline or DNS broken)" ;;
  esac
}

chk_NET_07() {
  local i o dev
  for i in l4tbr0 usb0 rndis0 dummy0; do have_path /sys/class/net/$i && info "interface $i exists (USB device-mode bridge: not packaged on Arch, report 07)"; done
  XV_ERR=0 xrun o ip -4 route show default || { na "ip not available"; return 0; }
  dev=$(printf '%s\n' "$o" | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
  case $dev in
    l4tbr0 | usb0 | rndis0 | dummy0) bad "default route goes through $dev" ;;
    *) ok "default route not via a device-mode bridge" ;;
  esac
}

chk_NET_08() {
  local o unk rules n
  XV_ERR=0 xrun o ss -H -ltnup || { na "ss not available"; return 0; }
  rules=$ALLOW_DIR/listeners.allow
  unk=
  while read -r proto _ _ _ laddr_port _; do
    [[ -n $proto ]] || continue
    local addr=${laddr_port%:*} port=${laddr_port##*:}
    addr=${addr%%%*}; addr=${addr#[}; addr=${addr%]}
    local scope=any
    case $addr in 127.* | ::1) scope=lo ;; esac
    local hit=0 p pr po sc
    while IFS=$'\t' read -r p pr po sc _; do
      [[ -z $p || $p == \#* ]] && continue
      prof_match "$p" "$PROFILE" || continue
      [[ $pr == "$proto" && $po == "$port" ]] || continue
      [[ $sc == any || $sc == "$scope" ]] && hit=1
    done <"$rules"
    ((hit)) || unk+="$proto/$laddr_port "
  done <<<"$o"
  n=$(printf '%s\n' "$o" | grep -c . || true)
  [[ -z $unk ]] && ok "$n listeners, all on the allowlist" || warn "unexpected listeners: $unk"
}
