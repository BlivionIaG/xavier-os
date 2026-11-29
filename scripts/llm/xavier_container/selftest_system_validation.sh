#!/usr/bin/env bash
# Purpose: offline self-test of the SYSTEM-daemon functional validation (no board, no docker daemon, no network, no root needed, nothing outside a
#   mktemp dir): validate_system_docker_gpu.sh, validate_system_docker_gpu_board.sh and the documentation that names them.
# Why: that run creates an image and containers in the SYSTEM dockerd of the one Xavier and runs a GPU job; the code that REFUSES, serialises,
#   judges and removes must be proven on canned input first:
#   * the gate refuses (exit 4) when the nvidia runtime is not registered/secure, when any container runs, when docker is unreachable or has
#     no runc, and treats a rootless/userns daemon as unverified; `--gpus` cases exist only when that route is PREREQ-MET; --require-gpus
#     exits 3 otherwise;
#   * the case table: positive cases, negative controls against real CUDA (runc, void, bad device ids, --gpus without --runtime nvidia),
#     every case hardened (no network, read-only, no capabilities, no --device/-v/--privileged), every `--gpus` case names --runtime;
#   * cleanup removes only containers carrying THIS run's token AND per-run name, and an image with its token and recorded id, and refuses
#     (touching nothing) on any mismatch; the board script contains no restart/reload/network/firewall/package/boot verb and no rm outside
#     its marker-checked directory and the two verified helpers;
#   * run_case judges with the shared judge_case, attributes the REASON of a rejected control from docker output or the daemon journal lines
#     naming the container id, and fails a control whose reason cannot be attributed;
#   * the thermal/RAM guard decisions and sensor reading; the launcher validates its arguments locally and sends the three scripts in order;
#     the one-stream loading path (`bash -s`) works and refuses a non-confirmed run before doing anything.
# Usage: bash scripts/llm/xavier_container/selftest_system_validation.sh   (bash >= 4, GNU coreutils)
# Exit 0 only when every check passed. Owner: Xavier OS.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
((BASH_VERSINFO[0] >= 4)) || { echo "selftest_system_validation.sh needs bash >= 4 (found $BASH_VERSION)" >&2; exit 2; }
stat -c %u / >/dev/null 2>&1 || { echo 'selftest_system_validation.sh needs GNU coreutils (stat -c, date -d, timeout); run it on the board or a Linux host' >&2; exit 2; }
BOARD=$HERE/validate_system_docker_gpu_board.sh
LAUNCHER=$HERE/validate_system_docker_gpu.sh
PRIVATE_BOARD=$HERE/validate_docker_gpu_board.sh
SDI_BOARD=$HERE/system_docker_integration_board.sh
DOC=$HERE/SYSTEM_INTEGRATION.md
export XAVIER_SYSTEM_VALIDATION_SOURCE_ONLY=1
# shellcheck source=validate_system_docker_gpu_board.sh
. "$BOARD"
set +e # the sourced scripts enable errexit; this harness reports failures itself
umask 022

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
equal() { [[ $1 == "$2" ]]; }

T=$(mktemp -d "${TMPDIR:-/tmp}/xavier-system-validation-selftest.XXXXXX")
trap 'rm -rf -- "$T"' EXIT

# The opt-in permits only the known desktop executables; another GPU holder must still block the run.
desktop_fixture() (
  readlink() {
    case $2 in
      /proc/11/exe) echo /usr/bin/Hyprland ;;
      /proc/12/exe) echo /usr/bin/Xwayland ;;
      /proc/13/exe) echo /usr/lib/xdg-desktop-portal-hyprland ;;
      /proc/14/exe) echo /usr/bin/python3 ;;
      /proc/15/exe) echo /usr/bin/Hyprland ;;
      *) return 1 ;;
    esac
  }
  sdi_path_secure() { [[ $1 != /usr/bin/Hyprland || ${INSECURE:-0} == 0 ]]; }
  sv_desktop_holders_only "$1"
)
check 'desktop opt-in accepts only known secure session processes' desktop_fixture '11 12 13'
refuse 'desktop opt-in rejects unrelated GPU workloads' desktop_fixture '11 14'
refuse 'desktop opt-in rejects vanished holders' desktop_fixture '11 16'
desktop_insecure() { INSECURE=1 desktop_fixture "$@"; }
refuse 'desktop opt-in rejects an insecure executable' desktop_insecure '15'

