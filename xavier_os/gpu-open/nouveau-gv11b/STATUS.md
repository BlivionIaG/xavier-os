# STATUS: nouveau GV11B port (M3), as of 2026-11-11

| work package | state |
|---|---|
| **W1** chip table + Tegra194 platform match (3 patches) | **code done, compiles clean on 6.18.63 and 7.3.4; not run on hardware** (board offline, no board access in this task) |
| W2..W7 | planned in [`PLAN.md`](PLAN.md); no code (each needs board facts first, PLAN section 6) |

## What the W1 series does

`patches/` (GPL-2.0, **unsubmitted**, no Signed-off-by, authored for `linux-6.18.63`, applies with zero fuzz to `linux-7.3.4` with line offsets):

| patch | change |
|---|---|
| `0001-drm-nouveau-device-Unlink-and-tear-down-on-ctor-fail.patch` | `nvkm_device_ctor()` leaves the device on `nv_devices` and keeps its subdevs/interrupts after a failed constructor (use-after-free for the next `nvkm_device_find`/`nvkm_device_list`). Now unlinks, tears down subdevs and the interrupt tree on every post-`list_add_tail` failure. Independent bug fix; same code at v7.4-rc2 |
| `0002-drm-nouveau-device-Identify-GV11B-Tegra194-chipset-0.patch` | `nv15b_chipset` "GV11B" with only `fuse` (`gm107_fuse_new`), `imem` (`gk20a_instmem_new`), `timer` (`gk20a_timer_new`), `top` (`gk104_top_new`); `case 0x150` => `GV100` card type; `case 0x15b` refuses to bind (`-ENODEV`, one clear log line) unless `nouveau.config=NvEnableUnsupportedChipsets=1`. Without MMU/FIFO/GR the DRM probe of a bound device ends at "No supported MMU class" (`nouveau_drm.c`, `nvif_mclass` -> `-ENODEV`), so the GPU stays inert. The gate lives in the `case` because 7.3.x removed the option's generic check |
| `0003-drm-nouveau-platform-Match-nvidia-gv11b-Tegra194.patch` | `gv11b_platform_data` (`iommu_bit = 36`, `require_vdd = false`) and OF match `nvidia,gv11b` (already the compatible of `gpu@17000000` in `tegra194.dtsi` since v5.9-rc1, `0f134e39ae65`) |

