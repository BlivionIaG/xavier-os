#!/usr/bin/env bash
# Purpose: offline self-test of the system-Docker integration tooling (no board, no docker, no network, no root, nothing outside a mktemp dir):
#   check_system_docker_integration.sh, system_docker_integration_board.sh, render_system_integration_plan.sh and SYSTEM_INTEGRATION.md.
# Why: these decide what may be said about the system dockerd and prepare a change to it, so the logic must be proven on canned input first:
#   * the verdict logic requires both CDI aliases for standalone --gpus and does not confuse unknown configurations with prerequisites met;
#   * the board script is READ-ONLY (static scan: no mutating command, no redirect to a file, only info/ps/inspect and is-active/show,
#     only pacman -Q) and never prints file contents or environment variables other than the PATH value;
#   * fact collection against a fixture tree with mocked docker/systemctl/pacman;
#   * the launcher validates its arguments locally (the remote shell re-parses them) and sends exactly the board script;
#   * the plan renderer: refuses unsafe input, preserves every existing daemon.json key, adds only runtimes.nvidia, never touches default-runtime,
#     contacts nothing (fake ssh/docker/sudo/systemctl record any call), unmerge round-trips, the rendered runtime configuration matches
#     the one the private-daemon validation generated (except the documented differences), and the plan/rollback texts contain no restart,
#     no package install and no rm outside the paths they own.
# Usage: bash scripts/llm/xavier_container/selftest_system_integration.sh   (bash >= 4, GNU coreutils; python3 for the renderer checks)
# Exit 0 only when every check passed. Owner: Xavier OS.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
((BASH_VERSINFO[0] >= 4)) || { echo "selftest_system_integration.sh needs bash >= 4 (found $BASH_VERSION)" >&2; exit 2; }
stat -c %u / >/dev/null 2>&1 || { echo 'selftest_system_integration.sh needs GNU coreutils (stat -c, readlink -f, date -d); run it on the board or a Linux host' >&2; exit 2; }
BOARD=$HERE/system_docker_integration_board.sh
LAUNCHER=$HERE/check_system_docker_integration.sh
RENDER=$HERE/render_system_integration_plan.sh
VALIDATE_BOARD=$HERE/validate_docker_gpu_board.sh
DOC=$HERE/SYSTEM_INTEGRATION.md
export XAVIER_SYSTEM_INTEGRATION_SOURCE_ONLY=1
# shellcheck source=system_docker_integration_board.sh
. "$BOARD"
set +e # the sourced script enables errexit; this harness reports failures itself
umask 022 # fixture modes below must not depend on the caller's umask
orig_defs=$(declare -f sdi_collect_facts sdi_is_chardev sdi_docker) # restored after the mocks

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

T=$(mktemp -d "${TMPDIR:-/tmp}/xavier-system-integration-selftest.XXXXXX")
trap 'rm -rf -- "$T"' EXIT

# --- verdict logic on canned facts ---------------------------------------------------------------------------------------------------------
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
assess_text() { sdi_assess < <(mkfacts "$@"); }
verdict() { # ID TEXT: the verdict word of "ROUTE ID VERDICT"
  awk -v id="$1" '$1 == "ROUTE" && $2 == id { print $3 }' <<<"$2"
}
registered=(docker.runtime.nvidia=/opt/xavier-nvidia-container-toolkit/1.20.1/bin-nvidia-runtime nvidia_runtime.state=executable-secure)
gpus_ready=(dockerd.path_hook=/usr/bin/nvidia-container-runtime-hook dockerd.hook_mtime_epoch=500 dockerd.env_ctk_config=yes)

out=$(assess_text)
check 'verdict: nothing registered -> runtime-nvidia BLOCKED' equal "$(verdict runtime-nvidia "$out")" BLOCKED
check 'verdict: the reason names the missing runtime' contains "$out" "no runtime named 'nvidia' is registered"
check 'verdict: nothing registered -> gpus-all-with-runtime-nvidia BLOCKED' equal "$(verdict gpus-all-with-runtime-nvidia "$out")" BLOCKED
check 'verdict: plain --gpus all is UNSUPPORTED with the default runtime runc' equal "$(verdict gpus-all-plain "$out")" BLOCKED
check 'verdict: plain --gpus all says why' contains "$out" "UNSUPPORTED in CSV mode: without --runtime nvidia NVIDIA's hook refuses --gpus"
check 'plan: a clean system daemon is READY for stage 1' contains "$out" '^PLAN stage1-reload READY'
check 'text: states that nothing was run in a container' contains "$out" 'NOT CLAIMED: no container was started and no GPU was used'
refuse 'text: never says PASS' contains "$out" '(^|[^A-Z-])PASS([^A-Z-]|$)'
refuse 'text: the legend does not call PREREQ-MET a validation' contains "$out" 'PREREQ-MET (means|is) (validated|proof)'

