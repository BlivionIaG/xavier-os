# Out-of-tree NVIDIA GPU patch sets (Track B, Xavier on mainline)

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Target tree: **OE4T `nvidia-kernel-oot` superproject** `3428d01926de97ca8b0f25fe6edd9c76e19472a1`
(branch `wip-r36.5-6.18`; NVIDIA Jetson Linux **R36.5** OOT sources with community Linux 6.11..6.18 compatibility), *not* the
R35.6.5 `public_sources.tbz2`. Reason: the R35 nvgpu/nvhost stack is 5.10-only (≈79k lines of nvhost); Track B ports the R36
tree (which no longer ships T194 support) back to GV11B. Evidence: `docs/research/omarchy-port/09-mainline-track.md` §3.
Submodule gitlinks (verified by `fetch.sh`, printed by `git submodule status`):

| path | repo | rev |
|---|---|---|
| `nvidia-oot` | OE4T/linux-nv-oot | `ccf7646c57462776fe1093af6643c54653f59861` |
| `nvgpu` | OE4T/linux-nvgpu | `d530a48d64f9ad3020d9f3307f53e8dde8e3fba1` |
| `nvdisplay` | OE4T/nv-kernel-display-driver | `f48baa7a63e596a239e18be2dfae300aaf74d55b` |
| `hwpm` | OE4T/linux-hwpm | `4d8a6998760d85f98637dbf61597bfbb88158206` |
| `nvethernetrm` | OE4T/nvethernetrm | `22e582e01d1c9c258ac56873f1aa0822acb695f3` |
| `kernel-devicetree` | OE4T/kernel-devicetree | `19952c8e25702e9de23500c3b1fb351bf4380446` |
| `hardware/nvidia/t23x/nv-public` | OE4T/t23x-public-dts | `ed1b0f6b113bb050c8cda1ccb411a163f8e2799f` |
| `hardware/nvidia/tegra/nv-public` | OE4T/tegra-public-dts | `8ba5d53ef1e1753f9f2a5b1f7b7b5fc5039de68e` |

## Licences

NVIDIA OOT sources are **GPL-2.0-only** (kernel modules; some files MIT/BSD-3-Clause, see per-file SPDX headers; the
`nvdisplay` tree is MIT/GPL-2.0, `third-party/COPYING.nvdisplay`). The patches below keep their original authorship and
licence (GPL-2.0-only unless the patch header says otherwise). `third-party/LICENSE.jetson-nixos` is the GPLv2 text shipped by
jetson-nixos; `NOTICE.*` carry its attribution notes. No NVIDIA binaries (libcuda, firmware) are in this repository.

## Origin of the vendored sets (all byte-identical to upstream unless noted)

| prefix in `third-party/` | origin | what |
|---|---|---|
| `cybrix-0006..0020` | <https://github.com/CybrixSystems/armbian-build> commit `b673d05018528b6735408bd777f4e3bf33d5becf`, `extensions/jetson-l4t/files/dkms/` (also vendored by jetson-nixos `patches/armbian/nvidia-oot/`; compared: identical) | restore Xavier (T194/GV11B) in the R36.5 tree |
| `nixos-oot-*`, `nixos-nvgpu-*` | <https://github.com/AkosSeres/jetson-nixos> HEAD `5c52fee368f63e165e7536fc41394654c9eaf0b8`, `patches/nvidia-oot`, `patches/nvgpu` (AI-assisted author, see its README) | provider ownership, watchdog syscore API, two nvgpu fixes |
| `nv-nvmap-*`, `nv-nvgpu-*` | NVIDIA gitlab commits listed in `nv-r36.5.2-manifest.json` (R36.5.2 security backports, vendored by jetson-nixos `patches/nvidia-r36.5.2/`) | bounds/arithmetic checks |

`series` is the application order (identical to jetson-nixos `pkgs/nvidia-oot.nix`: superproject patches first, then the nvmap and
nvgpu security patches *inside their submodule directories*, zero fuzz). Version-specific drift fixes live in
`patches/oot/<MAJOR.MINOR>/` with their own `series` and are applied afterwards.

## What every patch does

