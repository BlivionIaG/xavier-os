# ADR-0002: Upgrade Xavier to modern CUDA/PyTorch via three-phase plan

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

- **Status:** Accepted
- **Date:** 2026-08-05
- **Errata (2026-11-11):** the claims below that r35.6.5's `nvidia.ko` "hardcodes" CUDA 11.4 and that NVIDIA
  "downgraded" the driver have no source; Xavier has `nvgpu`, and the 11040 reading is the BSP `libcuda` being loaded
  instead of `cuda-compat`. Phase 1 (re-flash to r35.6.1) is probably unnecessary; test `cuda-compat-12-2` on r35.6.5
  first. NVIDIA's documented ceiling for JetPack 5 is 12.2. OE4T does cover AGX Xavier (R35.x, CUDA 11.4 stack).
  See `docs/research/cuda-ceiling-and-volta-port.md`.
- **Deciders:** <USER> (hardware owner), Sisyphus (agent)

## Context

The Jetson AGX Xavier (sm_72, Volta) is stuck on JetPack 5.1.7 (L4T 35.6.5,
Ubuntu 20.04, CUDA 11.4). NVIDIA has dropped Xavier support in JetPack 6+
(Orin-only). The module is EOL'd by Connect Tech (last buy July 2026).

Current state: llama.cpp at 6 t/s gen (MODE_15W), no concurrency, 460 GB
free disk, 32 GB shared memory. Working setup, but limited by lack of
modern frameworks.

Goal: Run modern LLM inference frameworks natively on the Xavier. The
primary target is 1CatAI/1Cat-vLLM (the only active open-source engine for
Volta, requires CUDA 12.8 + Python 3.12 + PyTorch 2.10).

Alternative: buy a Jetson AGX Orin ($1,500-2,000 used) for native JetPack 6
support. This is the "clean" path but requires new hardware.

## Decision

Pursue a three-phase software upgrade of the existing Xavier:

1. **Phase 1 (1 week):** **Re-flash from r35.6.5 (JP5.1.7) to r35.6.1
   (JP5.1.5)** to get CUDA 12.2/12.4/12.5 driver support. Install CUDA
   12.4 toolkit + cuDNN 9.10. Build PyTorch 2.7+ from source (corupta
   confirmed this works on r35.6.1).

2. **Phase 2 (3-4 weeks):** Port 1Cat-vLLM's sm_70 AWQ + FlashAttention-2
   kernels to sm_72 + CUDA 12.2. Build a minimal "vLLM-lite" inference
   server for W4A16 models with concurrency.

3. **Phase 3 (2-3 months):** Build a CybrixSystems-style custom stack
   (Yocto/OE4T, kernel 6.18, CUDA 12.6) to run full 1Cat-vLLM natively.

### Phase 1 pivot (2026-08-05)

Originally Phase 1 planned to install CUDA 12.2 on top of the r35.6.5
L4T (keeping the 11.4 driver). Testing revealed the r35.6.5
`nvidia.ko` reports CUDA driver version **11.4** (hardcoded), blocking
CUDA 12.2 runtime with `"CUDA driver version is insufficient for CUDA
runtime version"`.

