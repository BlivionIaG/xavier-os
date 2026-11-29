# QuixiAI/nvdriver — Dual-Bus ARM64 Port for Jetson AGX Xavier (PCIe + Internal `GV11B`)

Reproducible ARM64 (AArch64) dual-bus adaptation of [`QuixiAI/nvdriver`](https://github.com/QuixiAI/nvdriver)
(pinned upstream commit `4e77c1b9a13a581e73143428e0cca0369beca0b1`) targeting Linux `7.3.6` on the
NVIDIA Jetson AGX Xavier:

1. **Discrete PCIe NVIDIA GPUs** in the DevKit PCIe Gen4 x8 (x16 mechanical) expansion slot
   (`patches/0001-arm64-pcie-xavier-support.patch`).
2. **Internal Tegra194 `GV11B` iGPU** (`0x15b`, `sm_72`, `nvidia,gv11b` at `0x17000000`, unified
   `SYSMEM`, `patches/0002-tegra194-gv11b-igpu-platform.patch`).
3. **Live userspace-bridged compute runner** in [`gv11b_bridge/`](gv11b_bridge/Cargo.toml)
   (`nvdriver-gv11b-runner`), driving `nv_rs_core` command/class/MMU/netlist logic over Linux
   `/dev/nvgpu/igpu0/*` and `/dev/nvmap` without unloading or replacing `nvgpu.ko`.

## Verified Status & Boundaries

- **Full Linux `7.3.6-xavier1-gpu` Kbuild `.ko` link (`kbuild_736_check.sh`):** **PASS** —
  `kernel-open/nvidia_rs.ko` builds natively on `aarch64` against Linux `7.3.6-xavier1-gpu`
  Kbuild (`0` compile/modpost errors; all `182` imported kernel symbols present in
  `/proc/kallsyms` `__ksymtab_*`), and passes full `python3 tools/check_kernel_module.py`
  (`passed: true`, `arch: "aarch64"`, `object_only: false`, zero GOT relocations, zero
  FP/NEON instructions, zero unwind sections, `largest_conservative_function_stack_bytes: 1040`,
  `vermagic: 7.3.6-xavier1-gpu SMP preempt mod_unload aarch64`, `license: GPL`,
  `tegra_gv11b` & `pci_target` params present).
- **Module loading / replacing `nvgpu.ko` in kernel space:** **NOT-RUN** here — loading an
  unsigned `nvidia_rs.ko` into a running `CONFIG_MODULE_SIG_FORCE=y` (`sig_enforce=Y`) kernel
  or unbinding `nvgpu.ko` is intentionally not performed here because the kernel module-signing
  key (`/keys/xavier-module-signing.pem`) is kept offline. The opt-in platform shim
  (`tegra_gv11b=1`, no `MODULE_DEVICE_TABLE(of, ...)`) and PCIe driver (`pci_target=""`) never
  autoload or compete with `nvgpu.ko` by default.
- **Live discrete PCIe GPU bring-up:** **NOT-TESTED** (no physical discrete PCIe GPU attached in
  the DevKit x16 slot).

## What Each Patch Adapts

### 1. `patches/0001-arm64-pcie-xavier-support.patch` (ARM64 PCIe & Linux 7.3 Kbuild Base)

Preserves `x86_64` behavior intact while adding clean ARM64 and Linux `7.3.6` kernel-module build
and ABI support:

- **`utils.mk`, `Makefile`, `src/nvidia/Makefile`, `rust-toolchain.toml`:**
  Selects `aarch64-unknown-none` (or `aarch64-unknown-none-softfloat`) for `ARCH=arm64`, applies
  `-C code-model=small -C target-feature=-fp-armv8,-neon,+strict-align`, supports `KERNEL_SRC`,
  `LD`, `OBJCOPY`, and strips unreferenced archive symbols from `nv-rust.o_binary`.
- **`src/nvidia/src/hypervisor.rs` & `src/nvidia/kernel/lib.rs`:**
  Non-x86 fallback returning `HypervisorType::Unknown`; AArch64 `udf #0` panic trap.
- **`kernel-open/nvidia/pci_adapter.c` & `ioctl_policy.h`:**
  `dsb st` / `wmb()` barrier support and LP64 C11 `_Static_assert` checks (`sizeof == 16`).
- **Linux `7.3.6` & ARM64 Kbuild C shim updates:**
  - `diagnostic.c`, `gpu_owner.c`, `uvm_node.c`, `rmapi_node.c`: guards removed `no_llseek`
    under `< 6.12.0` and uses `nonseekable_open()`; uses `vm_flags_set()` / `vm_flags_clear()`
    under `>= 6.3.0`.
  - `irq_adapter.c`: maps removed `PCI_IRQ_LEGACY` to `PCI_IRQ_INTX`.
  - `nano_timer_adapter.c`: uses `timer_container_of()` (`>= 6.16.0`) and `hrtimer_setup()`
    (`>= 6.15.0`).
  - `rom_fw_adapter.c`: uses `MAX_PAGE_ORDER + 1` when `MAX_ORDER` is absent; isolates x86
    `set_memory_uc`/`set_memory_wb`/`lookup_address` PTE verification under `CONFIG_X86`, with
    ARM64 PFN verification for WB pages and clean `-EOPNOTSUPP` rejection for UC direct-map
    requests.
- **`tools/check_kernel_module.py`:**
  AArch64 ELF disassembly/relocation/stack/redzone/SIMD checks and `--object-only` mode.

### 2. `patches/0002-tegra194-gv11b-igpu-platform.patch` (Tegra194 `GV11B` iGPU Platform)

Preserves `x86_64` and discrete ARM64 PCIe defaults while adding Tegra194 `GV11B` (`0x15b`) support:

- **`src/nvidia/src/gpu/chip_arch.rs`:**
  Maps `0x15 => Some(ArchFamily::Volta)` in `ArchFamily::from_boot42_arch` so `GV11B`
  (`boot0`/`boot42 = 0x15b0_00a2`, `arch=0x15, impl=0xb`) resolves to `ArchFamily::Volta`,
  `MmuFormat::Ver2`, `compute=0xc3c0`, `3d=0xc397`, `channel=0xc36f`, `copy=0xc3b5`,
  `usermode=Some(0xc361)`, `gsp_supported=false`, `gsp_default=false`. Fixes
  `TEGRA_SOC_PROFILES[0]` (`TegraSocId::T194`) to `boot42_arch: 0x15`, `boot42_impl: 0xb`,
  `gsp_supported: false`, `gsp_default: false`, with unit tests.
- **`src/nvidia/src/mmu.rs` (+ `arena_tables.rs`, `table_store.rs`, `tests.rs`):**
  Adds `Architecture::VoltaIntegrated` (`va_bits: 49`, `page_sizes: &[K4, K64, M2]`, `format: 2`,
  40-bit physical/SMMU `address_bits`), allowing both `Aperture::SystemCoherent` and
  `Aperture::SystemNonCoherent` in `encode_pte` with the contiguous sysmem PTE encoding.
- **`src/nvidia/src/gpu/gv11b_fw.rs` (exported from `src/nvidia/src/gpu.rs`):**
  Pure `#![no_std]` safe Rust firmware header validators (`parse_netlist`, `parse_acr_header`,
  `parse_falcon_desc`, `parse_pmu_desc`) and `GV11B_POLICY` (`Gv11bBringupPolicy` with
  `has_sec2/vbios/vram/nvlink/rebar/uses_xve_eoi = false`, `compute_cap = (7, 2)`).
- **`kernel-open/nvidia/rmapi_node.{c,h}`:**
  Adds bus-agnostic `nv_rs_rmapi_gpu_desc`, `nv_rs_rmapi_node_gpu_add_desc`,
  `nv_rs_rmapi_node_gpu_reader_by_bdf`, and `nv_rs_rmapi_node_gpu_remove_by_bdf` (with the
  existing `struct pci_dev *` helpers delegating to them) so both PCIe and SoC platform GPUs
  expose `/dev/nvidia-rs-rmapi-gpu<minor>` and BAR0 `read32` hooks cleanly.
- **`kernel-open/nvidia/platform_driver.{c,h}`, `kernel-open/Kbuild`, `kernel-open/nvidia/pci_driver.c`:**
  Opt-in Linux `platform_driver` (`tegra_gv11b=0` default, binds `"nvidia,gv11b"` only when
  `tegra_gv11b=1`, no `MODULE_DEVICE_TABLE(of, ...)`), wired into module init/exit via
  `pci_driver.c` alongside the PCIe driver. Supports `#ifdef NV_RS_PLATFORM_HOST_FIXTURE` for
  headerless host fixture compilation/testing and Linux `platform_get_resource`,
  `devm_ioremap_resource`, optional BPMP clocks/reset, `pm_runtime`, `platform_get_irq`,
  40/36/32-bit `dma_set_mask_and_coherent`, `PMC_BOOT_0`/`PMC_BOOT_42` (`0x15b`) identity check,
  kref-counted `rmapi_node` BAR0 `read32` reader registration (`NV_RS_PLAT_DOMAIN = 0xffff`),
  and bounds/mutex-guarded MMIO `read32`/`write32` helpers.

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

This clones upstream at `4e77c1b9a13a581e73143428e0cca0369beca0b1`, applies both `0001` and
`0002`, runs `cargo test --workspace`, `tools/test_pci_bridge.sh`, and the `platform_driver.c`
host fixture (including `rmapi_node` descriptor & `read32` checks), builds `nv-rust.o_binary`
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
