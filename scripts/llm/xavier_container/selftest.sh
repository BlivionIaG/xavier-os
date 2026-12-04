#!/usr/bin/env bash
# Purpose: offline self-test of validate_docker_gpu_board.sh (no board, no docker, no network, no root, nothing outside a mktemp dir).
# Why: the board run is expensive and shares the one Xavier; the code that DECIDES pass/fail must be proven first on canned outputs:
#   * judge_case: positive cases need PROBE PASS; negative controls must fail for the specific reason (CUDA 34/35/100 inside the probe,
#     NVIDIA's hook refusal, the runtime's "unsupported device id"), never merely "somehow" (Docker/OCI/marker/usage errors, timeouts,
#     a started probe, an unexpected exit 0 all stay red);
#   * inspect_ok, si_field, check_pin;
#   * the generated private config files (JSON/TOML validity, CSV base file names the toolkit reads, no /etc reference, systemd cgroup
#     driver, embedded containerd, NVIDIA_CTK_CONFIG_FILE_PATH for the injected hook);
#   * the probe source agrees with the script (device node list, the exact CUDA failure line the regex expects);
#   * the generated network-namespace guard (exec()s dockerd only from a namespace that differs from PID 1's and holds only lo; refuses
#     the host namespace, docker0, extra interfaces and unreadable or malformed namespace links, and runs nothing then), against a fixture procfs;
#   * netns_pids_private (a daemon or slice process in the host network namespace, or one whose namespace is unreadable, is a failure);
# Usage: bash scripts/llm/xavier_container/selftest.sh   (needs bash >= 4; python3 for the JSON/TOML syntax checks, skipped if absent)
# Exit 0 only when every check passed. Owner: Xavier OS.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
((BASH_VERSINFO[0] >= 4)) || { echo "selftest.sh needs bash >= 4 (found $BASH_VERSION)" >&2; exit 2; }
BOARD=$HERE/validate_docker_gpu_board.sh
export XAVIER_DOCKER_GPU_SOURCE_ONLY=1
# shellcheck source=validate_docker_gpu_board.sh
. "$BOARD"
set +e # the sourced script enables errexit; this harness reports failures itself

n=0
bad=0
check() { # DESCRIPTION COMMAND...: must succeed
  local d=$1
  shift
  n=$((n + 1))
  if "$@"; then printf 'ok   %s\n' "$d"; else printf 'FAIL %s\n' "$d"; bad=$((bad + 1)); fi
}
refuse() { # DESCRIPTION COMMAND...: must fail
  local d=$1
  shift
  n=$((n + 1))
  if "$@"; then printf 'FAIL %s (unexpectedly succeeded)\n' "$d"; bad=$((bad + 1)); else printf 'ok   %s\n' "$d"; fi
}
contains() { grep -Eq -- "$2" <<<"$1"; }
quiet() { "$@" >/dev/null 2>&1; }

# systemd synthesizes absent slices as loaded/inactive with no backing state.
systemctl() {
  [[ $1 == show && $2 == -p && $4 == --value ]] || return 2
  case $3 in
    LoadState) echo "${MOCK_LOAD:-loaded}" ;;
    ActiveState) echo "${MOCK_ACTIVE:-inactive}" ;;
    FragmentPath) echo "${MOCK_FRAGMENT:-}" ;;
    DropInPaths) echo "${MOCK_DROPINS:-}" ;;
    Transient) echo "${MOCK_TRANSIENT:-no}" ;;
    ControlGroup) echo "${MOCK_GROUP:-}" ;;
    *) return 2 ;;
  esac
}
check 'slice: synthesized inactive slice is available' slice_unused example.slice
MOCK_ACTIVE=active; refuse 'slice: active slice rejected' slice_unused example.slice; unset MOCK_ACTIVE
MOCK_FRAGMENT=/etc/systemd/system/example.slice; refuse 'slice: configured slice rejected' slice_unused example.slice; unset MOCK_FRAGMENT
MOCK_DROPINS=/etc/systemd/system/example.slice.d/custom.conf; refuse 'slice: drop-in rejected' slice_unused example.slice; unset MOCK_DROPINS
MOCK_TRANSIENT=yes; refuse 'slice: transient slice rejected' slice_unused example.slice; unset MOCK_TRANSIENT
MOCK_GROUP=/example.slice; refuse 'slice: existing cgroup rejected' slice_unused example.slice; unset MOCK_GROUP
MOCK_LOAD=error; refuse 'slice: unknown load state rejected' slice_unused example.slice; unset MOCK_LOAD
unset -f systemctl
ldd_fixture=$'\t/lib/ld-linux-aarch64.so.1 => /usr/lib/ld-linux-aarch64.so.1 (0x1)\n\t/usr/lib/ld-linux-aarch64.so.1 (0x2)\n\tlibc.so.6 => /usr/lib/libc.so.6 (0x3)\n\tmissing.so => not found'
closure=$(ldd_closure <<<"$ldd_fixture")
check 'ldd: absolute left-hand loader becomes a basename' contains "$closure" $'^ld-linux-aarch64\\.so\\.1\t/usr/lib/ld-linux-aarch64\\.so\\.1$'
refuse 'ldd: no absolute path is used as a library name' contains "$closure" $'^/lib/ld-linux'
check 'ldd: missing dependency remains a failure marker' contains "$closure" '^MISSING'