out=$(assess_text "${registered[@]}")
check 'verdict: secure registered runtime -> runtime-nvidia PREREQ-MET' equal "$(verdict runtime-nvidia "$out")" PREREQ-MET
check 'verdict: ... but --gpus is BLOCKED without the hook on dockerd PATH' equal "$(verdict gpus-all-with-runtime-nvidia "$out")" BLOCKED
check 'verdict: ... and the reason explains the daemon-start registration' contains "$out" 'registers the --gpus device driver only when it finds that hook at daemon START'
check 'verdict: ... plain --gpus all stays BLOCKED' equal "$(verdict gpus-all-plain "$out")" BLOCKED
check 'plan: an already registered runtime makes stage 1 NOT-READY' contains "$out" '^PLAN stage1-reload NOT-READY'
check 'verdict: insecure runtime path is BLOCKED' equal "$(verdict runtime-nvidia "$(assess_text "${registered[@]}" nvidia_runtime.state=executable-insecure)")" BLOCKED
check 'verdict: non-executable runtime path is BLOCKED' equal "$(verdict runtime-nvidia "$(assess_text "${registered[@]}" nvidia_runtime.state=not-executable)")" BLOCKED
check 'verdict: bare runtime name is only UNVERIFIED' equal "$(verdict runtime-nvidia "$(assess_text docker.runtime.nvidia=nvidia-container-runtime nvidia_runtime.state=bare-name)")" UNVERIFIED

out=$(assess_text "${registered[@]}" "${gpus_ready[@]}")
check 'verdict: hook on PATH, dockerd started after it, config pinned -> gpus route PREREQ-MET' equal "$(verdict gpus-all-with-runtime-nvidia "$out")" PREREQ-MET
check 'verdict: ... plain --gpus all is still BLOCKED' equal "$(verdict gpus-all-plain "$out")" BLOCKED
check 'verdict: hook newer than the daemon start -> BLOCKED (restart required)' equal "$(verdict gpus-all-with-runtime-nvidia "$(assess_text "${registered[@]}" "${gpus_ready[@]}" dockerd.hook_mtime_epoch=2000)")" BLOCKED
check 'verdict: nvidia-cdi-hook on dockerd PATH -> UNVERIFIED' equal "$(verdict gpus-all-with-runtime-nvidia "$(assess_text "${registered[@]}" "${gpus_ready[@]}" dockerd.path_cdi_hook=/usr/bin/nvidia-cdi-hook)")" UNVERIFIED
cdi_hook=dockerd.path_cdi_hook=/opt/xavier-nvidia-container-toolkit/1.20.1/docker-hook-bin/nvidia-cdi-hook
out=$(assess_text "${registered[@]}" "${gpus_ready[@]}" "$cdi_hook" 'docker.cdi_devices=nvidia.com/gpu=0 nvidia.com/gpu=all')
check 'verdict: both registered CDI aliases allow standalone --gpus with runc' equal "$(verdict gpus-all-plain "$out")" PREREQ-MET
check 'verdict: verified CDI registry preserves the explicit NVIDIA route' equal "$(verdict gpus-all-with-runtime-nvidia "$out")" PREREQ-MET
out=$(assess_text "${registered[@]}" "${gpus_ready[@]}" "$cdi_hook" 'docker.cdi_devices=nvidia.com/gpu=0')
check 'verdict: a partial CDI registry cannot establish standalone --gpus all' equal "$(verdict gpus-all-plain "$out")" BLOCKED
check 'verdict: no NVIDIA_CTK_CONFIG_FILE_PATH in dockerd -> UNVERIFIED' equal "$(verdict gpus-all-with-runtime-nvidia "$(assess_text "${registered[@]}" "${gpus_ready[@]}" dockerd.env_ctk_config=no)")" UNVERIFIED
check 'verdict: unreadable dockerd PATH -> UNVERIFIED' equal "$(verdict gpus-all-with-runtime-nvidia "$(assess_text "${registered[@]}" dockerd.path_hook=unreadable dockerd.env_ctk_config=unreadable)")" UNVERIFIED
check 'verdict: unknown start time -> UNVERIFIED' equal "$(verdict gpus-all-with-runtime-nvidia "$(assess_text "${registered[@]}" "${gpus_ready[@]}" dockerd.start_epoch=unknown)")" UNVERIFIED
out=$(assess_text "${registered[@]}" "${gpus_ready[@]}" docker.default_runtime=nvidia)
check 'verdict: default runtime nvidia makes plain --gpus all at best UNVERIFIED' equal "$(verdict gpus-all-plain "$out")" UNVERIFIED
check 'verdict: ... and the reason is the changed default for every container' contains "$out" 'default-runtime is nvidia'
refuse 'verdict: plain --gpus all is never PREREQ-MET (default nvidia)' equal "$(verdict gpus-all-plain "$out")" PREREQ-MET

