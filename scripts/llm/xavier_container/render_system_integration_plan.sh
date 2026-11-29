#!/usr/bin/env bash
# Purpose: render, LOCALLY, a reviewable plan to register the NVIDIA runtime with the SYSTEM Docker daemon on the Xavier, with its rollback.
#   It contacts no board, runs no docker, installs nothing and never edits an existing file: it writes only into a NEW directory.
# Why: docs/status/cuda126-validation-queue.md still lists "a reproducible supported integration and install/rollback path" as open. The
#   private-daemon validation proved the configuration; this turns it into exact, hash-pinned artifacts that can be reviewed and tested
#   offline before anyone is asked for permission to touch the system daemon. Design choices (details: SYSTEM_INTEGRATION.md):
#     * the toolkit is NOT installed with pacman -U (that would add /usr/bin/nvidia-cdi-hook and /etc/nvidia-container-runtime, both of which
#       change what a later dockerd restart registers for --gpus). It is extracted into the root-owned side-by-side prefix
#       /opt/xavier-nvidia-container-toolkit/<version> with the SAME wrapper, csv-mode config and csv lists the validation used;
#     * the only change to Docker is ONE new key, runtimes.nvidia, merged into /etc/docker/daemon.json (every other key is preserved; the
#       default runtime is never changed) and applied by a SIGHUP reload, which Docker documents as supported for `runtimes`: no restart of
#       dockerd/containerd, no container interrupted, no network re-creation. This enables `--runtime nvidia` only. `--gpus` needs the hook on
#       dockerd's PATH at daemon START and therefore a restart: that is stage 2, deliberately not rendered (SYSTEM_INTEGRATION.md);
#     * the package must be pinned by sha256: there is no unpinned mode.
# Usage:
#   render_system_integration_plan.sh render --out NEWDIR --pkg-sha256 HEX64 (--daemon-json FILE | --no-daemon-json)
#       FILE is a read-only copy of the board's /etc/docker/daemon.json; --no-daemon-json states that the board has none.
#       NEWDIR must not exist. Writes daemon.json.current, payload/ (+MANIFEST.sha256), APPLY.txt, ROLLBACK.txt (all 0600/0700).
#   render_system_integration_plan.sh unmerge --daemon-json FILE --out NEWFILE
#       Removes exactly the runtimes.nvidia entry this plan adds (refuses if it differs); for a rollback when daemon.json changed meanwhile.
# Needs bash, python3 (JSON), sha256sum or shasum. Exit 2 on usage errors; any refusal exits non-zero and leaves no partial NEWDIR content
# beyond what was written before the refusal (NEWDIR is then removed). Offline tests: selftest_system_integration.sh. Owner: Xavier OS.
set -euo pipefail
umask 077

readonly TOOLKIT_VERSION=1.20.1
readonly PREFIX_BASE=/opt/xavier-nvidia-container-toolkit
readonly PREFIX=$PREFIX_BASE/$TOOLKIT_VERSION
readonly WRAPPER=$PREFIX/bin-nvidia-runtime
readonly STATE_DIR=/var/lib/xavier-docker-integration
readonly NVDIR=/usr/lib/aarch64-linux-gnu/nvidia
readonly RUNTIME_NAME=nvidia
# Keep in sync with DEVICES in validate_docker_gpu_board.sh (selftest_system_integration.sh compares the two).
readonly DEVICES=(
  /dev/nvmap /dev/nvhost-ctrl /dev/nvgpu/igpu0/ctrl /dev/nvgpu/igpu0/as /dev/nvgpu/igpu0/channel
  /dev/nvgpu/igpu0/tsg /dev/host1x-fence /dev/dri/renderD128
)

die() { printf 'render_system_integration_plan: %s\n' "$*" >&2; exit 1; }
usage() {
  echo 'usage: render_system_integration_plan.sh render --out NEWDIR --pkg-sha256 HEX64 (--daemon-json FILE | --no-daemon-json)' >&2
  echo '       render_system_integration_plan.sh unmerge --daemon-json FILE --out NEWFILE' >&2
  exit 2
}

sha256_of() {
  if command -v sha256sum >/dev/null; then sha256sum <"$1" | cut -d' ' -f1; else shasum -a 256 <"$1" | cut -d' ' -f1; fi
}

