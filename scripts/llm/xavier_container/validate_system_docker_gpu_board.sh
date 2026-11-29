#!/usr/bin/env bash
# Purpose: board half of the SYSTEM-daemon functional validation of a registered NVIDIA runtime (run as root by validate_system_docker_gpu.sh).
# Why: validate_docker_gpu_board.sh proved `--runtime nvidia [--gpus ...]` only in a PRIVATE dockerd; check_system_docker_integration.sh only
#   reports prerequisites ("PREREQ-MET" is not a pass). This runs the SAME probe workload (real CUDA 12.6 sm_72 kernel, 64 MiB GPU memory)
#   against the already running SYSTEM dockerd, after the owner has registered the `nvidia` runtime (SYSTEM_INTEGRATION.md, stage 1).
# What it does, in this order; every step before "gate passed" creates nothing:
#   1. REFUSES (exit 4) unless: root/aarch64/r36/cgroup v2/CUDA/devices are as validated; the system dockerd is reachable, answers a
#      `runtime-nvidia` assessment of PREREQ-MET (registered, root-owned, not group/world-writable; not rootless/userns), has a `runc` runtime,
#      runs NO container (running, paused or restarting: it never runs next to unrelated workloads), has no stale resources of an earlier
#      run of this script (label $SV_LABEL), and no other GPU device holder unless --allow-desktop explicitly permits the three known desktop
#      executables. Free space is checked in /var/tmp and Docker's data root. `--require-gpus` demands the `--gpus` route (exit 3 otherwise).
#   2. takes the shared GPU/build lock and thermal/RAM guard (start < 70 C, abort
#      >= 75 C or RAM >= 92 %), then records the full facts and a docker object inventory (images, containers, networks, volumes).
#   3. compiles the probe with the host CUDA 12.6 toolchain, runs it once on the host (baseline) and builds the same registry-free image from
#      its ldd closure (docker import; no network, no pull, no pacman, no toolkit download: the runtime is the one already registered).
#      The image is tagged $SV_IMAGE_REPO:<random> and carries the run's ownership label.
#   4. runs the cases, each as an unprivileged, network-less (`--network none`: docker0 and the firewall are never involved), read-only,
#      capability-less, no-new-privileges container with pids/cpu/memory limits, a bounded json-file log and a per-run name and label:
#        runtime-nvidia           --runtime nvidia NVIDIA_VISIBLE_DEVICES=all                 PROBE PASS
#        runtime-nvidia-device0   --runtime nvidia NVIDIA_VISIBLE_DEVICES=0 (explicit device) PROBE PASS
#        control-runc             --runtime runc: CUDA error 34/35/100 inside the probe (NEGATIVE CONTROL against real CUDA)
#        control-nvidia-void      NVIDIA_VISIBLE_DEVICES=void: GPU nodes absent and CUDA error 34/35/100
#        control-bad-device-env   NVIDIA_VISIBLE_DEVICES=99: the runtime rejects the container ("unsupported device id: 99")
#      and only when the `--gpus` route is PREREQ-MET (hook on dockerd's PATH at its start, CDI hook off it, private csv config):
#        gpus-all / gpus-device0  --runtime nvidia --gpus all | device=0                      PROBE PASS
#        control-gpus-runc        --gpus all WITHOUT --runtime nvidia: NVIDIA's hook refuses
#        control-bad-device-gpus  --gpus device=99: rejected
#      Otherwise the `--gpus` cases are reported as NOT RUN with the reason and the result is labelled runtime-route-only.
#      The runtime's own log is not available on the system daemon (the installed config has no debug log and must not be changed here), so
#      the REASON of a negative control must appear in docker's output or in the docker/containerd journal lines naming that container's
#      id; a control whose reason cannot be attributed FAILS (it is never accepted as "failed somehow").
#   5. removes ONLY what this run created and can prove it created (label == this run's random token and the per-run name for containers;
#      label, tag and image id for the image; its marker-checked directory), then compares: the full facts (daemon.json hash, runtimes,
#      MainPID, NRestarts, link names, docker0 ifindex, ip_forward, nft hash, ...) and the docker object inventory must be IDENTICAL to
#      before, and the kernel log must have no new error lines.
# It never: restarts or reloads docker/containerd, writes /etc, changes daemon settings, default runtime, networks, iptables/nft/sysctl or
# the board's power/boot/kernel-module state, pulls or pushes an image, prunes anything, or touches a container/image it did not create.
# A SIGKILL, power loss or a killed sudo/sshd leaves the owned container(s)/image/directory behind: the next run refuses (stale label) and
# lists them; remove them by hand after inspecting them (there is deliberately no cleanup mode: guessing ownership is unsafe).
# Usage (root): validate_system_docker_gpu_board.sh preflight [--require-gpus]
#               validate_system_docker_gpu_board.sh run PROBE_SOURCE_BASE64 --confirm-system-daemon [--require-gpus]
#   Exit: 0 PASS; 1 a check failed; 2 usage; 3 --require-gpus not PREREQ-MET; 4 refused (unsafe or unmet prerequisite, nothing created).
# It is delivered together with validate_docker_gpu_board.sh and system_docker_integration_board.sh in ONE stdin stream (their helpers
# judge_case, inspect_ok, build_image and sdi_collect_facts/sdi_assess are reused, not copied); sourcing it loads them from its own directory.
# Offline tests: XAVIER_SYSTEM_VALIDATION_SOURCE_ONLY=1 sourcing defines the functions without running main (selftest_system_validation.sh).
# Owner: Xavier OS.
set -euo pipefail
umask 022
export LC_ALL=C