for x in userland=r35 docker.reachable=no device./dev/nvmap=absent device./dev/dri/renderD128=not-char-device; do
  out=$(assess_text "${registered[@]}" "${gpus_ready[@]}" "$x")
  check "verdict: $x blocks runtime-nvidia" equal "$(verdict runtime-nvidia "$out")" BLOCKED
  check "verdict: $x blocks the gpus route" equal "$(verdict gpus-all-with-runtime-nvidia "$out")" BLOCKED
done
check 'verdict: rootless dockerd is UNVERIFIED' equal "$(verdict runtime-nvidia "$(assess_text "${registered[@]}" 'docker.security_options=["name=rootless"]')")" UNVERIFIED
check 'verdict: userns remapping is UNVERIFIED' equal "$(verdict runtime-nvidia "$(assess_text "${registered[@]}" 'docker.security_options=["name=userns"]')")" UNVERIFIED

for x in dockerd.flag_add_runtime=yes dockerd.flag_config_file=yes dockerd.flag_default_runtime=yes daemon_json.mentions.nvidia=yes \
  docker.service.has_exec_reload=no docker.reachable=no docker.service=inactive sidebyside.versions=1.20.1; do
  check "plan: $x makes stage 1 NOT-READY" contains "$(assess_text "$x")" '^PLAN stage1-reload NOT-READY'
done

# --require: exit 3 unless PREREQ-MET; the facts are always printed first.
sdi_collect_facts() { mkfacts "${registered[@]}"; }
rep=$(sdi_report assess runtime-nvidia); rc=$?
check 'report: --require runtime-nvidia is met -> exit 0' equal "$rc" 0
rep=$(sdi_report assess gpus-all-with-runtime-nvidia); rc=$?
check 'report: --require gpus route not met -> exit 3' equal "$rc" 3
check 'report: ... names the route and verdict' contains "$rep" 'REQUIRED ROUTE gpus-all-with-runtime-nvidia is BLOCKED'
rep=$(sdi_report assess gpus-all-plain); rc=$?
check 'report: --require gpus-all-plain is never met -> exit 3' equal "$rc" 3
rep=$(sdi_report facts ''); rc=$?
check 'report: facts mode prints no verdicts' equal "$(grep -c '^ROUTE ' <<<"$rep")" 0
check 'report: facts mode exits 0' equal "$rc" 0
unset -f sdi_collect_facts
eval "$orig_defs"
for args in '' 'bogus' 'facts extra' 'assess --require' 'assess --require nope' 'assess extra' 'assess --require runtime-nvidia extra'; do
  # shellcheck disable=SC2086
  (sdi_main $args) >/dev/null 2>&1
  check "usage: '$args' exits 2" equal "$?" 2
done

# --- fact collection against a fixture tree with mocked commands ---------------------------------------------------------------------
R=$T/root
mkdir -p "$R"/{run/xavier,proc/4242,etc/docker,usr/bin,usr/local/bin,opt/xavier-nvidia-container-toolkit/1.20.1,sys/class/net/docker0,etc/cdi,dev/nvgpu,dev/dri}
echo r36 >"$R/run/xavier/userland"
printf '/usr/bin/dockerd\0-H\0fd://\0--add-runtime=x=/y\0' >"$R/proc/4242/cmdline"
printf 'PATH=%s\0SECRET_TOKEN=hunter2\0' '/usr/local/bin:/usr/bin' >"$R/proc/4242/environ"
printf '{"auths": {"r.example": "TOPSECRETAUTH"}, "features": {}}\n' >"$R/etc/docker/daemon.json"
printf '#!/bin/sh\n' >"$R/usr/bin/nvidia-container-runtime-hook"
chmod 0755 "$R/usr/bin/nvidia-container-runtime-hook"
echo 7 >"$R/sys/class/net/docker0/ifindex"
: >"$R/dev/nvmap"
: >"$R/dev/dri/renderD128"
ROOT=$(readlink -f "$R")
sdi_is_chardev() { [[ $1 == /dev/nvmap ]]; }
sdi_docker() {
  case "$*" in
    *ServerVersion*) echo '29.7.0|runc|systemd|overlayfs|false|0' ;;
    *Runtimes*) printf 'io.containerd.runc.v2=runc\nrunc=runc\n' ;;
    *SecurityOptions*) echo '["name=seccomp,profile=builtin"]' ;;
    'ps -aq') ;;
    *) return 1 ;;
  esac
}
systemctl() {
  case "$*" in
    'is-active docker.service') echo active ;;
    'show -p MainPID -p NRestarts docker.service') printf 'MainPID=4242\nNRestarts=0\n' ;;
    'show -p ExecReload --value docker.service') echo '{ path=/bin/kill ; argv[]=/bin/kill -s HUP $MAINPID ; }' ;;
    'show -p MainPID --value docker.service') echo 4242 ;;
    'show -p ActiveEnterTimestamp --value docker.service') echo 'Thu 2026-11-19 10:00:00 UTC' ;;
    *) return 1 ;;
  esac
}
pacman() { return 1; }
getent() { [[ $2 == docker ]] && echo 'docker:x:998:alice'; return 0; }
ip() { printf '1: lo: <LOOPBACK>\n2: eth0: <UP>\n'; }
sysctl() { echo 1; }
nft() { echo 'table inet fixture'; }