# --- gate: canned facts ---------------------------------------------------------------------------------------------------------------------
base_facts() {
  cat <<'EOF'
kernel=5.10.216-tegra
userland=r36
docker.service=active
docker.service.MainPID=4242
docker.service.NRestarts=0
docker.service.has_exec_reload=yes
docker.reachable=yes
docker.server_version=29.7.0
docker.default_runtime=runc
docker.cgroup_driver=systemd
docker.storage_driver=overlayfs
docker.live_restore=false
docker.containers_running=0
docker.runtime.runc=runc
docker.runtime.io.containerd.runc.v2=runc
docker.security_options=["name=seccomp,profile=builtin","name=cgroupns"]
docker.containers_using_nvidia_runtime=0
nvidia_runtime.state=absent
dockerd.cmdline=/usr/bin/dockerd -H fd://
dockerd.flag_add_runtime=no
dockerd.flag_default_runtime=no
dockerd.flag_config_file=no
dockerd.env_path=/usr/local/sbin:/usr/local/bin:/usr/bin
dockerd.env_ctk_config=no
dockerd.path_hook=none
dockerd.path_cdi_hook=none
dockerd.start_epoch=1000
daemon_json.present=yes
daemon_json.mentions.runtimes=no
daemon_json.mentions.default-runtime=no
daemon_json.mentions.nvidia=no
sidebyside.versions=absent
device./dev/nvmap=root:video 660
device./dev/nvhost-ctrl=root:video 660
device./dev/nvgpu/igpu0/ctrl=root:video 660
device./dev/nvgpu/igpu0/as=root:video 660
device./dev/nvgpu/igpu0/channel=root:video 660
device./dev/nvgpu/igpu0/tsg=root:video 660
device./dev/host1x-fence=root:root 666
device./dev/dri/renderD128=root:render 666
EOF
}
mkfacts() { base_facts; if [[ $# -gt 0 ]]; then printf '%s\n' "$@"; fi; } # a later assignment of a key wins
registered=(docker.runtime.nvidia=/opt/xavier-nvidia-container-toolkit/1.20.1/bin-nvidia-runtime nvidia_runtime.state=executable-secure)
gpus_ready=(dockerd.path_hook=/usr/bin/nvidia-container-runtime-hook dockerd.hook_mtime_epoch=500 dockerd.env_ctk_config=yes)

# gate REQUIRE_GPUS FACT...: prints the gate output; $GATE_RC and $SV_GPUS are set in this shell (no subshell, so SV_GPUS survives).
gate() {
  local req=$1 facts text
  shift
  facts=$(mkfacts "$@")
  text=$(sdi_assess <<<"$facts")
  sv_gate "$req" "$facts" "$text" >"$T/gate.out"
  GATE_RC=$?
  GATE_OUT=$(<"$T/gate.out")
}

gate 0 "${registered[@]}"
check 'gate: registered secure runtime, clean daemon -> go (0)' equal "$GATE_RC" 0
check 'gate: ... the --gpus route is not PREREQ-MET -> SV_GPUS=0' equal "$SV_GPUS" 0
gate 0 "${registered[@]}" "${gpus_ready[@]}"
check 'gate: --gpus route PREREQ-MET -> go' equal "$GATE_RC" 0
check 'gate: ... SV_GPUS=1' equal "$SV_GPUS" 1
gate 1 "${registered[@]}" "${gpus_ready[@]}" \
  dockerd.path_cdi_hook=/opt/xavier-nvidia-container-toolkit/1.20.1/docker-hook-bin/nvidia-cdi-hook \
  'docker.cdi_devices=nvidia.com/gpu=0 nvidia.com/gpu=all'
check 'gate: CSV-only controls refuse CDI and direct the caller to the CDI validator' equal "$GATE_RC" 4
gate 1 "${registered[@]}" "${gpus_ready[@]}"
check 'gate: --require-gpus with the route met -> go' equal "$GATE_RC" 0
gate 1 "${registered[@]}"
check 'gate: --require-gpus with the route BLOCKED -> exit 3' equal "$GATE_RC" 3
check 'gate: ... names the route and its verdict' contains "$GATE_OUT" 'REFUSED: --require-gpus: route gpus-all-with-runtime-nvidia is BLOCKED'
gate 1 "${registered[@]}" "${gpus_ready[@]}" dockerd.hook_mtime_epoch=2000
check 'gate: hook newer than dockerd start -> --require-gpus exit 3' equal "$GATE_RC" 3
gate 0 "${registered[@]}" "${gpus_ready[@]}" dockerd.hook_mtime_epoch=2000
check 'gate: ... without --require-gpus the run is runtime-only (SV_GPUS=0)' equal "$SV_GPUS$GATE_RC" 00
gate 0 "${registered[@]}" "${gpus_ready[@]}" dockerd.path_cdi_hook=/usr/bin/nvidia-cdi-hook
check 'gate: CDI hook on dockerd PATH (route UNVERIFIED) -> no --gpus cases' equal "$SV_GPUS" 0

gate 0
check 'gate: no nvidia runtime registered -> refuse (4)' equal "$GATE_RC" 4
check 'gate: ... says the runtime route is BLOCKED' contains "$GATE_OUT" 'REFUSED: route runtime-nvidia is BLOCKED'
gate 0 "${registered[@]}" nvidia_runtime.state=executable-insecure
check 'gate: insecure runtime path -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" nvidia_runtime.state=not-executable
check 'gate: non-executable runtime path -> refuse (4)' equal "$GATE_RC" 4
gate 0 docker.runtime.nvidia=nvidia-container-runtime nvidia_runtime.state=bare-name
check 'gate: bare runtime name (UNVERIFIED) -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" 'docker.security_options=["name=rootless"]'
check 'gate: rootless dockerd (UNVERIFIED) -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" 'docker.security_options=["name=userns"]'
check 'gate: userns remapping (UNVERIFIED) -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" docker.containers_running=1
check 'gate: a running container -> refuse (4)' equal "$GATE_RC" 4
check 'gate: ... says why' contains "$GATE_OUT" '1 container\(s\) are running on the system dockerd'
gate 0 "${registered[@]}" docker.containers_running=unknown
check 'gate: unknown container count -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" docker.reachable=no
check 'gate: docker unreachable -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" docker.service=inactive
check 'gate: docker.service not active -> refuse (4)' equal "$GATE_RC" 4
gate 0 "${registered[@]}" docker.runtime.runc=
check 'gate: no runc runtime (controls impossible) -> refuse (4)' equal "$GATE_RC" 4
for x in userland=r35 device./dev/nvmap=absent device./dev/dri/renderD128=not-char-device; do
  gate 0 "${registered[@]}" "$x"
  check "gate: $x -> refuse (4)" equal "$GATE_RC" 4
done
gate 1 "${registered[@]}" docker.containers_running=2
check 'gate: refusal (4) wins over --require-gpus (3)' equal "$GATE_RC" 4
check 'sv_fact: exact key only' equal "$(sv_fact "$(mkfacts)" docker.runtime.runc)" runc
check 'sv_fact: absent key is empty' equal "$(sv_fact "$(mkfacts)" docker.runtime.nvidia)" ''
check 'sv_verdict: parses a ROUTE line' equal "$(sv_verdict $'x\nROUTE runtime-nvidia PREREQ-MET   (c)\n' runtime-nvidia)" PREREQ-MET

# --- case table ------------------------------------------------------------------------------------------------------------------------------
SV_CASE_FN=record_case
record_case() { # NAME EXPECT RUNTIME REQ WHY PROBE -- ARGS...
  local name=$1 expect=$2 rt=$3 req=$4 probe=$6
  shift 7
  printf '%s#%s#%s#%s#%s#%s\n' "$name" "$expect" "$rt" "$req" "$probe" "$*"
}
SV_GPUS=0
cases0=$(sv_run_cases)
SV_GPUS=1
cases1=$(sv_run_cases)
check 'cases: runtime route has 5 cases' equal "$(grep -c '^[a-z0-9-]*#' <<<"$cases0")" 5
check 'cases: with the --gpus route there are 9' equal "$(grep -c '^[a-z0-9-]*#' <<<"$cases1")" 9
check 'cases: --gpus cases are announced as NOT RUN when the route is not PREREQ-MET' contains "$cases0" '^CASES NOT RUN: gpus-all, gpus-device0, control-gpus-runc, control-bad-device-gpus'
refuse 'cases: no --gpus argument without the route' contains "$cases0" '--gpus'
check 'cases: --gpus cases present with the route' equal "$(grep -c -- '--gpus' <<<"$cases1")" 4
for c in runtime-nvidia runtime-nvidia-device0 gpus-all gpus-device0; do
  check "cases: $c is a positive case" contains "$cases1" "^$c#pass#nvidia#"
done
for c in control-runc control-bad-device-env control-gpus-runc control-bad-device-gpus; do
  check "cases: $c is a negative control run with --host (CUDA itself must fail)" contains "$cases1" "^$c#(cuda-fail|reject)#[a-z]+#[^#]*#--host#"
done
check 'cases: void control checks GPU nodes are absent' contains "$cases1" '^control-nvidia-void#cuda-fail#nvidia#[^#]*#--expect-no-gpu#'
check 'cases: control-runc fails inside CUDA (a real negative against CUDA)' contains "$cases1" '^control-runc#cuda-fail#runc#'
check 'cases: control-nvidia-void fails inside CUDA' contains "$cases1" '^control-nvidia-void#cuda-fail#nvidia#'
check 'cases: control-gpus-runc is --gpus WITHOUT the nvidia runtime and expects a rejection' contains "$cases1" '^control-gpus-runc#reject#runc#.*#--host#--runtime runc --gpus all$'
check 'cases: explicit device 0 through the environment' contains "$cases1" '^runtime-nvidia-device0#pass#nvidia#.*#--runtime nvidia -e NVIDIA_VISIBLE_DEVICES=0 '
check 'cases: explicit device 0 through --gpus' contains "$cases1" '^gpus-device0#.*--runtime nvidia --gpus device=0$'
check 'cases: bad device id 99 through the environment and through --gpus' equal "$(grep -c '99' <<<"$cases1")" 2
check 'cases: every --gpus case also names --runtime' equal "$(grep -- '--gpus' <<<"$cases1" | grep -c -- '--runtime ')" 4
check 'cases: the case runtime column agrees with the --runtime argument' bash -c '
  while IFS="#" read -r name expect rt req probe args; do
    [[ $name == CASES* ]] && continue
    [[ $args == *"--runtime $rt "* || $args == *"--runtime $rt" ]] || { echo "mismatch in $name"; exit 1; }
  done <<<"$1"' _ "$cases1"
refuse 'cases: no case weakens the container (privileged, devices, mounts, host namespaces, capabilities)' contains "$cases1" '--privileged|--device|--volume| -v |--mount|--cap-add|--pid|--ipc|--net|--userns|--uts|--security-opt'
check 'cases: the device selections are exactly all, all, 0, void and 99' equal "$(grep -o 'NVIDIA_VISIBLE_DEVICES=[a-z0-9]*' <<<"$cases1" | sort | tr '\n' ' ')" 'NVIDIA_VISIBLE_DEVICES=0 NVIDIA_VISIBLE_DEVICES=99 NVIDIA_VISIBLE_DEVICES=all NVIDIA_VISIBLE_DEVICES=all NVIDIA_VISIBLE_DEVICES=void '
SV_CASE_FN=sv_run_case

# --- ownership and cleanup (mocked docker) ----------------------------------------------------------------------------------------------------
TOKEN=a0000000-0000-4000-8000-000000000002
SV_PREFIX=xavier-sysgpu-abc12345
SV_IMAGE=xavier-system-docker-gpu-validation/probe:abc12345
SV_IMAGE_ID=sha256:$(printf 'a%.0s' $(seq 1 64))
STAGE=''
ID1=$(printf '1%.0s' $(seq 1 64))
ID2=$(printf '2%.0s' $(seq 1 64))
MOCK_PS=''
MOCK_IMG=''
declare -A MOCK_OWNER=()
sdi_docker() {
  printf '%s\n' "$*" >>"$T/docker.calls"
  case "$*" in
    'ps -aq --no-trunc --filter label='*) printf '%s' "$MOCK_PS" ;;
    'inspect --format {{.Name}} '*) local id=${*: -1}; [[ -n ${MOCK_OWNER[$id]+x} ]] && printf '%s\n' "${MOCK_OWNER[$id]}" || return 1 ;;
    'image inspect --format {{.Id}} {{index'*) [[ -n $MOCK_IMG ]] && printf '%s\n' "$MOCK_IMG" || return 1 ;;
    'rm -f '*) ;;
    'image rm '*) ;;
    *) return 1 ;;
  esac
}
calls() { cat "$T/docker.calls" 2>/dev/null; }
reset_mock() { : >"$T/docker.calls"; MOCK_PS=''; MOCK_IMG=''; MOCK_OWNER=(); }
cleanup_rc() { (sv_cleanup) >/dev/null 2>&1; echo $?; }

