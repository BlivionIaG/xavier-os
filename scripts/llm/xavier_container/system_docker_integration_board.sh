#!/usr/bin/env bash
# Purpose: board half of the READ-ONLY system-Docker GPU integration report (run as root by check_system_docker_integration.sh).
# Why: the private-daemon validation (validate_docker_gpu.sh) proved `docker run --runtime nvidia [--gpus ...]` only in a throw-away daemon.
#   Determine prerequisites from the running daemon. NVIDIA CSV mode needs an explicit runtime.
#   Standalone --gpus needs Moby's CDI discovery hook at startup and both Xavier aliases in the live CDI registry.
# What it does: gathers FACTS (key=value lines, deterministic, no timestamps of its own) and derives per-route verdicts from them:
#   ROUTE <id> PREREQ-MET   the prerequisites match the validated private-daemon configuration; NOT proof that the system daemon works
#   ROUTE <id> UNVERIFIED   something differs from what was validated, or cannot be determined from here
#   ROUTE <id> BLOCKED      a prerequisite is missing; the route cannot work (or is known to be refused)
#   PLAN stage1-reload      whether the staged, restart-free registration of the nvidia runtime (SYSTEM_INTEGRATION.md) may start
# It is strictly READ-ONLY: it starts no container, restarts nothing, writes no file, installs nothing, never touches the board's power or
# boot state. It reads only: `docker info` over the system socket, systemctl show/is-active, pacman -Q (local database, no lock), stat,
# sha256 of /etc/docker/daemon.json (its CONTENT is never printed), /proc/<dockerd>/cmdline and the PATH variable of /proc/<dockerd>/environ
# (no other environment variable is printed), getent, ip, sysctl, nft list. selftest_system_integration.sh enforces the read-only rule
# statically (no mutating verb, no redirect to a file).
# Usage (root): system_docker_integration_board.sh facts | assess [--require ROUTE_ID]. Exit: 0 report done; 2 usage; 3 --require not PREREQ-MET.
# Offline tests: XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY=1 sourcing defines the functions without running main. Owner: Xavier OS.
set -euo pipefail
export LC_ALL=C

# Keep in sync with DEVICES in validate_docker_gpu_board.sh (selftest_system_integration.sh compares the two).
readonly SDI_DEVICES=(
  /dev/nvmap /dev/nvhost-ctrl /dev/nvgpu/igpu0/ctrl /dev/nvgpu/igpu0/as /dev/nvgpu/igpu0/channel
  /dev/nvgpu/igpu0/tsg /dev/host1x-fence /dev/dri/renderD128
)
readonly SDI_PREFIX_BASE=/opt/xavier-nvidia-container-toolkit
readonly SDI_DEFAULT_CONFIG=/etc/docker/daemon.json
readonly SDI_ROUTES=(runtime-nvidia gpus-all-with-runtime-nvidia gpus-all-plain)
readonly SDI_NEED_TOOLS=(docker stat sha256sum getent pacman ip sysctl readlink date tr sort cut paste uname systemctl)

# Plain assignments (never taken from the environment); the selftest points ROOT at a fixture tree and SDI_TRUSTED_UID at its own uid.
ROOT=''
SDI_TRUSTED_UID=0
declare -A SDI_F=()
declare -A SDI_VERDICT=()

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

