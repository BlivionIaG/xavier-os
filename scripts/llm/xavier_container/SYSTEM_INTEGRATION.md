# System Docker GPU integration: preparation, verification and rollback

System Docker on this Jetson AGX Xavier now provides standalone `--gpus all` and `--gpus device=0` through CDI, while retaining the NVIDIA CSV runtime and the `runc` default. The [live replay](../../../docs/decisions/0020-opt-in-system-docker-cdi.md) verified four CUDA routes, both controls and rollback to stage 2 before re-enabling CDI. Docker access remains privileged; board-reboot persistence, GPU exclusivity and production isolation are unverified.

## What exists

| File | Runs where | Effect |
| --- | --- | --- |
| `check_system_docker_integration.sh` + `system_docker_integration_board.sh` | workstation → board (`sudo -n`) | **Read-only** report: facts (deterministic, usable as before/after snapshot) and per-route verdicts |
| `render_system_integration_plan.sh` | workstation only | Writes a **new** directory: proposed `daemon.json`, payload files with a hash manifest, `APPLY.txt`, `ROLLBACK.txt`. Contacts nothing, installs nothing |
| `install_system_runtime.sh` | workstation → board (`sudo -n`) | Installs the pinned side-by-side CSV runtime and reloads Docker; preserves the default runtime |
| `enable_system_gpus.sh` | workstation → board (`sudo -n`) | Adds the private hook PATH and restarts Docker only if no containers exist |
| `recover_system_runtime.sh` | workstation → board (`sudo -n`) | Recovers the specific interrupted rollback described in ADR 0018 |
| `selftest_system_integration.sh` | anywhere with bash ≥ 4, GNU coreutils, python3 | Offline proof of the above (no board, docker, network or root) |
| `validate_system_docker_gpu.sh` + `validate_system_docker_gpu_board.sh` | workstation → board (`sudo -n`) | **Mutating, owner-approved window only**: `preflight` (refusals only) and `run --confirm-system-daemon`, which imports one image and starts short owned containers in the **system** dockerd and removes them (see "Open verification gap") |
| `selftest_system_validation.sh` | anywhere with bash ≥ 4, GNU coreutils | Offline proof of the above (fake docker, canned facts; no board, daemon, network or root) |
| `validate_docker_gpu.sh`, `validate_docker_gpu_board.sh`, `selftest.sh` | workstation → board (or offline self-test) | Private daemon validation, including standalone `--gpus` and optional CSV coexistence |
| `publish_xavier_cdi.sh`, `xavier-docker-cdi.service` | board, stage 3 | Validate live R36 nodes and publish a hook-free spec in a private runtime directory removed when the unit stops |
| `validate_cdi_publisher.sh` | workstation → board (`sudo -n`) | Replays the publisher under an equivalent transient systemd unit; verifies teardown, idempotence and refusal to overwrite; no Docker restart |
| `configure_system_cdi.sh`, `91-xavier-cdi.conf` | workstation → board (`sudo -n`) | Read-only stage-3 preflight; enable and ownership-checked disable both require an exclusive Docker maintenance window |

## Runtime selection

- Stage 2 (CSV only): `--runtime nvidia` is required, including with `--gpus`. Docker finds the CSV hook on its startup PATH.
- Stage 3 (CDI and CSV): standalone `--gpus` uses the CDI hook and the live spec; explicit NVIDIA-runtime routes remain valid. The default stays `runc`. `check_system_docker_integration.sh` reports prerequisites, not workload success.
- Do not globally install the toolkit to expose the hooks. The tested setup uses the pinned, root-owned side-by-side toolkit and preserves the existing Docker firewall wrapper.

## Verification: `check_system_docker_integration.sh`

```
XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh                       # assess (default)
XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh facts                  # facts only
XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh assess --require runtime-nvidia   # exit 3 if not PREREQ-MET
```