reset_mock
MOCK_PS=$ID1$'\n'$ID2
MOCK_OWNER[$ID1]="/$SV_PREFIX-runtime-nvidia $TOKEN"
MOCK_OWNER[$ID2]="/$SV_PREFIX-control-runc $TOKEN"
MOCK_IMG="$SV_IMAGE_ID $TOKEN"
check 'cleanup: owned containers and image are removed (exit 0)' equal "$(cleanup_rc)" 0
check 'cleanup: both containers force-removed by id' equal "$(calls | grep -c '^rm -f ')" 2
check 'cleanup: the image is removed by its tag' contains "$(calls)" "^image rm $SV_IMAGE\$"
check 'cleanup: the container listing is filtered by THIS run'"'"'s label token' contains "$(calls)" "^ps -aq --no-trunc --filter label=$SV_LABEL=$TOKEN\$"
check 'cleanup: nothing else is removed or touched' equal "$(calls | grep -vcE '^(ps|inspect|image inspect|rm -f|image rm) ')" 0

reset_mock
MOCK_PS=$ID1
MOCK_OWNER[$ID1]="/someone-elses-container $TOKEN"
check 'cleanup: right token, wrong name -> refused (exit 1)' equal "$(cleanup_rc)" 1
check 'cleanup: ... and not removed' equal "$(calls | grep -c '^rm ')" 0
MOCK_OWNER[$ID1]="/$SV_PREFIX-runtime-nvidia othertoken"
check 'cleanup: right name, wrong token -> refused (exit 1)' equal "$(cleanup_rc)" 1
check 'cleanup: ... and not removed' equal "$(calls | grep -c '^rm ')" 0
MOCK_OWNER[$ID1]="/xavier-sysgpu-zzz-runtime-nvidia $TOKEN"
check 'cleanup: another run'"'"'s prefix with a matching token -> refused' equal "$(cleanup_rc)" 1
reset_mock
MOCK_PS=$ID1
check 'cleanup: a container that vanished before the check is refused, not removed' equal "$(cleanup_rc)" 1
check 'cleanup: ... and no rm was issued' equal "$(calls | grep -c '^rm ')" 0