| patch | dir | effect |
|---|---|---|
| cybrix-0006 mc-utils | root | nvgpu's `mc-utils` learns tegra194 (memory controller helper nvgpu depends on) |
| cybrix-0007 nv-platform display compat | root (nvdisplay) | add the T194 compatible to nvdisplay's platform match |
| cybrix-0008..0012 | nvdisplay generated HAL | enable T194/T19X HIDREV, HalVarIdx, rmconfig flags, `IsT194/IsT19X`, HAL registration so `nvidia.ko` (NVRM) can bind |
| cybrix-0013/0014 | nvdisplay | "NVRM only" GPU object for T194, name/address width |
| cybrix-0015 | nvdisplay | NVRM-only probe path (no display engine) for T194 |
| cybrix-0016 host1x-fence | nvidia-oot | add `nvidia,tegra194-host1x` to `host1x-fence` module alias table |
| cybrix-0017 mttcan | nvidia-oot | CAN `clk_set_parent` failure non-fatal on T194 (built only with the full, non-headless tree) |
| cybrix-0018/0019 | nvdisplay | conftest: `pci_resize_resource` signature, require `crypto_akcipher_verify` for LKCA (6.18 API drift) |
| cybrix-0020 tegra-fbdev | nvidia-oot | fbdev emulation for fb_info preallocated by fb-helper (6.18 API drift) |
| nixos-oot-0001 | nvidia-oot | `NV_OOT_BPMP_SKIP_BUILD=y` omits OOT `tegra_bpmp.ko` (hypervisor transport; name collides with mainline built-in); keep `ivc_ext`; host1x firewall define |
| nixos-oot-0002 | nvidia-oot | `NV_OOT_HEADLESS=y` omits camera/audio/SPI/VSE/SE provider subtrees |
| nixos-oot-0003 | nvidia-oot | watchdog-tegra adapts to the `struct syscore` context API (Linux ≥ 6.18.52) via conftest |
| nixos-nvgpu-0001/0002 | nvgpu | free-path mismatch in failed system-memory DMA allocations; usermode-mapping retry loop reset |
| nv-nvmap-0001..0003 | nvidia-oot | NVIDIA bug 6355805: invalid-handle deref, unchecked ranges in `GET_FD_FOR_RANGE_FROM_LIST` |
| nv-nvgpu-0001..0008 | nvgpu | NVIDIA bug 6355239: checked arithmetic (safe add/mul/sub helpers) in GV11B debug regs, AS alloc, remap, CE, PRAMIN/LTC. Keep all eight (later ones use earlier helpers) |

## Kernel-side companion patches (`../linux/<MAJOR.MINOR>/`)

Needed by the OOT build or by the Xavier hardware; `series.gpu` (full) and `series.boot` (EQOS/EMC/fan only, no GPU nodes).

| patch | what |
|---|---|
| cybrix-0004 nvmap carveouts, 0005 nvidia-nvrm node | DT nodes the OOT nvmap/nvidia drivers bind to (gpu profile only) |
| cybrix-0006/0007 | thermal-zone names for vendor userspace, enable the Tj zone (gpu only) |
| cybrix-0008, 0012 | EQOS AXI outstanding limits, multi-queue DT |
| cybrix-0009, 0010 | EMC clock floor from interconnect requests on T186/T194; EQOS requests ICC bandwidth (EMC otherwise stays at the boot frequency and EQOS RX stalls) |
| cybrix-0011 (author Sam Edwards) | stmmac RX buffer-exhaustion recovery (6.18.57 refresh by jetson-nixos) |
| nixos-0001 | arm64 defconfig tegra-drm off (6.18 only; redundant because our fragments set it; absent in 7.3) |
| nixos-0002 | active fan trips (25/60/75 C) so the kernel drives the pwm-fan |
| nixos-0003 | `TEGRA_HOST1X_CONTEXT_BUS` selectable without in-tree host1x (gpu only) |
| nixos-0004..0007 | stmmac/EQOS TX ring/coalescing, PBL and FIFO depths copied from nvethernet; reset IRQ window fix |

## Our own changes (API drift and rebases)

Applied after the vendored set by `container-build.sh oot_prep` from `<MAJOR.MINOR>/series` (single-column format, relative to that
directory, zero fuzz). Every compile-error category found is a work package: a patch here plus the entry below. Counts are *unique*
`error:` lines of a `-k` build (module `.ko` set in `../../MANIFEST.md` section 5b/5c).

