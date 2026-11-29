# 0020: Opt-in CDI for the Xavier system Docker daemon

**Status:** Accepted and enabled on Xavier, 2026-11-21. Docker restart and rollback verified; board reboot not tested.

## Context

The existing system Docker 29.9.3 setup uses NVIDIA CSV and defaults to `runc`. Standalone `--gpus` fails, while `--runtime nvidia --gpus` works. [Private-daemon evidence](../research/omarchy-port/30-evidence/cuda126-docker-cdi-live-nodes-20261121.txt) verifies both paths with the same daemon and live device numbers and permissions. The [publisher evidence](../research/omarchy-port/30-evidence/cuda126-docker-cdi-publisher-fixed-20261121.txt) verifies the hardened systemd service in an isolated transient unit, including teardown. Docker discovers the CDI hook at startup ([pinned Moby source](https://raw.githubusercontent.com/moby/moby/70efc0e31d/daemon/devices_nvidia_linux.go)); hot-reloading Docker config is not sufficient.

## Decision

The [stage-2 regression replay](../research/omarchy-port/30-evidence/cuda126-docker-cdi-launcher-20261121.txt) passed 1024 exact GPU outputs per explicit NVIDIA route, confirmed the no-request container lacked `libcuda.so.1`, and verified that `--require-cdi` refused before compiling a probe. Snapshots [before](../research/state-snapshots/pre-cuda126-docker-cdi-launcher-20261121.txt) and [after](../research/state-snapshots/post-cuda126-docker-cdi-launcher-20261121.txt).

Qualify an opt-in third stage over the installed CSV runtime. Do not replace or rewrite `daemon.json`, the stage-2 Docker drop-in, the firewall wrapper, or the NVIDIA package tree. Publish the spec to `/run/xavier-docker-cdi` after R36 userland selection and GPU load. Docker **wants**, but does not **require**, the publisher: a missing spec must not prevent Docker from starting. Give Docker the unchanged default search paths plus the publisher's private directory and add the pinned CDI hook to the existing discovery PATH. Use the existing `xavier-dockerd` launcher so kernel-specific firewall selection is retained. The [live read-only preflight](../research/omarchy-port/30-evidence/cuda126-docker-cdi-activation-preflight-20261121.txt) passed against the exact stage-2 installation.

The [first live activation](../research/omarchy-port/30-evidence/cuda126-system-docker-cdi-20261121.txt) generated the expected spec but did not register it: Docker treated a comma-delimited `--cdi-spec-dir` argument as a single directory. `dockerd --validate` had accepted the syntax without checking the resulting search list. The guard restored the stage-2 daemon, default CDI directory list, CSV-only hook PATH and bridge. The drop-in now uses one flag per directory; the preflight validates the flags parsed from the actual drop-in.

### Maintenance replay

This is a Docker service interruption, not a board boot. Use an exclusive maintenance window with no containers or Docker clients. The script can count containers but cannot verify client exclusivity: this kernel reports peer inode zero even for an open Docker socket. Do not start other Docker clients during the operation. On the workstation, set `XAVIER_HOST=xavier` and take a fresh `scripts/probe/probe.sh` snapshot before and after each enable, test and disable operation.

1. Run `bash scripts/llm/xavier_container/configure_system_cdi.sh preflight`, then `enable`. Save output; require both live CDI aliases, `runc` default and the original bridge gateway. The script stops and attempts stage-2 restoration if activation fails after restart. Do not rerun after a rollback-incomplete warning; inspect the retained paths and service journal first.
2. Run `bash scripts/llm/xavier_container/validate_ubuntu_gpu.sh --confirm-system-daemon --require-cdi`. Require exact numerical results from both standalone and both existing NVIDIA-runtime paths; `runc` without a request must lack driver injection, and index 99 must be rejected before workload startup. This step pulls the pinned ARM64 Ubuntu image if it is not present.
3. Run `bash scripts/llm/xavier_container/configure_system_cdi.sh disable`. Verify the same Ubuntu validator without `--require-cdi` still passes, and with `--require-cdi` exits 2 because the aliases are absent. Compare daemon facts and bridge gateway to stage 2; the Docker PID can change. Do not use the historical stage-1 rollback on this installation.
4. Only after a clean rollback and review, re-enable to keep CDI. Record a separately approved board boot before claiming boot persistence; CUDA, power menu and DLA boot gates are independent.

### Outcome

The [corrected first activation](../research/omarchy-port/30-evidence/cuda126-system-docker-cdi-fixed-20261121.txt) passed all four CUDA routes and both controls. Its first `disable` was conservatively refused because the kernel does not expose usable peer inodes on this board. A subsequent [rollback](../research/omarchy-port/30-evidence/cuda126-system-docker-cdi-rollout-20261121.txt) restored stage 2. The [final replay](../research/omarchy-port/30-evidence/cuda126-system-docker-cdi-final-20261121.txt) confirmed the stage-2 baseline, both explicit routes and absence of CDI, then re-enabled stage 3. The pinned Ubuntu ARM64 image verified 1024 exact GPU outputs per route (`--gpus all`, `--gpus device=0`, `--runtime nvidia`, and `--runtime nvidia --gpus all`); both negative controls passed. `runc` and the `172.17.0.1` bridge gateway were retained. No test image or container remains. Snapshots: [before activation](../research/state-snapshots/pre-final-enable-system-docker-cdi-final-20261121.txt), [after](../research/state-snapshots/post-final-enable-system-docker-cdi-final-20261121.txt), [after final CUDA tests](../research/state-snapshots/post-ubuntu-final-system-docker-cdi-final-20261121.txt).

## Consequences

Standalone `--gpus` no longer relies on changing the default runtime. The spec tracks live node metadata and is removed when the publisher stops. An actual board boot is still required to demonstrate boot persistence. System Docker access is still privileged; this does not change the isolation or trust model of Tegra GPU ioctls, introduce NVML, or provide DLA access.