facts1=$(sdi_collect_facts)
facts2=$(sdi_collect_facts)
check 'collect: deterministic (two runs give identical facts)' equal "$facts1" "$facts2"
refuse 'collect: every line is key=value' grep -qvE '^[A-Za-z0-9_./-]+=' <<<"$facts1"
check 'collect: userland' contains "$facts1" '^userland=r36$'
check 'collect: runtimes from docker info' contains "$facts1" '^docker\.runtime\.runc=runc$'
check 'collect: no nvidia runtime registered' equal "$(grep -c '^docker\.runtime\.nvidia=' <<<"$facts1")" 0
check 'collect: nvidia runtime state absent' contains "$facts1" '^nvidia_runtime\.state=absent$'
check 'collect: dockerd flag --add-runtime detected' contains "$facts1" '^dockerd\.flag_add_runtime=yes$'
check 'collect: dockerd PATH read' contains "$facts1" '^dockerd\.env_path=/usr/local/bin:/usr/bin$'
check 'collect: hook found on dockerd PATH' contains "$facts1" '^dockerd\.path_hook=/usr/bin/nvidia-container-runtime-hook$'
check 'collect: no cdi hook' contains "$facts1" '^dockerd\.path_cdi_hook=none$'
check 'collect: NVIDIA_CTK_CONFIG_FILE_PATH absent from dockerd env' contains "$facts1" '^dockerd\.env_ctk_config=no$'
check 'collect: dockerd start epoch parsed' contains "$facts1" '^dockerd\.start_epoch=[0-9]+$'
check 'collect: hook mtime recorded' contains "$facts1" '^dockerd\.hook_mtime_epoch=[0-9]+$'
check 'collect: daemon.json sha256' contains "$facts1" "^daemon_json\\.sha256=$(sha256sum <"$R/etc/docker/daemon.json" | cut -d' ' -f1)$"
check 'collect: daemon.json does not mention nvidia' contains "$facts1" '^daemon_json\.mentions\.nvidia=no$'
refuse 'collect: daemon.json content is never printed' contains "$facts1" 'TOPSECRETAUTH|r\.example'
refuse 'collect: other dockerd environment variables are never printed' contains "$facts1" 'hunter2|SECRET_TOKEN'
check 'collect: package absent' contains "$facts1" '^pacman\.nvidia-container-toolkit=absent$'
check 'collect: side-by-side prefix versions' contains "$facts1" '^sidebyside\.versions=1\.20\.1 $'
check 'collect: char device recorded' contains "$facts1" '^device\./dev/nvmap=[^ ]+ [0-7]+$'
check 'collect: non-char node flagged' contains "$facts1" '^device\./dev/dri/renderD128=not-char-device$'
check 'collect: missing node flagged' contains "$facts1" '^device\./dev/nvhost-ctrl=absent$'
check 'collect: group members' contains "$facts1" '^group\.docker=998:alice$'
check 'collect: docker0 ifindex' contains "$facts1" '^net\.docker0_ifindex=7$'
check 'collect: nft hash' contains "$facts1" '^net\.nft_sha256=[0-9a-f]{64}$'
out=$(sdi_assess <<<"$facts1")
check 'collect+assess: the fixture is BLOCKED for runtime-nvidia' equal "$(verdict runtime-nvidia "$out")" BLOCKED
check 'collect+assess: the --add-runtime flag blocks the plan' contains "$out" '^PLAN stage1-reload NOT-READY'
unset -f sdi_is_chardev sdi_docker systemctl pacman getent ip sysctl nft
eval "$orig_defs"
ROOT=''