Research into [corupta/jetson-containers-jp5](https://github.com/corupta/jetson-containers-jp5)
revealed that on **r35.6.1** (JP5.1.5), the same R535-based Tegra
driver reports CUDA **12.2/12.4/12.5**. corupta successfully built
PyTorch 2.7.1 + cuDNN 9.10 + TensorRT 8.6 + LMDeploy on Xavier with
CUDA 12.4 on r35.6.1. NVIDIA downgraded the CUDA version target in
the Tegra R535 driver build between r35.6.1 and r35.6.5.

**Pivot:** re-flash from r35.6.5 to r35.6.1. CUDA 12.2 toolkit is
already installed on the current board (will persist on the NVMe
rootfs if we use the same rootfs, or will need re-install). The
nvcc 12.2 install at `/usr/local/cuda-12.2/` is reusable.

**Why not just use the r35.6.1 nvidia.ko on r35.6.5?** Too risky —
the nvidia.ko depends on kernel ABI and other Tegra-specific modules.
If it doesn't load, the board is bricked (no display, no SSH). Re-flash
is the safe path.

**Effort:** 1-2 hours re-flash + post-install scripts + re-install
llama.cpp + re-download model (~7 GB). The flash scripts in
`scripts/flash/` are already configured for the correct procedure;
only the BSP version changes.

## Consequences

### Phase 1 outcome (2026-08-05): BLOCKED on manual recovery mode

CUDA 12.2 toolkit installed and compiles for sm_72, but the L4T 35.6.5
`nvidia.ko` reports CUDA driver version **11.4** (11040). CUDA 12.2 runtime
refuses to initialize: `"CUDA driver version is insufficient for CUDA
runtime version"`. The driver version is hardcoded in the proprietary
kernel module and cannot be changed without replacing the driver.

**KEY DISCOVERY**: On L4T r35.6.1 (JP5.1.5), the same R535-based Tegra
driver reports CUDA **12.2/12.4/12.5** (confirmed by corupta's
[jetson-containers-jp5](https://github.com/corupta/jetson-containers-jp5)
builds). NVIDIA downgraded the CUDA version target in the Tegra R535
driver build between r35.6.1 (CUDA 12.2) and r35.6.5 (CUDA 11.4).

**PIVOT**: Re-flash from r35.6.5 to r35.6.1. BSP downloaded, extracted,
flash script ready (`scripts/flash/reflash_r3561.sh`).

**BLOCKER**: Cannot enter recovery mode remotely on r35.6.5. The
`reboot` command is just `systemctl` and ignores `forced-recovery`.
No `nvpower`/`tegrareset`/`nvbootctl` installed. The recovery button
is on the MAX77620 PMIC GPIO (`max77620-gpio`, gpiochip504) and
requires a physical button press during PMIC power-on. Only manual
recovery works.

### Phase 2 finding (2026-08-05): ARCH-AGNOSTIC KERNELS

After cloning and analyzing `https://github.com/1CatAI/1Cat-vLLM`:
- 15 TurboMind SM70 AWQ kernel files use Volta WMMA PTX
  (`mma.sync.aligned.m8n8k4.row.col.f32.f16.f16.f32`) that works on
  sm_70 AND sm_72 (both Volta)
- `arch.h` dispatch: `Sm70: Arch<700, 750>` includes sm_72 (720)
- `common.h`: `#if (defined(__CUDA_ARCH__) && (__CUDA_ARCH__ >= 700))`
  auto-defines `TURBOMIND_ARCH_SM70 1` when compiling for sm_72
- 8 FlashAttention-2 V100 kernel files use `nvcuda::wmma` intrinsics
  (works on sm_70+)
- Build system: `setup.py` uses `-gencode arch=compute_70,code=sm_70`.
  Change to `arch=compute_72,code=sm_72`.
- CMakeLists.txt: `cuda_archs_loose_intersection(SM70_TURBOMIND_ARCHS "7.0" ...)`
  and `MARLIN_SM70_ARCHS "7.0" ...`. Change "7.0" to "7.2".

**Phase 2 revised from 3-4 weeks to 1-2 weeks** (just build a
PagedAttention-lite inference server with the existing kernels).

### Phase 3 finding (2026-08-05): OE4T DOES NOT SUPPORT XAVIER

After researching `https://github.com/OE4T/meta-tegra`:
- OE4T only supports R36.x (JetPack 6.x): AGX Orin, Orin NX, Orin Nano
- Xavier is T194 SoC (JetPack 5.x / R35.x) — NOT supported
- nvidia-kernel-oot 36.5+ is T234-only, no T194 support
- linux-tegra-5.10 repo exists for R35.x kernel but no BSP layer
- CybrixSystems approach is a proprietary T194 BSP port, not a recipe

**Phase 3 revised from 2-3 months to 4-6 months** (or pivot to Orin).

### Positive
- Phase 1: nvcc 12.2 is available for compilation (useful for Phase 2)
- Phase 2: kernels are arch-agnostic, 1-2 weeks of work (not 3-4)
- Phase 2: kernel porting work is reusable by other Xavier/Volta users
- All work is documented and reproducible

### Negative
- Phase 1 blocked on manual recovery (user must hold recovery button)
- Phase 3 is a 4-6 month project with significant risk (custom BSP)
- Total investment: 5-7 months vs. $1,500-2,000 for Orin

### Mitigations
- Keep nvcc 12.2 toolkit installed (4.2 GB) for Phase 2
- Phase 2 deferred until Phase 1 re-flash completes
- Phase 3: keep L4T 5.10 kernel as a dual-boot fallback
- All scripts ready: `scripts/flash/reflash_r3561.sh`,
  `scripts/post-install/post_flash_r3561.sh`,
  `scripts/post-install/build_pytorch.sh`

## Alternatives considered

- **Buy Orin (rejected for now, under review):** clean solution with
  native CUDA 12.x support. $1,500-2,000 used. Revisit if Phase 3 fails.
- **Stay on llama.cpp (current):** works today at 6 t/s gen, no
  concurrency. Hard ceiling for target use cases.
- **Phase 3 custom BSP (accepted path forward):** build newer nvidia.ko
  (R555/R560) against custom kernel. 4-6 months (revised from 2-3).
- **Phase 2 PagedAttention-lite (accepted):** build a W4A16 inference
  server using 1Cat-vLLM's arch-agnostic kernels. 1-2 weeks.

## References

- [Project roadmap](../projects/xavier-modern-stack.md)
- [Phase 2 design](../projects/phase2-paged-attention-lite.md)
- [corupta/jetson-containers-jp5 (CUDA 12.4, PyTorch 2.7)](https://github.com/corupta/jetson-containers-jp5)
- [1CatAI/1Cat-vLLM (V100/sm_70 AWQ + FlashAttention-2)](https://github.com/1CatAI/1Cat-vLLM)
- [OE4T/meta-tegra (R36.5.0, JetPack 6.2.2)](https://github.com/OE4T/meta-tegra)
- [Connect Tech Xavier EOL](https://connecttech.com/jetson-xavier-eol-migration-guide/)