sdi_fact() {
  local v=${2//$'\n'/ }
  printf '%s=%s\n' "$1" "$v"
}

# The system daemon, explicitly: never the caller's DOCKER_HOST/context/config. A nonexistent config dir means the docker CLI reads and
# writes nothing under the caller's home.
sdi_docker() { env -u DOCKER_HOST -u DOCKER_CONTEXT DOCKER_CONFIG=/nonexistent-xavier-sdi docker -H "unix://$ROOT/var/run/docker.sock" "$@"; }

sdi_is_chardev() { [[ -c $ROOT$1 ]]; }

# sdi_path_secure ABSOLUTE_PATH: the resolved path and every parent up to the (fixture) root is owned by SDI_TRUSTED_UID and neither
# group- nor world-writable: the system daemon runs the runtime as root, so anything a non-root user can replace is a root escalation.
sdi_path_secure() {
  local real top p mode
  real=$(readlink -f -- "$ROOT$1") || return 1
  top=$(readlink -f -- "${ROOT:-/}") || return 1
  p=$real
  while :; do
    [[ -e $p ]] || return 1
    [[ $(stat -c %u -- "$p") = "$SDI_TRUSTED_UID" ]] || return 1
    mode=$(stat -c %a -- "$p")
    (( (8#$mode & 8#022) == 0 )) || return 1
    if [[ $p = "$top" || $p = / ]]; then break; fi
    p=$(dirname -- "$p")
  done
  return 0
}

# sdi_runtime_state PATH: absent | bare-name | not-executable | executable-insecure | executable-secure
sdi_runtime_state() {
  local p=$1
  if [[ -z $p ]]; then echo absent; return 0; fi
  case $p in
    /*) ;;
    *) echo bare-name; return 0 ;;
  esac
  if ! [[ -f $ROOT$p && -x $ROOT$p ]]; then echo not-executable; return 0; fi
  if sdi_path_secure "$p"; then echo executable-secure; else echo executable-insecure; fi
}

# sdi_path_find PATH_STRING NAME: first executable file NAME on the colon-separated PATH_STRING (printed as an absolute path), else nothing.
sdi_path_find() {
  local -a dirs=()
  local dir
  IFS=: read -ra dirs <<<"$1" || true
  for dir in ${dirs[@]+"${dirs[@]}"}; do
    [[ -n $dir ]] || continue
    if [[ -f $ROOT$dir/$2 && -x $ROOT$dir/$2 ]]; then printf '%s' "$dir/$2"; return 0; fi
  done
  return 0
}

# --- fact collection (read-only) ------------------------------------------------------------------------------------------------------
sdi_collect_facts() {
  local v line d b g pkg key cfg pid cmd envl dpath hook cdi ts epoch ids n info rts rt_path=''
  local i_version i_default i_cgroup i_storage i_live i_running

  sdi_fact kernel "$(uname -r)"
  if [[ -r $ROOT/run/xavier/userland ]]; then
    v=''
    read -r v <"$ROOT/run/xavier/userland" || true
    sdi_fact userland "${v:-empty}"
  else
    sdi_fact userland absent
  fi

  v=$(systemctl is-active docker.service 2>/dev/null || true)
  sdi_fact docker.service "${v:-unknown}"
  while IFS= read -r line; do
    if [[ $line == *=* ]]; then sdi_fact "docker.service.${line%%=*}" "${line#*=}"; fi
  done < <(systemctl show -p MainPID -p NRestarts docker.service 2>/dev/null || true)
  v=$(systemctl show -p ExecReload --value docker.service 2>/dev/null || true)
  if [[ -n $v ]]; then sdi_fact docker.service.has_exec_reload yes; else sdi_fact docker.service.has_exec_reload no; fi

  if info=$(sdi_docker info --format '{{.ServerVersion}}|{{.DefaultRuntime}}|{{.CgroupDriver}}|{{.Driver}}|{{.LiveRestoreEnabled}}|{{.ContainersRunning}}' 2>/dev/null); then
    sdi_fact docker.reachable yes
    IFS='|' read -r i_version i_default i_cgroup i_storage i_live i_running <<<"$info" || true
    sdi_fact docker.server_version "$i_version"
    sdi_fact docker.default_runtime "$i_default"
    sdi_fact docker.cgroup_driver "$i_cgroup"
    sdi_fact docker.storage_driver "$i_storage"
    sdi_fact docker.live_restore "$i_live"
    sdi_fact docker.containers_running "$i_running"
    rts=$(sdi_docker info --format '{{range $k, $v := .Runtimes}}{{$k}}={{$v.Path}}{{"\n"}}{{end}}' 2>/dev/null || true)
    while IFS= read -r line; do
      if [[ $line == *=* ]]; then
        sdi_fact "docker.runtime.${line%%=*}" "${line#*=}"
        if [[ ${line%%=*} = nvidia ]]; then rt_path=${line#*=}; fi
      fi
    done <<<"$rts"
    sdi_fact docker.security_options "$(sdi_docker info --format '{{json .SecurityOptions}}' 2>/dev/null || true)"
    if v=$(sdi_docker info --format '{{range .DiscoveredDevices}}{{if eq .Source "cdi"}}{{.ID}}{{"\n"}}{{end}}{{end}}' 2>/dev/null); then
      sdi_fact docker.cdi_devices "$(sort <<<"$v" | paste -sd' ' -)"
    else
      sdi_fact docker.cdi_devices unknown
    fi
    ids=$(sdi_docker ps -aq 2>/dev/null || true)
    if [[ -n $ids ]]; then
      # shellcheck disable=SC2086 # container ids never contain whitespace
      n=$(sdi_docker inspect --format '{{.HostConfig.Runtime}}' $ids 2>/dev/null | grep -c '^nvidia$' || true)
    else
      n=0
    fi
    sdi_fact docker.containers_using_nvidia_runtime "${n:-0}"
  else
    sdi_fact docker.reachable no
  fi

  if [[ -n $rt_path ]]; then sdi_fact nvidia_runtime.state "$(sdi_runtime_state "$rt_path")"; else sdi_fact nvidia_runtime.state absent; fi

  # The running dockerd: its flags and PATH decide what a restart-free configuration reload may change and which --gpus drivers exist.
  pid=$(systemctl show -p MainPID --value docker.service 2>/dev/null || true)
  if [[ $pid =~ ^[1-9][0-9]*$ && -r $ROOT/proc/$pid/cmdline ]]; then
    cmd=$(tr '\0' ' ' <"$ROOT/proc/$pid/cmdline" || true)
    sdi_fact dockerd.cmdline "$cmd"
    if [[ $cmd == *--add-runtime* ]]; then sdi_fact dockerd.flag_add_runtime yes; else sdi_fact dockerd.flag_add_runtime no; fi
    if [[ $cmd == *--default-runtime* ]]; then sdi_fact dockerd.flag_default_runtime yes; else sdi_fact dockerd.flag_default_runtime no; fi
    if [[ $cmd == *--config-file* ]]; then sdi_fact dockerd.flag_config_file yes; else sdi_fact dockerd.flag_config_file no; fi
    if envl=$(tr '\0' '\n' <"$ROOT/proc/$pid/environ" 2>/dev/null); then
      dpath=$(sed -n 's/^PATH=//p' <<<"$envl" | head -n 1 || true)
      sdi_fact dockerd.env_path "${dpath:-unset}"
      if grep -q '^NVIDIA_CTK_CONFIG_FILE_PATH=' <<<"$envl"; then sdi_fact dockerd.env_ctk_config yes; else sdi_fact dockerd.env_ctk_config no; fi
      hook=$(sdi_path_find "$dpath" nvidia-container-runtime-hook)
      cdi=$(sdi_path_find "$dpath" nvidia-cdi-hook)
      sdi_fact dockerd.path_hook "${hook:-none}"
      sdi_fact dockerd.path_cdi_hook "${cdi:-none}"
      if [[ -n $hook ]]; then sdi_fact dockerd.hook_mtime_epoch "$(stat -c %Y -- "$ROOT$hook")"; fi
    else
      sdi_fact dockerd.env_path unreadable
      sdi_fact dockerd.env_ctk_config unreadable
      sdi_fact dockerd.path_hook unreadable
      sdi_fact dockerd.path_cdi_hook unreadable
    fi
    ts=$(systemctl show -p ActiveEnterTimestamp --value docker.service 2>/dev/null || true)
    if [[ -n $ts ]] && epoch=$(date -d "$ts" +%s 2>/dev/null); then sdi_fact dockerd.start_epoch "$epoch"; else sdi_fact dockerd.start_epoch unknown; fi
  else
    sdi_fact dockerd.cmdline unreadable
  fi

  # Configuration file: presence, hash, mode and whether it mentions the keys a change would touch. The content is never printed.
  cfg=$ROOT$SDI_DEFAULT_CONFIG
  if [[ -e $cfg ]]; then
    sdi_fact daemon_json.present yes
    sdi_fact daemon_json.sha256 "$(sha256sum <"$cfg" | cut -d' ' -f1)"
    sdi_fact daemon_json.mode_owner "$(stat -c '%a %U:%G' -- "$cfg")"
    for key in runtimes default-runtime nvidia; do
      if grep -q "\"$key\"" "$cfg"; then sdi_fact "daemon_json.mentions.$key" yes; else sdi_fact "daemon_json.mentions.$key" no; fi
    done
  else
    sdi_fact daemon_json.present no
  fi

  for pkg in nvidia-container-toolkit libnvidia-container; do
    if v=$(pacman -Q "$pkg" 2>/dev/null); then sdi_fact "pacman.$pkg" "${v#* }"; else sdi_fact "pacman.$pkg" absent; fi
  done
  for b in nvidia-container-runtime nvidia-ctk nvidia-container-runtime-hook nvidia-cdi-hook nvidia-container-cli; do
    if [[ -e $ROOT/usr/bin/$b ]]; then sdi_fact "usr_bin.$b" present; else sdi_fact "usr_bin.$b" absent; fi
  done
  if [[ -e $ROOT/etc/nvidia-container-runtime/config.toml ]]; then
    sdi_fact etc_toolkit_config.present yes
    v=$(grep -E '^[[:space:]]*mode[[:space:]]*=' "$ROOT/etc/nvidia-container-runtime/config.toml" | head -n 1 || true)
    sdi_fact etc_toolkit_config.mode_line "${v:-none}"
  else
    sdi_fact etc_toolkit_config.present no
  fi
  for d in /etc/cdi /var/run/cdi /run/xavier-docker-cdi; do
    if [[ -d $ROOT$d ]]; then sdi_fact "cdi.$d" "$(ls -A "$ROOT$d" | sort | tr '\n' ' ')"; else sdi_fact "cdi.$d" absent; fi
  done
  if [[ -d $ROOT$SDI_PREFIX_BASE ]]; then
    sdi_fact sidebyside.versions "$(ls -A "$ROOT$SDI_PREFIX_BASE" | sort | tr '\n' ' ')"
  else
    sdi_fact sidebyside.versions absent
  fi

  for d in "${SDI_DEVICES[@]}"; do
    if sdi_is_chardev "$d"; then
      sdi_fact "device.$d" "$(stat -c '%U:%G %a' -- "$ROOT$d")"
    elif [[ -e $ROOT$d ]]; then
      sdi_fact "device.$d" not-char-device
    else
      sdi_fact "device.$d" absent
    fi
  done
  for g in docker video render; do
    v=$(getent group "$g" 2>/dev/null | cut -d: -f3,4 || true)
    sdi_fact "group.$g" "${v:-absent}"
  done
  if [[ -S $ROOT/var/run/docker.sock ]]; then sdi_fact docker_socket "$(stat -c '%U:%G %a' -- "$ROOT/var/run/docker.sock")"; else sdi_fact docker_socket absent; fi

  # Same quantities as host_state() of the private-daemon validation, so a before/after pair can prove a reload touched nothing else.
  sdi_fact net.links "$(ip -o link show | awk '{print $2}' | sort | tr '\n' ' ')"
  sdi_fact net.docker0_ifindex "$(cat "$ROOT/sys/class/net/docker0/ifindex" 2>/dev/null || echo absent)"
  sdi_fact net.ip_forward "$(sysctl -n net.ipv4.ip_forward)"
  if command -v nft >/dev/null; then
    sdi_fact net.nft_sha256 "$(nft -s list ruleset 2>/dev/null | sha256sum | cut -d' ' -f1)"
  else
    sdi_fact net.nft_sha256 nft-absent
  fi
  return 0
}

# --- verdict logic (pure: facts on stdin, no board access; exercised offline by selftest_system_integration.sh) ------------------------
sdi_f() { printf '%s' "${SDI_F[$1]-${2-}}"; }

# Appends one reason line to the variable named by $1.
sdi_add() {
  local -n dest=$1
  dest+="    - $2"$'\n'
}

sdi_verdict() { # BLOCKED_TEXT UNVERIFIED_TEXT
  if [[ -n $1 ]]; then echo BLOCKED; elif [[ -n $2 ]]; then echo UNVERIFIED; else echo PREREQ-MET; fi
}

sdi_show_route() { # ID LABEL BLOCKED_TEXT UNVERIFIED_TEXT
  local v
  v=$(sdi_verdict "$3" "$4")
  SDI_VERDICT[$1]=$v
  printf 'ROUTE %s %s   (%s)\n' "$1" "$v" "$2"
  if [[ -n $3 ]]; then printf '  blocked by:\n%s' "$3"; fi
  if [[ -n $4 ]]; then printf '  unverified because:\n%s' "$4"; fi
}

sdi_assess() {
  local line d val missing='' opts cdi_hook cdi_ready=0
  local cb='' cu='' b1='' u1='' b2='' u2='' b3='' u3='' pb='' started hookm names=''
  SDI_F=()
  SDI_VERDICT=()
  while IFS= read -r line || [[ -n $line ]]; do
    if [[ $line == *=* ]]; then SDI_F[${line%%=*}]=${line#*=}; fi
  done

  names=$(for line in "${!SDI_F[@]}"; do
    if [[ $line == docker.runtime.* ]]; then printf '%s\n' "${line#docker.runtime.}"; fi
  done | sort | tr '\n' ' ')
  names=${names% }
  # Prerequisites shared by --runtime nvidia and --gpus.
  [[ $(sdi_f userland absent) = r36 ]] || sdi_add cb "the userland is '$(sdi_f userland absent)', not r36 (the validated CUDA 12.6 R36 userland)"
  if [[ $(sdi_f docker.reachable no) != yes ]]; then
    sdi_add cb "the system dockerd cannot be queried (docker.service is $(sdi_f docker.service unknown))"
  fi
  for d in "${SDI_DEVICES[@]}"; do
    val=$(sdi_f "device.$d" absent)
    if [[ $val = absent || $val = not-char-device ]]; then missing+=" $d"; fi
  done
  [[ -z $missing ]] || sdi_add cb "device node(s) missing or not character devices:$missing"
  opts=$(sdi_f docker.security_options '')
  if [[ $opts == *name=rootless* ]]; then sdi_add cu 'the system dockerd is rootless; the validated private daemon was rootful'; fi
  if [[ $opts == *name=userns* ]]; then sdi_add cu 'the system dockerd uses user-namespace remapping; never validated with the Tegra device nodes'; fi

  # Route 1: docker run --runtime nvidia
  b1=$cb
  u1=$cu
  if [[ -z $(sdi_f docker.runtime.nvidia) ]]; then
    sdi_add b1 "no runtime named 'nvidia' is registered in the running dockerd (docker info lists: ${names:-none})"
  else
    case $(sdi_f nvidia_runtime.state absent) in
      executable-secure) ;;
      executable-insecure) sdi_add b1 "the nvidia runtime path ($(sdi_f docker.runtime.nvidia)) or a parent directory is not root-owned or is group/world-writable: a root daemon would execute it" ;;
      not-executable) sdi_add b1 "the registered nvidia runtime path ($(sdi_f docker.runtime.nvidia)) is not an executable file" ;;
      bare-name) sdi_add u1 "the nvidia runtime is a bare name ($(sdi_f docker.runtime.nvidia)) resolved through dockerd's PATH; its owner and writability were not checked" ;;
      *) sdi_add u1 'the nvidia runtime path could not be checked' ;;
    esac
  fi

  # Route 2: docker run --runtime nvidia --gpus all  (needs route 1 plus the --gpus device driver)
  b2=$b1
  u2=$u1
  case $(sdi_f dockerd.path_hook unreadable) in
    none) sdi_add b2 "nvidia-container-runtime-hook is not on the running dockerd's PATH ($(sdi_f dockerd.env_path)): docker registers the --gpus device driver only when it finds that hook at daemon START (a restart, not a reload, is needed after it is installed)" ;;
    unreadable) sdi_add u2 "the running dockerd's PATH could not be read, so the --gpus driver registration is unknown" ;;
    *)
      hookm=$(sdi_f dockerd.hook_mtime_epoch '')
      started=$(sdi_f dockerd.start_epoch unknown)
      if [[ $hookm =~ ^[0-9]+$ && $started =~ ^[0-9]+$ ]]; then
        if [[ $hookm -gt $started ]]; then
          sdi_add b2 "the hook on dockerd's PATH is newer than the running dockerd: it started before the hook existed and has not registered --gpus (restart required)"
        fi
      else
        sdi_add u2 'cannot compare the hook file time with the dockerd start time'
      fi
      ;;
  esac
  cdi_hook=$(sdi_f dockerd.path_cdi_hook none)
  if [[ $cdi_hook != none && $cdi_hook != unreadable ]]; then
    if [[ $cdi_hook == "$SDI_PREFIX_BASE/1.20.1/docker-hook-bin/nvidia-cdi-hook" &&
          $(sdi_f docker.cdi_devices unknown) == 'nvidia.com/gpu=0 nvidia.com/gpu=all' ]]; then
      cdi_ready=1
    else
      sdi_add u2 'CDI hook is present but the hook path or live CDI registry differs from the Xavier installation'
    fi
  fi
  if [[ $(sdi_f dockerd.env_ctk_config unreadable) = no ]]; then
    sdi_add u2 'the running dockerd has no NVIDIA_CTK_CONFIG_FILE_PATH: the hook injected for --gpus would read /etc/nvidia-container-runtime/config.toml; only a private csv-mode config was validated'
  fi

  # Route 3: docker run --gpus all  (no --runtime)
  if [[ $(sdi_f docker.default_runtime unknown) = runc ]] && ((cdi_ready)); then
    b3=$cb
    u3=$cu
  elif [[ $(sdi_f docker.default_runtime unknown) = nvidia ]]; then
    b3=$b2
    u3=$u2
    sdi_add u3 'default-runtime is nvidia, so a plain --gpus all would go through the NVIDIA runtime: never tested, and it changes every container on the system'
  else
    sdi_add b3 "UNSUPPORTED in CSV mode: without --runtime nvidia NVIDIA's hook refuses --gpus (validated negative control control-gpus-runc); default runtime is '$(sdi_f docker.default_runtime unknown)'"
  fi

  # Plan precondition: the restart-free registration of the nvidia runtime (docs: SYSTEM_INTEGRATION.md, stage 1).
  [[ $(sdi_f docker.service unknown) = active ]] || sdi_add pb "docker.service is $(sdi_f docker.service unknown)"
  [[ $(sdi_f docker.reachable no) = yes ]] || sdi_add pb 'the system dockerd cannot be queried'
  [[ $(sdi_f docker.service.has_exec_reload no) = yes ]] || sdi_add pb 'docker.service defines no ExecReload: a SIGHUP reload would have to be sent by hand'
  [[ $(sdi_f dockerd.flag_add_runtime no) = no ]] || sdi_add pb 'dockerd runs with --add-runtime: a daemon.json "runtimes" entry would conflict and the reload would be rejected'
  [[ $(sdi_f dockerd.flag_config_file no) = no ]] || sdi_add pb 'dockerd runs with --config-file: the plan edits only the default /etc/docker/daemon.json'
  [[ $(sdi_f dockerd.flag_default_runtime no) = no ]] || sdi_add pb 'dockerd runs with --default-runtime: reload of default-runtime would conflict (the plan does not set it, but review)'
  [[ $(sdi_f daemon_json.mentions.nvidia no) = no ]] || sdi_add pb '/etc/docker/daemon.json already mentions "nvidia": merge by hand'
  [[ $(sdi_f docker.runtime.nvidia) = '' ]] || sdi_add pb "an 'nvidia' runtime is already registered ($(sdi_f docker.runtime.nvidia))"
  [[ $(sdi_f sidebyside.versions absent) = absent ]] || sdi_add pb "$SDI_PREFIX_BASE already exists ($(sdi_f sidebyside.versions)): the plan never reuses or overwrites it"

  printf 'userland=%s docker=%s %s default-runtime=%s cgroup-driver=%s live-restore=%s containers-running=%s\n' \
    "$(sdi_f userland absent)" "$(sdi_f docker.service unknown)" "$(sdi_f docker.server_version unknown)" "$(sdi_f docker.default_runtime unknown)" \
    "$(sdi_f docker.cgroup_driver unknown)" "$(sdi_f docker.live_restore unknown)" "$(sdi_f docker.containers_running unknown)"
  sdi_show_route runtime-nvidia 'container started with --runtime nvidia' "$b1" "$u1"
  sdi_show_route gpus-all-with-runtime-nvidia 'container started with --runtime nvidia --gpus all' "$b2" "$u2"
  sdi_show_route gpus-all-plain 'container started with --gpus all and no --runtime' "$b3" "$u3"
  if [[ -n $pb ]]; then
    printf 'PLAN stage1-reload NOT-READY   (restart-free registration of the nvidia runtime)\n  not ready because:\n%s' "$pb"
  else
    printf 'PLAN stage1-reload READY   (restart-free registration of the nvidia runtime; nothing has been changed)\n'
  fi
  cat <<'EOF'
LEGEND: PREREQ-MET = prerequisites match the validated PRIVATE-daemon configuration. It is NOT proof that the system daemon works.
NOT CLAIMED: no container was started and no GPU was used; configuration and files were only read. Differences from the validated private
daemon that this report cannot see: containerd (the private daemon used an embedded one), data-root and storage, bridge/firewall state,
cgroup parent, and whether Docker accepts the registered runtime path at container start. A functional claim needs a container run
against the system daemon (SYSTEM_INTEGRATION.md, "Open verification gap").
EOF
}

sdi_usage() {
  echo 'usage: system_docker_integration_board.sh facts | assess [--require ROUTE_ID]' >&2
  echo "ROUTE_ID: ${SDI_ROUTES[*]} (gpus-all-plain is never PREREQ-MET in CSV mode)" >&2
  exit 2
}

sdi_main() {
  local mode=${1:-} require='' t r known=0
  [[ -n $mode ]] || sdi_usage
  shift
  case $mode in
    facts) [[ $# -eq 0 ]] || sdi_usage ;;
    assess)
      if [[ $# -gt 0 ]]; then
        [[ $# -eq 2 && $1 = --require ]] || sdi_usage
        require=$2
        for r in "${SDI_ROUTES[@]}"; do if [[ $r = "$require" ]]; then known=1; fi; done
        [[ $known -eq 1 ]] || sdi_usage
      fi
      ;;
    *) sdi_usage ;;
  esac
  [[ $EUID = 0 ]] || die "must run as root (it reads the dockerd process entries and queries the system docker socket)"
  for t in "${SDI_NEED_TOOLS[@]}"; do command -v "$t" >/dev/null || die "required tool missing: $t"; done
  sdi_report "$mode" "$require"
}

# sdi_report MODE REQUIRE: prints the facts (and for MODE assess the verdicts); returns 3 when REQUIRE names a route that is not PREREQ-MET.
sdi_report() {
  local mode=$1 require=$2 facts
  facts=$(sdi_collect_facts)
  printf '== FACTS (read-only; file contents and secrets are never printed; capture before and after any board change) ==\n%s\n' "$facts"
  if [[ $mode = assess ]]; then
    printf '== ASSESSMENT (derived from the facts above; nothing was run in a container) ==\n'
    sdi_assess <<<"$facts"
    if [[ -n $require && ${SDI_VERDICT[$require]} != PREREQ-MET ]]; then
      printf 'REQUIRED ROUTE %s is %s: exiting 3\n' "$require" "${SDI_VERDICT[$require]}"
      return 3
    fi
  fi
  return 0
}

if [[ ${XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY:-} != 1 ]]; then
  # stdin is the script itself under `bash -s`: nothing below may read it.
  sdi_main "$@" </dev/null
  exit $?
fi