### 6.18 (6.18.63): none needed for the source; one build flag

`patches/oot/6.18/` does not exist. nvgpu, nvmap, host1x*, nvhwpm, nvidia (NVRM-only, nvdisplay), tegra-drm and ~90 other OOT modules build
with zero source changes. The only fix is a make-line flag, not a patch: `CONFIG_MEDIA_SUPPORT=` (empty) on the OOT make command. The
kernel has `MEDIA_SUPPORT=m`, so `nvidia-oot/drivers/video/tegra/Makefile` descends into `host/{nvcsi,vi,isp}`, whose providers
(`drivers/media/platform/tegra`) the headless patch `nixos-oot-0002` removed: 8 modpost "undefined" errors (`csi5_fops`,
`tegra_csi_media_controller_*`, `isp_channel_drv_*`). jetson-nixos avoids it by having `MEDIA_SUPPORT` off in its kernel.

### 7.3 (7.3.4 compute / 7.3.6 display): `7.3/series`, 13 patches, compute + display + DLA + nv-p2p stack

First contact without any 7.3 patch (`-k`, hwpm first): hwpm 3 errors (it is a prerequisite of everything else, so the rest of the tree
was not even attempted), then 420 error lines in nvidia-oot alone, 84 of them `X declared inside parameter list`, 78 incompatible pointer
types: almost all caused by row 1 below. With patch 0001 only: nvidia-oot 223 error lines (tegra-drm ~125 are real), nvgpu 35, nvdisplay 68
unique (partly the `Module.symvers` triage artifact, see below). With patches 0001-0006 the **compute set builds: 11/12 modules, 0
errors**. With patches 0001-0013 and `OOT_DISPLAY=1` (`NV_OOT_DISPLAY_ONLY=y`) on **7.3.6**, **the compute set, OOT display stack, `nvhost-nvdla`, and `nvidia-p2p` build cleanly**: 18 modules total (`nvidia`, `nvidia-modeset`, `nvidia-drm`, `nvidia-p2p`, `nvhost-nvdla`, `tegra-drm`, `tegra_wmark`, and the compute set), 0 errors,
15-module display set packaged with 0 `depmod -e -E` messages (**not run on hardware**); unrelated modules remain gated out (listed under
"known backlog").