reset_mock
MOCK_IMG="$SV_IMAGE_ID othertoken"
check 'cleanup: image with a foreign label is refused (exit 1)' equal "$(cleanup_rc)" 1
check 'cleanup: ... and not removed' equal "$(calls | grep -c '^image rm')" 0
MOCK_IMG="sha256:$(printf 'b%.0s' $(seq 1 64)) $TOKEN"
check 'cleanup: image with another id than the imported one is refused (exit 1)' equal "$(cleanup_rc)" 1
check 'cleanup: ... and not removed' equal "$(calls | grep -c '^image rm')" 0
reset_mock
check 'cleanup: nothing left -> idempotent (exit 0, nothing removed)' equal "$(cleanup_rc)" 0
check 'cleanup: ... no rm issued' equal "$(calls | grep -c ' rm ')" 0
TOKEN_SAVE=$TOKEN
TOKEN=''
reset_mock
check 'cleanup: before any resource exists (empty token) it does nothing and asks docker nothing' equal "$(cleanup_rc)$(calls | wc -l)" 00
TOKEN=$TOKEN_SAVE
sv_owned_line_ok "/$SV_PREFIX-gpus-device0 $TOKEN"; check 'owned-line: a per-run case name is accepted' equal "$?" 0
sv_owned_line_ok "/$SV_PREFIX- $TOKEN"; check 'owned-line: an empty case suffix is refused' equal "$?" 1
sv_owned_line_ok "/${SV_PREFIX}x-a $TOKEN"; check 'owned-line: a longer prefix is refused' equal "$?" 1
sv_owned_line_ok "/$SV_PREFIX-a $TOKEN trailing"; check 'owned-line: trailing text is refused' equal "$?" 1

# --- sv_run_case with a fake docker client ---------------------------------------------------------------------------------------------------
FAKE=$T/fakebin
mkdir -p "$FAKE"
cat >"$FAKE/docker" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$FAKE_DOCKER_LOG"
printf '%s\n' "$FAKE_DOCKER_OUT"
exit "${FAKE_DOCKER_RC:-0}"
EOF
chmod 0755 "$FAKE/docker"
export FAKE_DOCKER_LOG=$T/fake-docker.log
sleep() { :; }
journalctl() { printf '%s\n' "${MOCK_JOURNAL:-}"; }
CID=$(printf 'c%.0s' $(seq 1 64))
INSPECT_NONE='runtime=nvidia network=none privileged=false readonly=true devices=null deviceRequests=null'
sdi_docker() {
  printf '%s\n' "$*" >>"$T/docker.calls"
  case "$*" in
    'inspect --format {{.Id}} '*) printf '%s\n' "$CID" ;;
    'inspect --format runtime='*) printf '%s\n' "$MOCK_INSPECT_LINE" ;;
    'inspect --format {{.Name}} '*) printf '/%s-%s %s\n' "$SV_PREFIX" "$CASE_NAME" "$TOKEN" ;;
    'rm -f '*) ;;
    *) return 1 ;;
  esac
}
# runcase ...: runs sv_run_case in THIS shell (FAILS must survive); sets FAILDELTA and CASE_OUT.
runcase() {
  local before=$FAILS
  : >"$FAKE_DOCKER_LOG"
  : >"$T/docker.calls"
  local savepath=$PATH
  PATH="$FAKE:$PATH"
  sv_run_case "$@" >"$T/case.out" 2>&1
  PATH=$savepath
  CASE_OUT=$(<"$T/case.out")
  FAILDELTA=$((FAILS - before))
}
MOCK_INSPECT_LINE=$INSPECT_NONE
CASE_NAME=runtime-nvidia
FAKE_DOCKER_OUT=$'node x\nPROBE PASS'
FAKE_DOCKER_RC=0
export FAKE_DOCKER_OUT FAKE_DOCKER_RC
runcase runtime-nvidia pass nvidia "$REQ_NONE" '' '' -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all
check 'run_case: a passing workload with the expected inspect result adds no failure' equal "$FAILDELTA" 0
check 'run_case: ... reports two CHECK PASS lines' equal "$(grep -c '^CHECK PASS' <<<"$CASE_OUT")" 2
runline=$(grep ' run ' "$FAKE_DOCKER_LOG" | head -n 1)
check 'run_case: the client is the SYSTEM socket without the caller config or context' contains "$runline" '^-H unix:///var/run/docker\.sock run '
check 'run_case: the container has the per-run name and the ownership label' contains "$runline" "--name $SV_PREFIX-runtime-nvidia --label $SV_LABEL=$TOKEN "
check 'run_case: no network, read-only, all capabilities dropped, no-new-privileges' contains "$runline" '--network none --read-only --cap-drop ALL --security-opt no-new-privileges '
check 'run_case: pids, cpu and memory are bounded, the log is bounded' contains "$runline" '--pids-limit 64 --cpus 2 --memory 2g --log-driver json-file --log-opt max-size=1m --log-opt max-file=1 '
check 'run_case: the image is local only (--pull never) and the probe image is the per-run tag' contains "$runline" "--pull never --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=all $SV_IMAGE\$"
check 'run_case: the container is removed through the ownership-checked helper' contains "$(<"$T/docker.calls")" '^rm -f '
refuse 'run_case: nothing but run/inspect/rm reaches docker for a case' contains "$(<"$T/docker.calls")" '^(pull|build|network|volume|system|image rm|restart|stop|kill) '

