# shellcheck shell=bash
# 40-docker.sh - DKR group (tier 2): Docker end to end on the running kernel (report 27: on the mainline L4 kernel dockerd runs with the nftables
# firewall backend, xavier-dockerd drop-in). Every object the tests create carries the label xavier-functional=1 and a name starting with xvf-, is
# removed by a deferred cleanup after its test, and cln_DKR removes leftovers (a replay after a killed run). Images (hello-world, busybox) stay in
# the local cache on purpose: pulling them is part of the egress test the first time, and they are a few MB.
# Needs egress to Docker Hub the first time (rate limits are an environment flake, not a product bug). Runs as root (the docker socket).

DKR_LABEL=xavier-functional=1
DKR_PORT_DEFAULT=18089
dkr() { timeout "${XV_TIMEOUT:-120}" docker "$@" 2>&1; }
# is the daemon reachable? prints "version|storage driver|cgroup|ncpu"
dkr_info() { dkr info --format '{{.ServerVersion}}|{{.Driver}}|{{.CgroupVersion}}|{{.NCPU}}'; }
dkr_run() { dkr run "$@"; }
dkr_curl() { timeout 10 curl -s --max-time 5 "$1" 2>&1; }
dkr_unit() { systemctl is-active docker.socket docker.service xavier-dockerd.service 2>&1 | tr '\n' ' '; }

cln_DKR() {
  local ids
  ids=$(docker ps -aq --filter "label=$DKR_LABEL" 2>/dev/null)
  # shellcheck disable=SC2086
  [[ -z $ids ]] || docker rm -f $ids >/dev/null 2>&1
  docker compose -p xvf-compose down -v --remove-orphans >/dev/null 2>&1
  docker network ls -q --filter "name=xvf-" 2>/dev/null | xargs -r docker network rm >/dev/null 2>&1
  docker rmi -f xvf-build:1 >/dev/null 2>&1
  rm -rf /var/tmp/xvf-docker
  return 0
}

# _dkr_up: records na and returns 1 when docker is not usable here (not installed, daemon off: `docker on` enables it)
_dkr_up() {
  local o rc
  need_root || return 1
  xrun o dkr_info; rc=$?
  if ((rc == 127)); then na "docker is not installed"; return 1; fi
  if ((rc != 0)) || [[ $o != *"|"* ]]; then na "docker daemon not reachable (${o:0:100}); enable with: docker on"; return 1; fi
  return 0
}

ft_DKR_01() {
  local o u
  _dkr_up || return 0
  xrun o dkr_info
  IFS='|' read -r v drv cg ncpu <<<"$o"
  ok "dockerd $v, storage $drv, cgroup v$cg, $ncpu CPUs"
  [[ $cg == 2 ]] && ok "cgroup v2" || bad "cgroup version $cg (the userland expects v2)"
  xrun u dkr_unit
  [[ $u == *active* ]] && ok "units (docker.socket docker.service xavier-dockerd.service): $u" || bad "no docker unit active: $u"
}

ft_DKR_02() {
  local o rc
  _dkr_up || return 0
  XV_TIMEOUT=180 xrun o dkr_run --rm --label "$DKR_LABEL" hello-world; rc=$?
  [[ $o == *"Hello from Docker!"* ]] && ok "hello-world ran (pull + create + start + stdout)" || bad "hello-world failed (rc $rc): ${o:0:200}"
}

