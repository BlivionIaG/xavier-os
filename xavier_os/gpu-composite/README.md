# gpu-composite

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Opt-in GPU compositing for Hyprland on the Jetson AGX Xavier: Hyprland/aquamarine render through NVIDIA's R36.5.2 EGL/GLES (GV11B) instead of Mesa llvmpipe. Design, evidence and the experiment ladder: `docs/research/omarchy-port/33-gpu-composited-hyprland.md`; decision: `docs/decisions/0016-gpu-composited-desktop.md` (Proposed).

**State: Phase 1 only (off-board). Nothing here has run on the board.** The default desktop stays software-rendered; this tree changes nothing until `phase2.sh g2-install` and `g2-select on` are run with Main's BOARD GO.

## Layout

| Path | What |
|---|---|
| `patches/aquamarine/0001..0004` | patches against aquamarine **v0.16.0** (what the board runs): `AQ_SCANOUT_COPY`, render-only GBM, render-node allocation, scoped vendor EGL/GBM env |
| `patches/kernel/0410-…` | proposal only (tegra-drm `DRIVER_SYNCOBJ_TIMELINE`), NOT in the kernel series |
| `pkgbuilds/aquamarine-xavier-gpu` | candidate package, prefix `/opt/xavier-gpu`, only `libaquamarine.so.15*`; does not replace `/usr/lib/libaquamarine` |
| `tests/` | `egl_probe`, `dmabuf_probe`, `copy_bench`, `kms_present`, `aq_gpu_test` (compiled on the build host, run in Phase 2), `session_test.sh`, `chromium_wrapper_test.sh` (hardware-free, run anywhere), `fdbroker_test.c` (unit test of the Chromium GPU-sandbox fd-broker shim, built and run by `scripts/fdbroker_unit_test.sh`, report 33 §16) |
| `session/` | symlink to `../packages/gpu-session/xavier-gpu-session/` (the `xavier-gpu-session` package sources): `env.sh`, `setup-private-dirs.sh`, `xavier-gpu-session`, `install-session.sh`, `Xwayland-gpu`, `chromium-gpu` (+ its two flag files), `modlimit-shim.c`, `fdbroker-shim.c` (keeps Chromium's GPU sandbox on, §16) |
| `patches/egl-platform/`, `patches/hyprland/` | symlinks to the patches owned by the packages `egl-wayland-xavier`, `egl-gbm-xavier`, `hyprland-xavier-gpu` under `../packages/gpu-session/` (report 33 §15; the Hyprland package is a ready PKGBUILD, not built, not in `PKGS`) |
| `scripts/` | `chromium_sandbox_probe.sh` (bounded board probe, report 33 §16), `strace_gpu_summary.py`, `fdbroker_unit_test.sh`, `build-image.sh`, `build.sh [build\|pkg]`, `container-*.sh` (the build host aarch64 container), `fetch-r36-gl.sh`, `metrics.sh`, `phase2.sh` |

## Build (the build host, never on the board)

```
rsync -a --delete -e "ssh -i <BUILD_KEY>" gpu-composite/ <BUILD_USER>@<BUILD_HOST>:xavier-build/GpuComposite/gpu-composite/
ssh -i <BUILD_KEY> <BUILD_USER>@<BUILD_HOST> 'cd ~/xavier-build/GpuComposite && sh gpu-composite/scripts/build.sh [pkg]'
```
The container is `--platform linux/arm64` with the exact package versions of the board (aquamarine 0.16.0, hyprutils 0.14.3, libdrm 2.4.134, mesa 26.2.6); `nice -n 19`, 2 jobs, work only in `~/xavier-build/GpuComposite/`.

## Environment variables (all off by default)

`AQ_SCANOUT_COPY=off|auto|cpu|gpu` (tegra primary backend only), `AQ_COPY_STATS=1`, `AQ_GBM_RENDER_NODE`, `AQ_GBM_QUERY_MODIFIER`, `AQ_SCOPE_EGL_VENDOR_DIRS`, `AQ_SCOPE_EGL_PLATFORM_DIRS`, `AQ_SCOPE_GBM_BACKENDS_PATH` (applied around aquamarine's own EGL/GBM init only), plus upstream `AQ_DRM_DEVICES`.

## Rules

* NVIDIA userland is not redistributable: the private tree (`GPUC_NV_ROOT`, default `~/dsp-egl`) is extracted by `scripts/fetch-r36-gl.sh` and never committed.
* Gate every display run on CmaFree >= 256 MiB (ADR 0013). The software session stays the default; the kill switch is `~/.local/state/xavier-gpu/disable` or `/etc/xavier-gpu/disable`.