# json_edit merge|unmerge SRC|- DEST NAME PATH: DEST must not exist. Semantic edit only: the output is re-serialised (2-space indent), so
# comments and key order formatting of a hand-edited file are NOT preserved; a file with comments or duplicate keys is refused.
json_edit() {
  python3 - "$@" <<'PY'
import collections, json, sys

def pairs(items):
    d = collections.OrderedDict()
    for k, v in items:
        if k in d:
            raise ValueError("duplicate key %r" % k)
        d[k] = v
    return d

mode, src, dst, name, path = sys.argv[1:6]
try:
    if src == "-":
        cfg = {}
    else:
        with open(src, "rb") as f:
            cfg = json.loads(f.read().decode("utf-8"), object_pairs_hook=pairs)
except (OSError, ValueError) as e:
    sys.exit("cannot use %s: %s (a daemon.json with comments or duplicate keys must be merged by hand)" % (src, e))
if not isinstance(cfg, dict):
    sys.exit("the top level of %s is not a JSON object" % src)
if "runtimes" in cfg and not isinstance(cfg["runtimes"], dict):
    sys.exit('"runtimes" in %s is not an object' % src)
want = {"path": path}
if mode == "merge":
    rt = cfg.setdefault("runtimes", collections.OrderedDict())
    if name in rt:
        sys.exit('"runtimes" already has "%s": refusing to modify it' % name)
    rt[name] = want
elif mode == "unmerge":
    rt = cfg.get("runtimes")
    if rt is None or rt.get(name) != want:
        sys.exit('"runtimes.%s" is not exactly %s: refusing to remove it' % (name, json.dumps(want)))
    del rt[name]
    if not rt:
        del cfg["runtimes"]
else:
    sys.exit("bad mode")
with open(dst, "x", encoding="utf-8") as f:
    f.write(json.dumps(cfg, indent=2, ensure_ascii=False) + "\n")
PY
}

# write_payload DIR: the files that end up under PREFIX, byte-for-byte the validation's configuration except for the paths, the missing
# per-run debug log (a persistent debug log would grow without bound) and log-level info instead of debug.
write_payload() {
  local dir=$1 d
  mkdir -p -- "$dir/csv.d"
  : >"$dir/csv.d/devices.csv"
  for d in "${DEVICES[@]}"; do echo "dev, $d" >>"$dir/csv.d/devices.csv"; done
  echo "dir, $NVDIR" >"$dir/csv.d/drivers.csv"
  cat >"$dir/config.toml" <<EOF
# Private NVIDIA Container Toolkit config; the system /etc/nvidia-container-runtime is not read (NVIDIA_CTK_CONFIG_FILE_PATH).
[nvidia-container-runtime]
log-level = "info"
mode = "csv"
runtimes = ["/usr/bin/runc"]

[nvidia-container-runtime.modes.csv]
mount-spec-path = "$PREFIX/csv.d"

[nvidia-ctk]
path = "$PREFIX/root/usr/bin/nvidia-ctk"
EOF
  cat >"$dir/bin-nvidia-runtime" <<EOF
#!/bin/sh
export NVIDIA_CTK_CONFIG_FILE_PATH=$PREFIX/config.toml
export PATH=$PREFIX/root/usr/bin:/usr/bin
exec $PREFIX/root/usr/bin/nvidia-container-runtime "\$@"
EOF
}

write_manifest() {
  local dir=$1 f
  (cd "$dir" && find . -type f ! -name MANIFEST.sha256 | LC_ALL=C sort) | while IFS= read -r f; do
    printf '%s  %s\n' "$(sha256_of "$dir/$f")" "$f"
  done >"$dir/MANIFEST.sha256"
}

# fill TEMPLATE_FILE: replaces the @TOKEN@ placeholders (values never contain '|' or '&').
fill() {
  sed -e "s|@TOOLKIT_VERSION@|$TOOLKIT_VERSION|g" -e "s|@PREFIX_BASE@|$PREFIX_BASE|g" -e "s|@PREFIX@|$PREFIX|g" -e "s|@WRAPPER@|$WRAPPER|g" \
    -e "s|@STATE_DIR@|$STATE_DIR|g" -e "s|@PIN@|$PIN|g" -e "s|@CUR_SHA@|$CUR_SHA|g" -e "s|@PROPOSED_SHA@|$PROPOSED_SHA|g" \
    -e "s|@MANIFEST_SHA@|$MANIFEST_SHA|g" -e "s|@NVDIR@|$NVDIR|g"
}