Verdicts per route: `PREREQ-MET` (prerequisites match the validated private-daemon configuration), `UNVERIFIED` (differs from what was
validated or cannot be determined), `BLOCKED` (a prerequisite is missing or the route is known to be refused). **`PREREQ-MET` is not a pass:**
no container is started, so the report can never say that the system daemon works. It also prints `PLAN stage1-reload READY|NOT-READY`, the
precondition of the plan below (no `--add-runtime`/`--config-file` flag, `ExecReload` defined, nothing registered or installed yet).

Read-only by construction: it uses `docker info/ps/inspect` on the system socket (never the caller's context or config), `systemctl show/is-active`,
`pacman -Q`, `stat`, `getent`, `ip`, `sysctl`, `nft list`, a SHA-256 of `/etc/docker/daemon.json` (its content is never printed) and, from
`/proc/<dockerd>/environ`, only the `PATH` value. The self-test enforces this statically. It needs passwordless `sudo` for the dockerd process
entries and the socket. Save its output before and after any board change (ADR 0018).

## Plan: `render_system_integration_plan.sh`

```
# on the board, read-only, to get the file the plan is rendered from (or state that there is none):
ssh <board> sudo -n cat /etc/docker/daemon.json > daemon.json.board
bash scripts/llm/xavier_container/render_system_integration_plan.sh render --out ./plan --pkg-sha256 <sha256 of the 1.20.1 aarch64 package> --daemon-json daemon.json.board
bash scripts/llm/xavier_container/render_system_integration_plan.sh render --out ./plan --pkg-sha256 <sha256> --no-daemon-json     # board has none
```

The package sha256 is **mandatory** (no unpinned mode); obtain it from the board's own signature-verified download (`validate_docker_gpu.sh` prints it
as the UNPINNED INPUT on a run) and review it. The renderer refuses a `daemon.json` with comments, duplicate keys, a non-object top level, a
non-object `runtimes`, or an existing `runtimes.nvidia`; it refuses an existing output directory; it removes its output directory on any refusal.

### Stage 1: historical review-only plan

* Toolkit 1.20.1 is extracted (not installed) into `/opt/xavier-nvidia-container-toolkit/1.20.1`, root-owned, with the **same** wrapper, csv-mode
  `config.toml` and csv lists the validation generated (the self-test compares them; differences: no persistent debug log, `log-level = "info"`, paths).
* The only Docker change is **one new key**, `runtimes.nvidia`, merged into `/etc/docker/daemon.json`; every other key is preserved and
  `default-runtime` is never touched. It is activated by `systemctl reload docker.service` (SIGHUP), which Docker documents as supported for
  `runtimes`: no dockerd/containerd restart, no container interrupted, no network re-creation. *[INFERENCE: not exercised on this board.]*
* Gates: pinned package hash, signature check, manifest check of a root-owned copy of the payload, `daemon.json` hash equal to the one rendered
  from, `dockerd --validate`, unchanged `MainPID`/`NRestarts` after the reload, and a before/after `facts` comparison with an enumerated list of
  allowed differences.