| # | category (root cause) | symptom | where | fix (patch) |
|---|---|---|---|---|
| 1 | **NVIDIA conftest cannot compile any test on 7.x**: Kbuild now force-includes `kconfig.h` (needed so `IS_ENABLED(CONFIG_X)` of a CONFIG that is `=n` expands) and builds with `-fms-extensions` (headers use unnamed typedef-struct members; `static assertion failed: sizeof(struct filename) % 64`). `conftest.sh` runs outside Kbuild without either, so all tests report "API absent" and the sources fall back to the oldest API variants | hundreds of `class_create too many arguments`, `platform_driver.remove int`, `no_llseek`, `get_user_pages too many arguments`, `__assign_str` ... | `nvidia-oot/scripts/conftest/conftest.sh`, `nvdisplay/kernel-open/conftest.sh` | **0001**: `build_cflags` appends `-include <src>/include/linux/kconfig.h -fms-extensions`. (Adding more force-includes, e.g. `compiler_types.h`, pollutes the `-E`-based header tests: `headers.h` then contains preprocessed kernel text) |
| 2 | conftest false negative: `NV_VM_AREA_STRUCT_HAS_CONST_VM_FLAGS` tested `offsetof(struct vm_area_struct, __vm_flags)`, which 7.x no longer exposes | `assignment of read-only member 'vm_flags'` (nvmap_dmabuf.c, nvgpu debug_gr/dmabuf_nvs/ioctl_ctrl, nvidia nv-mm.h) | same two conftest files | **0002**: test `vm_flags_set(vma, 0)` instead (exists exactly when `vm_flags` is const, since 6.3) |
| 3 | `struct dma_fence::lock` removed (`extern_lock`/`inline_lock`; `dma_fence_spinlock()`) | 4 errors | `nvidia-oot/drivers/gpu/host1x-fence/dev.c` | **0003**: `spin_lock(dma_fence_spinlock(fence))` |
| 4 | `strncpy()` removed from `<linux/string.h>` (7.0) | `implicit declaration of function 'strncpy'`, 13 nvgpu files + nvsched | nvgpu | **0004**: `include/nvgpu/compat_linux7.h` (force-included via `ccflags-y`): `#define strncpy(d,s,n) strscpy_pad(d,s,n)` (zero-pads, always NUL-terminates) |
| 5 | `<linux/of_gpio.h>` removed | `fatal error: linux/of_gpio.h` | nvgpu `os/linux/module.c`, `pci_power.c` (thermal-alert GPIO, PCI dGPU power: unused on Xavier) | **0004**: include `<linux/gpio.h>`; compat `of_get_named_gpio()` = `fwnode_gpiod_get_index()` + `desc_to_gpio()` (needs `GPIOLIB_LEGACY=y`, set). Caveat: the descriptor stays requested, so the later `gpio_request()` of the PCI path would return `-EBUSY` (dGPU only) |
| 6 | `zap_vma_ptes()` renamed `zap_vma_range()` (7.3 only exports `zap_special_vma_range()`) | implicit declaration / modpost undefined `zap_vma_range` | nvgpu `ioctl_ctrl.c`, `dmabuf_nvs.c` | **0004**, **0013**: `zap_special_vma_range()` (`EXPORT_SYMBOL_GPL` for `VM_PFNMAP`/`VM_MIXEDMAP` VMAs) |
| 7 | `clk_ops.round_rate` removed (`.determine_rate`) | `has no member named 'round_rate'` | nvgpu `platform_gk20a_tegra.c` (gm20b gpcclk; compile-only for GV11B) | **0004**: `gm20b_determine_rate_ops()` |
| 8 | nvdisplay core: `in_irq()` -> `in_hardirq()`, `strncpy`, `dma_map_ops.map_resource` removed, `pm_runtime_put()` returns void | 6 errors in `nvidia.ko` | `nvdisplay/kernel-open/{common/inc/nv-time.h,nvidia/os-interface.c,nvidia/nv-dma.c,nvidia/nv-platform-pm.c}` | **0006** (map_resource: report "no peer MMIO mapping", correct for a SoC GPU) |
| 9 | not a drift fix: the compute set must not depend on modules that do not build | `make modules` fails on tegra-drm/camera/... and skips modpost for the whole `nvidia-oot` directory | `nvidia-oot/drivers/{,gpu,misc,platform/tegra,video/tegra,devfreq}/Makefile` | **0005**: `NV_OOT_COMPUTE_ONLY=y` keeps an allow-list (host1x, host1x-fence, host1x-nvhost, nvmap, nvsciipc, tsecriscv, tegra-dce, mc-utils, governor_pod_scaling); `nvdisplay` is limited to `nvidia.ko` with `NV_EXCLUDE_KERNEL_MODULES="nvidia-modeset nvidia-drm"` (make line, `container-build.sh`) |
| 10 | `struct drm_atomic_state` renamed to `struct drm_atomic_commit`; per-object `.state` split into `.old_state`/`.new_state`; `drm_atomic_state_*` helpers renamed; `<drm/drm_print.h>` and `<drm/drm_timeout.h>` no longer transitive | incompatible pointer types / implicit declarations across `nvidia-drm` and OOT `tegra-drm` | `nvdisplay/kernel-open/{conftest.sh,nvidia-drm/*}`, `nvidia-oot/scripts/conftest/conftest.sh`, `nvidia-oot/drivers/gpu/drm/tegra/{dc.c,dc.h,drm.c,hub.c,hub.h,uapi.c}` | **0007**: `drm_atomic_commit` rename + `for_each_new_*`/`for_each_old_*` (`nv_drm_for_each_crtc_in_state_cond` for check vs commit); `drm_print.h` in `drm.c`, `drm_timeout.h` in `uapi.c` |
| 11 | display build gating: unrelated OOT subtrees (`bmi088`, camera, PVA, ethernet) fail on 7.x and block `nvidia-oot` modpost | `make modules` aborts before `tegra-drm.ko` and `tegra_wmark.ko` finish | `nvidia-oot/drivers/{,gpu,misc,platform/tegra,video/tegra,devfreq}/Makefile` | **0008**: `NV_OOT_DISPLAY_ONLY=y` (`OOT_DISPLAY=1` in `container-build.sh`) allow-lists the compute set plus `drm/tegra/`, `tegra_wmark.o`, `host/nvdla/`, and `nv-p2p/` |
| 12 | `dma_fence_array_create()` dropped `signal_on_any` (always signals when all fences signal) | `too many arguments to function 'dma_fence_array_create'` | `nvidia-oot/drivers/gpu/host1x-nvhost/nvhost_ctrl.c` | **0009**: drop the `false` 5th argument (preserves semantics) |
| 13 | `<drm/drm_print.h>` no longer pulled transitively; `drm_atomic_private_obj_init()` dropped initial `state` arg; `drm_atomic_get_existing_crtc_state()` removed; `tegra_powergate_*`/`tegra_io_pad_power_*` require `struct tegra_pmc *` | `DRM_DEBUG_KMS`/`DRM_ERROR` undeclared, `drm_atomic_private_obj_init` type/arg errors, `tegra_powergate_*`/`tegra_io_pad_power_*` implicit declarations | `nvidia-oot/drivers/gpu/drm/tegra/{fb.c,hub.c,dc.h,dc.c,hdmi.c,dsi.c,sor.c,gr3d.c}` | **0010** (`fb.c`), **0011** (`dc.h`, `dc.c`, `hub.c` `.atomic_create_state`, `hdmi.c`, `dsi.c`, `sor.c`, `gr3d.c` via `devm_tegra_pmc_get()`) |
| 14 | `nvidia-drm` / `nvidia-modeset` 7.x drift: missing `<drm/drm_print.h>`, `struct drm_mode_create_dumb` scope-trapped in `nv_drm_dumb_create` prototype, `dma_fence_signal[_locked]()` return `void`, `strncpy()` removed | `DRM_*` undeclared, conflicting types for `nv_drm_dumb_create`, void return in `nv_dma_fence_signal*`, implicit `strncpy` | `nvdisplay/kernel-open/{nvidia-drm/nvidia-drm-priv.h,nvidia-drm/nvidia-drm-gem-nvkms-memory.h,nvidia-drm/nvidia-dma-fence-helper.h,nvidia-modeset/nvidia-modeset-linux.c}` | **0012**: include `<drm/drm_print.h>`, forward-declare `struct drm_mode_create_dumb`, `void` return for `nv_dma_fence_signal*`, `strscpy_pad()` in `nvkms_strncpy()` |

