# Jetson AGX Xavier — Knowledge Base

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Reproducible notes and provisioning for `<USER>@<BOARD_IP>`, plus the
Phase 2 inference server (`xavier_lite/`) built on top of the provisioned
board.

**Read [`AGENTS.md`](./AGENTS.md) first.** It points at every directory in this repo.

## Quick links

- Hardware/OS research: [`docs/research/`](./docs/research/)
- State snapshots of the actual board: [`docs/research/state-snapshots/`](./docs/research/state-snapshots/)
- Architectural decisions: [`docs/decisions/`](./docs/decisions/)
- Reproducible provisioning: [`docs/setup/reproducible.md`](./docs/setup/reproducible.md)
- Scripts: [`scripts/`](./scripts/)
- Modern stack upgrade plan: [`docs/projects/xavier-modern-stack.md`](./docs/projects/xavier-modern-stack.md)
- **`xavier_lite/`** — W4A16 inference server (current focus, see below)
- Feature matrix (what works, what is broken, what is untested) and CUDA status: [`docs/status/FEATURES.md`](./docs/status/FEATURES.md), [`docs/status/cuda.md`](./docs/status/cuda.md); replayable CUDA suite: [`xavier_os/validate/cuda-extended/`](./xavier_os/validate/cuda-extended/README.md)

## Current state

**2026-11-13: Arch Linux ARM + Omarchy desktop on the NVMe, DEFAULT boot `arch-mainline-L4` = mainline `6.18.63-xavier3-gpu` + out-of-tree NVIDIA R36.5 GPU stack** (Hyprland on the TV at 1080p60, CUDA 12.2.140 sm_72, Docker on the iptables backend; `arch-mainline-L4-prev` = xavier2, `primary` = stock 5.10, `arch-usb` = rescue; ADR 0013). `omarchy-desktop` 0.1.0-5 deployed. Cold boot without the USB key passed. HDMI audio and a USB keyboard/mouse were confirmed by the user; ufw (Omarchy defaults + ssh allowed) is active but not yet proven across a reboot; an opt-in GPU-composited Hyprland session exists (report 33): a plain Wayland client and Chromium render on the GPU in it, Xwayland GL clients still use llvmpipe, and explicit sync hangs in NVIDIA's EGL (report 33 §14). A 2 h soak in that session passed; open: 4K60 is marginal and no full 12 h soak has completed. One-page dashboard: [`docs/status/CURRENT.md`](./docs/status/CURRENT.md); matrix: [`docs/status/FEATURES.md`](./docs/status/FEATURES.md) (61 WORKS / 44 WORKS-WITH-CAVEAT / 5 BROKEN / 36 NOT-TESTED / 16 NOT-PLANNED, 162 rows).

*History (2026-08-05 flash, superseded by the paragraph above):* **Flashed to JetPack 5.1.7 (L4T R35.6.5) on 2026-08-05.** Vanilla Ubuntu 20.04
(retired 2026-11-12) + L4T R35.6.5 + kernel 5.10.216-tegra. Rootfs on NVMe (458 GB). NOPASSWD
sudo for `<USER>`. nvcc 12.2.140 installed (runtime blocked by r525 driver,
waiting for r35.6.1 re-flash). llama.cpp v10285 built from source,
serving Gemma 4 12B QAT Q4_0 at ~6 tok/s decode (1 slot).

| Field | Value |
|---|---|
| Board | NVIDIA Jetson AGX Xavier (Volta, sm_72, 32 GB) |
| Hostname | `<BOARD_HOST>` |
| SSH | `<USER>@<BOARD_IP>` (NOPASSWD sudo) |
| OS userland | **Arch Linux ARM + Omarchy** (since 2026-11-12; was Ubuntu 20.04.6 LTS, retired) |
| L4T / JetPack | **R35.6.5 / 5.1.7** (flashed 2026-08-05) |
| Kernel | **DEFAULT `6.18.63-xavier3-gpu`** (mainline + OOT NVIDIA GPU stack, `arch-mainline-L4`); stock `5.10.216-tegra` via `primary` |
| Power mode | `MODE_15W` (baseline, user kept defaults) |
| nvcc | 12.2.140; CUDA runs on the default L4 boot (driver 12060) and on `primary` (compat 12.2) |
| llama.cpp | v10285 (commit `717dad5c8`), built for sm_72 |
| xavier_lite | 4258 lines, 109/109 tests passing, ready for Phase 1 |