# The helpers arrive in the same stream (launcher) or are sourced from this directory (offline tests).
if ! declare -F judge_case sdi_assess >/dev/null 2>&1; then
  sv_here=$(cd "$(dirname "${BASH_SOURCE[0]:-}")" 2>/dev/null && pwd) || { echo 'FAIL: helpers are not loaded and this script has no directory to load them from' >&2; exit 1; }
  export XAVIER_DOCKER_GPU_SOURCE_ONLY=1 XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY=1
  . "$sv_here/validate_docker_gpu_board.sh"
  . "$sv_here/system_docker_integration_board.sh"
  unset sv_here XAVIER_DOCKER_GPU_SOURCE_ONLY XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY
fi

readonly SV_LABEL=xavier.system-docker-gpu-validation
readonly SV_NAME_PREFIX=xavier-sysgpu
readonly SV_IMAGE_REPO=xavier-system-docker-gpu-validation/probe
readonly SV_STAGE_BASE=/var/tmp/xavier-system-docker-gpu-validation
# The same lock every other GPU/build job on this board takes (build_pytorch_cuda126.sh, validate_docker_gpu_board.sh, ...).
readonly SV_LOCK=/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock
readonly SV_LOCK_WAIT=900
readonly SV_START_MC=70000
readonly SV_ABORT_MC=75000
readonly SV_RAM_MAX_PCT=92
readonly SV_MIN_FREE_BYTES=$((2 * 1024 * 1024 * 1024))
readonly SV_CASE_TIMEOUT=180
readonly SV_NEED_TOOLS=(
  docker dockerd containerd-shim-runc-v2 runc nice xavier-cuda-12.6-env ldd readelf timeout awk sha256sum tar base64 dmesg journalctl
  flock mktemp stat df sed grep sort comm cut find date seq sleep readlink uname tail install cmp diff pgrep findmnt
)

# Plain assignments (never taken from the environment); the self-test points them at fixtures or recorders.
SV_SYSFS=/sys
SV_CASE_FN=sv_run_case
SV_GPUS=0
SV_ALLOW_DESKTOP=0
SV_FACTS=''
SV_PREFIX=''
SV_IMAGE=''
SV_IMAGE_ID=''
TEMP_MC=0
RAM_PCT=-1
# STAGE, TOKEN, MARKER, FAILS, JUDGE_MSG, own_dir, make_run_dir, own_mounts, build_image, judge_case, inspect_ok come from
# validate_docker_gpu_board.sh; RUN stays empty (this run has no second directory).

sv_refuse() { printf 'REFUSED: %s\n' "$*" >&2; exit 4; }

# --- pure helpers (no board access; exercised offline by selftest_system_validation.sh) ---------------------------------------------------

# sv_fact FACTS KEY: the value of KEY in key=value lines ('' when absent); a later assignment wins, as in sdi_assess.
sv_fact() { awk -v k="$2" 'index($0, k "=") == 1 { v = substr($0, length(k) + 2); f = 1 } END { if (f) print v }' <<<"$1"; }

# sv_verdict ASSESSMENT_TEXT ROUTE_ID: the verdict word of "ROUTE ID VERDICT".
sv_verdict() { awk -v id="$2" '$1 == "ROUTE" && $2 == id { print $3; exit }' <<<"$1"; }