ft_DKR_03() {
  local o port url got=''
  _dkr_up || return 0
  port=$(bl func.docker_port) || port=$DKR_PORT_DEFAULT
  url=http://127.0.0.1:$port/
  defer docker rm -f xvf-web
  XV_TIMEOUT=180 xrun o dkr_run -d --name xvf-web --label "$DKR_LABEL" -p "127.0.0.1:$port:80" busybox sh -c 'mkdir -p /www && echo xvf-port-ok >/www/index.html && httpd -f -p 80 -h /www'
  [[ ${o##*$'\n'} =~ ^[0-9a-f]{12,}$ ]] || { bad "docker run -d failed: ${o: -200}"; return 0; }
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    xrun got dkr_curl "$url" && [[ $got == *xvf-port-ok* ]] && break
    nap 1
  done
  [[ $got == *xvf-port-ok* ]] && ok "published port $port: curl $url returned the container's page" || bad "published port $port not reachable from the host (curl: '${got:0:100}'; nftables DNAT/forward?)"
}

ft_DKR_04() {
  local d o
  _dkr_up || return 0
  d=$XV_WORK/dkr-build
  mkdir -p "$d"
  printf 'FROM busybox\nLABEL xavier-functional=1\nRUN echo xvf-built >/marker\nCMD ["cat","/marker"]\n' >"$d/Dockerfile"
  defer docker rmi -f xvf-build:1
  XV_TIMEOUT=240 xrun o dkr build -t xvf-build:1 "$d"
  [[ $o == *"xvf-build:1"* || $o == *"Successfully built"* || $o == *"naming to"* || $o == *"writing image"* ]] && ok "docker build produced xvf-build:1" || { bad "docker build failed: ${o: -200}"; return 0; }
  xrun o dkr_run --rm --label "$DKR_LABEL" xvf-build:1
  [[ $o == *xvf-built* ]] && ok "the built image runs (RUN layer present)" || bad "built image output '${o:0:100}'"
}

ft_DKR_05() {
  local d o c
  _dkr_up || return 0
  XV_ERR=0 xrun c dkr compose version
  [[ $c == *"Docker Compose"* ]] || { na "docker compose plugin missing"; return 0; }
  d=$XV_WORK/dkr-compose
  mkdir -p "$d"
  cat >"$d/compose.yml" <<'YML'
name: xvf-compose
services:
  web:
    image: busybox
    labels: {xavier-functional: "1"}
    command: sh -c "mkdir -p /www && echo xvf-compose-ok >/www/index.html && httpd -f -p 80 -h /www"
  client:
    image: busybox
    labels: {xavier-functional: "1"}
    command: sleep 120
    depends_on: [web]
YML
  defer docker compose -p xvf-compose -f "$d/compose.yml" down -v --remove-orphans
  XV_TIMEOUT=240 xrun o dkr compose -p xvf-compose -f "$d/compose.yml" up -d
  nap 2
  xrun o dkr compose -p xvf-compose -f "$d/compose.yml" exec -T client wget -qO- http://web/
  [[ $o == *xvf-compose-ok* ]] && ok "compose: two services, the client reached 'web' by service name over the project network" || bad "compose client could not reach web: ${o:0:200}"
}

ft_DKR_06() {
  local o name
  _dkr_up || return 0
  name=$(bl func.dns_name) || name=archlinuxarm.org
  XV_TIMEOUT=120 xrun o dkr_run --rm --label "$DKR_LABEL" busybox nslookup "$name"
  [[ $o == *Address* && $o != *"can't resolve"* && $o != *NXDOMAIN* ]] && ok "container DNS resolved $name" || bad "container cannot resolve $name: ${o:0:200}"
}

ft_DKR_07() {
  local o url
  _dkr_up || return 0
  url=$(bl func.egress_url) || url=http://connectivitycheck.gstatic.com/generate_204
  XV_TIMEOUT=120 xrun o dkr_run --rm --label "$DKR_LABEL" busybox sh -c "wget -q -T 10 -O /dev/null '$url' && echo xvf-egress-ok"
  [[ $o == *xvf-egress-ok* ]] && ok "container egress through the NAT: $url" || bad "container egress failed ($url): ${o:0:200} (nftables masquerade?)"
}

ft_DKR_08() {
  local c n
  _dkr_up || return 0
  xrun _ dkr_cleanup run
  xrun c dkr ps -aq --filter "label=$DKR_LABEL"
  xrun n dkr network ls -q --filter "name=xvf-"
  [[ -z $c && -z $n ]] && ok "cleanup: no xvf- container or network left" || bad "leftovers after cleanup: containers '${c:0:60}' networks '${n:0:60}'"
}

# the cleanup as a wrapper (fixture key dkr_cleanup)
dkr_cleanup() { cln_DKR; }