# --- canned outputs ----------------------------------------------------------------------------------------------------------------
PASS_OUT=$'node /dev/nvmap major=10 minor=1\ncontainer markers OK: pid 1, /.dockerenv present, no host CUDA tree, 8 device nodes\nhardening OK: CapEff 0, NoNewPrivs 1, root filesystem read-only, network lo only\ndriver 12060 runtime 12060 devices 1\ndevice 0: Xavier cc 7.2 sms 8 globalMem 31000 MiB integrated 1\nverified 4194304 elements, mismatches 0, checksum 1\nlibcuda /usr/lib/aarch64-linux-gnu/nvidia/libcuda.so.1.1 is on mount /usr/lib/aarch64-linux-gnu/nvidia\nPROBE PASS'
CUDA35=$'PROBE FAIL: cudaGetDeviceCount(&count) -> CUDA driver version is insufficient for CUDA runtime version (35) at line 175'
CUDA100=$'PROBE FAIL: cudaGetDeviceCount(&count) -> no CUDA-capable device is detected (100) at line 175'
NODEV0=$'PROBE FAIL: expected exactly one device, got 0 (line 186)'
HOOK_ERR='docker: Error response from daemon: failed to create task for container: OCI runtime create failed: runc create failed: unable to start container process: error during container init: error running hook #0: exit status 1, stdout: , stderr: invoking the NVIDIA Container Runtime Hook directly (e.g. specifying the docker --gpus flag) is not supported. Please use the NVIDIA Container Runtime (e.g. specify the --runtime=nvidia flag) instead.: unknown'
GENERIC_OCI='docker: Error response from daemon: failed to create task for container: OCI runtime create failed: runc create failed: unable to start container process: exec: "/opt/xavier-docker-gpu/probe": permission denied: unknown'
RT_DEBUG='time="2026-11-16T10:00:00Z" level=debug msg="Using OCI specification file path: /run/x/config.json"'
RT_INFO_VOID='time="2026-11-16T10:00:01Z" level=info msg="No modification required; no devices requested"'
RT_ERR_TEXT='time="2026-11-16T10:00:02Z" level=error msg="failed to modify"'
RT_ERR_JSON='{"level":"error","msg":"failed to generate CDI spec: unsupported device id: 99","time":"2026-11-16T10:00:03Z"}'

# --- judge_case: positive ----------------------------------------------------------------------------------------------------------
check 'pass: PROBE PASS, exit 0, quiet runtime log' judge_case pass 0 "$PASS_OUT" "$RT_DEBUG"
refuse 'pass: exit 1 even with PROBE PASS text' judge_case pass 1 "$PASS_OUT" ''
refuse 'pass: exit 0 without PROBE PASS' judge_case pass 0 'driver 12060' ''
refuse 'pass: PROBE PASS together with PROBE FAIL' judge_case pass 0 "$PASS_OUT"$'\nPROBE FAIL: late' ''
refuse 'pass: PROBE PASS only as a substring' judge_case pass 0 'echo PROBE PASS here' ''
refuse 'pass: runtime log error (text format)' judge_case pass 0 "$PASS_OUT" "$RT_ERR_TEXT"
refuse 'pass: runtime log error (JSON format)' judge_case pass 0 "$PASS_OUT" "$RT_ERR_JSON"
refuse 'pass: timeout (124)' judge_case pass 124 "$PASS_OUT" ''

