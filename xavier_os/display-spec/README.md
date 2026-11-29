# display-spec - bring the L4 display back to what the past kernels did (report 28)

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Report: [`docs/research/omarchy-port/28-display-max-spec.md`](../../docs/research/omarchy-port/28-display-max-spec.md) (evidence in `28-evidence/`). Everything here is
a PROPOSAL next to the build, none of it is applied to any kernel or board: `xavier_os/kernel-mainline/` (series, fragments, the `-xavier2-gpu` build) is owned by
DisplayCuda/Main, the board kernel is L4 (as of 2026-11-13 the DEFAULT L4 label boots `6.18.63-xavier3-gpu`, which carries 0405 and the render-allowed `DESTROY_DUMB`; the text below was written against `-xavier1-gpu`).

| path | what | proven how |
| --- | --- | --- |
| `patches/0401-tegra-drm-sor-hdmi-mode-valid-tmds-limit.patch` | OOT `sor.c`: do not offer HDMI modes > 600 MHz TMDS (or > 340 MHz without SCDC) | `patch --dry-run` on the exact OOT file; **not compiled** |
| `patches/0402-tegra-drm-accept-nvidia-kind-0xfe-block-linear-modifiers.patch` | OOT `fb.c` + `hub.c`: planes accept NVIDIA GBM's block-linear modifiers (kind 0xfe) | dry-run only; **not compiled; scanout unproven** |
| `patches/0403-tegra-drm-enable-the-cmu-srgb-output-lut-on-nvdisplay.patch` | OOT `dc.c/dc.h/sor.c`: backport of linux-7.3's CMU + sRGB LUT ("dark colours") | hunks verbatim from 6.18.63 -> 7.3.4; dry-run clean on OOT; **not compiled** |
| `patches/0404-arm64-tegra-tegra194-iso-smmu-for-display.patch` | `tegra194.dtsi`: ISO SMMU on + `iommus` on the 4 display nodes (the 7.3 change) | dry-run on 6.18.63; the DTB route below was built and checked offline; **never booted** |
| `patches/0405-tegra-drm-gem-cached-pin-mapping-must-not-hold-a-bo-reference.patch` | **CMA leak fix**: OOT `gem.c` restores the mainline pin refcount (a mapping the DC keeps in its host1x_bo_cache must not hold a GEM reference); report 28 section 11 | root cause read in the OOT source (diff vs 6.18.63/7.3.4 gem.c); dry-run clean on OOT; **not compiled, not booted** |
| `tests/cma_leak_repro.c` | userspace reproducer without Hyprland: `gem` / `fb` / `scanout` rounds printing CmaFree (guard 128 MiB) | compiled clean on the board (gcc, libdrm); **not run** (needs Main's GO; `scanout` needs DRM master) |
| `patches/series` | the order and the `nvidia-oot` / `linux` subdirs (same format as `kernel-mainline/patches/oot/series`) | - |
| `config/33-display-spec.config` | `CEC_TEGRA=m`, `CMA_DEBUGFS`, `CMA_SYSFS` | symbols checked in 6.18.63 Kconfig and the running `/proc/config.gz` |
| `dt/build_l6_dtb.sh` | the 0404 change applied to a finished DTB (`dtc`/`fdtput`, no kernel rebuild); `--dp-hpd` = separate experiment (NVIDIA's HPD GPIOs PM.00/PM.01 on sor0/sor1) | run on the real L4 DTB (sha256 `5d730ef7...05b8`): only the 7 intended lines differ |
| `dt/label_l6.sh` | adds/removes ONE extlinux block `arch-mainline-L6` derived from the L4 block (same Image + cmdline, own FDT, optional extra args) | `tests/test_l6_fixture.sh`: 20 checks incl. byte-for-byte round trip, run on the fixture of the board's extlinux.conf |
| `tests/disp2x.sh`, `catalogue-disp2x.tsv` | the DISP-20..31 tests (read-only by default) and their catalogue rows (format of `validate/functional/catalogue.tsv`) | run read-only on L4: 6 FAIL, 1 WARN, 1 PASS, 3 SKIP (as expected) |
| `tools/` | `mode_probe.sh` (per-mode sampler incl. SCDC error counters; CmaFree guard), `scdc_ced.sh`, `drm_caps.py` (DRM caps + IN_FORMATS decode), `dumb_alloc.py` (guarded CMA leak probe) | used for the report's measurements |
| `egl/` | `egl_probe.c`, `gbm_fbo_probe.c` (R36 EGL/GBM/dmabuf-FBO probes) and `run.sh` (private-dir environment) | used for the report's measurements |

## Build + test recipe

Nothing below needs a boot until step 3. Order = lowest risk first; one change per boot (ADR 0013: serial attached with `e1_serial.sh`, the retry-counter guard of
`l4_cycle.sh`, never more than one unverified start, a hang = stop + serial log + the exact power-cycle ask).

1. **Offline checks (no board):** `bash tests/test_l6_fixture.sh /path/to/L4/tegra194-p2972-0000.dtb` (needs `dtc`). The DTB of the L4 label is
   `/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb`; fetch it with `ssh xavier 'sudo cat ...' > l4.dtb`.
2. **Kernel-side patches (DisplayCuda's build, `-xavier2-gpu`):** add `patches/0401..0403` to `kernel-mainline/patches/oot/` + its `series` (subdir `nvidia-oot`),
   `0404` to a `patches/linux/<series>/series.gpu-<VARIANT>` (the zero-fuzz applier takes it: no offsets), `config/33-display-spec.config` to `fragments/`, build, stage with
   `scripts/usb/stage_mainline_e4.sh`, label L5 (`apply_extlinux_label.sh --target mainline-l5`). Run `tests/disp2x.sh` on L5: 20 and 24 should flip to PASS,
   28 to PASS, 26 stays FAIL (0403 only enables the CMU). 0402/0403 are display-visible changes: look at the TV (colour ramp, no tile garbage).
3. **DT-only test, the existing L4 kernel and modules (label L6):**
   ```
   bash dt/build_l6_dtb.sh l4.dtb l6.dtb                      # on the workstation (dtc, fdtput)
   scp l6.dtb xavier:/tmp/ && ssh xavier 'sudo install -D -m 0644 /tmp/l6.dtb /boot/omarchy/mainline-6.18.63-l6/tegra194-p2972-0000.dtb'
   scp dt/label_l6.sh xavier:/tmp/ && ssh xavier 'sudo bash /tmp/label_l6.sh add --extra-args "trace_event=cma:cma_alloc_finish,cma:cma_release trace_buf_size=16M"'
   ```
   Boot it ONCE with the menu digit `status` prints (`label_l6.sh status`; it never becomes DEFAULT), then `l4_cycle.sh --tag l6 --expect-kernel '6.18.63-xavier1-gpu' --desktop ...`.
   After the boot run `tests/disp2x.sh` (DISP-29 and DISP-22 are the point) and read the boot CMA trace: `sudo cat /sys/kernel/tracing/trace | grep cma_alloc_finish | awk '{print $1,$6,$7}' | sort | uniq -c | sort -rn | head`
   (comm + count of CMA allocations since boot: names the holder of the 512 MB pool). Expect `arm-smmu ... Unhandled context fault` lines between the UEFI framebuffer
   scanout and the tegra-drm takeover; a hang or a fault storm that does not stop = power cycle and back to L4. Rollback: `label_l6.sh remove` (the L4 block is never touched).
   The DP experiment (`build_l6_dtb.sh ... --dp-hpd`) is a separate DTB/boot and needs a DP or USB-C sink to mean anything.
4. **GPU-composited Hyprland experiment** (report 28 section 8) only after 0402 + 0404 pass DISP-28/29 on a clean CmaFree.

## Guard for any display test on the shared board

`/proc/meminfo` `CmaFree` is read before every modeset and allocation test: need = 5 x buffer + 32 MiB (1080p 71 MiB, 1440p 102, 4K 190, 4096x2160 200); below that the test
stops (`mode_probe.sh` restores the managed default with `hyprctl reload`, `dumb_alloc.py` refuses, `disp2x.sh` marks the row SKIP/FAIL). Never run these while another
agent drives the display; a failed GEM allocation leaves the TV at 1152x864 until the pool is freed.

## The CMA leak (report 28 section 11): reproducer, fix, stopgap

Root cause (source): the OOT `gem.c` takes a GEM reference in `tegra_bo_pin()` (`map->bo = host1x_bo_get(bo)`), mainline does not; the display controller keeps its
pin mappings in `dc->client.cache` for reuse, so every buffer that was ever scanned out is kept alive by its own cached mapping and `tegra_bo_free_object()` (which purges
the cache) never runs: the `dma_alloc_wc()` CMA chunk is never freed. Fix = patch 0405 (mainline semantics). Fold 0405 into the `-xavier2-gpu` OOT build first.

Reproducer (board, after Main's GO; the kernel under test is whatever is booted: unpatched L4 shows the leak, `-xavier2-gpu` with 0405 must not):
```
scp tests/cma_leak_repro.c xavier:/tmp/ && ssh xavier 'cd /tmp && gcc -O1 -Wall -I/usr/include/libdrm cma_leak_repro.c -o cma_leak_repro -ldrm'
ssh xavier '/tmp/cma_leak_repro gem -n 6; /tmp/cma_leak_repro fb -n 6'     # no master: expected drift 0 on both kernels (GEM alloc/free and fb refcounts are fine)
# the leak itself needs DRM master: stop the desktop, run, start it again (Main reboots to L4 afterwards on a leaking kernel)
ssh xavier 'sudo systemctl stop sddm; sleep 3; sudo /tmp/cma_leak_repro scanout -n 4; sudo systemctl start sddm'
```
`scanout` creates a NEW dumb buffer per round, `SetCrtc`s it on HDMI-A-1 (primary-plane pin through `tegra_dc_pin()`), frees the previous one; unpatched: CmaFree drops by one buffer per
round (8 MiB at 1080p), patched: 0. It stops by itself below CmaFree 128 MiB (+ one buffer). Diagnostic without any kernel change: `echo 1 > /sys/kernel/tracing/events/cma/enable` before a modeset
(or the reproducer): `cma_alloc_finish` events without any matching `cma_release` after the buffers are destroyed = the leak.

Stopgap on the leaking kernel (not a fix): `cma=1G` on the L4 cmdline. Budget [MEASURED, board]: MemTotal 31.9 GB, MemFree 27.6 GB, so 1 GiB (3 %) is affordable; the pool is the only CMA area
(`No reserved-memory node in the DT`, global default area, 512 MiB at 0x8f000000) and the clean-boot use is ~69 MB (fbdev 32 + drivers 37). It only doubles the runway (~8 round trips instead of ~4).
Guard until 0405 is built: no modeset to a new size when CmaFree < the table in report 28 section 7; `tests/disp2x.sh --with-modesets` DISP-32 is the regression test.