# sv_gate REQUIRE_GPUS(0|1) FACTS ASSESSMENT: decides from the facts alone (no board access). Prints one "REFUSED:" line per reason on
# stdout. Sets SV_GPUS=1 when the `--gpus` cases may run. Returns 0 (go), 3 (--require-gpus and the route is not PREREQ-MET) or 4 (refuse).
sv_gate() {
  local require=$1 facts=$2 text=$3 v n refused=0 gv
  SV_GPUS=0
  if [[ $(sv_verdict "$text" gpus-all-plain) == PREREQ-MET ]]; then
    echo 'REFUSED: these controls assume CSV-only Docker; use validate_ubuntu_gpu.sh --confirm-system-daemon --require-cdi'
    return 4
  fi
  v=$(sv_verdict "$text" runtime-nvidia)
  if [[ $v != PREREQ-MET ]]; then
    printf 'REFUSED: route runtime-nvidia is %s, not PREREQ-MET (see the assessment above); this run only exercises a registered, secure nvidia runtime\n' "${v:-missing}"
    refused=1
  fi
  [[ $(sv_fact "$facts" docker.reachable) = yes ]] || { echo 'REFUSED: the system dockerd cannot be queried'; refused=1; }
  [[ $(sv_fact "$facts" docker.service) = active ]] || { echo "REFUSED: docker.service is '$(sv_fact "$facts" docker.service)', not active"; refused=1; }
  n=$(sv_fact "$facts" docker.containers_running)
  if ! [[ $n =~ ^[0-9]+$ ]]; then
    echo 'REFUSED: cannot determine how many containers are running'
    refused=1
  elif ((n != 0)); then
    echo "REFUSED: $n container(s) are running on the system dockerd; this run never starts a GPU workload next to unrelated active containers"
    refused=1
  fi
  [[ -n $(sv_fact "$facts" docker.runtime.runc) ]] || { echo "REFUSED: the system dockerd has no 'runc' runtime (the negative controls need it)"; refused=1; }
  ((refused == 0)) || return 4
  gv=$(sv_verdict "$text" gpus-all-with-runtime-nvidia)
  if [[ $gv = PREREQ-MET ]]; then
    SV_GPUS=1
  elif [[ $require = 1 ]]; then
    printf 'REFUSED: --require-gpus: route gpus-all-with-runtime-nvidia is %s, not PREREQ-MET (the --gpus device driver needs the hook on dockerd'"'"'s PATH at its START)\n' "${gv:-missing}"
    return 3
  fi
  return 0
}

# sv_sensor_ok TEMP_MC RAM_PCT LIMIT_MC: both readings valid and below their limits (a failed read is never "safe").
sv_sensor_ok() { (($1 > 0 && $1 < $3 && $2 >= 0 && $2 < SV_RAM_MAX_PCT)); }

# sv_read_sensors: sets TEMP_MC (hottest thermal zone, millidegrees C; 0 when unreadable) and RAM_PCT (used memory %, -1 when unreadable).
sv_read_sensors() {
  local f value max=0
  for f in "$SV_SYSFS"/class/thermal/thermal_zone*/temp; do
    [[ -r $f ]] || continue
    value=$(<"$f") || continue
    if [[ $value =~ ^[0-9]+$ ]] && ((value > max)); then max=$value; fi
  done
  TEMP_MC=$max
  RAM_PCT=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; h=1} END{if (t>0 && h) print int((t-a)*100/t); else print -1}' "$PROC_ROOT/meminfo")
}

# sv_owned_line_ok "<name> <label>" (as `docker inspect` prints it): "/<prefix>-<case>" carrying THIS run's token.
sv_owned_line_ok() {
  local re="^/${SV_PREFIX}-[a-z0-9-]+ ${TOKEN}\$"
  [[ -n $SV_PREFIX && -n $TOKEN && $1 =~ $re ]]
}

# --- case table ------------------------------------------------------------------------------------------------------------------------------
# Every case goes through "$SV_CASE_FN NAME EXPECT RUNTIME DEVICE_REQUEST_REGEX WHY_REGEX PROBE_ARG -- docker-run-args..." (the self-test
# replaces SV_CASE_FN with a recorder). The `--gpus` cases exist only when SV_GPUS=1. Negative controls check the actual CUDA failure;
# the void case additionally verifies that the GPU device nodes are absent.
sv_run_cases() {
  local fn=$SV_CASE_FN
  "$fn" runtime-nvidia pass nvidia "$REQ_NONE" '' '' -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all -e NVIDIA_DRIVER_CAPABILITIES=compute,utility
  "$fn" runtime-nvidia-device0 pass nvidia "$REQ_NONE" '' '' -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=0 -e NVIDIA_DRIVER_CAPABILITIES=compute,utility
  "$fn" control-runc cuda-fail runc "$REQ_NONE" '' --host -- --runtime runc -e NVIDIA_VISIBLE_DEVICES=all
  "$fn" control-nvidia-void cuda-fail nvidia "$REQ_NONE" 'GPU DEVICE NODES ABSENT' --expect-no-gpu -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=void
  "$fn" control-bad-device-env reject nvidia "$REQ_NONE" 'unsupported device id: 99' --host -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=99
  if ((SV_GPUS)); then
    "$fn" gpus-all pass nvidia "$REQ_ALL" '' '' -- --runtime nvidia --gpus all
    "$fn" gpus-device0 pass nvidia "$REQ_DEV0" '' '' -- --runtime nvidia --gpus device=0
    "$fn" control-gpus-runc reject runc "$REQ_ALL" "$HOOK_REJECT_RE" --host -- --runtime runc --gpus all
    "$fn" control-bad-device-gpus reject nvidia "$REQ_DEV99" 'unsupported device id: 99' --host -- --runtime nvidia --gpus device=99
  else
    printf 'CASES NOT RUN: gpus-all, gpus-device0, control-gpus-runc, control-bad-device-gpus (route gpus-all-with-runtime-nvidia is not PREREQ-MET on the running dockerd)\n'
  fi
}