FAKE_DOCKER_OUT='PROBE FAIL: cudaGetDeviceCount(&n) -> no CUDA-capable device is detected (100) at line 12'
FAKE_DOCKER_RC=1
runcase runtime-nvidia pass nvidia "$REQ_NONE" '' '' -- --runtime nvidia
check 'run_case: a positive case whose probe fails is a failure' equal "$((FAILDELTA > 0))" 1

CASE_NAME=control-runc
MOCK_INSPECT_LINE='runtime=runc network=none privileged=false readonly=true devices=null deviceRequests=null'
runcase control-runc cuda-fail runc "$REQ_NONE" '' --host -- --runtime runc
check 'run_case: a negative control that fails inside CUDA with 100 passes' equal "$FAILDELTA" 0
FAKE_DOCKER_OUT='PROBE PASS'
FAKE_DOCKER_RC=0
runcase control-runc cuda-fail runc "$REQ_NONE" '' --host -- --runtime runc
check 'run_case: a negative control that finds CUDA is a failure' equal "$((FAILDELTA > 0))" 1
FAKE_DOCKER_OUT='docker: Error response from daemon: OCI runtime create failed: nvidia-container-runtime did not terminate successfully'
FAKE_DOCKER_RC=125
CASE_NAME=control-bad-device-env
MOCK_INSPECT_LINE="$INSPECT_NONE"
MOCK_JOURNAL=''
runcase control-bad-device-env reject nvidia "$REQ_NONE" 'unsupported device id: 99' --host -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=99
check 'run_case: a rejection whose reason cannot be attributed FAILS (never "failed somehow")' equal "$((FAILDELTA > 0))" 1
check 'run_case: ... and says the reason never appeared' contains "$CASE_OUT" "'unsupported device id: 99' never appeared"
MOCK_JOURNAL="time=x level=error msg=\"container $CID: unsupported device id: 99\""
runcase control-bad-device-env reject nvidia "$REQ_NONE" 'unsupported device id: 99' --host -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=99
check 'run_case: the reason in the daemon journal lines of THIS container id is accepted' equal "$FAILDELTA" 0
MOCK_JOURNAL="time=x level=error msg=\"container $(printf 'd%.0s' $(seq 1 64)): unsupported device id: 99\""
runcase control-bad-device-env reject nvidia "$REQ_NONE" 'unsupported device id: 99' --host -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=99
check 'run_case: ... but the same line of ANOTHER container id is not' equal "$((FAILDELTA > 0))" 1
MOCK_JOURNAL=''
FAKE_DOCKER_OUT='docker: Error: unsupported device id: 99'
runcase control-bad-device-env reject nvidia "$REQ_NONE" 'unsupported device id: 99' --host -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=99
check 'run_case: the reason in the docker output is accepted' equal "$FAILDELTA" 0
MOCK_INSPECT_LINE='runtime=nvidia network=host privileged=false readonly=true devices=null deviceRequests=null'
runcase control-bad-device-env reject nvidia "$REQ_NONE" 'unsupported device id: 99' --host -- --runtime nvidia -e NVIDIA_VISIBLE_DEVICES=99
check 'run_case: a container with another network mode fails the inspect check' equal "$((FAILDELTA > 0))" 1
check 'sv_case_evidence: only lines naming the id' equal "$(MOCK_JOURNAL=$'a\nxx'"$CID"$'yy\nb' sv_case_evidence 1700000000 "$CID")" "xx${CID}yy"
check 'sv_case_evidence: no container id -> no lines' equal "$(MOCK_JOURNAL=anything sv_case_evidence 1700000000 '')" ''
unset -f sleep journalctl

# --- guard ---------------------------------------------------------------------------------------------------------------------------------
check 'sensors: 60 C and 40 % are fine to start' sv_sensor_ok 60000 40 "$SV_START_MC"
refuse 'sensors: 70 C does not start' sv_sensor_ok 70000 40 "$SV_START_MC"
check 'sensors: 74 C keeps running' sv_sensor_ok 74999 40 "$SV_ABORT_MC"
refuse 'sensors: 75 C aborts' sv_sensor_ok 75000 40 "$SV_ABORT_MC"
refuse 'sensors: RAM 92 % aborts' sv_sensor_ok 50000 92 "$SV_ABORT_MC"
refuse 'sensors: unreadable temperature (0) is never safe' sv_sensor_ok 0 10 "$SV_START_MC"
refuse 'sensors: unreadable RAM (-1) is never safe' sv_sensor_ok 50000 -1 "$SV_START_MC"
mkdir -p "$T/sys/class/thermal/thermal_zone0" "$T/sys/class/thermal/thermal_zone1" "$T/proc"
echo 41000 >"$T/sys/class/thermal/thermal_zone0/temp"
echo 58500 >"$T/sys/class/thermal/thermal_zone1/temp"
printf 'MemTotal:       1000 kB\nMemAvailable:    250 kB\n' >"$T/proc/meminfo"
SV_SYSFS=$T/sys
PROC_ROOT_SAVE=$PROC_ROOT
PROC_ROOT=$T/proc
sv_read_sensors
check 'sensors: the hottest zone is used' equal "$TEMP_MC" 58500
check 'sensors: RAM use is computed from MemAvailable' equal "$RAM_PCT" 75
echo garbage >"$T/sys/class/thermal/thermal_zone0/temp"
rm "$T/sys/class/thermal/thermal_zone1/temp"
sv_read_sensors
check 'sensors: unparsable or missing readings give 0 (unsafe), not a guess' equal "$TEMP_MC" 0
printf 'MemTotal:       1000 kB\n' >"$T/proc/meminfo"
sv_read_sensors
check 'sensors: no MemAvailable gives -1 (unsafe)' equal "$RAM_PCT" -1
PROC_ROOT=$PROC_ROOT_SAVE
SV_SYSFS=/sys
check 'guard: the thresholds are the ones of the private-daemon validation (start 70 C, abort 75 C, RAM 92 %)' bash -c '
  grep -q "TEMP_MC < 70000" "$1" && grep -q "TEMP_MC >= 75000" "$1" && grep -q "RAM_PCT < 92" "$1" && [[ $2 = 70000 && $3 = 75000 && $4 = 92 ]]' _ "$PRIVATE_BOARD" "$SV_START_MC" "$SV_ABORT_MC" "$SV_RAM_MAX_PCT"
