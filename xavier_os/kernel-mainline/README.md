# xavier_os/kernel-mainline — mainline arm64 kernel + out-of-tree GPU modules for Jetson AGX Xavier

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Off-board, reproducible build recipe (run on the build host, nothing is installed or booted by it). Background and decisions:
`docs/research/omarchy-port/09-mainline-track.md` (feasibility), `11-open-gpu-stack.md`, `12-security-posture.md`
(hardening list). Results, hashes, timings, per-version blockers: [`MANIFEST.md`](MANIFEST.md). Patch inventory and licences:
[`patches/oot/README.md`](patches/oot/README.md). The 5.10-tegra recipe it replaces for the new track lives in `../kernel/`.

## What it builds

| | |
|---|---|
| kernel | kernel.org stable, `KVER` parametric. **Production line: 6.18 LTS (`DEFAULT_KVER`).** 7.x (`KVER_CANARY`) is a canary: non-LTS stable lines die ~2 weeks after the next mainline |
| release string | `<KVER>-xavier1` (`XAVIER_LOCALVERSION`), so `/lib/modules/` never collides with `5.10.216-tegra` |
| toolchain | docker image `xavier-mainline-build:ubuntu24.04`: Ubuntu 24.04, `gcc-aarch64-linux-gnu` 13.3 cross + host gcc 13.3, pahole 1.25 (for BTF) |
| DTB | `arch/arm64/boot/dts/nvidia/tegra194-p2972-0000.dtb` — the **only** AGX Xavier devkit DTS in mainline (p2972-0000 = p2888 module + p2822 carrier, compatible `nvidia,p2972-0000`). There are no separate p2888+p2822 combo DTS in the tree (`tegra194-p3509+p3668` are the Xavier NX). A copy padded by 64 KiB (`dtc -p 65536`, node/property-identical, verified by `dtc -s` diff) is shipped as `tegra194-p2972-0000.dtb`; the raw one as `*.unpadded.dtb` |
| profile `boot` | **E1/E2 target**: mainline `host1x` + `tegra-drm` (HDMI/DP), **no OOT modules**, series `series.boot` (EQOS/EMC/fan fixes only) |
| profile `gpu` | **E3+ target (CUDA)**: in-tree `TEGRA_HOST1X`/`DRM_TEGRA` off, OOT-owned host1x/nvhost (nvgpu links against it), 256 MB CMA, devfreq governors built in, DT nodes for nvmap/NVRM; series `series.gpu`; plus the OOT module tarball |
| out-of-tree | OE4T `nvidia-kernel-oot` R36.5 (`wip-r36.5-6.18`, rev in `versions.env`) + 15 T194-restoring patches (Cybrix/Armbian lineage) + jetson-nixos ownership patches + NVIDIA R36.5.2 security backports → `nvgpu.ko`, `nvmap.ko`, `host1x*.ko`, `nvidia.ko` (NVRM-only), … |

## Quick start (on the build host, from this directory copied to `~/xavier-build/mainline/tool`)

```bash
cd ~/xavier-build/mainline/tool
./build.sh image                                  # once: docker image (Ubuntu 24.04, ~700 MB)
./build.sh keygen                                 # once: module-signing key under ../keys/modsign (0600, never in git)
KVER=6.18.63 ./fetch.sh                           # tarball + PGP + sha256sums.asc + OE4T superproject/submodules + xusb.bin
KVER=6.18.63 PROFILE=boot ./build.sh all          # prep -> config(+check) -> Image/dtbs/modules -> package
KVER=6.18.63 PROFILE=gpu  ./build.sh all && KVER=6.18.63 PROFILE=gpu ./build.sh oot && KVER=6.18.63 PROFILE=gpu ./build.sh ootpackage
OOT_DISPLAY=1 KVER=6.18.63 PROFILE=gpu ./build.sh oot && OOT_DISPLAY=1 KVER=6.18.63 PROFILE=gpu ./build.sh ootpackage   # E4: also the display set (tegra-drm + tegra_wmark on the OOT host1x), no kernel rebuild
XAVIER_LOCALVERSION=-xavier2 KVER=6.18.63 PROFILE=gpu ./build.sh all                       # stabilization kernel 6.18.63-xavier2-gpu (report 28): own WORK dir recommended, -xavier1* artifacts untouched
OOT_DISPLAY=1 XAVIER_LOCALVERSION=-xavier2 KVER=6.18.63 PROFILE=gpu ./build.sh oot && OOT_DISPLAY=1 XAVIER_LOCALVERSION=-xavier2 KVER=6.18.63 PROFILE=gpu ./build.sh ootpackage   # its OOT/display set, against the NEW tree (module vermagic = release)
KVER=7.3.4  PROFILE=boot  ./build.sh all          # canary / E1 candidate
KVER=6.18.63 PROFILE=gpu  ./build.sh clean        # drop trees after copying artifacts (src/ and out/ stay)
OBJS="drivers/net/ethernet/stmicro/stmmac/dwmac-dwc-qos-eth.o" VARIANT=e2 XAVIER_LOCALVERSION=-xavier2 KVER=6.18.63 PROFILE=boot ./build.sh objects   # E2 variant check (~1 min): base series + series.boot-e2
VARIANT=e2 XAVIER_LOCALVERSION=-xavier2 KVER=6.18.63 PROFILE=boot ./build.sh all   # full E2b kernel (~28 min at 4 cpus); trees/out dirs are `*-boot-e2`, never `-xavier1`
```