# --- board access ----------------------------------------------------------------------------------------------------------------------------

sv_gpu_holders() {
  find /proc -maxdepth 3 -path '/proc/[0-9]*/fd/*' \( -lname '/dev/nvmap' -o -lname '/dev/nvhost-*' -o -lname '/dev/nvgpu/*' \) 2>/dev/null |
    awk -F/ '{print $3}' | sort -un || true
}

# Everything docker-side that this run must leave exactly as it found it. Compared before/after.
sv_inventory() {
  local images containers networks volumes
  images=$(sdi_docker images -aq --no-trunc) || die 'cannot list images'
  containers=$(sdi_docker ps -aq --no-trunc) || die 'cannot list containers'
  networks=$(sdi_docker network ls -q --no-trunc) || die 'cannot list networks'
  volumes=$(sdi_docker volume ls -q) || die 'cannot list volumes'
  printf 'images: %s\ncontainers: %s\nnetworks: %s\nvolumes: %s\n' \
    "$(sort <<<"$images" | tr '\n' ' ')" "$(sort <<<"$containers" | tr '\n' ' ')" "$(sort <<<"$networks" | tr '\n' ' ')" "$(sort <<<"$volumes" | tr '\n' ' ')"
}

sv_stale_resources() {
  local c i d
  c=$(sdi_docker ps -aq --no-trunc --filter "label=$SV_LABEL") || sv_refuse 'cannot list containers'
  i=$(sdi_docker images -aq --no-trunc --filter "label=$SV_LABEL") || sv_refuse 'cannot list images'
  if [[ -n $c || -n $i ]]; then
    sv_refuse "resources of an earlier run of this script exist (label $SV_LABEL): containers: ${c:-none}; images: ${i:-none}. Inspect them (docker inspect) and remove them by hand; this script never removes what it cannot prove it created in THIS run"
  fi
  d=$(find /var/tmp -maxdepth 1 -name "${SV_STAGE_BASE##*/}.*" 2>/dev/null | tr '\n' ' ' || true)
  [[ -z $d ]] || echo "NOTE: leftover directories of earlier runs exist and are not touched: $d"
  return 0
}

sv_desktop_holders_only() {
  local pid exe
  for pid in $1; do
    [[ $pid =~ ^[0-9]+$ ]] || return 1
    exe=$(readlink -f "/proc/$pid/exe") || return 1
    case $exe in
      /usr/bin/Hyprland|/usr/bin/Xwayland|/usr/lib/xdg-desktop-portal-hyprland) ;;
      *) return 1 ;;
    esac
    sdi_path_secure "$exe" || return 1
  done
}