Triage pitfalls (cost real time, keep): (a) `nvidia-oot` conftest results are only valid with a **complete** kernel build tree
(`Module.symvers`); `export_symbol_present_conftest` greps `$OUTPUT/Module.symvers` **and** `$OOT_SOURCES/Module.symvers` and GNU grep
returns 2 (= "absent") if one of the two files is missing, so building `nvdisplay` before `nvidia-oot` yields false negatives
(`del_timer_sync`, `hrtimer_init`, `sys_close` errors that are not real); (b) the superproject Makefile hands `$(MAKECMDGOALS)` to
kbuild, so only the goal `modules` works; per-component runs use `make -o <other targets>`; (c) `CONFIG_MODVERSIONS` is **off** in our
kernels (`Module.symvers` CRCs are all `0x00000000`): `vermagic` and the release string are the only protection against loading
modules into the wrong kernel (hence the `-gpu` release suffix, `MANIFEST.md` 5b).

### 7.3 known backlog (unrelated modules still unported; display stack ported)

The OOT display stack (`tegra-drm`, `tegra_wmark`, `nvidia-drm`, `nvidia-modeset`) and the compute set now compile and package cleanly on
7.3.6 (`patches/oot/7.3/series`, `OOT_DISPLAY=1`, `NV_OOT_DISPLAY_ONLY=y`; not yet run on hardware). Unrelated modules in the full
`nvidia-oot` tree remain gated out because they still fail on 7.x API drift: `linux/of_gpio.h` in 9 modules (`bluedroid_pm`, `bmi088`,
`nvpps`, `nvethernet`, `mttcan`, `fusb301`, `ufs-tegra`, `tegra-uss-io-proxy`, dc/bridge serializers) and `pva`/`nvscic2c-pcie`/
`tegra_hv_pm_ctl`/`thermal-trip-event`/`tegra_bootloader_debug`/camera subtrees. On 6.18 the full tree builds.

### R39.2.1 trial

