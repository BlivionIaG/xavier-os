# QuixiAI/nvdriver — Dual-Bus ARM64 Port for Jetson AGX Xavier (PCIe + Internal `GV11B`)

Reproducible ARM64 (AArch64) dual-bus adaptation of [`QuixiAI/nvdriver`](https://github.com/QuixiAI/nvdriver)
(pinned upstream commit `f983e916f70311a1de6dcc215885957e5dcf1b07` on `BlivionIaG/nvdriver` `master`, synced with [`QuixiAI/nvdriver`](https://github.com/QuixiAI/nvdriver)) targeting Linux `7.3.6` on the
NVIDIA Jetson AGX Xavier:

1. **Discrete PCIe NVIDIA GPUs** (upstreamed in [`QuixiAI/nvdriver#224`](https://github.com/QuixiAI/nvdriver/pull/224), [`#355`](https://github.com/QuixiAI/nvdriver/pull/355), and [`#356`](https://github.com/QuixiAI/nvdriver/pull/356)) for the DevKit PCIe Gen4 x8 (x16 mechanical) expansion slot.
2. **Internal Tegra194 `GV11B` iGPU** (`0x15b`, `sm_72`, `nvidia,gv11b` at `0x17000000`, unified
   `SYSMEM`, `patches/0001-tegra194-gv11b-igpu-platform.patch`, submitted as [`QuixiAI/nvdriver#385`](https://github.com/QuixiAI/nvdriver/pull/385)).
3. **Live userspace-bridged compute runner** in [`gv11b_bridge/`](gv11b_bridge/Cargo.toml)
   (`nvdriver-gv11b-runner`), driving `nv_rs_core` command/class/MMU/netlist logic over Linux
   `/dev/nvgpu/igpu0/*` and `/dev/nvmap` without unloading or replacing `nvgpu.ko`.

## Verified Status & Boundaries

- **Full Linux `7.3.6-xavier1-gpu` Kbuild `.ko` link (`kbuild_736_check.sh`):** **PASS** —
  `kernel-open/nvidia_rs.ko` builds natively on `aarch64` against Linux `7.3.6-xavier1-gpu`
  Kbuild (`0` compile/modpost errors; all `257` imported kernel symbols present in
  `/proc/kallsyms` `__ksymtab_*`), and passes full `python3 tools/check_kernel_module.py`
  (`passed: true`, `arch: "aarch64"`, `object_only: false`, zero GOT relocations, zero
  FP/NEON instructions, zero unwind sections, `largest_conservative_function_stack_bytes: 960`,
  `vermagic: 7.3.6-xavier1-gpu SMP preempt mod_unload aarch64`, `license: Dual MIT/GPL`,
  `tegra_gv11b` & `pci_target` params present, empty `alias`).
- **Module loading / replacing `nvgpu.ko` in kernel space:** **NOT-RUN** here — loading an
  unsigned `nvidia_rs.ko` into a running `CONFIG_MODULE_SIG_FORCE=y` (`sig_enforce=Y`) kernel
  or unbinding `nvgpu.ko` is intentionally not performed here because the kernel module-signing
  key (`/keys/xavier-module-signing.pem`) is kept offline. The opt-in platform shim
  (`tegra_gv11b=1`, no `MODULE_DEVICE_TABLE(of, ...)`) and PCIe driver (`pci_target=""`) never
  autoload or compete with `nvgpu.ko` by default.
- **Live discrete PCIe GPU bring-up:** **NOT-TESTED** (no physical discrete PCIe GPU attached in
  the DevKit x16 slot).

## Upstreamed Base + Remaining Patch

Upstream `QuixiAI/nvdriver` (`f983e916`) already includes ARM64 & Linux `7.3.6` Kbuild (`#356`),
`GV11B` `chip_arch` / `VoltaIntegrated` MMU / `#![no_std]` `gv11b_fw` (`#355`), and module
hygiene/init fixes (`#224`).

### `patches/0001-tegra194-gv11b-igpu-platform.patch` (PR `#385`)

Preserves `x86_64` and discrete ARM64 PCIe defaults while adding opt-in Tegra194 `GV11B` (`0x15b`) platform registration:

- **`kernel-open/nvidia/rmapi_node.{c,h}`:**
  Adds bus-agnostic `nv_rs_rmapi_gpu_desc`, `nv_rs_rmapi_node_gpu_add_desc`,
  `nv_rs_rmapi_node_gpu_reader_by_bdf`, and `nv_rs_rmapi_node_gpu_remove_by_bdf` (with the
  existing `struct pci_dev *` helpers delegating to them) so both PCIe and SoC platform GPUs
  expose `/dev/nvidia-rs-rmapi-gpu<minor>` and BAR0 `read32` hooks cleanly under `CONFIG_PCI` or platform-only configs.
- **`kernel-open/nvidia/platform_driver.{c,h}`, `kernel-open/Kbuild`, `kernel-open/nvidia/pci_driver.c`:**
  Opt-in Linux `platform_driver` (`SPDX-License-Identifier: MIT`, `tegra_gv11b=0` default, binds `"nvidia,gv11b"` only when
  `tegra_gv11b=1`, no `MODULE_DEVICE_TABLE(of, ...)`), wired into module init/exit via
  `pci_driver.c` alongside the PCIe driver. Supports `#ifdef NV_RS_PLATFORM_HOST_FIXTURE` for
  headerless host fixture compilation/testing and Linux `platform_get_resource`,
  `devm_ioremap_resource`, optional BPMP clocks/reset, `pm_runtime`, `platform_get_irq`,
  40/36/32-bit `dma_set_mask_and_coherent`, `PMC_BOOT_0`/`PMC_BOOT_42` (`0x15b`) identity check,
  kref-counted `rmapi_node` BAR0 `read32` reader registration (`NV_RS_PLAT_DOMAIN = 0xffff`),
  and bounds/mutex-guarded MMIO `read32`/`write32` helpers.
- **`tests/platform-mock/platform_fixture.c`, `tools/test_pci_bridge.sh`, `docs/KERNEL_COMPAT.md`:**
  C11 host fixture exercising opt-in gating, `tegra_gv11b=1` probe/remove, BAR0 `read32`/`write32` bounds, and non-GV11B rollback, plus Linux `6.11` `platform_driver.remove` guard note.

## Live Compute Runner (`gv11b_bridge/`)

`gv11b_bridge/` provides `nvdriver-gv11b-runner` (`gv11b_bridge/Cargo.toml`), a standalone Rust
userspace bridge over `/dev/nvgpu/igpu0/*` and `/dev/nvmap` that uses `nv_rs_core` primitives
(`chip_arch`, `channels`, `compute::gv100`, `gr_netlist`, `gr_golden`) for live `GV11B` compute
execution without replacing `nvgpu.ko`.

## Reproducible Build & Verification

### 1. Automated host check (without kernel headers)

```bash
bash xavier_os/ports/nvdriver/build_check.sh
```

This clones upstream at `f983e916f70311a1de6dcc215885957e5dcf1b07`, applies `0001-tegra194-gv11b-igpu-platform.patch`,
runs `cargo test --workspace`, `tools/test_pci_bridge.sh` (including `tests/platform-mock/platform_fixture.c`), builds `nv-rust.o_binary`
for `aarch64-unknown-none`, runs `tools/check_kernel_module.py --object-only`, and
compile-checks `ioctl_policy.h` and `platform_driver.c` (`-DNV_RS_PLATFORM_HOST_FIXTURE`) with
AArch64 GCC when available.

### 2. Full Linux `7.3.6` `.ko` Kbuild + `check_kernel_module.py` + `modinfo` audit

On an ARM64 Linux `7.3.6` host (either with `KERNEL_SRC=/path/to/linux-7.3.6` or letting the
script prepare Linux `7.3.6` from `/proc/config.gz`):

```bash
bash xavier_os/ports/nvdriver/kbuild_736_check.sh
```

Or with an existing prepared kernel tree:

```bash
KERNEL_SRC=/path/to/linux-7.3.6 bash xavier_os/ports/nvdriver/kbuild_736_check.sh
```

Opt-in device binding (never autoloads; requires signed module when `sig_enforce=Y`):

```bash
# Discrete PCIe GPU in the DevKit x16 slot:
sudo insmod kernel-open/nvidia_rs.ko pci_target=0005:01:00.0

# Or internal Tegra194 GV11B platform device (only when nvgpu is unbound):
sudo insmod kernel-open/nvidia_rs.ko tegra_gv11b=1
```