# --- judge_case: CUDA-absent negative controls ---------------------------------------------------------------------------------------
check 'cuda-fail: error 35 from cudaGetDeviceCount' judge_case cuda-fail 1 "$CUDA35" ''
check 'cuda-fail: error 100 from cudaGetDeviceCount' judge_case cuda-fail 1 "$CUDA100" ''
check 'cuda-fail: zero devices' judge_case cuda-fail 1 "$NODEV0" ''
check 'cuda-fail: error 34 from cudaDriverGetVersion' judge_case cuda-fail 1 'PROBE FAIL: cudaDriverGetVersion(&driver) -> unknown (34) at line 5' ''
check 'cuda-fail: WHY found in the runtime log (void control)' judge_case cuda-fail 1 "$CUDA35" "$RT_INFO_VOID" 'no devices requested'
refuse 'cuda-fail: WHY missing from every log' judge_case cuda-fail 1 "$CUDA35" "$RT_DEBUG" 'no devices requested'
refuse 'cuda-fail: exit 0' judge_case cuda-fail 0 "$CUDA35" ''
refuse 'cuda-fail: PROBE PASS' judge_case cuda-fail 1 "$PASS_OUT" ''
refuse 'cuda-fail: Docker/OCI error is not a CUDA failure' judge_case cuda-fail 125 "$GENERIC_OCI" ''
refuse 'cuda-fail: missing device node (marker failure) is not a CUDA failure' judge_case cuda-fail 1 $'PROBE FAIL: /dev/nvmap is not visible in the container (line 56)' ''
refuse 'cuda-fail: CUDA error other than 34/35/100' judge_case cuda-fail 1 $'PROBE FAIL: cudaMalloc(&da, bytes) -> out of memory (2) at line 100' ''
refuse 'cuda-fail: wrong CUDA call' judge_case cuda-fail 1 $'PROBE FAIL: cudaMemcpy(da, ha, bytes, cudaMemcpyHostToDevice) -> invalid argument (1) at line 101' ''
refuse 'cuda-fail: timeout' judge_case cuda-fail 124 "$CUDA35" ''

# --- judge_case: rejected-before-start negative controls -------------------------------------------------------------------------------------
check 'reject: NVIDIA hook refuses --gpus without --runtime nvidia' judge_case reject 125 "$HOOK_ERR" '' "$HOOK_REJECT_RE"
check 'reject: WHY only in the runtime log (JSON)' judge_case reject 125 'docker: Error response from daemon: OCI runtime create failed: exit status 1: unknown' "$RT_ERR_JSON" 'unsupported device id: 99'
refuse 'reject: exit 0' judge_case reject 0 "$HOOK_ERR" '' "$HOOK_REJECT_RE"
refuse 'reject: a generic OCI error does not satisfy the hook refusal' judge_case reject 125 "$GENERIC_OCI" '' "$HOOK_REJECT_RE"
refuse 'reject: probe ran to PROBE PASS' judge_case reject 1 "$HOOK_ERR"$'\n'"$PASS_OUT" '' "$HOOK_REJECT_RE"
refuse 'reject: probe started and failed in CUDA' judge_case reject 1 "$CUDA35"$'\n'"$HOOK_ERR" '' "$HOOK_REJECT_RE"
refuse 'reject: probe printed its device line' judge_case reject 1 $'driver 12060 runtime 12060 devices 1\n'"$HOOK_ERR" '' "$HOOK_REJECT_RE"
refuse 'reject: no WHY given' judge_case reject 125 "$HOOK_ERR" ''
refuse 'reject: timeout' judge_case reject 124 "$HOOK_ERR" '' "$HOOK_REJECT_RE"
n=$((n + 1))
if (judge_case bogus 0 x y) >/dev/null 2>&1; then printf 'FAIL judge: unknown expectation must exit\n'; bad=$((bad + 1)); else printf 'ok   judge: unknown expectation exits non-zero\n'; fi

