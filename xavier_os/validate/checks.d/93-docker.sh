# shellcheck shell=bash
# 93-docker.sh - DKR group: Docker daemon health and Xavier R36 GPU CDI spec registration.

chk_DKR_01() {
  local o info_out rc
  XV_ERR=0 xrun o systemctl is-active docker.service
  rc=$?
  ((rc == 127)) && { na "systemctl not available"; return 0; }
  [[ $o == active ]] && ok "docker.service active" || bad "docker.service is '${o:-unknown}'"
  if have_path /etc/docker/daemon.json; then
    if [[ -s $R/etc/docker/daemon.json ]]; then
      ok "/etc/docker/daemon.json present"
    else
      bad "/etc/docker/daemon.json is empty"
    fi
  else
    bad "/etc/docker/daemon.json missing"
  fi
  XV_ERR=0 xrun info_out docker info --format '{{.ServerVersion}}|{{.CgroupDriver}}|{{.LoggingDriver}}'
  rc=$?
  if ((rc == 127)); then
    na "docker cli not installed"
  elif ((rc == 0)) && [[ $info_out == *"|"* ]]; then
    ok "docker info: $info_out"
  else
    bad "docker daemon unreachable via docker info (rc $rc): ${info_out:-empty}"
  fi
}

chk_DKR_02() {
  local o rc spec='' f cdi_out
  XV_ERR=0 xrun o systemctl is-active xavier-docker-cdi.service
  rc=$?
  ((rc == 127)) && { na "systemctl not available"; return 0; }
  [[ $o == active ]] && ok "xavier-docker-cdi.service active" || bad "xavier-docker-cdi.service is '${o:-unknown}'"
  for f in "$R"/run/xavier-docker-cdi/*.json "$R"/etc/cdi/*.json "$R"/var/run/cdi/*.json; do
    [[ -r $f ]] && { spec=$f; break; }
  done
  if [[ -n $spec ]] && grep -q 'nvidia\.com/gpu' "$spec" 2>/dev/null; then
    ok "CDI spec ${spec#"$R"} defines nvidia.com/gpu"
  else
    bad "no valid GPU CDI spec under /run/xavier-docker-cdi, /etc/cdi, or /var/run/cdi"
  fi
  XV_ERR=0 xrun cdi_out docker info --format '{{range .DiscoveredDevices}}{{.Source}}:{{.ID}};{{end}}'
  rc=$?
  if ((rc == 127)); then
    na "docker cli not installed"
  elif ((rc == 0)) && [[ $cdi_out == *cdi:nvidia.com/gpu=* ]]; then
    ok "docker discovered CDI devices: $cdi_out"
  else
    bad "docker reports no cdi:nvidia.com/gpu= devices (rc $rc, got '${cdi_out:-none}')"
  fi
}