# --- path security ---------------------------------------------------------------------------------------------------------------------------
ROOT=$(readlink -f "$R")
SDI_TRUSTED_UID=$(id -u)
mkdir -p "$R/opt/rt"
chmod 0755 "$R/opt/rt"
printf '#!/bin/sh\n' >"$R/opt/rt/wrapper"
chmod 0755 "$R/opt/rt/wrapper"
check 'path: owned, not group/world writable -> executable-secure' equal "$(sdi_runtime_state /opt/rt/wrapper)" executable-secure
chmod 0775 "$R/opt/rt/wrapper"
check 'path: group-writable file -> executable-insecure' equal "$(sdi_runtime_state /opt/rt/wrapper)" executable-insecure
chmod 0755 "$R/opt/rt/wrapper"
chmod 0757 "$R/opt/rt"
check 'path: world-writable parent -> executable-insecure' equal "$(sdi_runtime_state /opt/rt/wrapper)" executable-insecure
chmod 0755 "$R/opt/rt"
SDI_TRUSTED_UID=$(($(id -u) + 1))
check 'path: owned by someone else -> executable-insecure' equal "$(sdi_runtime_state /opt/rt/wrapper)" executable-insecure
SDI_TRUSTED_UID=$(id -u)
chmod 0644 "$R/opt/rt/wrapper"
check 'path: not executable' equal "$(sdi_runtime_state /opt/rt/wrapper)" not-executable
check 'path: missing file' equal "$(sdi_runtime_state /opt/rt/none)" not-executable
check 'path: empty path' equal "$(sdi_runtime_state '')" absent
check 'path: bare name' equal "$(sdi_runtime_state nvidia-container-runtime)" bare-name
ln -s rt "$R/opt/link"
chmod 0755 "$R/opt/rt/wrapper"
check 'path: symlinked directory is resolved before checking' equal "$(sdi_runtime_state /opt/link/wrapper)" executable-secure
check 'path find: first executable on a colon PATH' equal "$(sdi_path_find /nonexistent:/opt/rt nvidia-none)" ''
check 'path find: finds the file' equal "$(sdi_path_find /nonexistent:/opt/rt wrapper)" /opt/rt/wrapper
ROOT=''
SDI_TRUSTED_UID=0

# --- the board script is read-only (static scan) -------------------------------------------------------------------------------------------
code=$(grep -v '^[[:space:]]*#' "$BOARD")
refuse 'read-only: no mutating command' contains "$code" '(^|[^[:alnum:]_.-])(rm|mv|cp|tee|install|mkdir|rmdir|chmod|chown|ln|truncate|dd|kill|pkill|reboot|shutdown|poweroff|modprobe|rmmod|insmod|mount|umount|systemd-run|iptables|ip6tables|useradd|usermod|gpasswd|sed -i)([^[:alnum:]_.-]|$)'
refuse 'read-only: no nft/ip/sysctl mutation' contains "$code" 'nft +(add|delete|flush|insert|replace|-f)|ip +(link|addr|route|rule) +(add|del|set|flush)|sysctl +-w'
refuse 'read-only: no systemctl state change' contains "$code" 'systemctl +(start|stop|restart|reload|kill|enable|disable|mask|unmask|daemon-reload|edit|set-property|reset-failed|isolate|reboot|poweroff|halt|suspend)'
check 'read-only: systemctl is used only with is-active and show' equal "$(grep -oE 'systemctl +[a-z-]+' <<<"$code" | awk '{print $2}' | sort -u | tr '\n' ' ')" 'is-active show '
check 'read-only: sdi_docker is used only with info, ps and inspect' equal "$(grep -oE 'sdi_docker +[a-z]+' <<<"$code" | awk '{print $2}' | sort -u | tr '\n' ' ')" 'info inspect ps '
refuse 'read-only: the docker CLI is only reached through sdi_docker' contains "$code" '(^|[^_[:alnum:]-])docker +(run|rm|rmi|pull|create|exec|start|stop|restart|kill|import|load|build|network|volume|system|cp|commit|tag|push|login)([^[:alnum:]_-]|$)'
check 'read-only: pacman is used only with -Q' equal "$(grep -oE 'pacman +-[A-Za-z]+' <<<"$code" | sort -u | tr '\n' ' ')" 'pacman -Q '
check 'read-only: no redirect writes anywhere but /dev/null' equal "$(sed -E 's#[0-9]*>[[:space:]]*/dev/null##g; s#[0-9]*>&[0-9]##g' <<<"$code" | grep -c '>')" 0
check 'read-only: the docker client never uses the caller config or context' contains "$code" 'env -u DOCKER_HOST -u DOCKER_CONTEXT DOCKER_CONFIG=/nonexistent-xavier-sdi docker -H'
check 'read-only: only the PATH variable of the dockerd environment is extracted' equal "$(grep -c '/environ"' <<<"$code")" 1
check 'device list agrees with the private-daemon validation' equal \
  "$(printf '%s\n' "${SDI_DEVICES[@]}")" \
  "$(bash -c 'export XAVIER_DOCKER_GPU_SOURCE_ONLY=1; . "$1"; printf "%s\n" "${DEVICES[@]}"' _ "$VALIDATE_BOARD")"

# --- launcher ------------------------------------------------------------------------------------------------------------------------------
FAKE=$T/fakebin
mkdir -p "$FAKE"
for c in ssh scp docker sudo systemctl pacman; do
  cat >"$FAKE/$c" <<EOF