check 'guard: the lock is the one of the private-daemon validation and every other GPU/build job' bash -c 'grep -qF "lock=$2" "$1"' _ "$PRIVATE_BOARD" "$SV_LOCK"
guard=$(declare -f sv_guarded_run)
check 'guard: takes the lock exclusively with a bounded wait' contains "$guard" 'flock -x -w "\$SV_LOCK_WAIT" 9'
check 'guard: checks the sensors against the start limit before the child starts' contains "$guard" 'SV_START_MC'
check 'guard: ... and against the abort limit every second while it runs' bash -c 'grep -q SV_ABORT_MC <<<"$1" && grep -q "sleep 1" <<<"$1"' _ "$guard"
check 'guard: terminates the child on a safety abort (its own cleanup then runs)' contains "$guard" 'kill -TERM "\$child"'
entry=$(declare -f sv_entry)
check 'entry: run goes through the guard' contains "$entry" 'sv_guarded_run sv_main run'
check 'entry: preflight takes no lock and creates nothing (sv_main preflight)' contains "$entry" 'sv_main preflight'
mainfn=$(declare -f sv_main)
order=$(grep -nE 'sv_preflight|make_run_dir|record_inputs|build_image|sv_import_image|sv_run_cases|sv_cleanup;|sv_verify_clean|sv_inventory|sdi_collect_facts' <<<"$mainfn" | sed -E 's/^[0-9]+: *//' | tr '\n' ' ')
check 'main: order is preflight, directory, inputs, inventory, build, import, cases, cleanup, verify, inventory, facts' contains "$order" '^sv_preflight .*make_run_dir .*record_inputs.*sv_inventory.*build_image .*sv_import_image.*sv_run_cases.*sv_cleanup.*sv_verify_clean.*sv_inventory.*sdi_collect_facts'
check 'main: nothing is created before the preflight returns' bash -c '
  p=$(grep -n "sv_preflight " <<<"$1" | head -n 1 | cut -d: -f1); m=$(grep -n "make_run_dir" <<<"$1" | head -n 1 | cut -d: -f1); [[ $p -lt $m ]]' _ "$mainfn"

# --- static scan of the board script ------------------------------------------------------------------------------------------------------------
code=$(grep -v '^[[:space:]]*#' "$BOARD" | awk '/^readonly SV_NEED_TOOLS=\(/ { skip = 1 } !skip { print } skip && /^\)/ { skip = 0 }')
# Human-readable log messages can mention forbidden operations without executing them.
code_commands=$(grep -vE '^[[:space:]]*(log|echo|pass_check|fail_check) ' <<<"$code")
check 'static: docker verbs used through sdi_docker are info, inspect, ps, images, import, run-free, rm, image and the two read-only listings' equal \
  "$(grep -oE 'sdi_docker +[a-z]+' <<<"$code" | awk '{print $2}' | sort -u | tr '\n' ' ')" 'image images import info inspect network ps rm volume '