See `docs/research/state-snapshots/post-resize-nvme-app-20260805-064259Z.txt`
for the full post-flash snapshot.

## Modern stack upgrade project

Three-phase plan to get modern CUDA/PyTorch for 1Cat-vLLM inference. See
[`docs/projects/xavier-modern-stack.md`](./docs/projects/xavier-modern-stack.md)
for the full roadmap and
[`docs/decisions/0002-xavier-modern-stack-upgrade.md`](./docs/decisions/0002-xavier-modern-stack-upgrade.md)
for the ADR.

| Phase | Goal | Status |
|-------|------|--------|
| 1 | Re-flash r35.6.5 → r35.6.1 for CUDA 12.x driver | **BLOCKED** on manual recovery mode. All scripts ready. |
| 2 | Build `xavier_lite` W4A16 inference server | **READY** — 4258 lines, 109/109 tests. Only AWQ kernel build (Phase 2.1) remains. |
| 3 | OE4T custom BSP for CUDA 12.6 | **BLOCKED** — OE4T does not support Xavier (T194 SoC). 4-6 months or buy Orin. |

**Phase 1 unblock** is one physical action: hold the recovery button
during power-on (2 s), then `bash scripts/flash/reflash_r3561.sh` from
the host. Full runbook at
[`docs/projects/post-recovery-runbook.md`](./docs/projects/post-recovery-runbook.md).

## xavier_lite (Phase 2)

PagedAttention-lite W4A16 inference server for Jetson AGX Xavier.
Built on [1Cat-vLLM](https://github.com/1CatAI/1Cat-vLLM)'s arch-agnostic
Volta kernels (TurboMind SM70 AWQ GEMM + FlashAttention-2 V100).

**Targets**: 2-4× llama.cpp Q4_0 per-user throughput at 4-slot
concurrent batching, with full OpenAI API compatibility, Prometheus
monitoring, and systemd-deployable production surface.

**Status**: 4258 lines, 109/109 tests passing, complete deployment
surface. Only the AWQ kernel build remains — flag-only change
(`compute_70 → compute_72`), ~30 minutes on Xavier after Phase 1.

| Doc | What it covers |
|---|---|
| [`xavier_lite/README.md`](./xavier_lite/README.md) | Package entry point: status, quick start, performance |
| [`xavier_lite/docs/ARCHITECTURE.md`](./xavier_lite/docs/ARCHITECTURE.md) | How it works: data flow, design, perf, failure modes |
| [`xavier_lite/docs/DEPLOY.md`](./xavier_lite/docs/DEPLOY.md) | Deployment guide: foreground, systemd, Docker, capacity |
| [`xavier_lite/docs/MONITORING.md`](./xavier_lite/docs/MONITORING.md) | Monitoring: Prometheus, Grafana, alert runbook |

**Run the test suite on host** (no GPU needed):
```bash
cd <REPO>
pip install -e "xavier_lite/[dev]"
pytest xavier_lite/tests/ -W ignore
# 109 passed in ~9s
```

## Why this repo exists

The board went through three upgrades tracked here:
1. **Stock JetPack 4.3** (Ubuntu 18.04) → hybrid 20.04 userland on 4.3 kernel
   (community workaround, documented in `docs/research/hacks.md`)
2. **JetPack 5.1.7 / L4T R35.6.5** (Ubuntu 20.04 + kernel 5.10) — **current**,
   flashed 2026-08-05
3. **JetPack 5.1.5 / L4T R35.6.1** (CUDA 12.x driver) — Phase 1, blocked
   on manual recovery

Each jump has community hacks, dead-ends, and tradeoffs. This repo is
the audit trail + the runnable reproduction + the `xavier_lite`
inference server that runs on the result.