`CPUS=4 MEM=8g JOBS=6` are the defaults (container `--cpus/--memory`, `nice -n 19`; never touches anything outside `$WORK`).
`CONFIG_ONLY=1 ./build.sh all` stops after the config check (~15 s). Everything lives under `WORK=~/xavier-build/mainline`:
`src/` (tarballs, OOT clone, firmware), `tree/` (extracted+patched sources, build dirs), `out/<KVER>-<PROFILE>/` (artifacts, logs,
`timings.txt`), `keys/` (GPG keyring, module-signing key).

## Files

| file | role |
|---|---|
| `versions.env` | all pins (kernel default/canary, localversion, OOT rev, xusb firmware commit+sha256); env overrides win |
| `fetch.sh` | kernel tarball (PGP detached signature over the uncompressed tar **and** `sha256sums.asc`), OOT superproject + submodules at the pinned gitlinks (no `--remote`), `xusb.bin` |
| `fragments/*.config` | `00-boot` (EFI stub, NVMe/USB/UAS, filesystems, simpledrm, devmem), `10-tegra194`, `20-systemd-arch`, `30-gpu-oot`+`31-oot-owns-host1x` (gpu) or `32-mainline-display` (boot), `40-hardening`, `hardening-kmalloc-<series>` |
| `container-build.sh` | in-container steps: `prep config kernel package oot ootpackage` and the fast `objects` (compile only `OBJS="path.o ..."`; no vmlinux, no modules). `ootpackage` writes the compute set; with `OOT_DISPLAY=1` also `...-oot-modules-display-<krel>.tar.zst` (compute set + `tegra-drm` + `tegra_wmark`, own merged `modules.*`, `oot-depmod-display.txt` must be empty; `MANIFEST.md` 5d) |
| `check-config.sh` | every `CONFIG_X=v` / `# CONFIG_X is not set` line of every fragment must have landed after `olddefconfig` (renamed/removed symbols FAIL), plus invariants |
| `fragment-report.sh` | the listing behind `check-config.sh`: one TSV line per requested symbol (`wanted`, `resolved`, `ok`/`promoted`/`FAIL`); `container-build.sh config` writes it to `out/<tag>/fragment-symbols.tsv` |
| `check-modules.sh` | OOT module audit: license, vermagic, depends, signature, undefined symbols vs `Module.symvers` + the other OOT modules |
| `apply-patches.sh` | zero-fuzz series applier |
| `patches/linux/<series>/series.{boot,gpu}` | kernel patches (Cybrix/Armbian DT+EQOS, jetson-nixos) and our rebases; `series.<profile>-<VARIANT>` (e.g. `series.boot-e2`) = extra patches applied after the base series by `VARIANT=...` builds, the base series and the `-xavier1` artifacts stay untouched |
| `patches/oot/` | OOT patches, `series`, per-series drift fixes |

## Config design (what lands and why)

* **Boot:** `EFI_STUB`, `ARM64_4K_PAGES`, NVMe + `PCIE_TEGRA194_HOST` + `PHY_TEGRA194_P2U` built in (root=PARTUUID without initrd drivers),
  `SERIAL_TEGRA_TCU(_CONSOLE)` + `TEGRA_HSP_MBOX` + `TEGRA_IVC` (ttyTCU0), `PWM_TEGRA` + `SENSORS_PWM_FAN` (fan), MC/EMC/ICC, EQOS
  `DWMAC_DWC_QOS_ETH` + `MARVELL_PHY` built in (rgmii-id delays are applied by the PHY driver). These are exactly the symbols
  Arch Linux ARM's `linux-aarch64` leaves off (research 09 §1).
* **USB root without initramfs:** `USB_XHCI_TEGRA=y` with `xusb.bin` (linux-firmware commit in `versions.env`, sha256 pinned, licence
  `LICENCE.nvidia`, redistributable) embedded via `CONFIG_EXTRA_FIRMWARE`. `USB_BUILTIN_FW=0` gives the module + initramfs variant.
  Always boot with `rootwait`.
* **`/dev/mem`:** `DEVMEM=y`, `STRICT_DEVMEM=y`, `IO_STRICT_DEVMEM` unset. Reason: `nvbootctrl` (nvidia-l4t-tools) maps scratch registers via `/dev/mem`
  (research 03 §5, from `strings` and the stock 5.10 config; not traced) and `IO_STRICT_DEVMEM` also refuses ranges a mainline driver
  (tegra-pmc) has claimed. [INFERENCE: not verified on mainline; E1 must run `nvbootctrl verify`.]