# --- inspect_ok --------------------------------------------------------------------------------------------------------------------------
BASE='runtime=nvidia network=none privileged=false readonly=true'
check 'inspect: runtime-only, null devices/requests' inspect_ok "$BASE devices=null deviceRequests=null" nvidia "$REQ_NONE"
check 'inspect: runtime-only, empty arrays' inspect_ok "$BASE devices=[] deviceRequests=[]" nvidia "$REQ_NONE"
GPUS_ALL='[{"Driver":"","Count":-1,"DeviceIDs":null,"Capabilities":[["gpu"]],"Options":null}]'
GPUS_D0='[{"Driver":"","Count":0,"DeviceIDs":["0"],"Capabilities":[["gpu"]],"Options":{}}]'
GPUS_D99='[{"Driver":"","Count":0,"DeviceIDs":["99"],"Capabilities":[["gpu"]],"Options":{}}]'
check 'inspect: --gpus all' inspect_ok "$BASE devices=null deviceRequests=$GPUS_ALL" nvidia "$REQ_ALL"
check 'inspect: --gpus device=0' inspect_ok "$BASE devices=null deviceRequests=$GPUS_D0" nvidia "$REQ_DEV0"
check 'inspect: --gpus device=99' inspect_ok "$BASE devices=null deviceRequests=$GPUS_D99" nvidia "$REQ_DEV99"
check 'inspect: runc with --gpus all' inspect_ok "runtime=runc network=none privileged=false readonly=true devices=null deviceRequests=$GPUS_ALL" runc "$REQ_ALL"
refuse 'inspect: --gpus all is not a runtime-only case' inspect_ok "$BASE devices=null deviceRequests=$GPUS_ALL" nvidia "$REQ_NONE"
refuse 'inspect: runtime-only case is not a --gpus device request' inspect_ok "$BASE devices=null deviceRequests=null" nvidia "$REQ_ALL"
refuse 'inspect: device 0 is not device 99' inspect_ok "$BASE devices=null deviceRequests=$GPUS_D0" nvidia "$REQ_DEV99"
refuse 'inspect: all is not device 0' inspect_ok "$BASE devices=null deviceRequests=$GPUS_ALL" nvidia "$REQ_DEV0"
refuse 'inspect: wrong runtime' inspect_ok "runtime=runc network=none privileged=false readonly=true devices=null deviceRequests=null" nvidia "$REQ_NONE"
refuse 'inspect: privileged' inspect_ok "runtime=nvidia network=none privileged=true readonly=true devices=null deviceRequests=null" nvidia "$REQ_NONE"
refuse 'inspect: bridge network' inspect_ok "runtime=nvidia network=bridge privileged=false readonly=true devices=null deviceRequests=null" nvidia "$REQ_NONE"
refuse 'inspect: writable rootfs' inspect_ok "runtime=nvidia network=none privileged=false readonly=false devices=null deviceRequests=null" nvidia "$REQ_NONE"
refuse 'inspect: --device mapping present' inspect_ok "$BASE devices=[{\"PathOnHost\":\"/dev/nvmap\",\"PathInContainer\":\"/dev/nvmap\",\"CgroupPermissions\":\"rwm\"}] deviceRequests=null" nvidia "$REQ_NONE"
refuse 'inspect: empty line' inspect_ok '' nvidia "$REQ_NONE"

# --- si_field / check_pin ------------------------------------------------------------------------------------------------------------------
SI=$'Repository      : extra\nName            : nvidia-container-toolkit\nVersion         : 1.20.1-1\nDescription     : tools: build and run containers\nValidated By    : MD5 Sum  SHA-256 Sum  Signature\nMD5 Sum         : 0123456789abcdef0123456789abcdef\nSHA-256 Sum     : '"$(printf 'ab%.0s' $(seq 1 32))"$'\n'
check 'si_field: Version' test "$(si_field Version <<<"$SI")" = 1.20.1-1
check 'si_field: Repository' test "$(si_field Repository <<<"$SI")" = extra
check 'si_field: SHA-256 Sum is 64 hex' contains "$(si_field 'SHA-256 Sum' <<<"$SI")" '^[0-9a-f]{64}$'
check 'si_field: a ":" inside the description does not leak' test "$(si_field Description <<<"$SI")" = 'tools: build and run containers'
check 'si_field: absent field is empty' test -z "$(si_field 'No Such Field' <<<"$SI")"
check 'check_pin: empty pin records only' check_pin abc ''
check 'check_pin: equal pin' check_pin abc abc
refuse 'check_pin: different pin' check_pin abc abd