write_apply() {
  fill >"$1" <<'EOF'
XAVIER SYSTEM DOCKER INTEGRATION - STAGE 1: register the NVIDIA runtime for `docker run --runtime nvidia`
=========================================================================================================
STATUS: REVIEW-ONLY PLAN. It was rendered, never executed: no step below has been run on any board, and the end state has never been
observed on the system daemon. Run it only after the owner has approved a window, and capture a before/after snapshot (ADR 0018).
Commands marked [workstation] run on the machine that holds this directory; the others run on the board in a root shell (sudo -i).
Abort at the first failing check and go to ROLLBACK.txt (it is safe at any point).

Pinned inputs
  toolkit        nvidia-container-toolkit @TOOLKIT_VERSION@ aarch64, package sha256 @PIN@ (no unpinned mode)
  daemon.json    current sha256 @CUR_SHA@  ->  proposed sha256 @PROPOSED_SHA@  (the ONLY change: one new key runtimes.nvidia)
  payload        MANIFEST.sha256 sha256 @MANIFEST_SHA@
  prefix         @PREFIX@ (root-owned, side by side, never a package install)

What this stage does NOT do
  - no restart of docker.service, containerd or the board (a SIGHUP configuration reload only); no power, boot or kernel change;
  - no package is installed or removed (pacman only downloads, with -Sw, into a private cache: it takes the DB lock and appends to /var/log/pacman.log);
  - no default-runtime change, no change to any existing daemon.json key, nothing under /etc/nvidia-container-runtime or /etc/cdi;
  - no `--gpus` support: Docker registers that device driver only if nvidia-container-runtime-hook is on dockerd's PATH when dockerd STARTS.
    After this stage `--runtime nvidia --gpus all` is expected to stay BLOCKED and plain `--gpus all` is never supported in CSV mode.

Step 0 [workstation] approvals and the BEFORE snapshot (read-only)
  Needed: approval to run root commands on the board; to read /etc/docker/daemon.json; to write @PREFIX@ and @STATE_DIR@; to replace
  /etc/docker/daemon.json; to send SIGHUP to dockerd. A copy of daemon.json is needed to render this plan (a read-only `sudo cat`).
  XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh > before-docker-integration.txt
  grep -F 'PLAN stage1-reload READY' before-docker-integration.txt     # abort unless it matches
  Take the board snapshots your process requires (ADR 0018) now.

Step 1 [workstation] ship the payload (untrusted until step 2)
  sha256sum payload/MANIFEST.sha256        # must print @MANIFEST_SHA@
  scp -r payload <board>:xavier-docker-integration-payload

Step 2 take root-owned copies, then verify them (the copy, not the user-owned source, is what is verified and used)
  set -euo pipefail
  W=@STATE_DIR@
  mkdir -m 0700 "$W"                       # fails if it exists: a previous run's state is never reused or overwritten
  cp -rT --no-dereference --no-preserve=all /home/<user>/xavier-docker-integration-payload "$W/payload"
  test -z "$(find "$W/payload" ! -type f ! -type d)"                  # no symlinks, devices or sockets
  test "$(sha256sum "$W/payload/MANIFEST.sha256" | cut -d' ' -f1)" = @MANIFEST_SHA@
  (cd "$W/payload" && sha256sum -c MANIFEST.sha256)
  chown -R root:root "$W"
  read -r T </proc/sys/kernel/random/uuid; printf '%s\n' "$T" >"$W/token"

Step 3 preconditions and rollback state (read-only except files inside $W)
  # daemon.json must be exactly what the plan was rendered from:
  if [[ @CUR_SHA@ = ABSENT ]]; then test ! -e /etc/docker/daemon.json; else test "$(sha256sum /etc/docker/daemon.json | cut -d' ' -f1)" = @CUR_SHA@; fi
  # dockerd must not take these settings from flags (a daemon.json "runtimes" key would then conflict and the reload would be rejected):
  tr '\0' ' ' </proc/$(systemctl show -p MainPID --value docker.service)/cmdline; echo     # no --add-runtime, --config-file, --default-runtime
  test -n "$(systemctl show -p ExecReload --value docker.service)"
  test ! -e @PREFIX@
  dockerd --validate --config-file="$W/payload/daemon.json.proposed"
  if [[ @CUR_SHA@ = ABSENT ]]; then : >"$W/daemon.json.was-absent"; else cp -p /etc/docker/daemon.json "$W/daemon.json.orig"; fi
  systemctl show -p MainPID -p NRestarts docker.service >"$W/service-before.txt"
  docker ps -q | wc -l                                                         # informational: a reload does not touch running containers

Step 4 fetch and verify the toolkit (downloads only; nothing is installed)
  pacman -Sii nvidia-container-toolkit | grep -E '^(Version|SHA-256 Sum)'     # Version must start with @TOOLKIT_VERSION@-; never use -y here
  install -d -m 0700 "$W/pkgcache"
  pacman -Sw --noconfirm --noprogressbar --nodeps --nodeps --cachedir "$W/pkgcache" nvidia-container-toolkit
  pkg=$(ls "$W"/pkgcache/nvidia-container-toolkit-@TOOLKIT_VERSION@-*-aarch64.pkg.tar.* | grep -v '\.sig$')   # exactly one line
  pacman-key --verify "$pkg.sig"
  test "$(sha256sum "$pkg" | cut -d' ' -f1)" = @PIN@                           # hard stop on mismatch

Step 5 build the tree in a staging directory that nothing references yet
  install -d -m 0755 -o root -g root @PREFIX_BASE@
  S=@PREFIX@.staging
  mkdir -m 0755 "$S" "$S/root"             # fails if it exists
  bsdtar -xpf "$pkg" -C "$S/root" usr
  chown -R root:root "$S"; chmod -R go-w "$S"
  for b in nvidia-container-runtime nvidia-ctk nvidia-container-runtime-hook; do readelf -h "$S/root/usr/bin/$b" | grep -q AArch64; done
  install -m 0755 -o root -g root "$W/payload/bin-nvidia-runtime" "$S/bin-nvidia-runtime"
  install -m 0644 -o root -g root "$W/payload/config.toml" "$S/config.toml"
  install -d -m 0755 -o root -g root "$S/csv.d"
  install -m 0644 -o root -g root "$W/payload/csv.d/devices.csv" "$W/payload/csv.d/drivers.csv" "$S/csv.d/"
  install -m 0644 -o root -g root "$W/token" "$S/.xavier-install-token"

Step 6 activate the tree (atomic rename; nothing refers to @PREFIX@ yet)
  mv -T "$S" @PREFIX@                      # fails if @PREFIX@ exists
  @PREFIX@/root/usr/bin/nvidia-container-runtime --version
  namei -m @WRAPPER@                       # every component root-owned, no group/world write bit

Step 7 register the runtime (the only change to Docker; atomic replace within /etc/docker)
  if [[ @CUR_SHA@ = ABSENT ]]; then mode=0644; else mode=$(stat -c %a /etc/docker/daemon.json); fi
  install -m "$mode" -o root -g root "$W/payload/daemon.json.proposed" /etc/docker/.daemon.json.xavier-new
  mv -T /etc/docker/.daemon.json.xavier-new /etc/docker/daemon.json

Step 8 reload (NOT restart) and verify immediately; any failure here means: run ROLLBACK.txt now
  systemctl reload docker.service
  sleep 2
  journalctl -u docker.service --since '-60s' --no-pager | grep -i -E 'reload|runtime|error'    # expect a reload message and no error
  systemctl show -p MainPID -p NRestarts docker.service | diff - "$W/service-before.txt"       # identical: the daemon was not restarted
  docker info --format '{{json .Runtimes}}'          # must list nvidia with path @WRAPPER@; runc unchanged
  docker info --format '{{.DefaultRuntime}}'         # unchanged from before

Step 9 [workstation] AFTER snapshot and comparison (read-only)
  XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh > after-docker-integration.txt
  diff before-docker-integration.txt after-docker-integration.txt
  Allowed differences: docker.runtime.nvidia, nvidia_runtime.state, daemon_json.sha256 / mentions.runtimes / mentions.nvidia,
  sidebyside.versions, and the ROUTE/PLAN verdict lines (runtime-nvidia becomes PREREQ-MET; gpus-all-with-runtime-nvidia stays BLOCKED
  because the hook is not on dockerd's PATH; PLAN stage1-reload becomes NOT-READY because nvidia is registered).
  Anything else (docker.service.MainPID, NRestarts, net.*, docker.default_runtime, docker.containers_running, device.*) is a failure: rollback.

Step 10 functional verification: NOT AUTOMATED YET (open gap)
  PREREQ-MET only says the prerequisites match the validated private-daemon configuration. A claim that `docker run --runtime nvidia` works
  on the system daemon needs the validation workload (the probe image and its negative controls) run against it, with a disposable image
  that is removed afterwards. That tooling does not exist yet; do not report this stage as validated without it.
EOF
}

write_rollback() {
  fill >"$1" <<'EOF'
XAVIER SYSTEM DOCKER INTEGRATION - ROLLBACK of stage 1
======================================================
STATUS: REVIEW-ONLY PLAN, never executed. Run as root on the board; every step checks before it acts, so it is safe to start at any point
of APPLY.txt (steps already not done are skipped). It never restarts docker.service or containerd and never uses rm outside @PREFIX@ and
@STATE_DIR@. Restore the CONFIGURATION first, remove FILES last: the runtime path in daemon.json must never point at a missing file while
the daemon could still start a container with it.
  W=@STATE_DIR@

R0 inspect (read-only)
  test -d "$W" || echo 'no state dir: nothing of this plan was applied, or it was already rolled back'
  docker ps -aq | xargs -r docker inspect --format '{{.Name}} {{.ID}} {{.HostConfig.Runtime}}' | grep ' nvidia$'
  # Containers created with --runtime nvidia cannot start once the runtime is removed. Stop/remove them (docker rm -f) only with the owner's
  # agreement, before R1; unrelated containers are never touched.

R1 restore daemon.json (only if it is still the file this plan wrote; atomic replace)
  Case A - sha256sum /etc/docker/daemon.json equals @PROPOSED_SHA@:
    if "$W/daemon.json.orig" exists:
      install -m "$(stat -c %a "$W/daemon.json.orig")" -o root -g root "$W/daemon.json.orig" /etc/docker/.daemon.json.xavier-rollback
      mv -T /etc/docker/.daemon.json.xavier-rollback /etc/docker/daemon.json
      test "$(sha256sum /etc/docker/daemon.json | cut -d' ' -f1)" = @CUR_SHA@
    if "$W/daemon.json.was-absent" exists: rm -- /etc/docker/daemon.json
  Case B - any other content (somebody edited it since): DO NOT overwrite it. On the workstation copy the file out read-only and run
    render_system_integration_plan.sh unmerge --daemon-json COPY --out NEWFILE
    (it removes exactly the runtimes.nvidia entry of this plan and refuses if the entry differs), review `diff COPY NEWFILE`, then install
    NEWFILE with the install/mv pair above.

R2 reload (not restart) and verify
  systemctl reload docker.service
  docker info --format '{{json .Runtimes}}'          # must no longer list nvidia
  systemctl show -p MainPID -p NRestarts docker.service | diff - "$W/service-before.txt"
  # If the daemon does not answer: do NOT restart blindly. A restart re-creates docker0 and interrupts containers (see
  # restore_docker_bridge.sh, which refuses with running containers); it needs its own approval.

R3 remove the files (only after R2 succeeded)
  test "$(cat @PREFIX@/.xavier-install-token)" = "$(cat "$W/token")"            # proves @PREFIX@ is the tree this plan created
  rm -rf --one-file-system -- @PREFIX@
  rmdir @PREFIX_BASE@ 2>/dev/null || true                                       # only if empty; other versions are never removed
  test ! -e @PREFIX@.staging || rm -rf --one-file-system -- @PREFIX@.staging   # left by an abort in steps 5-6

R4 verify and clean up
  XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh > rollback-docker-integration.txt   [workstation]
  diff before-docker-integration.txt rollback-docker-integration.txt           # expected: no difference in the FACTS section
  rm -rf --one-file-system -- "$W"                                              # LAST: it holds the original daemon.json copy and the token

Residue that rollback does not remove by design: the /var/log/pacman.log download entry, journal entries, the sha256-verified package
cache (it lives inside $W and is removed with it), and shell history.
EOF
}

main() {
  local mode=${1:-} out='' pin='' daemon_json='' no_json=0 cur_sha proposed_sha manifest_sha
  [[ -n $mode ]] || usage
  shift
  while [[ $# -gt 0 ]]; do
    case $1 in
      --out) [[ $# -ge 2 ]] || usage; out=$2; shift 2 ;;
      --pkg-sha256) [[ $# -ge 2 ]] || usage; pin=$2; shift 2 ;;
      --daemon-json) [[ $# -ge 2 ]] || usage; daemon_json=$2; shift 2 ;;
      --no-daemon-json) no_json=1; shift ;;
      *) usage ;;
    esac
  done
  command -v python3 >/dev/null || die 'python3 is required (JSON handling)'
  [[ -n $out ]] || usage
  case $mode in
    unmerge)
      [[ -n $daemon_json && -z $pin && $no_json -eq 0 ]] || usage
      [[ -f $daemon_json ]] || die "no such file: $daemon_json"
      [[ ! -e $out ]] || die "$out already exists; refusing to overwrite"
      json_edit unmerge "$daemon_json" "$out" "$RUNTIME_NAME" "$WRAPPER"
      echo "wrote $out (runtimes.$RUNTIME_NAME removed); review: diff $daemon_json $out"
      ;;
    render)
      [[ $pin =~ ^[0-9a-f]{64}$ ]] || die '--pkg-sha256 must be 64 lowercase hex digits (there is no unpinned mode)'
      [[ -n $daemon_json || $no_json -eq 1 ]] || usage
      [[ -z $daemon_json || $no_json -eq 0 ]] || usage
      [[ -z $daemon_json || -f $daemon_json ]] || die "no such file: $daemon_json"
      [[ ! -e $out ]] || die "$out already exists; refusing to overwrite"
      [[ -d $(dirname -- "$out") ]] || die "parent of $out does not exist"
      mkdir -m 0700 -- "$out"
      RENDER_OUT=$out
      trap 'rm -rf -- "$RENDER_OUT"' EXIT
      mkdir -m 0700 -- "$out/payload"
      if [[ -n $daemon_json ]]; then
        cp -- "$daemon_json" "$out/daemon.json.current"
        cur_sha=$(sha256_of "$out/daemon.json.current")
        json_edit merge "$out/daemon.json.current" "$out/payload/daemon.json.proposed" "$RUNTIME_NAME" "$WRAPPER"
      else
        cur_sha=ABSENT
        json_edit merge - "$out/payload/daemon.json.proposed" "$RUNTIME_NAME" "$WRAPPER"
      fi
      proposed_sha=$(sha256_of "$out/payload/daemon.json.proposed")
      write_payload "$out/payload"
      write_manifest "$out/payload"
      manifest_sha=$(sha256_of "$out/payload/MANIFEST.sha256")
      PIN=$pin CUR_SHA=$cur_sha PROPOSED_SHA=$proposed_sha MANIFEST_SHA=$manifest_sha
      write_apply "$out/APPLY.txt"
      write_rollback "$out/ROLLBACK.txt"
      trap - EXIT
      echo "rendered $out (nothing was sent anywhere):"
      echo "  daemon.json current $cur_sha -> proposed $proposed_sha"
      echo "  payload MANIFEST.sha256 sha256 $manifest_sha"
      echo "  review APPLY.txt and ROLLBACK.txt; they are plans, not scripts, and have never been executed"
      ;;
    *) usage ;;
  esac
}

PIN='' CUR_SHA='' PROPOSED_SHA='' MANIFEST_SHA='' RENDER_OUT=''
if [[ ${XAVIER_PLAN_SOURCE_ONLY:-} != 1 ]]; then main "$@"; fi