Not in W1 on purpose (each would be dead or wrong code until its subsystem exists, see PLAN sections 3-5): no `bus`/`mc` (would unmask unserviced interrupts), no `ltc` (GP10B's init writes registers nvgpu never writes on GV11B), no `bar`/`mmu`/`fb`/`fault`, no firmware loaders, no `MODULE_FIRMWARE`.

## How it was built and checked

Host: the build host (x86_64, Fedora 44, docker), directory `~/xavier-build/nouveaugv11b/` (4 CPUs max, `nice -n 19`, `--memory 8g`; sibling build chain untouched). Image: existing `xavier-mainline-build:ubuntu24.04` (Ubuntu 24.04, gcc 13 aarch64 cross, `ARCH=arm64`). Sources: the sha256/PGP-verified tarballs `linux-6.18.63.tar.xz` and `linux-7.3.4.tar.xz` from `xavier_os/kernel-mainline` (`versions.env`: `DEFAULT_KVER=6.18.63`, `KVER_CANARY=7.3.4`). Nothing installed, booted or flashed.

Exact commands (repo synced to `~/xavier-build/nouveaugv11b/repo/` with a tar of this directory + `versions.env`):

```sh
cd ~/xavier-build/nouveaugv11b/repo/xavier_os/gpu-open/nouveau-gv11b/tools
KVER=6.18.63 ./build.sh baseline   # unpatched: environment proof + pre-existing warnings
KVER=6.18.63 ./build.sh check      # patches applied (patch -p1 -F0) + build + W=1 on touched .c + checkpatch.pl --no-tree
KVER=7.3.4   ./build.sh baseline
KVER=7.3.4   ./build.sh check
```

`build.sh` does: `make defconfig` + merge `tools/nouveau.config` (`ARCH_TEGRA=y`, `DRM=m`, `DRM_NOUVEAU=m`, `NOUVEAU_PLATFORM_DRIVER=y`, `TEGRA_HOST1X=m`; `DRM_GPUVM/EXEC/SCHED/TTM` follow from `select`, see `logs/*/config.txt`) -> `modules_prepare` -> `make M=drivers/gpu/drm/nouveau KBUILD_MODPOST_WARN=1 modules` (every nouveau `.c` compiled, `nouveau.ko` linked).

Results (logs in [`logs/`](logs/)):

| | 6.18.63 baseline | 6.18.63 + W1 | 7.3.4 baseline | 7.3.4 + W1 |
|---|---|---|---|---|
| patch apply (`patch -p1 -F0`) | - | clean, no offsets | - | clean, hunks at offsets +1/-6/+17 lines, no fuzz |
| gcc warnings in the module build | **0** | **0** | **0** | **0** |
| W=1 on `base.c`, `nouveau_platform.c` | - | **no warnings** | - | **no warnings** |
| `nouveau.ko` text/data/bss | 1864820/108924/600 | 1866580/108924/600 | 1913824/111509/612 | 1915568/111509/612 |
| `nouveau.ko` sha256 | `187ba0f3...6e7e` | `15516be3...b1ee` | `8ec89b6e...66e8` | `4ecc6cb8...1db41` |
| build time (4 CPUs, `nice 19`, shared host) | 273 s | 314 s (fresh extract) | 289 s | 11 s (incremental) |

The patched modules contain `nvidia,gv11b`, the `GV11B` chip name and the "support is incomplete ... not binding" message (`strings`).

Warnings/errors to know about:
- **modpost: 11 "symbol ... undefined" warnings** per build (reported for `ch7006.ko` etc.) and `Module.symvers is missing`: expected, because a `modules_prepare` tree has no `vmlinux`/DRM-core `Module.symvers`; `KBUILD_MODPOST_WARN=1` downgrades them. They are identical in baseline and patched builds (the baseline count 11 equals the patched count). Symbol resolution is only checked by the full kernel build in `xavier_os/kernel-mainline`, which has not been run with these patches.
- `checkpatch.pl --no-tree`: `MISSING_SIGN_OFF` x3 (intentional: unsubmitted, no fake sign-off) and `TRAILING_STATEMENTS` for `case 0x150: device->card_type = GV100; break;` (copies the neighbouring `case 0x140:` style of the same switch; submit-time reformatting is the reviewer's call). Nothing else (0 warnings).

## Not verified (explicit)

- **Nothing was executed on hardware.** Expected dmesg lines in PLAN section 5.1 (W1 board test) are derived from source reading, not observed. boot0 `0x15b000a1` is [INFERENCE] (GP10B shows `13b000a1`; revision field unknown).
- No full-kernel build with the patches (`modpost` symbol resolution), no module-signing check, no `rmmod`/reload test.
- Patch 0001's bug (use-after-free after a failed ctor) was found by reading the code (both 6.18.63 and v7.4-rc2); not reproduced dynamically.
- The 22 open questions in `analysis/` (fuses, WPR range, coherency, SMMU, BAR1 existence, ECC, silicon revision, FBIF aperture) need the board; PLAN section 6 lists the single read-only probe that answers them.

## Next step

Board window with `arch-mainline-L7` (mainline `boot`-profile kernel + `CONFIG_DRM_NOUVEAU=m` + these patches via the kernel-mainline patch series): run the W1 test (PLAN 5.1) and the L7-0 read-only register probe, then start W2 (aperture series + `gv11b_bar`/`mmu`/`fb`/`fault`/`mc`, ~36 pd).