* **Module signing:** `MODULE_SIG=y SHA512`, key = persistent `keys/modsign/xavier-module-signing.pem` on the build host (public cert is
  baked in; key never in git). `MODULE_SIG_FORCE=y` by default (all in-tree **and** OOT modules are signed by the same build; `modules_install`
  signs OOT modules via the kernel's `sign-file`). `MODULE_SIG_FORCE=0 ./build.sh ...` builds without force; at run time
  `module.sig_enforce=1` is the equivalent. Modules built later (DKMS on the board) will NOT load under FORCE: rebuild on the build host.
* **Hardening** (`40-hardening.config`, from report 12): init_on_alloc, stack zeroing, kfence, hardened usercopy/freelist/slab buckets, kmalloc partitioning, lockdown LSM
  (compiled in, mode none), `BPF_JIT_ALWAYS_ON`, `BPF_UNPRIV_DEFAULT_OFF`, `/proc/kcore` and kexec off; `CRYPTO_USER_API_{AEAD,SKCIPHER,HASH}=m`
  (iwd/cryptsetup autoload them; AEAD was `=y` in the 5.10 fragment) and `NF_TABLES_BRIDGE`/bridge nft expressions off (CVE refs in the fragment).
  `CGROUP_BPF` and `PSI` stay on (systemd-oomd, `DeviceAllow=`, `IPAddress*`).
* **systemd 262:** baseline list from systemd's README is in `20-systemd-arch.config`; `DEBUG_INFO_BTF` is on (BPF LSM/CO-RE) which needs `pahole` ≥ 1.22 (image has 1.25) and `DEBUG_INFO_REDUCED` off.

## Booting it (NOT done by this task; for the board experiments)

L4TLauncher reads `/boot/extlinux/extlinux.conf` from the filesystem it boots (the NVMe `APP`), and loads `LINUX`/`FDT`/`INITRD` from **that same
filesystem**, so the Image and DTB must be copied to `APP:/boot/` (ADR 0006/0007; `nvidia-l4t-*` packages are `apt-mark hold`). Sketch:

```
LABEL arch-mainline
  MENU LABEL Arch mainline 6.18.63-xavier1
  LINUX /boot/Image-6.18.63-xavier1
  FDT /boot/tegra194-p2972-0000.dtb          # the 64 KiB-padded one
  APPEND root=PARTUUID=<usb> rw rootwait console=ttyTCU0,115200n8 console=tty0 efi=noruntime earlycon
```

Pitfalls recorded by third-party ports (research 09 §2): `efi=noruntime` (T194 UEFI runtime services fault after ExitBootServices) means `efivarfs` writes
(`RootfsStatusSlotA`, `nvbootctrl verify`) may not work: **cold power-cycle between tests and keep Ubuntu DEFAULT** (ADR 0003). A replacement DTB with zero
free capacity is rejected by the EFI stub (hence the padding). The NIC MAC is patched by UEFI only into its own tree [INFERENCE]: set it with a
`.link` file/`local-mac-address` if the `FDT` path loses it.

## Reproducibility / pitfalls

* **Build-time levers:** `TEGRA_ONLY=1` (default) switches off the other arm64 SoC platforms (~35% fewer objects); `TRIM_DGPU=1` (default for `gpu`) drops amdgpu/radeon/nouveau; `CONFIG_ONLY=1`, `./build.sh dtb|prepare` for fast checks. Expect 2-3 h per profile on the build host at 4 cpus.
* **Run long builds from a frozen copy** (`cp -a tool tool-run`); never re-sync the tool dir while a chain runs. Run `fetch.sh` before the first build.
* **The OOT step needs a finished kernel build** (`Module.symvers`): on a `modules_prepare`-only tree NVIDIA's conftest reports exported symbols as missing and nvdisplay fails on `del_timer_sync`/`hrtimer_init`/`sys_close` (false negatives).

* Pin everything in `versions.env`; the OOT git checkout uses the superproject gitlinks only. `KBUILD_BUILD_TIMESTAMP` derives from the tarball mtime.
* `gcc 13` is the cross compiler; do not use the Bootlin gcc 9.3 from `../kernel/` (5.10 only).
* NVIDIA's OOT conftest only detects the kernel API if `KERNEL_SRC`/`KBUILD_OUTPUT` point at the *source* and *build* dirs (otherwise it silently picks
  pre-5.18 code paths and fails on `<linux/dma-buf-map.h>`): `container-build.sh` sets both. OOT builds with `-Werror`: `FRAME_WARN=2048` (fragment 30).
* Docker bind mounts are relabelled `:z` (SELinux enforcing on Fedora). Container runs as the invoking uid; `docker run alpine rm -rf` is needed only for root-owned leftovers.
* Disk: see MANIFEST. Clean trees with `./build.sh clean`; `src/` (~1.2 GB with the OOT clone) is kept.