* Expected result: `ROUTE runtime-nvidia PREREQ-MET`; `ROUTE gpus-all-with-runtime-nvidia` stays `BLOCKED` (hook not on dockerd's PATH).

### Stage 2: historical design

Needs the hook on the PATH of dockerd at start (for example a symlink to the side-by-side hook in a directory that is on the unit's PATH), the
private config in dockerd's environment (`NVIDIA_CTK_CONFIG_FILE_PATH`, as the validation did, or the hook would read
`/etc/nvidia-container-runtime`), `nvidia-cdi-hook` off that PATH, and a **dockerd restart**. A restart interrupts containers and re-creates
`docker0` (the 2026-11-16 incident; see `restore_docker_bridge.sh` and `check_docker_bridge.sh`). This stage was subsequently implemented by
`enable_system_gpus.sh` and performed with no containers present; the recorded validation is linked above.

## Rollback

**Do not apply the stage-1 plan's `ROLLBACK.txt` to the current installation:** stage 2 added a Docker systemd drop-in and hook path
that the stage-1 rollback does not account for. Removing the side-by-side tree first would leave Docker configured to use missing files.
There is currently no tested complete rollback for the successful two-stage installation. The separate `recover_system_runtime.sh` handles
only the documented interrupted stage-1 rollback; it is not a general uninstall. Keep both stages in place until a complete, ownership-checked
rollback has been implemented and verified. Neither tool removes the `pacman.log` download entry or journal entries.

## Narrow tests (offline; run by whoever integrates)

```
bash scripts/llm/xavier_container/selftest_system_integration.sh     # the read-only report and the plan renderer
bash scripts/llm/xavier_container/selftest_system_validation.sh      # the system-daemon functional validation (gate, cases, cleanup, guard, launcher)
bash scripts/llm/xavier_container/selftest.sh                        # unchanged private-daemon validation logic
```

## Open verification gap

The [system-daemon run](../../../docs/research/omarchy-port/30-evidence/system-docker-gpus-validation-20261120.txt) passed both NVIDIA runtime routes and their negative controls using an image assembled by the validation suite. A separate [pinned Ubuntu 22.04 ARM64 image test](../../../docs/research/omarchy-port/30-evidence/cuda126-docker-ubuntu-fixed-20261121.txt) passed `--runtime nvidia` and `--runtime nvidia --gpus all`. The read-only bind mount held only the driver probe and its `sm_72` cubin. Both routes loaded the injected R36 driver and returned all 1,024 expected values; plain `runc` failed with no `libcuda.so.1`. The image pulled for that run was removed, and the daemon PID, restart count, default runtime, image/container inventory, and bridge matched their pre-run values. Reproduce with `XAVIER_HOST=xavier bash scripts/llm/xavier_container/validate_ubuntu_gpu.sh --confirm-system-daemon` and take before/after snapshots.

Plain `--gpus` without `--runtime nvidia` remains rejected by the **system daemon's CSV setup**. The installed [Moby source](https://raw.githubusercontent.com/moby/moby/70efc0e31d/daemon/devices_nvidia_linux.go) attempts CDI before the CSV hook, but registers the NVIDIA CDI route only when `nvidia-cdi-hook` is on the daemon's startup PATH.

The [private CDI daemon test](../../../docs/research/omarchy-port/30-evidence/cuda126-docker-cdi-20261121.txt) passed standalone `--gpus all` and `--gpus device=0` with default `runc`: each checked 4,194,304 CUDA outputs with no mismatches. There was no CSV fallback. No-request and invalid-device controls passed. The private spec was generated from the Xavier CSV files with all injected hooks disabled, validated for the eight expected devices and two read-only mounts, then removed with the private daemon. The system daemon, CDI directories, measured network state and kernel log were unchanged. Hyprland remained active.

```bash
XAVIER_HOST=xavier \
  XAVIER_TOOLKIT_PKG_SHA256=3f8522d45affed2bf29d805432fd6039803fb63384a6ba2534d5ef40f24445d3 \
  bash scripts/llm/xavier_container/validate_docker_gpu.sh --cdi
```

Take before/after snapshots. Use `--cdi-and-csv` to replay the [private coexistence test](../../../docs/research/omarchy-port/30-evidence/cuda126-docker-cdi-coexist-20261121.txt). All four positive cases passed (`--gpus all`, `--gpus device=0`, explicit NVIDIA runtime, and explicit NVIDIA runtime plus `--gpus all`) and both negative controls passed. With both drivers available, an invalid device request fell back to the CSV hook and was still rejected. With both flags on a valid request, CDI injected the device and the explicit NVIDIA runtime reported that it had no further edits to apply.

The [withdrawal/republication replay](../../../docs/research/omarchy-port/30-evidence/cuda126-docker-cdi-refresh-20261121.txt), also part of `--cdi-and-csv`, atomically withdraws the private spec and waits for Docker to stop listing the device names. Standalone `--gpus all` then fails before startup, while explicit `--runtime nvidia --gpus all` still computes correctly. Republish a byte-identical spec from current device inputs and standalone `--gpus all` passes again, with no private daemon restart. The host daemon and measured host state are unchanged.

The [live-node replay](../../../docs/research/omarchy-port/30-evidence/cuda126-docker-cdi-live-nodes-20261121.txt) additionally checks both CDI aliases against the live node major/minor, owner, group and mode before each atomic publication. All nine container cases passed.

Stage 3 uses the same publisher on system Docker. The oneshot runs after userland selection and GPU load, refuses an absent R36 driver or unexpected device metadata, and publishes to its owned `/run/xavier-docker-cdi` directory. Docker wants the unit without requiring it and adds this private path to the default CDI search paths. Stopping the publisher removes the directory; the CSV hook remains available. See [ADR 0020](../../../docs/decisions/0020-opt-in-system-docker-cdi.md) for the tested enable/disable sequence.

Reproduce the unit checks (take before/after board snapshots): `XAVIER_HOST=xavier bash scripts/llm/xavier_container/validate_cdi_publisher.sh`. See the [launcher replay](../../../docs/research/omarchy-port/30-evidence/cuda126-docker-cdi-publisher-replay-20261121.txt).

See [ADR 0020](../../../docs/decisions/0020-opt-in-system-docker-cdi.md) for the activation, numerical validation and rollback commands. Use the same checkout for enable and disable so rollback can verify the installed payload. `configure_system_cdi.sh preflight` passed on the live stage-2 installation and does not write or restart anything.

### Functional validation of the CSV-only runtime

For stage 3, use `XAVIER_HOST=xavier bash scripts/llm/xavier_container/validate_ubuntu_gpu.sh --confirm-system-daemon --require-cdi`. The CSV-only validator below refuses an active CDI configuration because its standalone `--gpus` control expects rejection.

```
XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh > before.txt          # snapshot (ADR 0018)
XAVIER_HOST=<board> bash scripts/llm/xavier_container/validate_system_docker_gpu.sh preflight                   # every refusal, creates nothing
XAVIER_HOST=<board> bash scripts/llm/xavier_container/validate_system_docker_gpu.sh run --confirm-system-daemon # owner-approved window only
XAVIER_HOST=<board> bash scripts/llm/xavier_container/check_system_docker_integration.sh > after.txt           # diff before.txt after.txt: empty
```

`--require-gpus` (both modes) additionally refuses with exit 3 unless the `--gpus` route is `PREREQ-MET`. Exit codes: 0 pass, 1 a check failed,
2 usage, 3 `--require-gpus` not met, 4 refused (nothing created).

* **Same workload, same judge:** the probe (`docker_gpu_probe.cu`, 64 MiB GPU memory), the image construction (ldd closure, `docker import`, no
  registry, no pull, no pacman, no toolkit download) and `judge_case`/`inspect_ok` are the private-daemon validation's own functions; the launcher
  sends the three board scripts in one stream. Cases: `runtime-nvidia`, `runtime-nvidia-device0` (explicit device 0; not a case of the private
  suite), negative controls `control-runc`, `control-nvidia-void` (CUDA error 34/35/100 inside the real probe) and `control-bad-device-env`
  (device 99 rejected); with a `PREREQ-MET` `--gpus` route also `gpus-all`, `gpus-device0`, `control-gpus-runc` and `control-bad-device-gpus`.
  Otherwise the `--gpus` cases are printed as `NOT RUN` and the result is labelled "runtime route only".
* **Refuses (exit 4), before creating anything:** runtime-nvidia not `PREREQ-MET` (not registered, not root-owned/secure, rootless, userns),
  docker unreachable or no `runc`, any running/paused/restarting container, another process holding Tegra GPU device nodes, leftovers of an earlier
  run (label `xavier.system-docker-gpu-validation`), less than 2 GiB free in `/var/tmp` or Docker's data root.
* **Serialisation:** the board-wide GPU/build lock (bounded 900 s wait), start only below 70 °C and 92 % RAM, a 1 Hz watchdog that terminates the run
  at 75 °C or 92 % RAM (its cleanup then runs).
* **Bounded, owned resources:** one image tagged `xavier-system-docker-gpu-validation/probe:<random>` and containers named
  `xavier-sysgpu-<random>-<case>`, all labelled with a per-run token; each container is `--network none`, read-only, `--cap-drop ALL`,
  no-new-privileges, pids/cpu/memory-limited with a 1 MiB log, no `--device`, mount or privileged flag. Cleanup removes a container only when
  its label token **and** per-run name match, the image only when its label token and recorded id match, and the directory only after the
  marker/owner/mode check; any mismatch dies and preserves everything. A SIGKILL leaves them behind; the next run refuses and lists them (no
  cleanup mode, by design).
* **Preserved:** nothing is restarted or reloaded; no daemon setting, default runtime, network, firewall rule, sysctl, package, module or boot state
  is written. The run compares the complete `facts` (daemon.json hash, runtimes, `MainPID`, `NRestarts`, link names, `docker0` ifindex,
  `ip_forward`, nft hash, toolkit files) and a docker inventory (images, containers, networks, volumes) before and after: they must be identical.
* **Negative-control attribution:** the runtime's installed config has no debug log, so rejected device IDs and the hook refusal must appear in
  Docker output or the matching container journal; an unattributed failure is rejected. The void-device control instead verifies device nodes
  are absent and makes an actual CUDA call. The subsequent run passed all five controls without changing the installed runtime config.
* **Not claimed on a pass:** independent-board validation, production isolation, an ordinary non-root user's access path, an independently
  assembled image, behaviour after a board reboot, and effects the before/after comparison cannot see (iptables-legacy, routes, conntrack).

Also not covered: an independently assembled image, an ordinary (non-root, non-`docker`-group) user's access path, and a review of the Tegra
ioctls a container can reach.

## Unresolved permissions and security risks

* **Permissions used:** root on the board for the report (`sudo -n`), writes under `/opt/xavier-nvidia-container-toolkit`,
  `/var/lib/xavier-docker-integration`, `/etc/docker/daemon.json` and the Docker systemd drop-in, a Docker reload and restart,
  and `pacman -Sw` (DB lock and `pacman.log` entry).
* **Root-equivalence:** the registered runtime is executed by a root daemon. The wrapper, config, csv lists and toolkit tree must be root-owned and
  not group/world writable (the report checks this and the plan sets it). A writable parent directory is a root escalation.
* **Docker group:** joining `docker` is root-equivalent (SEC-08). Device nodes are `root:video 0660`, `/dev/host1x-fence` and `renderD128` are
  `0666`; containers get the Tegra device nodes and therefore the nvgpu/nvmap ioctl surface. Not reviewed; the private-daemon run does not show isolation.
* **Supply chain:** the toolkit package is verified by signature, sync-database hash and a mandatory pin, but the pin's value is only as trustworthy
  as the run that produced it.
* **daemon.json is re-serialised** (2-space indent, key order kept); comments are not supported and are refused. A concurrent edit between
  rendering and applying is caught by the hash gate, not merged.
* **Reload semantics** for `runtimes` come from Docker's documentation; a failing reload leaves the old configuration running, and the rollback
  restores the file. A hung daemon would need a restart, which has the `docker0` and container-interruption consequences above.
* **Host effects the checks cannot see:** the before/after facts cover `daemon.json`, runtimes, `MainPID`, `NRestarts`, link names, `docker0`,
  `ip_forward` and the nft ruleset hash; not iptables-legacy, routes, conntrack or other sysctls.