# Prerequisites that need the board (tools, files, docker queries). Refuses (exit 4) before anything is created.
sv_host_prereqs() {
  local t root avail holders running
  [[ $EUID = 0 ]] || sv_refuse 'must run as root'
  [[ $(uname -m) = aarch64 ]] || sv_refuse "not aarch64: $(uname -m)"
  for t in "${SV_NEED_TOOLS[@]}" "${SDI_NEED_TOOLS[@]}"; do command -v "$t" >/dev/null || sv_refuse "required tool missing: $t"; done
  [[ $(stat -fc %T /sys/fs/cgroup) = cgroup2fs ]] || sv_refuse 'cgroup v2 required'
  [[ -e $NVDIR/libcuda.so.1 ]] || sv_refuse "$NVDIR/libcuda.so.1 missing"
  [[ -x /usr/local/cuda-12.6/bin/nvcc ]] || sv_refuse 'CUDA 12.6 toolkit missing'
  [[ -x /usr/bin/runc ]] || sv_refuse '/usr/bin/runc missing (the NVIDIA runtime is pinned to it)'
  avail=$(df --output=avail -B1 /var/tmp | tail -n 1)
  ((avail > SV_MIN_FREE_BYTES)) || sv_refuse 'less than 2 GiB free in /var/tmp'
  root=$(sdi_docker info --format '{{.DockerRootDir}}') || sv_refuse 'the system dockerd cannot be queried'
  [[ -d $root ]] || sv_refuse "docker data root '$root' is not a directory on this host"
  avail=$(df --output=avail -B1 "$root" | tail -n 1)
  ((avail > SV_MIN_FREE_BYTES)) || sv_refuse "less than 2 GiB free in docker's data root $root"
  running=$(sdi_docker ps -q --filter status=running --filter status=paused --filter status=restarting) || sv_refuse 'cannot list containers'
  [[ -z $running ]] || sv_refuse "active container(s) exist on the system dockerd: $(echo $running); this run never starts a GPU workload next to unrelated containers"
  holders=$(sv_gpu_holders)
  if [[ -n $holders ]]; then
    if ((SV_ALLOW_DESKTOP)) && sv_desktop_holders_only "$holders"; then
      echo "WARNING: desktop processes hold GPU devices (pid $(echo $holders)); this run is concurrent and kernel-log errors cannot be attributed solely to the test"
    else
      sv_refuse "other process(es) hold Tegra GPU device nodes open (pid $(echo $holders)): only the explicitly allowed desktop processes may coexist"
    fi
  fi
  sv_stale_resources
}

# preflight REQUIRE_GPUS: every refusal, no resource created. Sets SV_FACTS and SV_GPUS; exits 3/4 on refusal.
sv_preflight() {
  local require=$1 text t rc=0 more
  [[ $EUID = 0 ]] || sv_refuse 'must run as root'
  for t in "${SDI_NEED_TOOLS[@]}"; do command -v "$t" >/dev/null || sv_refuse "required tool missing: $t"; done
  SV_FACTS=$(sdi_collect_facts)
  printf '== FACTS before (read-only; the same facts as check_system_docker_integration.sh) ==\n%s\n' "$SV_FACTS"
  text=$(sdi_assess <<<"$SV_FACTS")
  printf '== ASSESSMENT (prerequisites only; nothing has run in a container yet) ==\n%s\n' "$text"
  sv_gate "$require" "$SV_FACTS" "$text" || rc=$?
  if ((rc != 0)); then printf 'preflight: exiting %s\n' "$rc"; exit "$rc"; fi
  sv_host_prereqs
  if ((SV_GPUS)); then more=' + --gpus route (4)'; else more='; --gpus route NOT RUN (not PREREQ-MET)'; fi
  printf 'gate passed: cases to run: runtime route (5)%s\n' "$more"
}

# --- ownership and cleanup -------------------------------------------------------------------------------------------------------------------

# sv_container_owned ID_OR_NAME: the container carries THIS run's label token AND its per-run name.
sv_container_owned() {
  local got
  got=$(sdi_docker inspect --format "{{.Name}} {{index .Config.Labels \"$SV_LABEL\"}}" "$1" 2>/dev/null) || return 1
  sv_owned_line_ok "$got"
}

sv_rm_container() { # ID_OR_NAME
  sv_container_owned "$1" || die "container $1 is not one this run created (label/name mismatch); refusing to remove it"
  sdi_docker rm -f "$1" >/dev/null || die "cannot remove container $1; preserving the run directory"
}

# Removes only what this run created and can still prove it created: containers by label token + per-run name, the image by tag, label token
# and recorded id, and the marker-checked directory. Idempotent. A mismatch dies and preserves everything that is left.
sv_cleanup() {
  local ids id got gid glab
  [[ -n $TOKEN ]] || return 0
  ids=$(sdi_docker ps -aq --no-trunc --filter "label=$SV_LABEL=$TOKEN") || die 'cannot list this run'"'"'s containers; preserving everything'
  for id in $ids; do sv_rm_container "$id"; done
  if [[ -n $SV_IMAGE ]] && got=$(sdi_docker image inspect --format "{{.Id}} {{index .Config.Labels \"$SV_LABEL\"}}" "$SV_IMAGE" 2>/dev/null); then
    read -r gid glab <<<"$got"
    [[ $glab = "$TOKEN" && ( -z $SV_IMAGE_ID || $gid = "$SV_IMAGE_ID" ) ]] ||
      die "image $SV_IMAGE is not the one this run imported (label or id mismatch); refusing to remove it"
    sdi_docker image rm "$SV_IMAGE" >/dev/null || die "cannot remove image $SV_IMAGE; preserving the run directory"
  fi
  if [[ -n $STAGE && -e $STAGE ]]; then
    own_dir "$STAGE" || die "$STAGE failed the ownership check (owner, mode 0700, marker); refusing to touch it"
    [[ -z $(own_mounts) ]] || die "mounts remain under $STAGE: $(own_mounts | tr '\n' ' ')"
    rm -rf --one-file-system -- "$STAGE" || die "cannot remove $STAGE"
  fi
  return 0
}