nvgpu R39.2.1 compiles clean (0 errors, 896 objects) on 6.18.63; R39 nvidia-oot fails only in Realtek wifi/BT, nvvse and one nvethernet file (not needed); details and open items in `../../MANIFEST.md` section 7.

## `0100-fw-nvgpu-request-firmware-from-kworker.patch` (optional, NOT in `series`)

First GV11B power-on on 6.18 fails with `loading /lib/firmware/gv11b/fecs.bin failed with error -40` (ELOOP) although the blob exists
(E3, report 21). Root cause and the QEMU reproduction are in `docs/research/omarchy-port/22-nvgpu-firmware-eloop.md`: nvgpu powers the GPU
on inside `open()` (`gk20a_ctrl_dev_open` -> `gk20a_busy`), `request_firmware()` runs nested path lookups that inherit and accumulate the
outer lookup's `nameidata.total_link_count`, every search path crosses the `/lib` -> `usr/lib` symlink, and the 40-symlink budget
(`MAXSYMLINKS`) is spent after about five blobs (same code in 6.18.63 and 7.3.4).

The preferred fix needs no rebuild: boot with `firmware_class.path=/usr/lib/firmware` (or write it to
`/sys/module/firmware_class/parameters/path` before the GPU is opened). The patch makes nvgpu independent of the rootfs layout instead: it
runs the `request_firmware[_direct]()` call on a kworker (no outer lookup, so the count starts at 0 for every blob). One file
(`nvgpu/drivers/gpu/nvgpu/os/linux/firmware.c`, +49/-4), byte-identical base in the 6.18.63 build tree (sha256 `67fd72db...b38d9`; none of
the 30 series patches touches it). Verified: applies with zero fuzz on the pristine OE4T `3428d019` file and compiles with the exact Kbuild
command of the 6.18.63-gpu build (`os/linux/.firmware.o.cmd`). To use it, append `nvgpu 0100-fw-nvgpu-request-firmware-from-kworker.patch`
to `series` (after the `nv-nvgpu-0008` line) and rebuild `nvgpu.ko`; `series` is deliberately unchanged here.

## `0200-nvhost-ctrl-legacy-syncpt-node.patch` (in `series`, functional addition, not API drift)

The R36.5.2 userland (`libnvrm_host1x`, under `libcuda`) opens `/dev/nvhost-ctrl` whenever no tegra DRM render node exists and fails with
CUDA error 801 without it (E3, report 21 section R); no module of the OOT set serves that node (`host1x-nvhost` is a helper library,
`nvhost_client_device_init()` is only reached from the camera/DLA drivers). The patch adds a misc device `nvhost-ctrl` to the
`host1x-nvhost` module that serves the legacy `NVHOST_IOCTL_CTRL_*` ABI (syncpoint read/incr/wait/waitex/waitmex, version,
characteristics, module support, poll fds, sync fences/files, `ALLOC_SYNCPT`) on the OOT host1x's `host1x_syncpt_*`/`host1x_fence_*` API.
Files: `nvidia-oot/drivers/gpu/host1x-nvhost/{Makefile,nvhost.c}` (explicit `module_init/exit` instead of `module_platform_driver()`,
`nvhost_ctrl.o`), new `nvhost_ctrl.c` (~810 lines, GPL-2.0-only) and `nvhost_ctrl.h`. Same file also in
`xavier_os/gpu-open/nvhost-ctrl/src/`, design, ABI table and board test in `xavier_os/gpu-open/nvhost-ctrl/`, analysis in
`docs/research/omarchy-port/23-nvhost-ctrl.md`. Verified (6.18.63-gpu): applies with zero fuzz on the pristine files; compiles with the E3
Kbuild flags (`-Werror`); the signed module passes the merged `depmod -e -E` (0 messages); only `host1x-nvhost.ko` differs from the E3
tarball (`-nvhost1` tarball, report 23 section 7). **Not run on hardware** and not tried on the 7.3 series.

## `0300-tegra-drm-skip-engines-param.patch`, `0301-tegra-drm-engines-guard-devfreq-rate-table.patch` (in `series`, boot-safety additions, not API drift)