#!/bin/sh
printf '%s %s\n' "$c" "\$*" >>"$T/calls"
cat >"$T/stdin-$c" 2>/dev/null || true
exit 97
EOF
  chmod 0755 "$FAKE/$c"
done
run_launcher() { env PATH="$FAKE:$PATH" XAVIER_HOST=fixture-host bash "$LAUNCHER" "$@" >/dev/null 2>&1; }
for args in 'bogus' 'facts extra' 'assess --require' 'assess --require nope' 'assess --require runtime-nvidia;id' 'assess extra'; do
  rm -f "$T/calls"
  # shellcheck disable=SC2086
  run_launcher $args
  rc=$?
  check "launcher: '$args' exits 2 locally" equal "$rc" 2
  check "launcher: '$args' never reaches ssh" test ! -e "$T/calls"
done
rm -f "$T/calls"
run_launcher assess --require gpus-all-plain
check 'launcher: a valid request goes to ssh once' equal "$(wc -l <"$T/calls")" 1
check 'launcher: batch mode, sudo -n, the route id verbatim' contains "$(cat "$T/calls")" '^ssh .*-o BatchMode=yes .* fixture-host sudo -n bash -s -- assess --require gpus-all-plain$'
check 'launcher: sends exactly the board script on stdin' cmp -s "$T/stdin-ssh" "$BOARD"
rm -f "$T/calls"
run_launcher
check 'launcher: no argument means assess' contains "$(cat "$T/calls")" 'sudo -n bash -s -- assess$'
refuse 'launcher: set XAVIER_HOST is required' env -u XAVIER_HOST -u XOS_BOARD_HOST XOS_CONFIG_FILE=/nonexistent PATH="$FAKE:$PATH" bash "$LAUNCHER" facts

# --- plan renderer -------------------------------------------------------------------------------------------------------------------------
if ! command -v python3 >/dev/null; then
  echo 'skip renderer checks (python3 not found)'
else
  PIN=$(printf 'ab%.0s' $(seq 1 32))
  WRAP=/opt/xavier-nvidia-container-toolkit/1.20.1/bin-nvidia-runtime
  render() { env PATH="$FAKE:$PATH" bash "$RENDER" render --pkg-sha256 "$PIN" "$@" >"$T/render.out" 2>&1; }
  rm -f "$T/calls"
  printf '{"log-driver": "journald", "features": {"containerd-snapshotter": true}, "registry-mirrors": ["https://m.example"], "live-restore": true}\n' >"$T/d1.json"
  printf '{"runtimes": {"crun": {"path": "/usr/bin/crun"}}, "default-runtime": "crun"}\n' >"$T/d2.json"
  printf '{}\n' >"$T/d3.json"
  # shellcheck disable=SC2016
  PYCMP='import json,sys