sv_verify_clean() {
  [[ -z $(sdi_docker ps -aq --filter "label=$SV_LABEL=$TOKEN") ]] || die 'a container of this run still exists'
  if sdi_docker image inspect "$SV_IMAGE" >/dev/null 2>&1; then die "image $SV_IMAGE still exists"; fi
  [[ ! -e $STAGE ]] || die "$STAGE still exists"
  if pgrep -f -- "$STAGE/" >/dev/null; then die "processes still reference the stage: $(pgrep -af -- "$STAGE/")"; fi
  log "clean: no container, image, directory, mount or process left by this run"
}

sv_on_exit() {
  local rc=$?
  trap '' INT TERM HUP PIPE # cleanup must not be interrupted half-way
  trap - EXIT
  if [[ -n $TOKEN ]]; then sv_cleanup || rc=1; fi
  exit "$rc"
}

# --- the run ---------------------------------------------------------------------------------------------------------------------------------

sv_import_image() {
  if sdi_docker image inspect "$SV_IMAGE" >/dev/null 2>&1; then die "image $SV_IMAGE already exists; refusing to use it"; fi
  sdi_docker import \
    --change "LABEL $SV_LABEL=$TOKEN" \
    --change 'ENV LD_LIBRARY_PATH=/opt/xavier-docker-gpu/lib:/usr/lib/aarch64-linux-gnu/nvidia' \
    --change 'ENTRYPOINT ["/opt/xavier-docker-gpu/probe"]' \
    "$STAGE/build/rootfs.tar" "$SV_IMAGE" >/dev/null
  SV_IMAGE_ID=$(sdi_docker image inspect --format '{{.Id}}' "$SV_IMAGE")
  [[ $SV_IMAGE_ID =~ ^sha256:[0-9a-f]{64}$ ]] || die "unexpected image id '$SV_IMAGE_ID'"
  log "imported $SV_IMAGE as $SV_IMAGE_ID"
}

# sv_case_evidence SINCE_EPOCH CONTAINER_ID: the docker/containerd journal lines that name this container's id (its stand-in for the
# NVIDIA runtime log of the private daemon, which the system daemon does not write).
sv_case_evidence() {
  [[ $2 =~ ^[0-9a-f]{64}$ ]] || return 0
  journalctl --no-pager -o cat -u docker.service -u containerd.service --since "$(date -d "@$1" '+%Y-%m-%d %H:%M:%S')" 2>/dev/null |
    grep -F -- "$2" | cut -c1-600 | head -n 80 || true
}

# sv_run_case NAME EXPECT(pass|cuda-fail|reject) RUNTIME DEVICE_REQUEST_REGEX WHY_REGEX PROBE_ARG('' or --host) -- docker-run-args...
sv_run_case() {
  local name=$1 expect=$2 runtime=$3 reqre=$4 why=$5 probe=$6 cname out ev id line t0 rc=0
  shift 6
  [[ ${1:-} = -- ]] || die "sv_run_case $name: missing -- before the docker arguments"
  shift
  cname=$SV_PREFIX-$name
  t0=$(date +%s)
  out=$(timeout "$SV_CASE_TIMEOUT" env -u DOCKER_HOST -u DOCKER_CONTEXT DOCKER_CONFIG=/nonexistent-xavier-sdi docker -H unix:///var/run/docker.sock \
    run --name "$cname" --label "$SV_LABEL=$TOKEN" --network none --read-only --cap-drop ALL \
    --security-opt no-new-privileges --pids-limit 64 --cpus 2 --memory 2g \
    --log-driver json-file --log-opt max-size=1m --log-opt max-file=1 --pull never "$@" "$SV_IMAGE" ${probe:+"$probe"} 2>&1) || rc=$?
  sleep 1 # let journald take the daemon's lines for this container
  id=$(sdi_docker inspect --format '{{.Id}}' "$cname" 2>/dev/null || true)
  ev=$(sv_case_evidence "$t0" "$id")
  printf '%s\n' "$out" | sed "s/^/  [$name] /"
  if [[ -n $ev ]]; then printf '%s\n' "$ev" | sed "s/^/  [$name daemon-journal] /"; fi
  if line=$(sdi_docker inspect --format 'runtime={{.HostConfig.Runtime}} network={{.HostConfig.NetworkMode}} privileged={{.HostConfig.Privileged}} readonly={{.HostConfig.ReadonlyRootfs}} devices={{json .HostConfig.Devices}} deviceRequests={{json .HostConfig.DeviceRequests}}' "$cname" 2>/dev/null); then
    printf '  [%s] exit=%s inspect: %s\n' "$name" "$rc" "$line"
    sv_rm_container "$cname"
    if inspect_ok "$line" "$runtime" "$reqre"; then
      pass_check "$name: docker configuration is runtime=$runtime, unprivileged, no network, read-only rootfs, no --device mappings, expected device request"
    else
      fail_check "$name: docker inspect does not match runtime=$runtime / device request /$reqre/"
    fi
  else
    printf '  [%s] exit=%s: docker created no container\n' "$name" "$rc"
    fail_check "$name: docker created no container (every case here fails at container start, not at create)"
  fi
  if judge_case "$expect" "$rc" "$out" "$ev" "$why"; then pass_check "$name ($JUDGE_MSG)"; else fail_check "$name ($JUDGE_MSG)"; fi
}