Purpose: the OOT `tegra-drm` (HDMI + render node on the OOT host1x, so that display and nvgpu CUDA share one kernel, report 24) has never run on
T194 with mainline BPMP/MC/ICC, and its `host1x` device only registers once **every** client the DT lists has probed. The OOT driver lists more
clients than the in-tree one (NVENC, NVJPG, OFA, a virtual engine) and the engines carry OOT-only probe code (`clk_set_rate(ULONG_MAX)`,
interconnect, devfreq with the `tegra_wmark` governor, `host1x_actmon_register`). One failing engine therefore hides the display and the render
node silently, and a hang in an engine's rate-table loop would block the boot with nobody at the board. Both patches only touch
`drivers/gpu/drm/tegra/`:

| patch | file(s) | effect |
|---|---|---|
| 0300 | `drm.c` | read-only module parameter `skip_engines` (set at `modprobe`): `0` all clients the DT lists (default, behaviour unchanged), `1` without NVENC/NVJPG/OFA/virtual engine (the clients the in-tree driver does not have), `2` display only (also without VIC and NVDEC). Filters both the host1x subdev list (`host1x_drm_subdevs_filtered`) and the platform drivers registered (the engines are the last entries of `drivers[]`: VIC, NVDEC, NVENC, NVJPG, OFA, virtual engine) |
| 0301 | `vic.c`, `nvdec.c`, `nvenc.c`, `nvjpg.c` | `*_devfreq_init()` builds an OPP table with `while (rate <= max_rate) { dev_pm_opp_add(...); rate += margin; }` from three `clk_round_rate()` calls: a negative errno (huge unsigned value) or `margin == 0` never terminates. Reject min/max errors, `max < min`, `margin == 0`, `margin > max` with `-EINVAL` and a `bad clock rate table` message; the probe then fails cleanly and `skip_engines` is the way around it |

The DRM syncpoint/fence ioctls that the R36.5.2 `libnvrm_host1x` DRM backend uses (`DRM_TEGRA_SYNCPOINT_{ALLOCATE,FREE,WAIT}`,
`/dev/host1x-fence`) need no engine. The `xavier-gpu-load` loader of `scripts/usb/stage_mainline_e4.sh` loads `tegra-drm`, waits for
`/dev/dri/renderD*`, and on timeout unloads and retries with `skip_engines=1`, then `2`. Verified (6.18.63-gpu, the build host): both patches apply with
zero fuzz on the pristine `3428d019` files (docker `patch -p1 -F0`); the full OOT build (96 modules) has 0 `error:` lines; the signed
`tegra-drm.ko` carries `parm=skip_engines`; `depmod -e -E` of the display set against the kernel gives 0 messages (`../../MANIFEST.md` 5d).
**Not run on hardware** (that is the E4 boot).

## `0401`, `0402`, `0403`, `0405`, `0406` - display max-spec and the CMA-leak fix (in `series`, for `-xavier2-gpu`; report 30, design in report 28)

Copies of `xavier_os/display-spec/patches/040{1,2,3,5}-*.patch` (the reference and rationale stay there; `0404` is the DTB change and is **not** part of this
series: it is built as a separate DTB artifact, `display-spec/dt/build_l6_dtb.sh`) plus one new patch of ours. All apply to `nvidia-oot` (`-p1`) after 0300/0301.

| patch | file(s) | effect |
|---|---|---|
| 0401 | `sor.c` | HDMI `mode_valid`: reject modes above 600 MHz TMDS (and above 340 MHz without SCDC / above the EDID max TMDS clock): removes the 6 modes the link cannot carry from the list |
| 0402 | `fb.c`, `hub.c` | planes accept NVIDIA GBM's block-linear modifiers (kind 0xfe) as the legacy 16Bx2 layouts (scanout of GPU-rendered buffers; unproven on hardware) |
| 0403 | `dc.c`, `dc.h`, `sor.c` | backport of linux-7.3's default sRGB output LUT through the nvdisplay CMU |
| 0405 | `gem.c` | **CMA leak**: `tegra_bo_pin()` no longer takes a GEM reference per mapping (the DC keeps mappings in its host1x_bo_cache, so every scanned-out buffer stayed alive and `dma_free_wc()` never ran); mainline semantics |
| 0406 | `sor.c` | module parameter `hdmi_tmds_termadj` (`-1` = settings table = default, `0..15`; `/sys/module/tegra_drm/parameters/hdmi_tmds_termadj`, read at every HDMI modeset) to A/B the 4K60 TMDS termination without a rebuild (report 28 section 4) |