# --- generated private configuration -------------------------------------------------------------------------------------------------------
T=$(mktemp -d "${TMPDIR:-/tmp}/xavier-docker-gpu-selftest.XXXXXX")
trap 'rm -rf -- "$T"' EXIT
STAGE=$T/stage
RUN=$T/private-exec
# Read by write_private_config from the sourced board script.
# shellcheck disable=SC2034
SLICE=xaviergpuvalidationselftest.slice
mkdir -p "$STAGE" "$RUN"
write_private_config
check 'config: runtime log path set to the per-run log' test "$RTLOG" = "$STAGE/logs/nvidia-container-runtime.log"
check 'config: CSV dir holds exactly the two base files the toolkit reads' test "$(ls "$STAGE/csv.d" | sort | tr '\n' ' ')" = 'devices.csv drivers.csv '
check 'config: one dev line per device node' test "$(grep -c '^dev, /dev/' "$STAGE/csv.d/devices.csv")" = "${#DEVICES[@]}"
check 'config: drivers.csv mounts the R36 userland directory' grep -Fxq "dir, $NVDIR" "$STAGE/csv.d/drivers.csv"
check 'config: toolkit mode is csv' grep -Fxq 'mode = "csv"' "$STAGE/config.toml"
check 'config: toolkit debug log is the per-run log' grep -Fxq "debug = \"$RTLOG\"" "$STAGE/config.toml"
check 'config: CSV path is private' grep -Fq "mount-spec-path = \"$STAGE/csv.d\"" "$STAGE/config.toml"
check 'config: daemon uses the systemd cgroup driver' grep -Fq '"native.cgroupdriver=systemd"' "$STAGE/daemon.json"
check 'config: daemon uses embedded containerd' grep -Eq '"embedded-containerd": *true' "$STAGE/daemon.json"
check 'config: daemon listens only on the private socket' grep -Fq "\"hosts\": [\"unix://$RUN/docker.sock\"]" "$STAGE/daemon.json"
check 'config: daemon has no bridge or firewall management' grep -Fq '"bridge": "none"' "$STAGE/daemon.json"
check 'config: iptables/ip-forward/ip-masq are off' test "$(grep -Ec '"(iptables|ip6tables|ip-forward|ip-masq)": false' "$STAGE/daemon.json")" = 4
check 'config: default runtime stays runc' grep -Fq '"default-runtime": "runc"' "$STAGE/daemon.json"
check 'config: nvidia runtime wrapper path is under the stage' grep -Fq "\"nvidia\": { \"path\": \"$STAGE/bin-nvidia-runtime\" }" "$STAGE/daemon.json"
check 'config: wrapper pins the private toolkit config' grep -Fxq "export NVIDIA_CTK_CONFIG_FILE_PATH=$STAGE/config.toml" "$STAGE/bin-nvidia-runtime"
check 'config: wrapper is executable' test -x "$STAGE/bin-nvidia-runtime"
check 'config: wrapper forwards its arguments' grep -Fq 'nvidia-container-runtime "$@"' "$STAGE/bin-nvidia-runtime"
check 'config: daemon-bin offers only the legacy hook (no nvidia-cdi-hook, so --gpus takes the hook route)' test "$(ls "$STAGE/daemon-bin")" = nvidia-container-runtime-hook
check 'config: the hook link targets the staged toolkit' test "$(readlink "$STAGE/daemon-bin/nvidia-container-runtime-hook")" = "$STAGE/root/usr/bin/nvidia-container-runtime-hook"
etc_refs() { grep -hv '^[[:space:]]*#' "$@" | grep -E '/etc/'; }
refuse 'config: no non-comment line references /etc' etc_refs "$STAGE/config.toml" "$STAGE/daemon.json" "$STAGE/bin-nvidia-runtime"
refuse 'config: no reference to the system docker/containerd sockets' grep -Eq '[" ](/var)?/run/(docker\.sock|containerd)' "$STAGE/daemon.json" "$STAGE/config.toml"
if command -v python3 >/dev/null; then
  check 'config: daemon.json is valid JSON' python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$STAGE/daemon.json"
  if python3 -c 'import tomllib' 2>/dev/null; then
    check 'config: config.toml is valid TOML' python3 -c 'import tomllib,sys; tomllib.load(open(sys.argv[1],"rb"))' "$STAGE/config.toml"
  else
    echo 'skip config: config.toml TOML syntax (python3 has no tomllib)'
  fi
else
  echo 'skip config: JSON/TOML syntax (python3 not found)'
fi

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

SAMPLE=$'PROBE FAIL: cudaGetDeviceCount(&count) -> x (35) at line 1'
check 'CUDA_ABSENT_RE matches the exact probe print format' grep -Eq "$CUDA_ABSENT_RE" <<<"$SAMPLE"


printf '\n%d checks, %d failed\n' "$n" "$bad"
((bad == 0))