# Inputs of this run that the check can be reproduced or challenged by: the system runtime that was exercised (the helper record_inputs
# prints the binaries, versions and GPU users).
sv_record_system_runtime() {
  local rt
  rt=$(sv_fact "$SV_FACTS" docker.runtime.nvidia)
  printf '  system nvidia runtime: %s -> %s sha256 %s\n' "$rt" "$(readlink -f "$rt")" "$(sha256sum "$rt" | cut -d' ' -f1)"
  if [[ $(head -c 2 "$rt") = '#!' ]]; then
    printf '  system runtime wrapper (first 20 lines):\n'
    head -n 20 "$rt" | sed 's/^/    | /'
  fi
}

sv_main() {
  local mode=$1 b64=$2 require=$3 before_inv after_inv after_facts k0 k1 suffix
  trap sv_on_exit EXIT
  trap 'exit 130' INT TERM HUP
  trap 'exit 141' PIPE
  sv_preflight "$require"
  [[ $mode = run ]] || { echo 'RESULT PREFLIGHT OK: all refusal checks passed; nothing was created or run.'; return 0; }
  # Everything this run creates gets a fresh random name; nothing pre-existing is ever adopted, stopped or deleted.
  read -r TOKEN </proc/sys/kernel/random/uuid
  STAGE=$(make_run_dir "$SV_STAGE_BASE")
  suffix=${STAGE##*.}
  SV_PREFIX=$SV_NAME_PREFIX-${suffix,,}
  SV_IMAGE=$SV_IMAGE_REPO:${suffix,,}
  log "this run owns directory $STAGE, image $SV_IMAGE and containers named $SV_PREFIX-* (label $SV_LABEL=$TOKEN); it removes only those on exit."
  log "after a SIGKILL they stay behind: inspect them, then remove them by hand (there is deliberately no automatic cleanup mode)."
  record_inputs
  sv_record_system_runtime
  before_inv=$(sv_inventory)
  log 'docker inventory before:'; printf '%s\n' "$before_inv" | sed 's/^/  /'
  k0=$(dmesg | sort)
  build_image "$b64"
  sv_import_image
  sv_run_cases
  log 'removing everything this run created'
  sv_cleanup
  sv_verify_clean
  after_inv=$(sv_inventory)
  after_facts=$(sdi_collect_facts)
  if [[ $before_inv = "$after_inv" ]]; then
    pass_check 'docker inventory unchanged (images, containers, networks, volumes)'
  else
    fail_check 'docker inventory changed:'
    diff <(printf '%s\n' "$before_inv") <(printf '%s\n' "$after_inv") || true
  fi
  if [[ $SV_FACTS = "$after_facts" ]]; then
    pass_check 'system facts unchanged (daemon.json hash, runtimes, MainPID, NRestarts, link names, docker0 ifindex, ip_forward, nft ruleset hash, toolkit files, devices)'
  else
    fail_check 'system facts changed:'
    diff <(printf '%s\n' "$SV_FACTS") <(printf '%s\n' "$after_facts") || true
  fi
  k1=$(comm -13 <(printf '%s\n' "$k0") <(dmesg | sort))
  if grep -qiE "$BAD_KERNEL_LOG" <<<"$k1"; then
    fail_check 'new kernel log lines match an error pattern:'
    printf '%s\n' "$k1" | grep -iE "$BAD_KERNEL_LOG" | sed 's/^/  /'
  else
    pass_check "kernel log: $(printf '%s\n' "$k1" | sed '/^$/d' | wc -l) new lines, none match the error patterns"
  fi
  if ((FAILS != 0)); then
    echo "RESULT FAIL: $FAILS check(s) failed"
    return 1
  fi
  if ((SV_GPUS)); then
    echo 'RESULT PASS: the SYSTEM dockerd ran a verified CUDA 12.6 sm_72 workload through --runtime nvidia and --runtime nvidia --gpus (all, device=0), with negative controls, on THIS board; everything this run created was removed.'
  else
    echo 'RESULT PASS (runtime route only): the SYSTEM dockerd ran a verified CUDA 12.6 sm_72 workload through --runtime nvidia (all, device 0), with negative controls, on THIS board. The --gpus route was NOT RUN (not PREREQ-MET) and is NOT validated.'
  fi
  echo 'NOT CLAIMED: independent-board validation, production isolation (kernel, cgroups and the Tegra device ioctls are shared), an ordinary non-root user'"'"'s access path, an independently assembled image,'
  if ((SV_ALLOW_DESKTOP)); then echo 'NOT CLAIMED: exclusive GPU access or attribution of kernel messages while desktop processes are active.'; fi
  echo 'behaviour after a dockerd restart or a reboot, or the absence of firewall/sysctl effects beyond the before/after comparison above (iptables-legacy, routes, conntrack and other sysctls are not compared).'
}

# The same serialisation as validate_docker_gpu_board.sh: the board-wide GPU/build lock (bounded wait here), a start check and a 1 Hz
# thermal/RAM watchdog that terminates the child (which then runs its own cleanup).
sv_guarded_run() {
  local child rc aborted=0
  [[ -f $SV_LOCK && ! -L $SV_LOCK ]] || sv_refuse "the GPU/build lock $SV_LOCK is unavailable"
  exec 9<"$SV_LOCK"
  flock -x -w "$SV_LOCK_WAIT" 9 || sv_refuse "the GPU/build lock is held by another job for ${SV_LOCK_WAIT}s; one GPU job at a time"
  sv_read_sensors
  sv_sensor_ok "$TEMP_MC" "$RAM_PCT" "$SV_START_MC" || sv_refuse "unsafe or unreadable sensors: ${TEMP_MC}mC RAM=${RAM_PCT}%"
  "$@" </dev/null &
  child=$!
  trap 'kill -TERM "$child" 2>/dev/null || true; wait "$child" 2>/dev/null || true' EXIT
  trap 'exit 130' INT TERM HUP
  while kill -0 "$child" 2>/dev/null; do
    sv_read_sensors
    if ! sv_sensor_ok "$TEMP_MC" "$RAM_PCT" "$SV_ABORT_MC"; then
      echo "safety abort: ${TEMP_MC}mC RAM=${RAM_PCT}%" >&2
      aborted=1
      kill -TERM "$child" 2>/dev/null || true
      break
    fi
    sleep 1
  done
  set +e
  wait "$child"
  rc=$?
  set -e
  ((aborted == 0)) || exit 1
  exit "$rc"
}

sv_usage() {
  echo 'usage: validate_system_docker_gpu_board.sh preflight [--require-gpus]' >&2
  echo '       validate_system_docker_gpu_board.sh run PROBE_SOURCE_BASE64 --confirm-system-daemon [--require-gpus]' >&2
  exit 2
}

sv_entry() {
  local mode=${1:-} b64='' require=0 confirm=0 a
  [[ -n $mode ]] || sv_usage
  shift
  case $mode in
    preflight) ;;
    run)
      [[ $# -ge 1 && $1 =~ ^[A-Za-z0-9+/=]+$ ]] || sv_usage
      b64=$1
      shift
      ;;
    *) sv_usage ;;
  esac
  for a in "$@"; do
    case $a in
      --require-gpus) require=1 ;;
      --allow-desktop) SV_ALLOW_DESKTOP=1 ;;
      --confirm-system-daemon) confirm=1 ;;
      *) sv_usage ;;
    esac
  done
  if [[ $mode = run && $confirm != 1 ]]; then
    echo 'run creates and removes an image and containers in the SYSTEM dockerd: it needs --confirm-system-daemon (owner approval of a window)' >&2
    exit 2
  fi
  [[ $mode = run || $confirm = 0 ]] || sv_usage
  [[ $EUID = 0 ]] || sv_refuse 'must run as root'
  if [[ $mode = preflight ]]; then
    # Read-only: no lock, no resources.
    sv_main preflight '' "$require" </dev/null
  else
    sv_guarded_run sv_main run "$b64" "$require"
  fi
}

if [[ ${XAVIER_SYSTEM_VALIDATION_SOURCE_ONLY:-} != 1 ]]; then
  # stdin is the script itself under `bash -s`: nothing below may read it.
  sv_entry "$@" </dev/null
  exit $?
fi