cur = json.load(open(sys.argv[1])); new = json.load(open(sys.argv[2])); name, path = sys.argv[3], sys.argv[4]
exp = json.loads(json.dumps(cur)); exp.setdefault("runtimes", {})[name] = {"path": path}
assert new == exp, (new, exp)
assert new.get("default-runtime") == cur.get("default-runtime"), "default-runtime changed"
assert [k for k in new if k not in cur] in ([], ["runtimes"]), "unexpected new top-level key"'
  for i in 1 2 3; do
    render --out "$T/plan$i" --daemon-json "$T/d$i.json"
    check "render d$i: succeeds" equal "$?" 0
    check "render d$i: only runtimes.nvidia is added; everything else, incl. default-runtime, is preserved" \
      python3 -c "$PYCMP" "$T/d$i.json" "$T/plan$i/payload/daemon.json.proposed" nvidia "$WRAP"
    check "render d$i: the plan directory is private" equal "$(stat -c %a "$T/plan$i")" 700
    check "render d$i: the original is copied unchanged" cmp -s "$T/d$i.json" "$T/plan$i/daemon.json.current"
    check "render d$i: the manifest verifies" bash -c 'cd "$1" && sha256sum -c MANIFEST.sha256 >/dev/null' _ "$T/plan$i/payload"
    unmerged=$T/un$i.json
    bash "$RENDER" unmerge --daemon-json "$T/plan$i/payload/daemon.json.proposed" --out "$unmerged" >/dev/null 2>&1
    check "unmerge d$i: round-trips to the original configuration" python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == json.load(open(sys.argv[2]))' "$unmerged" "$T/d$i.json"
  done
  check 'render: contacts nothing (no ssh/scp/docker/sudo/systemctl/pacman call)' test ! -e "$T/calls"
  render --out "$T/plan-none" --no-daemon-json
  check 'render --no-daemon-json: succeeds' equal "$?" 0
  check 'render --no-daemon-json: proposed is only the runtimes entry' python3 -c 'import json,sys; assert json.load(open(sys.argv[1])) == {"runtimes": {"nvidia": {"path": sys.argv[2]}}}' "$T/plan-none/payload/daemon.json.proposed" "$WRAP"
  check 'render --no-daemon-json: the plan records the absent file' grep -q 'ABSENT' "$T/plan-none/APPLY.txt"

  # Refusals: each must fail, name nothing it must not, and leave no output directory behind.
  printf '{"runtimes": {"nvidia": {"path": "/usr/bin/nvidia-container-runtime"}}}\n' >"$T/bad-has-nvidia.json"
  printf '// comment\n{"features": {}}\n' >"$T/bad-comment.json"
  printf '{"a": 1, "a": 2}\n' >"$T/bad-dup.json"
  printf '[1, 2]\n' >"$T/bad-array.json"
  printf '{"runtimes": ["x"]}\n' >"$T/bad-runtimes.json"
  printf '{"runtimes": null}\n' >"$T/bad-runtimes-null.json"
  printf '{not json' >"$T/bad-syntax.json"
  for f in has-nvidia comment dup array runtimes runtimes-null syntax; do
    render --out "$T/plan-bad-$f" --daemon-json "$T/bad-$f.json"
    check "render refuses daemon.json '$f'" test "$?" -ne 0
    check "render refusal '$f' leaves no output directory" test ! -e "$T/plan-bad-$f"
  done
  render --out "$T/plan1" --daemon-json "$T/d1.json"
  check 'render refuses an existing output directory' test "$?" -ne 0
  env PATH="$FAKE:$PATH" bash "$RENDER" render --out "$T/p-nopin" --daemon-json "$T/d1.json" >/dev/null 2>&1
  check 'render refuses a missing package pin' test "$?" -ne 0
  for badpin in abc "${PIN^^}" "${PIN}0" ''; do
    env PATH="$FAKE:$PATH" bash "$RENDER" render --pkg-sha256 "$badpin" --out "$T/p-badpin" --daemon-json "$T/d1.json" >/dev/null 2>&1
    check "render refuses the pin '${badpin:0:8}...'" test "$?" -ne 0
  done
  render --out "$T/p-both" --daemon-json "$T/d1.json" --no-daemon-json
  check 'render refuses --daemon-json together with --no-daemon-json' test "$?" -ne 0
  render --out "$T/p-neither"
  check 'render requires --daemon-json or --no-daemon-json' test "$?" -ne 0
  render --out "$T/p-missing" --daemon-json "$T/does-not-exist.json"
  check 'render refuses a missing daemon.json file' test "$?" -ne 0
  bash "$RENDER" unmerge --daemon-json "$T/d1.json" --out "$T/un-x.json" >/dev/null 2>&1
  check 'unmerge refuses a file without runtimes.nvidia' test "$?" -ne 0
  printf '{"runtimes": {"nvidia": {"path": "/somewhere/else"}}}\n' >"$T/other-path.json"
  bash "$RENDER" unmerge --daemon-json "$T/other-path.json" --out "$T/un-y.json" >/dev/null 2>&1
  check 'unmerge refuses an nvidia entry with a different path' test "$?" -ne 0
  bash "$RENDER" unmerge --daemon-json "$T/plan1/payload/daemon.json.proposed" --out "$T/un1.json" >/dev/null 2>&1
  check 'unmerge refuses to overwrite an existing output file' test "$?" -ne 0

  # The rendered runtime configuration is the validated one, except for the documented differences.
  V=$T/validated
  mkdir -p "$V"
  (
    export XAVIER_DOCKER_GPU_SOURCE_ONLY=1
    . "$VALIDATE_BOARD"
    set +e
    # shellcheck disable=SC2034 # read by write_private_config
    STAGE=$V/stage RUN=$V/run SLICE=xaviergpuvalidationselftest.slice
    mkdir -p "$STAGE" "$RUN"
    write_private_config
  ) >/dev/null 2>&1
  P=$T/plan1/payload
  PREFIX=/opt/xavier-nvidia-container-toolkit/1.20.1
  check 'validated config: devices.csv is identical' cmp -s "$V/stage/csv.d/devices.csv" "$P/csv.d/devices.csv"
  check 'validated config: drivers.csv is identical' cmp -s "$V/stage/csv.d/drivers.csv" "$P/csv.d/drivers.csv"
  check 'validated config: config.toml differs only in the debug log, the log level and the paths' equal \
    "$(grep -vE '^(debug|log-level) = ' "$V/stage/config.toml" | sed "s|$V/stage|$PREFIX|g")" \
    "$(grep -vE '^(debug|log-level) = ' "$P/config.toml")"
  check 'rendered config: log level info, no persistent debug log' equal "$(grep -cE '^log-level = "info"$' "$P/config.toml")$(grep -c '^debug' "$P/config.toml")" 10
  check 'validated config: the runtime wrapper is identical except for the paths' equal \
    "$(sed "s|$V/stage|$PREFIX|g" "$V/stage/bin-nvidia-runtime")" "$(cat "$P/bin-nvidia-runtime")"
  check 'rendered config: csv mode, private config path, no /etc reference' equal \
    "$(grep -c '^mode = "csv"$' "$P/config.toml")$(grep -v '^#' "$P/config.toml" "$P/bin-nvidia-runtime" | grep -c '/etc/')" 10

  # The texts.
  A=$T/plan1/APPLY.txt
  B=$T/plan1/ROLLBACK.txt
  both=$(cat "$A" "$B")
  check 'plan text: rendered as review-only, never executed' contains "$(head -n 6 "$A")" 'REVIEW-ONLY PLAN'
  check 'plan text: rollback is review-only too' contains "$(head -n 6 "$B")" 'REVIEW-ONLY PLAN, never executed'
  check 'plan text: pins the package and both configuration hashes' bash -c 'grep -q "$1" "$3" && grep -q "$(sha256sum <"$2/daemon.json.current" | cut -d" " -f1)" "$3" && grep -q "$(sha256sum <"$2/payload/daemon.json.proposed" | cut -d" " -f1)" "$3"' _ "$PIN" "$T/plan1" "$A"
  refuse 'plan text: no unreplaced placeholder' contains "$both" '@[A-Z_0-9]+@'
  check 'plan text: applies by SIGHUP reload' contains "$(cat "$A")" 'systemctl reload docker\.service'
  refuse 'plan text: no systemctl restart/start/stop/kill/disable/mask command' contains "$both" 'systemctl +(restart|start|stop|kill|disable|mask|daemon-reload)'
  refuse 'plan text: no pacman install/removal/refresh' contains "$both" 'pacman +-(U|R|Sy|Su|S )'
  check 'plan text: pacman -Sw downloads only, with no database refresh' contains "$both" 'pacman -Sw --noconfirm --noprogressbar --nodeps --nodeps --cachedir'
  refuse 'plan text: nothing reboots, powers off or changes boot' contains "$both" '(^|[^[:alnum:]_-])(reboot|poweroff|shutdown|halt|efibootmgr|extlinux|update-grub|mkinitcpio)([^[:alnum:]_-]|$)'
  check 'plan text: every rm -rf is bounded to a path the plan owns' equal \
    "$(grep 'rm -rf' <<<"$both" | grep -cvE '(--one-file-system -- (/opt/xavier-nvidia-container-toolkit/1\.20\.1|"\$W")|\.staging)')" 0
  check 'plan text: --gpus is stated to stay unsupported / blocked' contains "$(cat "$A")" 'plain `--gpus all` is never supported in CSV mode'
  check 'plan text: the functional verification gap is stated' contains "$(cat "$A")" 'NOT AUTOMATED YET \(open gap\)'
  check 'plan text: rollback restores config before removing files' bash -c 'a=$(grep -n "^R1 " "$1" | cut -d: -f1); b=$(grep -n "^R3 " "$1" | cut -d: -f1); [ "$a" -lt "$b" ]' _ "$B"
  check 'plan text: rollback verifies the token before removing the prefix' contains "$(cat "$B")" '\.xavier-install-token'
  check 'plan text: the scripts it names exist' bash -c 'for s in $(grep -ohE "scripts/llm/xavier_container/[A-Za-z0-9_.-]+\.sh" "$2" "$3" | sort -u); do [ -e "$1/../../../$s" ] || { echo "missing $s"; exit 1; }; done' _ "$HERE" "$A" "$B"
fi

# --- documentation -------------------------------------------------------------------------------------------------------------------------
if [[ -f $DOC ]]; then
  check 'doc: every script it names exists' bash -c 'for s in $(grep -ohE "[A-Za-z0-9_]+\.(sh|cu)" "$1" | sort -u); do [ -e "$2/$s" ] || { echo "missing $s"; exit 1; }; done' _ "$DOC" "$HERE"
  check 'doc: states that --gpus all needs --runtime nvidia' contains "$(cat "$DOC")" '--gpus all.*--runtime nvidia|--runtime nvidia.*--gpus all'
  check 'doc: has the open verification gap section' contains "$(cat "$DOC")" 'Open verification gap'
  check 'doc: has a rollback section' contains "$(cat "$DOC")" '^#+ .*[Rr]ollback'
  check 'doc: lists the unresolved permissions and risks' contains "$(cat "$DOC")" '^#+ .*(Unresolved|Risks)'
else
  printf 'FAIL doc: %s is missing\n' "$DOC"
  bad=$((bad + 1))
  n=$((n + 1))
fi

echo
if ((bad == 0)); then
  echo "selftest_system_integration: all $n checks passed"
else
  echo "selftest_system_integration: $bad of $n checks FAILED"
  exit 1
fi