check 'static: sdi_docker image is only used with inspect and rm' equal "$(grep -oE 'sdi_docker +image +[a-z]+' <<<"$code" | awk '{print $3}' | sort -u | tr '\n' ' ')" 'inspect rm '
check 'static: sdi_docker network/volume are only listed' equal "$(grep -oE 'sdi_docker +(network|volume) +[a-z]+' <<<"$code" | awk '{print $3}' | sort -u | tr '\n' ' ')" 'ls '
check 'static: exactly one container removal and it is the ownership-checked helper' equal "$(grep -c 'sdi_docker rm' <<<"$code")" 1
check 'static: ... it runs only after sv_container_owned' contains "$(declare -f sv_rm_container | tr '\n' ' ')" 'sv_container_owned .* sdi_docker rm -f'
check 'static: exactly one image removal and it follows the label/id check' equal "$(grep -c 'sdi_docker image rm' <<<"$code")" 1
check 'static: ... after the label and id comparison' contains "$(declare -f sv_cleanup | tr '\n' ' ')" 'glab = "\$TOKEN".*SV_IMAGE_ID.*sdi_docker image rm'
check 'static: exactly one recursive file removal and it targets the marker-checked directory' equal "$(grep -E '(^|[^[:alnum:]_.-])rm +-' <<<"$code" | grep -vc 'sdi_docker')" 1
check 'static: ... it is rm -rf --one-file-system -- "$STAGE" after own_dir' contains "$(declare -f sv_cleanup | tr '\n' ' ')" 'own_dir "\$STAGE".*rm -rf --one-file-system -- "\$STAGE"'
refuse 'static: no systemctl at all (nothing restarted, reloaded or started)' contains "$code" 'systemctl|systemd-run|service +(docker|containerd)'
refuse 'static: no signal to dockerd/containerd, no pkill/killall' contains "$code" 'kill +(-HUP|-s +HUP|-1)|SIGHUP|pkill|killall'
refuse 'static: no package, module, boot or power command' contains "$code_commands" '(^|[^[:alnum:]_.-])(pacman|modprobe|insmod|rmmod|depmod|reboot|poweroff|shutdown|halt|kexec|mount|dracut|mkinitcpio|useradd|usermod|gpasswd)([^[:alnum:]_.-]|$)'
refuse 'static: no firewall, link, route or sysctl change' contains "$code" 'nft +(add|delete|flush|insert|replace|-f)|(^|[^[:alnum:]_-])(iptables|ip6tables)( +-|$)|ip +(link|addr|route|rule) +(add|del|set|flush)|sysctl +-w|brctl'
refuse 'static: no docker verb that changes daemon, network, registry or other images' contains "$code" '(^|[^_[:alnum:]-])docker +(pull|push|login|logout|build|commit|save|load|tag|prune|system|restart|stop|kill|update|exec|cp|create|start|pause|unpause|plugin|swarm|context|config|daemon)([^[:alnum:]_-]|$)|sdi_docker +(pull|push|login|build|commit|save|load|tag|system|restart|stop|kill|update|exec|cp|create|start|plugin|swarm|config)|prune'
refuse 'static: the container is never started with a weaker setup' contains "$code_commands" '--privileged|--cap-add|--device[ =]|--network +host|--net[ =]host|--pid[ =]|--ipc[ =]|--userns|--uts|--volume|--mount|--restart|--rm( |$)|seccomp=unconfined|apparmor=unconfined'
check 'static: every container is hardened' contains "$code" '--network none --read-only --cap-drop ALL'
check 'static: ... no-new-privileges, bounded pids/cpu/memory/log, never pulls' contains "$code" 'no-new-privileges --pids-limit 64 --cpus 2 --memory 2g'
check 'static: the image is imported with the ownership label and a per-run tag' contains "$code" '--change "LABEL \$SV_LABEL=\$TOKEN"'
check 'static: no redirect writes a file outside the run directory (only /dev/null, stderr and heredoc-free pipes)' equal \
  "$(sed -E 's#[0-9]*>[[:space:]]*/dev/null##g; s#[0-9]*>&[0-9]##g; s#<<<#   #g' <<<"$code" | grep -cE '[^-=<]>>?[[:space:]]*["$/]')" 0
refuse 'static: no tee or install into the system' contains "$code" '(^|[^[:alnum:]_.-])(tee|install|chmod|chown|ln|mv|cp)( |$)'
check 'static: no write below /etc, /opt, /usr, /lib or /var/lib' bash -c '! grep -E "(^|[^[:alnum:]_.-])(install|tee|cp|mv|rm|mkdir|touch)( |$).*(/etc/|/opt/|/usr/|/lib/|/var/lib/)" <<<"$1"' _ "$code"
check 'static: the daemon is asked only about the system socket, never the caller config or context' contains "$code" 'env -u DOCKER_HOST -u DOCKER_CONTEXT DOCKER_CONFIG=/nonexistent-xavier-sdi docker -H unix:///var/run/docker.sock'
check 'static: reuses the shared judge, inspect, build and gate code instead of copying it' bash -c '
  ! grep -qE "^(judge_case|inspect_ok|build_image|ldd_closure|sdi_assess|sdi_collect_facts)\(\)" "$1"' _ "$BOARD"
check 'static: --confirm-system-daemon is required by run' contains "$(declare -f sv_entry)" 'confirm != 1'
check 'static: refusal exit code 4 and usage exit code 2 are distinct' contains "$(declare -f sv_refuse sv_usage | tr '\n' ' ')" 'exit 4.*exit 2'

# --- one-stream loading (what the launcher sends under `bash -s`) -----------------------------------------------------------------------------
STREAM=$T/stream.sh
{
  printf 'XAVIER_DOCKER_GPU_SOURCE_ONLY=1\nXAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY=1\n'
  cat "$PRIVATE_BOARD" "$SDI_BOARD"
  printf '\nunset XAVIER_DOCKER_GPU_SOURCE_ONLY XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY\n'
  cat "$BOARD"
} >"$STREAM"
run_stream() { env -u XAVIER_SYSTEM_VALIDATION_SOURCE_ONLY bash -s -- "$@" <"$STREAM" 2>"$T/stream.err" >"$T/stream.out"; }
run_stream; rc=$?
check 'stream: no arguments -> usage, exit 2' equal "$rc" 2
check 'stream: ... printed by the board script' contains "$(<"$T/stream.err")" 'usage: validate_system_docker_gpu_board.sh preflight'
run_stream bogus; check 'stream: unknown mode -> exit 2' equal "$?" 2
run_stream run QUJD; check 'stream: run without --confirm-system-daemon -> exit 2, nothing started' equal "$?" 2
check 'stream: ... and says why' contains "$(<"$T/stream.err")" '--confirm-system-daemon'
run_stream run 'not base64!' --confirm-system-daemon; check 'stream: run with an invalid probe argument -> exit 2' equal "$?" 2
run_stream preflight --confirm-system-daemon; check 'stream: preflight does not take --confirm-system-daemon' equal "$?" 2
run_stream preflight --bogus; check 'stream: unknown flag -> exit 2' equal "$?" 2
run_stream run QUJD --confirm-system-daemon --bogus; check 'stream: unknown flag after run -> exit 2' equal "$?" 2
if [[ $(id -u) != 0 ]]; then
  run_stream preflight; rc=$?
  check 'stream: preflight as a non-root user -> refused (exit 4)' equal "$rc" 4
  check 'stream: ... and says so' contains "$(<"$T/stream.err")" 'REFUSED: must run as root'
else
  printf 'skip stream: non-root refusal checks (running as root; a preflight here would query the real docker)\n'
