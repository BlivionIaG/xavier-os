#!/usr/bin/env bash
# docker_check.sh - does Docker WORK on this kernel? hello-world, pull, container DNS, container egress (NAT), a published port on 127.0.0.1 and on the LAN address,
# `docker build` + run, a two-service `docker compose up` with service-name DNS, the daemon's firewall backend and storage/cgroup facts. Report 27 / report 28.
# Runs ON THE BOARD as the desktop user (uses `sudo docker` unless it is root or in the docker group) or as root. Needs network (docker hub: hello-world, busybox).
# Usage: docker_check.sh [--expect-backend iptables|nftables] [--keep-images]
#   --expect-backend B  also require `docker info` to report that firewall backend (L4/xavier1: nftables via xavier-dockerd; L5/xavier2 with xt_MASQUERADE: iptables)
#   --keep-images       do not remove the images pulled/built here (default: remove them again; containers, networks and the compose project always go)
#   output: PASS/FAIL lines and `# N pass, M FAIL`; exit 0 = all passed, 1 = a check failed, 2 = cannot run
set -uo pipefail
EXPECT="" KEEP=0
while (($#)); do
  case $1 in
    --expect-backend) EXPECT=${2:?needs iptables|nftables}; shift 2 ;;
    --keep-images) KEEP=1; shift ;;
    -h | --help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "docker_check.sh: unknown argument $1" >&2; exit 2 ;;
  esac
done
D=(docker)
if ((EUID != 0)) && ! docker info >/dev/null 2>&1; then D=(sudo docker); fi
"${D[@]}" version >/dev/null 2>&1 || { echo "docker_check.sh: no docker daemon reachable (socket activation: systemctl start docker.socket)" >&2; exit 2; }
BB=busybox:1.37 PROJ=xdockcheck W=$(mktemp -d /tmp/xdockcheck.XXXXXX) PASS=0 FAIL=0
cleanup() {
  "${D[@]}" rm -f xdc-web >/dev/null 2>&1
  "${D[@]}" compose -p "$PROJ" -f "$W/compose.yml" down -v >/dev/null 2>&1
  if ((!KEEP)); then "${D[@]}" rmi -f xdc-build:1 hello-world "$BB" >/dev/null 2>&1; fi
  rm -rf "$W"
}
trap cleanup EXIT
pass() { PASS=$((PASS + 1)); echo "PASS $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL $1: ${2:-}"; }
cleanup_pre() { "${D[@]}" rm -f xdc-web >/dev/null 2>&1; }
cleanup_pre

fw=$("${D[@]}" info 2>/dev/null | sed -n 's/^ *Firewall Backend: *//p' | head -n1)
st=$("${D[@]}" info 2>/dev/null | sed -n 's/^ *Storage Driver: *//p' | head -n1)
cg=$("${D[@]}" info 2>/dev/null | sed -n 's/^ *Cgroup Version: *//p' | head -n1)
echo "info  firewall backend '${fw:-?}', storage driver '${st:-?}', cgroup v${cg:-?}, kernel $(uname -r), ip_forward $(cat /proc/sys/net/ipv4/ip_forward)"
if [[ -n $EXPECT ]]; then [[ $fw == "$EXPECT" ]] && pass "firewall backend is $EXPECT" || fail "firewall backend" "wanted $EXPECT, docker info says '${fw:-?}'"; fi
[[ $cg == 2 ]] && pass "cgroup v2" || fail "cgroup v2" "docker info says '${cg:-?}'"

"${D[@]}" run --rm hello-world 2>&1 | grep -q 'Hello from Docker' && pass hello-world || fail hello-world "no greeting"
"${D[@]}" pull -q "$BB" >/dev/null 2>&1; "${D[@]}" image inspect "$BB" >/dev/null 2>&1 && pass "pull $BB" || fail "pull $BB" "image missing"
out=$("${D[@]}" run --rm "$BB" nslookup archlinux.org 2>&1); grep -q 'Address' <<<"$out" && pass "container DNS" || fail "container DNS" "$(tail -n2 <<<"$out" | tr '\n' ' ')"
out=$("${D[@]}" run --rm "$BB" wget -q -T 10 -O /dev/null http://archlinux.org 2>&1); [[ $? -eq 0 || $out == *'TLS certificate validation not implemented'* ]] && pass "container egress (NAT)" || fail "container egress" "$out"
"${D[@]}" run -d --name xdc-web -p 18080:80 "$BB" sh -c 'mkdir -p /www && echo xavier-ok > /www/index.html && httpd -f -p 80 -h /www' >/dev/null 2>&1
sleep 2
[[ $(curl -s -m 5 http://127.0.0.1:18080/) == xavier-ok ]] && pass "published port on 127.0.0.1" || fail "published port on 127.0.0.1" "$(curl -sv -m 5 http://127.0.0.1:18080/ 2>&1 | tail -n2 | tr '\n' ' ')"
IP=$(ip -4 -o addr show scope global | awk '{print $4}' | cut -d/ -f1 | head -n1)
if [[ -n $IP ]]; then [[ $(curl -s -m 5 "http://$IP:18080/") == xavier-ok ]] && pass "published port on the LAN address $IP" || fail "published port on $IP" "no answer"; else fail "LAN address" "none found"; fi
"${D[@]}" rm -f xdc-web >/dev/null 2>&1
printf 'FROM %s\nRUN echo built > /b\nCMD cat /b\n' "$BB" >"$W/Dockerfile"
"${D[@]}" build -q -t xdc-build:1 "$W" >/dev/null 2>&1 && [[ $("${D[@]}" run --rm xdc-build:1) == built ]] && pass "docker build + run" || fail "docker build + run" "build or run failed"
cat >"$W/compose.yml" <<EOF
services:
  web:
    image: $BB
    command: sh -c "mkdir -p /www && echo compose-ok > /www/index.html && httpd -f -p 80 -h /www"
  cli:
    image: $BB
    command: sh -c "sleep 2; wget -q -O- http://web/; sleep 30"
    depends_on: [web]
EOF
"${D[@]}" compose -p "$PROJ" -f "$W/compose.yml" up -d >/dev/null 2>&1; sleep 6
"${D[@]}" compose -p "$PROJ" -f "$W/compose.yml" logs cli 2>&1 | grep -q compose-ok && pass "compose: two services, service-name DNS" || fail "compose" "$("${D[@]}" compose -p "$PROJ" -f "$W/compose.yml" logs 2>&1 | tail -n3 | tr '\n' ' ')"
echo "# $PASS pass, $FAIL FAIL"
((FAIL == 0))