fi
check 'sourcing from the directory loads the shared helpers' bash -c '
  export XAVIER_SYSTEM_VALIDATION_SOURCE_ONLY=1; . "$1"; declare -F judge_case sdi_assess build_image sv_gate >/dev/null' _ "$BOARD"

# --- launcher -------------------------------------------------------------------------------------------------------------------------------
LB=$T/launcher-bin
mkdir -p "$LB"
cat >"$LB/ssh" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$LAUNCH_DIR/ssh.args"
cat >"$LAUNCH_DIR/ssh.stdin"
exit 0
EOF
chmod 0755 "$LB/ssh"
export LAUNCH_DIR=$T
launch() { rm -f "$T/ssh.args" "$T/ssh.stdin"; env PATH="$LB:$PATH" XAVIER_HOST=testboard XOS_CONFIG=/nonexistent bash "$LAUNCHER" "$@" >"$T/launch.out" 2>"$T/launch.err"; }
for a in '' 'bogus' 'run' 'run --require-gpus' 'preflight --confirm-system-daemon' 'run --confirm-system-daemon --bogus' 'preflight extra' 'run --confirm-system-daemon; reboot' 'preflight $(id)'; do
  # shellcheck disable=SC2086
  launch $a
  check "launcher: '$a' exits 2 locally" equal "$?" 2
  refuse "launcher: '$a' never reaches ssh" test -e "$T/ssh.args"
done
launch preflight; rc=$?
check 'launcher: preflight runs' equal "$rc" 0
check 'launcher: preflight asks ssh for sudo -n bash -s with exactly the mode' equal "$(tr '\n' ' ' <"$T/ssh.args")" '-o BatchMode=yes -o ServerAliveInterval=15 -o ServerAliveCountMax=4 testboard sudo -n bash -s -- preflight '
launch preflight --require-gpus
check 'launcher: --require-gpus is passed on' contains "$(tr '\n' ' ' <"$T/ssh.args")" 'bash -s -- preflight --require-gpus $'
launch run --confirm-system-daemon --require-gpus; rc=$?
check 'launcher: run with confirmation' equal "$rc" 0
args=$(<"$T/ssh.args")
check 'launcher: run passes mode, base64 probe, and both flags in order' contains "$(tr '\n' ' ' <<<"$args")" 'bash -s -- run [A-Za-z0-9+/=]+ --confirm-system-daemon --require-gpus $'
probe_arg=$(awk '/^run$/{getline; print; exit}' <<<"$args")
check 'launcher: the probe argument is the repository probe source' equal "$(printf '%s' "$probe_arg" | base64 -d | sha256sum)" "$(sha256sum <"$HERE/docker_gpu_probe.cu")"
first=$(head -n 2 "$T/ssh.stdin" | tr '\n' ' ')
check 'launcher: the stream starts by selecting SOURCE_ONLY for the two helpers' equal "$first" 'XAVIER_DOCKER_GPU_SOURCE_ONLY=1 XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY=1 '
p1=$(grep -n 'board half of the isolated Docker' "$T/ssh.stdin" | head -n 1 | cut -d: -f1)
p2=$(grep -n 'board half of the READ-ONLY system-Docker' "$T/ssh.stdin" | head -n 1 | cut -d: -f1)
p3=$(grep -n 'board half of the SYSTEM-daemon functional' "$T/ssh.stdin" | head -n 1 | cut -d: -f1)
p4=$(grep -n '^unset XAVIER_DOCKER_GPU_SOURCE_ONLY XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY' "$T/ssh.stdin" | head -n 1 | cut -d: -f1)
check 'launcher: private-daemon helper, read-only report helper, SOURCE_ONLY unset, then the system board script' bash -c '[[ -n $1 && $1 -lt $2 && $2 -lt $4 && $4 -lt $3 ]]' _ "$p1" "$p2" "$p3" "$p4"
check 'launcher: the stream equals the three scripts byte for byte' bash -c '
  { cat "$2" "$3"; printf "\nunset XAVIER_DOCKER_GPU_SOURCE_ONLY XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY\n"; cat "$4"; } >"$5"
  tail -n +3 "$1" | cmp -s - "$5"' _ "$T/ssh.stdin" "$PRIVATE_BOARD" "$SDI_BOARD" "$BOARD" "$T/expected.stream"
refuse 'launcher: the launcher itself never writes on the workstation or touches docker' contains "$(grep -v '^[[:space:]]*#' "$LAUNCHER")" '(^|[^[:alnum:]_.-])(rm|mv|cp|tee|docker|sudo +[^-])( |$)'
launch_nohost() { env -u XAVIER_HOST -u XOS_BOARD_HOST PATH="$LB:$PATH" XOS_CONFIG=/nonexistent bash "$LAUNCHER" preflight >/dev/null 2>"$T/nohost.err"; }
launch_nohost; check 'launcher: no board configured -> exit 2 naming the key' equal "$?" 2
check 'launcher: ... the message names XAVIER_HOST' contains "$(<"$T/nohost.err")" 'XAVIER_HOST'

# --- documentation ---------------------------------------------------------------------------------------------------------------------------
if [[ -f $DOC ]]; then
  doc=$(<"$DOC")
  check 'doc: every script it names exists' bash -c 'for s in $(grep -ohE "[A-Za-z0-9_]+\.(sh|cu)" "$1" | sort -u); do [ -e "$2/$s" ] || { echo "missing $s"; exit 1; }; done' _ "$DOC" "$HERE"
  check 'doc: names the system validation launcher and its selftest' bash -c 'grep -q "validate_system_docker_gpu\.sh" "$1" && grep -q "selftest_system_validation\.sh" "$1"' _ "$DOC"
  check 'doc: states the confirmation flag' contains "$doc" '--confirm-system-daemon'
  check 'doc: states the refusal exit code' contains "$doc" 'exit 4'
  check 'doc: states what is not claimed' contains "$doc" 'NOT CLAIMED|not claimed|Not claimed'
else
  printf 'FAIL doc: %s is missing\n' "$DOC"
  bad=$((bad + 1))
fi

printf '%s checks, %s failed\n' "$n" "$bad"
((bad == 0))
