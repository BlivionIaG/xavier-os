# Mainline nouveau for GV11B (Jetson AGX Xavier): gap analysis, work packages, bring-up ladder (Milestone M3)

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Date: 2026-11-11. Owner: `xavier_os/gpu-open/nouveau-gv11b/`. Charter: `docs/projects/omarchy-xavier.md` (M3), `docs/research/omarchy-port/11-open-gpu-stack.md`.
Convention: **[VERIFIED]** = read in source / parsed from a blob / fetched this session (path or URL given). **[INFERENCE]** = reasoned, not observed.
Estimates are person-days (pd) for one engineer who knows nvkm, with coding agents; they exclude board wall-clock waiting unless stated.
**No board access was used for this document.** Everything a register or firmware blob "does" below comes from source (nvgpu, nouveau) or from parsing the blobs offline.

Detailed per-subsystem evidence (file:line citations, register tables, blob field decodes) lives in `analysis/` and is not repeated in full here:

| note | scope |
|---|---|
| [`analysis/01-acr-secboot-falcon.md`](analysis/01-acr-secboot-falcon.md) | HS ACR, PMU falcon, LS FECS/GPCCS loading, firmware blob decode, WPR |
| [`analysis/02-gr-netlist-topology.md`](analysis/02-gr-netlist-topology.md) | GR topology, netlist `NETD_img.bin` decode, FECS/GPCCS, context image, init deltas, classes |
| [`analysis/03-mmu-fb-fifo-ce-core.md`](analysis/03-mmu-fb-fifo-ce-core.md) | MMU/VMM, FB, fault, BAR/instmem, FIFO/CE/usermode, MC/LTC/privring/TOP, apertures, coherency |
| [`analysis/04-uapi-nvk-platform-power.md`](analysis/04-uapi-nvk-platform-power.md) | what NVK needs from the nouveau UAPI, Tegra platform glue, clocks/power, cache maintenance, display |
| [`reference/`](reference/README.md) | Thierry Reding's 2019-2020 GV11B/GP10B mails and his unposted WIP tree (patches kept verbatim) |
| [`patches/`](patches/) + [`STATUS.md`](STATUS.md) | the W1 series, how it was built, results |

## 0. Verdict in ten lines

1. Nothing in mainline binds GV11B: no `0x15b` chipset (6.18.63 `base.c` has `0x13b`, `0x140`), no `nvidia,gv11b` in `nouveau_platform.c`, although `tegra194.dtsi` has had `gpu@17000000` (`nvidia,gv11b`) since 5.9 and the binding already lists it. **W1 (done here, 3 patches, compiles on 6.18.63 and 7.3.4)** fixes exactly that, gated so it cannot misbehave by default.
2. Volta *formats* are reusable as they are: page tables (`gv100_vmm`), runlist/ramfc, usermode doorbell (`0x810000`), fault-buffer registers, CE, TOP. The work is **Tegra glue** (apertures, coherency, BAR1 absence/BAR2 VM, interrupts, clocks), **secure boot**, **GR bring-up** (netlist, context constants), then **UAPI plumbing** that already exists but has never run on this chip.
3. Secure boot is **PMU-falcon-hosted HS ACR, single run, no bootloader, no LS-PMU RTOS needed**, v1 WPR structs (gp102-generation) - not GP10B's v0 structs and not GV100's SEC2 route. FECS/GPCCS are loaded by the ACR; the host only writes `cpuctl_alias`. (`analysis/01`, nvgpu `acr_sw_gv11b.c:191,205`)
4. NVIDIA's GR data for GV11B is **one file: `NETD_img.bin`** (NETA/B/C are pre-silicon). nouveau must parse it at load time (the licence forbids shipping a converted derivative). The parser shape already exists (`ga102_gr_load`); region 6 (`sw_nonctx`) must be added, region 34 must be ignored. (`analysis/02`)
5. Topology: **1 GPC, 4 TPC, 2 PES, 8 SM, 1 FBP**, 3 PBDMA, 4 host engines (`hal_gv11b_litter.c`). Reuse `gv100_gr` (Volta ISA/classes) and `gp10b_gr` (Tegra), ~12 register deltas plus ECC scrub and three SW methods.
6. **Biggest risks**: (a) apertures/coherency (HW honours the aperture field on GV11B, DT says `dma-coherent`, nouveau hard-codes `cpu_coherent=false` and aperture 3/0); (b) a virtual **BAR2 VM** that `gm20b_bar` does not have, needed by the MMU fault buffers and CE method buffers (NULL deref otherwise); (c) opaque HS-ACR failures with no debugger.
7. Reding's unposted WIP (2018-2020, `reference/reding-wip-gv11b/`) covers the same touch points but was never run past firmware loading; the aperture series is not merged and is still required.
8. Effort: **~125 pd coding, ~180 pd with board iteration, range 130-260 pd** (section 6) vs report 11's 120-300 pd. Critical path: W2 (apertures/BAR2/coherency) -> W3 (ACR) -> W4 (GR) -> W5 (FIFO/CE/UAPI).
9. NVK needs no new UAPI for the common case (VM_INIT/VM_BIND/EXEC exist, driver 1.4.0); on this chip it needs a working usermode doorbell, a `VOLTA_DMA_COPY_A` object on every channel (`abi16CeWar`), the nonstall IRQ, and a decision on CPU cache maintenance (coherent host type vs a new `GEM_SYNC` ioctl).
10. Upstream: **blocked on firmware licensing/redistribution (linux-firmware) and on NVIDIA's blessing of the aperture/ACR details**; plan in section 8.

## 1. Facts established (sources)

| fact | evidence |
|---|---|
| nouveau chip tables 6.18.63: `nv13b_chipset` GP10B, `nv140_chipset` GV100 (PCIe, GSP/SEC2 ACR); no `0x15x`; platform match only `nvidia,gk20a|gm20b|gp10b` | `base.c:2278,2302,3337-3338`, `nouveau_platform.c` (tarball `linux-6.18.63`, versions.env pin) [VERIFIED] |
| 7.3.4 tree differs: GP10B has `.clk = gp10b_clk_new` (Kling reclocking, merged for 6.19), `NvEnableUnsupportedChipsets` no longer exists (grep of 7.3.4 `base.c`), `tegra.c` gained `tdev->pmc`/`regs` | diff of 6.18.63 vs 7.3.4 `base.c`/`tegra.c`/`nouveau_platform.c` [VERIFIED] |
| Latest upstream tag at time of writing: `v7.4-rc2`; 222 nouveau commits between `v6.18` and `v7.4-rc2`; top authors 2026: Lyude Paul 32, Dave Airlie 28 (incl. `vmm: fix another SPT/LPT race`, 2026-06), Timur Tabi 12, uvmm sparse fixes 2026-08/09; the last Ben Skeggs commit in that range is `0ee6a72bb034` 2025-11-10 | blobless clone of `github.com/torvalds/linux` on the build host, `git log v6.18..v7.4-rc2` [VERIFIED] |
| GP10B port effort anchor: Courbot's series 2017-03-29, 13 commits `fa1dbc49725b`..`598a8148e720`; Reding's GP10B fixes merged for 5.6 (`0ac7facb7071`, `6992ceb8c0f6`, `0d0d498265e7`, `d7ca5ddf585e`); Kling GP10B reclocking `d5603737e7ec` + devfreq `6ca1701cecdb` merged for 6.19 | `git log --grep=gp10b -- drivers/gpu/drm/nouveau` [VERIFIED] |
| GV11B work by Reding: 6-patch "Preparatory work" (not merged), "RFC: Make BAR1 support optional" (not merged), and an unposted WIP "Add support for GV11B" in `github.com/thierryreding/linux` branch `for-5.7/nouveau` (`544f71c4d294`, `8f67a6f7e208`, `5242418c0d5f`, `ff8caa083e04`) | `reference/` [VERIFIED]; DT: `0f134e39ae65` (5.9) `90a09178f309` binding, `818ae79a50da`, `d89886eb76f6` register sizes |
| Maintainers per 6.18.63 `MAINTAINERS`: nouveau = Lyude Paul (Red Hat) + Danilo Krummrich; Tegra arch = Thierry Reding + Jonathan Hunter; tegra-drm/host1x = Reding + Mikko Perttunen | `MAINTAINERS` [VERIFIED] |
| Chip id `0x15B` = `NVGPU_GPUID_GV11B`; boot0 `0x15b000a1` is the expected value (GP10B logs `13b000a1`) | nvgpu `gk20a.h:1075`; boot0 value [INFERENCE: board] |
| GV11B Tegra platform (nvgpu): `honors_aperture = true`, `dma_mask = 38`, IOMMU bit 36, `unified_memory`, ptimer 31.25 MHz, DT `dma-coherent` => `NVGPU_USE_COHERENT_SYSMEM` | `platform_gv11b_tegra.c:305-307`, `gmmu_gp10b_fusa.c:36-43`, `module.c:1824-1828` [VERIFIED] |
| DT node: regs `0x17000000/16M` + `0x18000000/16M`, IRQ SPI 70 "stall" + SPI 71 "nonstall", clocks `GPCCLK/GPU_PWR/FUSE` ("gpu","pwr","fuse"), reset `TEGRA194_RESET_GPU`, `dma-coherent`, BPMP power domain 27, 12 interconnects, **no `iommus`** | `tegra194.dtsi:2796-2828` [VERIFIED] |
| Firmware set (nvidia-l4t-firmware 35.6.5): see section 7 | parsed locally [VERIFIED] |
| NVK: `VM_INIT/VM_BIND/EXEC` in nouveau 1.4.0; Mesa needs >= 1.3.1; `sm_for_chipset(>=0x14b) = 72`; Tegra support is tracked in mesa#14105 (nouveau#452 coherent-map SIGBUS, #453 cache flush ioctl) | `nouveau_drm.h`, `analysis/04` [VERIFIED; issue comments not readable without login] |

## 2. Hardware summary (what the driver must model)

| item | GV11B (AGX Xavier) | source |
|---|---|---|
| chipset / family | `0x15b`, Volta (NVIF family `VOLTA`), sm_72 | nvgpu, Mesa `sm_for_chipset` |
| GR topology | 1 GPC, 4 TPC/GPC, 2 PES/GPC (2 TPC each), 2 SM/TPC = **8 SM**; FBP 1, LTC sets 0x40/ways 0x10 | `hal_gv11b_litter.c`, `hw_proj_gv11b.h:84-98` (static maxima; the **fuses decide the real mask**: TPC `0x21c38`, PES `0x21dbc`, GPC count `0x120078`) |
| memory | no VRAM; all BOs in DRAM; direct path (physical) or via SMMU with bit 36 | nvgpu |
| page tables | GP100/GV100 VER2: 5-level 49-bit, PDE0 16 B dual, PTE 8 B; PTE aperture bits [2:1]: vid 0, **coh 2 (0x4), ncoh 3 (0x6)** | `hw_gmmu_gv11b.h:115-124` |
| host | 0x200 channels, 3 PBDMA, 4 engines (GR + CE), runlist/ramfc = Volta; usermode `0x810000` class `0xC361`; **no BAR1** (`gv11b_mm_is_bar1_supported() == false`); virtual BAR2 VM 32 MB for fault/method buffers | `hw_fifo/ram/usermode_gv11b.h`, `mm_gv11b_fusa.c:90` |
| interrupts | legacy PMC tree (`0x100/0x104`, set `0x160`, clr `0x180`), `0x200` MMU-fault ("hub") bit, no `0x20c` ELPG write, **two SPIs** (stall/nonstall) | `mc_gv11b_fusa.c`, `hw_mc_gv11b.h` |
| secure boot | HS ACR on PMU falcon (`0x10a000`), WPR from `0x100cd4` idx 2/3 (programmed by secure firmware), FECS `0x409000`, GPCCS `0x41a000`; fuse `priv_sec_en` `0x21434` | `acr_sw_gv11b.c`, `fb_gm20b_fusa.c:262-290` |
| classes | `0xC36F` GPFIFO, `0xC397` VOLTA_A, `0xC3C0` VOLTA_COMPUTE_A, `0xC3B5` VOLTA_DMA_COPY_A, `0x902D` 2D, I2M_B | `class_gv11b_fusa.c` |
| no | SEC2, GSP, NVDEC/NVENC (under nvgpu), display engine in the GPU (KMS = tegra-drm/host1x), VFN interrupt tree | `hal_gv11b.c` |

## 3. Gap analysis (summary; row IDs refer to `analysis/0x`)

Legend: **R** reusable as is; **A** alias an existing implementation with a small change; **N** new code. Risk H/M/L. pd = coding estimate from the notes.

| nouveau subdev/engine | exists for GP10B (`nv13b`) | exists for GV100 (`nv140`) | GV11B needs | class | risk | pd |
|---|---|---|---|---|---|---|
| core: chip id, card type, platform match | GP10B entries | `0x140` | `case 0x150 -> GV100`, `nv15b_chipset`, `nvidia,gv11b` (**W1, done**) | N | L | 1.5 |
| tegra platform (`device/tegra.c`) | clk/reset/genpd-aware power-up, IOMMU domain | - | "nonstall" IRQ, "fuse" clk, `cpu_coherent = dev_is_dma_coherent()`, safe initial GPCCLK (not `ULONG_MAX`), check `clk_set_rate(pwr)`; icc/EMC floor optional | A | M | 3 (+2-3 icc/devfreq) |
| imem | `gk20a_instmem_new` (IOMMU/DMA-API) | `nv50_instmem` | host/NCOH target selection per coherency; `.bar2` hook | A | M | in B1 |
| timer, top, fuse, bus | `gk20a_timer`, `gk104_top`, `gm107_fuse`, `gf100_bus` | same | none (log TOP table); fuse clock | R | L | 2.5 |
| mc | `gp10b_mc_new` (writes `0x20c` ELPG) | `gp100_mc_new` (+vfn tree) | `gv11b_mc`: gp100 funcs, no `0x20c`, `0x204 mc_enable_pb`, nonstall leaf | A | M | 3 |
| privring | `gp10b_privring` (`0x1200a8`, `0x122204`) | `gm200_privring` | nvgpu writes only `0x12004c=4`; drop extra writes unless board needs | A | L | 1 |
| ltc | `gp10b_ltc` (`.init` writes `0x160000` SID + 3 regs) | `gp102_ltc` | `gv11b_ltc`: no GP10B init writes; after-ACR ordering (PLM) | A | M | 3 |
| fb | `gp10b_fb` (gm200 init, no aperture bits) | `gv100_fb` (dGPU, VRAM/ram) | `gv11b_fb`: no VRAM, debug buffers with aperture bits, atomic mode, flush page | N | M | 2 |
| mmu/vmm | `gp10b_mmu` (`gk20a_vmm_aper`: sysmem=0, **wrong**) | `gv100_vmm` (+subctx PDB) | `gv11b_vmm`: gv100 PDE + real apertures (2/3), invalidate target 2, no `0x100cec`, `SVHx` 4K; **Reding aperture series revived** | N | M | 4 |
| fault | `gp10b_fault` (gp100 regs, not valid) | `gv100_fault` (BAR2 pin) | `gv11b_fault`: gv100 regs, unmask inst aperture, 9-bit engine, hub intr via MC `0x200`; physical-mode or BAR2 pin | A | M | 3 |
| bar | `gm20b_bar` (BAR1 only, no BAR2) | `gm107_bar` | `gv11b_bar`: **no BAR1**, virtual BAR2 VM (`0x1714` bind, aperture+virtual), `instobj.bar2` | N | **H** | 8 |
| acr/secboot | `gp10b_acr` (v0 structs, needs LS PMU RTOS, `gm20b_acr_load`) | `gv100_acr` (SEC2) | `gv11b_acr`: PMU-hosted, v1 structs, no BL, `bootstrap_falcons=FECS\|GPCCS`, two images (prod/dbg by `0x10ac08[20]`), `0x10c=0` before start | N | **H** | 5-8 |
| falcon/hsfw | `nvkm_falcon_fw_ctor_hs` (bl=NULL supported) | - | hsfw ctor/fwif registering both images; PIO vs inst path | A | M | 3-4 |
| pmu | `gp10b_pmu` (LS RTOS, needs desc/image/sig) | `gp102_pmu` (+`gm200_pmu_nofw`) | no-firmware PMU as ACR host; `bind_inst` with sysmem FBIF (idx0/idx2 = sysmem physical, not FB), post-boot `0x10a7b0`/`0x10a6b0` checks, reset `0x3c0` | N | H | 3-5 |
| lsfw (FECS/GPCCS) | `nvkm_acr_lsfw_load_bl_inst_data_sig` | `..._bl_sig_net` (tu102) | loader for L4T `fecs.bin`/`gpccs.bin` (16 B nvgpu BL descriptor + 512 B BL) + 108 B sig zero-padded to 192 B | N | M-H | 4-6 |
| gr | `gp10b_gr` (1 GPC/2 TPC, Pascal classes, split-file fw) | `gv100_gr` (6 GPC/7 TPC, Volta classes/ctx) | `gv11b_gr`: `.gpc_nr=1 .tpc_nr=4 .ppc_nr=2`, new `gv11b_grctx` constants (token 0x380, fifo depth 0x302, attrib 0x800, gfxp 0x1100), init deltas (gpc_mmu `0xfb00087f`, `0x419bd8=0x100`, `0x409c24=0x007f0003`...), ECC scrub, ESR mask, SW methods `0x23c/0x250` | N | M-H | 21 |
| netlist | - | `ga102_gr_load` (regions 0-5,7,28,34,48-51) | generalise: add region 6, ignore 34, bounds-check, tolerate odd GPCCS size | A | L | 2.5 |
| fifo/runlist/chan | `gp100_fifo` | `gv100_fifo` (new runl/chan design, userd in sysmem) | targets in `0x800000+8i`, runlist entry, ramfc, `0x2270` HOST; ctxsw-timeout `0x2a30`; 3 PBDMA | A | M | 8 |
| vfn / usermode | - | `gv100_vfn` (usermode + intr tree) | usermode object only (`0x810000`, token = chid), no intr tree | A | L | 0.5 |
| ce | `gp100_ce` | `gv100_ce` (mask `0x1ff`, BAR2 method buffer) | mask >= `0x7`, method buffer in BAR2 VA, `mthd_buffer_fault` | A | L-M | 2 |
| UAPI (abi16/uvmm/exec/gem) | - | chip-agnostic | `CHANNEL_ALLOC` CE WAR, usermode, nonstall fence IRQ, kinds, GRAPH_UNITS, cache maintenance | R+N | M | 10-14 |
| clk / devfreq / PM | (7.3: `gp10b_clk` + devfreq) | - | `gv11b` pstates from board `clk_summary`; runtime PM optional | A | M | 2 (+3-5 PM) |
| display | none in nouveau (tegra-drm) | `gv100_disp` (PCIe) | none in nouveau; PRIME to tegra-drm; modifiers | - | M-H | 8-12 (W7) |

## 4. Design decisions (and the evidence for each)

| ID | decision | why / evidence | alternative |
|---|---|---|---|
| D1 | **Target 6.18.63 first (production LTS), keep patches applying to 7.3.4 and later**; no use of `NvEnableUnsupportedChipsets` as an *implementation* dependency (7.x removed it, the W1 patch re-implements the gate inside `case 0x15b`) | `versions.env`; diff 6.18/7.3 | develop on `drm-misc-next` directly: more rebase churn before anything works |
| D2 | Boot with the **direct (non-IOMMU) DMA path** (no `iommus`, no bit 36, no big pages), reject a DT with `iommus` with a clear error until the DMA-API bit-36 path (Reding 06-09/11 of the first series) is revived | T194 DT has no `iommus`; nvgpu `disable_bigpage = !iommu_get_domain_for_dev()`; `analysis/03` P3 | SMMU path first: needs DT change + arm-smmu-nvidia quirks (SID 0x10) |
| D3 | **Coherency: option A**: `cpu_coherent = dev_is_dma_coherent()`, HOST apertures (PTE 0x4) everywhere sysmem is accessed, normal write-back CPU maps; fallback B: keep NCOH (0x6) + WC maps + new `GEM_SYNC`-style ioctl | nvgpu does A when DT has `dma-coherent`; A removes the need for nouveau#452/#453 workarounds; only a board test (Q1) can confirm the GPU snoops | B first = permanent uapi addition |
| D4 | **ACR: PMU-hosted, single HS run, no LS-PMU RTOS**; FECS/GPCCS non-lazy; image chosen by SCP debug bit; keep RTOS (desc/image/sig, 8-15 pd) as a later option for ELPG/perf | `acr_sw_gv11b.c:108-205`, `support_ls_pmu=false` | Reding's route (LS PMU + `BOOTSTRAP_MULTIPLE_FALCONS`) |
| D5 | **Netlist parsed in the kernel from the unmodified `NETD_img.bin`**; no offline converter, no derived `sw_*.bin`/`fecs_inst.bin` | licence 2.3 (no modification); `ga102_gr_load` already parses the same container | converter in a package: legally questionable |
| D6 | **Firmware names = the L4T names, under `nvidia/gv11b/`** (`acr_ucode_prod.bin`, `acr_ucode_dbg.bin`, `fecs.bin`, `fecs_sig.bin`, `gpccs.bin`, `gpccs_sig.bin`, `NETD_img.bin`; optional LS-PMU `gpmu_ucode_desc.bin`, `gpmu_ucode_image.bin`, `pmu_sig.bin`); never `pmu_bl.bin`, `gpmu_ucode.bin`, `NETA..NETC` | `analysis/01` s3.1, `analysis/02` s2.3 | rename into the GP10B scheme: still needs new parsers, adds a second name for dbg |
| D7 | Gate the chipset (`NvEnableUnsupportedChipsets=1`) **until W5 passes**; then remove the gate and the option dependency | W1 patch 0002 | bind always: unfinished driver on every Xavier boot |
| D8 | A virtual BAR2 VM is implemented in a new `bar/gv11b.c` (not as a hack inside `gf100_bar`), BAR1 absent at the type level | nvgpu `mm_gv11b_fusa.c:90`; `analysis/03` B1 | Reding's "BAR1 optional" FIFO variant only: leaves fault/CE broken |
| D9 | Keep nouveau and nvgpu **mutually exclusive** on a boot: nouveau tests run on a mainline `boot`-profile kernel with `nvidia-kernel-oot` absent (`arch-mainline-L7`); the `gpu` profile (OOT host1x/nvhost) stays the CUDA label | kernel-mainline profiles; both bind `nvidia,gv11b` | one kernel with both: host1x ownership conflict (`31-oot-owns-host1x.config`) |

## 5. Work packages and bring-up ladder

Serial label for every rung: **`arch-mainline-L7`** (new rung after L6 in the charter; its own extlinux entry; Ubuntu stays `DEFAULT`; serial capture on; cold power cycle between failed attempts; ADR 0003/0006/0007 apply). Kernel for L7: `PROFILE=boot` build of `xavier_os/kernel-mainline` (mainline host1x + tegra-drm, **no OOT modules**) plus the W-series applied through `patches/linux/<ver>/series.nouveau` (to be added when the first board test is scheduled) and `CONFIG_DRM_NOUVEAU=m`; modules are signed by the same build key (`MODULE_SIG_FORCE=y` blocks anything built elsewhere). Firmware: package from section 7 under `/usr/lib/firmware/nvidia/gv11b/`. Kernel command line additions: `nouveau.config=NvEnableUnsupportedChipsets=1 nouveau.debug=debug` (per-subdev: `nouveau.debug=fb=trace,info`). Failure = capture the serial log, power cycle, fall back to the stock-kernel Arch entry.

**No WP below may touch the stock-kernel entry, bootloader, partitions or `nvpmodel`**; clocks are changed only through the Linux clk API; GPCCLK limits are respected (section 5.2 W2).

### 5.1 W1: chip table + device probe on Tegra (no engines) [DONE: code compiles; board test pending]

| | |
|---|---|
| goal | nouveau recognises GV11B, binds the Tegra194 GPU node, powers it, reads `PMC_BOOT_0`, constructs only fuse/imem/timer/top, then stops cleanly |
| files | `nvkm/engine/device/base.c` (ctor cleanup fix, `case 0x150`, `nv15b_chipset`, gate), `nouveau_platform.c` (`gv11b_platform_data`) -> `patches/0001..0003` |
| effort | 1.5 pd coding (done) + 0.5 pd board |
| test (L7-1) | boot `arch-mainline-L7`, `modprobe nouveau`. **Expect without the option**: `nouveau 17000000.gpu: NVIDIA GV11B (15b000a1): support is incomplete (chipset identification only, no engines); not binding...` and `probe ... failed with error -19` (clean: `nv_devices` no longer holds a freed device, patch 0001). **With `nouveau.config=NvEnableUnsupportedChipsets=1`**: `NVIDIA GV11B (15b000a1)` then `nouveau 17000000.gpu: drm: No supported MMU class` and probe failure `-19` (no MMU subdev yet) with a clean unbind; no oops, no IRQ storm (`/proc/interrupts` stall/nonstall counts stay 0/0), no hang on BAR0 access. Record `boot0`, `strap`, the `clk_summary` rows for `gpcclk`/`gpu_pwr`/`fuse`, `pm_genpd_summary` domain 27, and with `NvDebug`/a debugfs-free log patch the 64 TOP words at `0x22700`. Any value in `analysis/` tagged *expect* (boot0 `0x15b000a1`, TOP engines, `0x2004`, `0x2008`) is compared here first. |
| risk | BAR0 read before the fuse clock / genpd is ready would hang the bus (serial shows a lockup): mitigation = if `boot0` read stalls, add the `fuse` clk enable (`analysis/04` row 3) as W1.5 |
| exit | dmesg as above x10 boots, reload cycle `rmmod/modprobe` x20 clean (also proves patch 0001's teardown) |

### 5.2 W2: clocks, power, MMU, FB, BAR2, MC, fault, apertures

| | |
|---|---|
| goal | the memory system works end to end for the CPU-visible parts: BAR2 VM bound, fault buffers armed and reporting, interrupts routed, apertures programmed for coherent sysmem, `nouveau` binds the device to the end of `nouveau_drm_device_new()` (MMU class present) |
| files | `device/tegra.c`, `include/nvkm/core/tegra.h` (nonstall IRQ, fuse clk, `cpu_coherent`, initial rate), `nvkm/subdev/{bar/gv11b.c,bar/priv.h,instmem/gk20a.c,fb/gv11b.c,mmu/gv11b.c,mmu/vmmgv11b.c,mmu/vmm.h,mmu/mem.c,fault/gv11b.c,fault/priv.h,ltc/gv11b.c,mc/gv11b.c,privring/*}`, `core/memory.h` + `core/firmware.c` (`nvkm_memory_aperture()`; the unmerged Reding 4/6, 5/6, 6/6 revived for the 6.18 API), `include/nvkm/subdev/*.h`, `nouveau_ttm.c` (skip BAR1 WC reservation), DT overlay for tests only |
| deliverables | (1) aperture plumbing (`nvkm_memory_aperture`, drop `vmm->func->aper` for gk20a/gp10b, program inst/runlist/userd/BAR targets) ; (2) `gv11b_bar` (BAR2 VM 32 MB, `0x1714` bind, `0x1710` status); (3) `gv11b_mmu/vmm` (gv100 PDE + HOST/NCOH apertures, invalidate target 2, no `0x100cec`); (4) `gv11b_fb`; (5) `gv11b_fault` (+ inst mask fix, 9-bit engine, aperture field, BAR2 or physical pin); (6) `gv11b_mc` + second IRQ line; (7) `gv11b_ltc` (no GP10B writes), privring trim; (8) coherency mode D3 and a module/DT guard for `iommus` (D2); (9) safe initial GPCCLK + `fuse` clk |
| effort | **~36 pd** (P2 3, P3 2, C1 3, M1 4, F1 2, F2 3, B1 8, L1 3, PR1 1, MC1 3, BU1/TM1/FU1 1.5, T1 1, clk 1) + ~14 pd board iteration |
| test (L7-2) | `nouveau.config=... nouveau.debug=debug`. Expect: all W2 subdevs `init` lines, `bar2: bound`, `fault: buffer 0/1 armed`, `drm: MMU ...` type list, `NVIDIA GV11B` then DRM probe continuing to `nouveau_ttm_init` and, with no FIFO/GR in the table, ending in "failed to initialise sync subsystem, -38 / acceleration disabled" (nouveau_accel_init, graceful) or a render node without accel. Readbacks (`analysis/03` s6): `0x1714`/`0x1710`, `0x100e34` enable, `0x100cb8/bc` invalidate completes, MC `0x100/0x104` before/after `request_irq`, PTE/PDE aperture bits via `NvDebug=mmu=debug`. A CPU-visible memory test needs an engine (CE, W5) or the PMU DMA (W3); until then W2 is validated by register readbacks and by W3's ACR DMA of the WPR blob. No fault storm (`/proc/interrupts`). 10 reload cycles clean |
| risk | coherency (C1: `dma-coherent` vs NCOH): decided by the first CE/PMU DMA read-back diff with/without the DT property (`analysis/03` s6 P3/C1); BAR2 (B1) is the largest single item |
| exit | DRM probe completes with MMU class; fault buffer round-trip proven by a deliberately unmapped access through the PMU DMA (W3) or CE (W5) |

### 5.3 W3: falcon + secure boot (ACR) with the L4T firmware

| | |
|---|---|
| goal | PMU-hosted HS ACR runs to `mailbox0 == 0`; FECS and GPCCS are loaded into WPR by the ACR and started (`cpuctl_alias`) |
| files | `nvkm/subdev/acr/{gv11b.c,lsfw.c,priv.h,base.c,Kbuild}`, `nvkm/subdev/pmu/{gv11b.c,priv.h}`, `nvkm/falcon/{fw.c,gm200.c,gp102.c}` (hsfw dual-image, `0x10c`), `include/nvkm/subdev/{acr,pmu}.h`, `include/nvfw/*.h` (only if a missing struct), firmware names per D6 |
| deliverables | `gv11b_acr` (v1 WPR build without sub-WPR gap, `no_regions=1`, `bootstrap_falcons`), prod/dbg image selection by `0x10ac08[20]` and by fuse `0x21434`/`0x21218` (no ACR when `priv_sec_en == 0`: PIO path), `nvkm_acr_lsfw_load_nvgpu_bl_net()` for `fecs.bin/gpccs.bin` + padded sigs, no-RTOS PMU with sysmem FBIF, ACR-first ordering of LTC/FB init (PLM), WPR read from `0x100cd4` idx 2/3, a firmware-sha256 log line per blob |
| effort | **20-35 pd** (`analysis/01` table: 5-8 + 3-4 + 4-6 + 1 + 3-5 + 2-3 + 1-2 + 1 + 5-12 debug); +8-15 if the LS-PMU RTOS is wanted |
| test (L7-3) | Expected dmesg: `acr: using hsfw acr_ucode_prod.bin`, `acr: WPR [lo..hi]` inside DRAM, one `acr: ... mbox0 0x00000000`, `gr: fecs/gpccs ... started`. Read after: PMU `0x10a108/240/100/040/044`, `0x10a7b0`, `0x10a6b0`, `0x10a168`; FECS `0x409100`, `0x409108`, `0x409800`; GPCCS `0x41a100`. Failure modes to try in order (nvgpu behaviour, `analysis/01` s6): idx0 aperture coherent(5) vs non-coherent(6) FBIF, engine reset `0x3c0` vs PMC bit, dbg vs prod image, `0x100ce4` WPR bypass only when `!priv_sec_en`. Dump the non-WPR blob and diff vs the nvgpu structure (`analysis/01` s2.6). Recovery: runtime re-run of the ACR (`nvkm_acr_reload`) |
| risk | opaque ACR errors on production-fused silicon, no debugger; mailbox codes of this older ACR build are unknown (`analysis/01` Q6). Needs the board fuse facts first (Q1: `priv_sec_en`, `sec_debug_en`) |
| exit | HS ACR success x20 cold boots + x10 warm reloads; FECS/GPCCS running in LS mode (`sctl`), WPR range sanity |

### 5.4 W4: GR (FECS/GPCCS context, netlist, init)

| | |
|---|---|
| goal | `gr` initialises: FECS handshake, context size discovery, golden context generated and saved; GR classes exposed |
| files | `nvkm/engine/gr/{gv11b.c,ctxgv11b.c,gf100.c,gf100.h,ga102.c,gm200.c,gp100.c?,gv100.c,Kbuild}`, `include/nvkm/engine/gr.h` |
| deliverables | `gv11b_gr_load` (netlist `NETD_img.bin`: regions 0-5,6,7,28; ignore 34 and ctxreg lists), `gv11b_gr`/`gv11b_grctx` (constants), 12 register deltas (`analysis/02` s2.5), ECC scrub (`gv11b_gr_init_ecc_scrub_reg` equivalent, honouring fuse `0x21228` and FECS override `0x409658`), ESR report mask fix (also fixes the existing gv100 SET_SHADER_EXCEPTIONS bug `0x419e44/4c -> 0x419ea8/ac`), SW methods `0x23c/0x250` (compute) and the VOLTA_A set, FECS handshake variant (watchdog PASS check, mailbox 1/6) |
| effort | **~21 pd coding** (G1-G13) + board loop 10-15 pd => 30-40 pd |
| test (L7-4) | Log `NETLIST_NUM`(`0x0f`), region table, pack counts (bundle 959, veid 22, sw_ctx 789, nonctx 325, method 1537 in 3 packs), `bundle64 == NULL`; sha256 of `NETD_img.bin` equals the package's. After init: `gpc_nr=1 tpc_nr=4 ppc_nr=2 sm_nr=8`, FECS methods `0x10/0x16/0x25/0x1a` answers (image/zcull/pm/preempt sizes), `0x409800` handshake `1`, golden-context header (`0x600dc0de` at `0xfc`). Compare register readbacks against a stock-kernel nvgpu trace (kprobe on register writes) on the same board (stock entry only, as a **separate** read-only boot) |
| risk | `alpha_nr_max/attrib_nr_max` for the CB size are not exposed by nvgpu (`analysis/02` Q5); ECC scrub omission with ECC enabled (Q2); T194 silicon rev workarounds (Q3) |
| exit | golden ctx saved without FECS error x20 boots; the GR object (`VOLTA_COMPUTE_A`) can be instantiated from userspace (`nvif` test) |

### 5.5 W5: FIFO/channel + compute class + vm_bind/exec UAPI

| | |
|---|---|
| goal | `DRM_IOCTL_NOUVEAU_CHANNEL_ALLOC` + `VM_INIT` + `VM_BIND` + `EXEC` work; a compute push buffer runs and a fence completes (interrupt-driven) |
| files | `nvkm/engine/fifo/{gv11b.c,gv100.c,gk104.c,chan.c,runl.c,cgrp.c}`, `nvkm/subdev/vfn/gv11b.c` (usermode only), `nvkm/engine/ce/gv11b.c`, `nvkm/subdev/mmu/uvmm.c` (verify), `nouveau_abi16.c`, `nouveau_drm.c` (`nouveau_accel_init`: usermode before channel), `nouveau_exec.c`, `nouveau_ttm.c`, `include/uapi/drm/nouveau_drm.h` (only if option B: `GEM_SYNC`, driver minor bump), `Documentation/gpu/nouveau.rst` |
| deliverables | apertures in `gk104_chan_bind_inst`/`gv100_runl_insert_chan`/`gk104_runl_commit`/`gv100_chan_ramfc_write`; CE mask >= `0x7`, method buffer in BAR2 VA; ctxsw-timeout handler (`0x2a30`) -> `nvkm_runl_rc`; usermode object; nonstall IRQ -> `nvkm_intr` uevent; `VOLTA_DMA_COPY_A` CE WAR; `GRAPH_UNITS` correct; kind table check; cache-maintenance policy (D3) |
| effort | fifo/CE `~10.5 pd` (FI1 4, FI2 4, FI3 0.5, CE1 2) + UAPI plumbing and NVK vecadd bring-up `~14 pd` (`analysis/04` s6.4, range 10-22) + 2-3 pd if `GEM_SYNC` is needed => **~25-28 pd** |
| test (L7-5) | in-tree: `drm_info`/`nvif` smoke (device/sclass dump: expect `0x902D,0xA140,0xC397,0xC3C0,0xC3B5`), a tiny C test using `libdrm` + `drm_nouveau_*` structs: CHANNEL_ALLOC, VM_INIT {1<<39,(1<<40)-(1<<39)}, GEM_NEW(GART), VM_BIND MAP/UNMAP/sparse, EXEC of a 0xC3C0 push writing a semaphore, `DRM_IOCTL_SYNCOBJ_WAIT`; `/proc/interrupts` shows both SPIs counting; run 1e5 submissions; forced hang -> channel killed, driver survives (`gpu_sched` timeout path); doorbell `0x810090` token = `chid` |
| risk | nonstall IRQ semantics (Q5), coherency again, CE WAR ordering in `nouveau_accel_init` (every early failure becomes `CHANNEL_ALLOC -ENODEV`) |
| exit | remove the `NvEnableUnsupportedChipsets` gate for 0x15b (default-on) in the same patch that adds W5's passing test log; this is the point where the series is worth posting as RFC (section 8) |

### 5.6 W6: NVK triangle/compute smoke test

| | |
|---|---|
| goal | Mesa NVK (stock `nvkmd_nouveau`) runs on GV11B: `vulkaninfo`, vector add compute, an offscreen triangle, a CTS subset |
| files | none in the kernel except fixes found; Mesa side: `src/nouveau/vulkan/nvk_physical_device.c` (Tegra/SOC specifics), `src/nouveau/nil` (GOB type TegraColor vs sector layout), `nvkmd_nouveau_*` (`COHERENT` flag semantics) - upstream MRs, shared with Aaron Kling's/Faith Ekstrand's Tegra work (mesa#14105) |
| effort | **8-14 pd** (device bring-up beyond W5 vecadd, CTS triage, NIL layout check `analysis/04` Q4) |
| test (L7-6) | build recipe reuses `xavier_os/gpu-open/nvk-nvgpu/build` (Mesa on aarch64; owned by the NVK workstream): `vulkaninfo --summary` (Vulkan 1.3, `PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU`, `NVK`, no vram heap), `NVK_DEBUG=push_dump`-validated vector add via a compute shader; offscreen triangle `vkcube --c 50` (headless/WSI-less) pixel readback; `dEQP-VK.api.smoke.*`, `dEQP-VK.compute.basic.*`, `dEQP-VK.memory.*coherent*`, `dEQP-VK.sparse_resources.buffer.*`; 24 h soak with llama.cpp Vulkan (shares the M2c criterion) |
| risk | tiling layout (Q4: misrender not crash), event-heap COHERENT BO assumption, shader hangs (G9/G11 gaps) |
| exit | CTS compute subset pass rate and a llama.cpp Vulkan run give identical tokens vs the nvgpu/NVK path (M2) |

### 5.7 W7: display path (renderonly / PRIME) with tegra-drm

| | |
|---|---|
| goal | an accelerated Wayland compositor (Hyprland/aquamarine) renders with NVK and scans out through tegra-drm |
| files | none structural in nouveau (dma-buf import/export exists, `nouveau_prime.c`); tegra-drm modifier/sector-layout checks; compositor config (`AQ_DRM_DEVICES`, PRIME) ; possibly `nouveau_prime.c` cache handling |
| effort | **8-12 pd** (range 6-16): 3-4 dma-buf/modifier agreement, 3-5 GOB/sector-layout verification + NIL fix, 2-3 compositor integration |
| test (L7-7) | `drm_info`: tegra-drm planes with `DRM_FORMAT_MOD_NVIDIA_16BX2_BLOCK(n)` (+`SECTOR_LAYOUT`), import an NVK image with the modifier into a tegra-drm plane (`kmscube` PRIME), `modetest` flip, stale-line/tearing check, Hyprland session on `arch-mainline-L7` |
| risk | Q4 sector layout, NCOH scan-out if the display engine does not observe writes held in the SCF (`analysis/04` 6.3) |
| exit | charter S4 variant "GPU-accelerated Hyprland" |

## 6. Effort, ordering, critical path

| WP | coding pd | board/iteration pd | total (point) | range | depends on |
|---|---|---|---|---|---|
| W1 chip table + probe | 1.5 (done) | 0.5 | 2 | 2-3 | - |
| W2 clocks/power/MMU/FB/BAR2/MC/fault/apertures | 36 | 14 | 50 | 38-70 | W1, board facts |
| W3 falcon + ACR | 20-30 (24-40 gross) | 8-12 | 33 | 25-50 | W2 (MMU/instmem for the PMU inst block, WPR memory) |
| W4 GR | 21 | 10-15 | 34 | 28-45 | W3 (FECS/GPCCS loaded) |
| W5 FIFO/CE/UAPI | 24 | 6 | 28 | 20-40 | W2, W4 |
| W6 NVK smoke | 8 | 4 | 11 | 8-18 | W5, Mesa NVK Tegra work |
| W7 display | 8 | 3 | 10 | 6-16 | W5/W6 |
| **total** | **~125** | **~45** | **~170-180** | **130-260** | |

Compare report 11 §1.2: 120-300 pd [INFERENCE-level there]; this note's bottom-up numbers narrow the low end because the Volta formats turned out reusable and the GR topology is small (8 SM). Add the optional items if wanted: LS-PMU RTOS (+8-15), devfreq/runtime PM (+5-8), compression/CBC (+8), GR exception/ECC interrupt handlers (+3), upstreaming work (section 8: reviews and rebases, +15-30 over the process).

Critical path: W1 -> **W2 (B1 BAR2, aperture series)** -> **W3 (ACR, no debugger)** -> **W4 (netlist + grctx constants + G14 bring-up)** -> W5. W6/W7 follow; NVK-side Tegra work proceeds in parallel and is not under our control.

**Information needed from the board before W2** (a single read-only L7-0 probe, nvgpu stays untouched on its own entry): fuses `0x21434`, `0x21218`, `0x21228`, `0x21c38`, `0x21dbc`; `0x120078`; TOP table `0x22700..0x227fc`, `0x22430..0x22460`; `0x100cd4` idx 0-3; `0x10ac08`; `0x2004`, `0x2008`; clock rates (`gpcclk` at nvpmodel `MODE_15W_DESKTOP` and idle); `dmesg` of nvgpu for the same boot (ACR mode prints). 22 open questions collected in the four notes (`analysis/*` "open questions") reduce to these reads.

## 7. Firmware and licence plan

Facts [VERIFIED: `nvidia-l4t-firmware_35.6.5-20260701022834_arm64.deb` unpacked on the build host, `/usr/share/doc/nvidia-l4t-firmware/copyright`]:
- Licence "NVIDIA Driver License Agreement": **1.1(d)** allows distributing the SOFTWARE "for use with operating system kernels distributed under the terms of an OSI-approved open source license ... provided that (i) the binary files thereof are not modified in any way (except for uncompressing of compressed files) and (ii) this Agreement is provided to each SOFTWARE recipient"; **2.1** use only with NVIDIA-designed/sold SoCs/GPUs ("You may only use firmware in NVIDIA Platforms"); firmware may not be translated from its original architecture; **2.3** no modification of binary-form software. Not legal advice [INFERENCE]; confirm with NVIDIA before any public repository.
- Consequence: nouveau loads the blobs **byte-identical at load time and parses them in the kernel** (D5/D6). **No blobs in git, ever** (this directory contains none; `reference/` and `analysis/` hold only hashes and decoded field values).

Blob inventory (sha256, 35.6.5; from `lib/firmware/gv11b/`):

| file | bytes | sha256 | role in the port |
|---|---|---|---|
| `acr_ucode_prod.bin` | 24832 | `50e984d1bfe5ce03eecd2c38109bb2d8b90bf417f42e53467d5eb5500406c5b2` | HS ACR (fused boards) |
| `acr_ucode_dbg.bin` | 24832 | `7c593a6cde9d62e1a7cde2e553c3a107d0e0c71d6d68cfbbfbb86db7c13a28d6` | HS ACR (debug-fused) |
| `fecs.bin` | 528 | `db7262128a8627bc6444af8f7efad0d76d4d2d6b788e291a60c4adb7cebfe1b1` | FECS bootloader + 16 B nvgpu descriptor |
| `fecs_sig.bin` | 108 | `bbb75d45c678c8776e31158dce24f4e05a02d31c6a834c50f5d59769aa2cef83` | FECS signature (`lsf_ucode_desc`) |
| `gpccs.bin` | 528 | `06d61e7b8cc74aaeb804d444082a3c52ebfbaaec9bdad74de2b9f90c8a33c27c` | GPCCS bootloader + descriptor |
| `gpccs_sig.bin` | 108 | `0fc850e7cafa4d07d8e86c8bdefc5a990f0e6330b4c2f20477560be87d837812` | GPCCS signature |
| `NETD_img.bin` | 100280 | `6cd01b1a5fc23049bf9ab964ff9d727ff236b23289ff052f0c4cdce4ab801623` | netlist (production GV11B); FECS/GPCCS code+data, sw lists |
| `NETA/NETB/NETC_img.bin` | ~104 kB | `4f3fa824...`, `35ce6bb9...`, `6f2c5b6c...` | pre-silicon builds: **not loaded** |
| `gpmu_ucode_desc.bin` + `gpmu_ucode_image.bin` + `pmu_sig.bin` | 656 + 96512 + 108 | `e589519026b1...`, `a2f23c837412...`, `fdc3f446e4f5...` | optional LS-PMU RTOS (ELPG/perf) |
| `gpmu_ucode.bin`, `pmu_bl.bin` | 97168, 1280 | `99f161a2fe5c...`, `dcee20bfa564...` | not loaded (`gpmu_ucode.bin` = desc||image byte-exact; `pmu_bl.bin` unused by nvgpu GV11B) |

Packaging (proposal; the existing `xavier_os/packages/l4t` is owned by another track and was **not** changed):
1. New package `linux-firmware-nvidia-gv11b` (Arch) / `firmware-nvidia-gv11b` (Debian): PKGBUILD fetches the pinned deb from `repo.download.nvidia.com/jetson/t194/pool/main/n/nvidia-l4t-firmware/` (sha256-pinned from the Packages index, as `packages/l4t` does), extracts only `lib/firmware/gv11b/*` byte-identically (no recompression: kernel `FW_LOADER_COMPRESS_*` would store a modified file; 1.1(d) only exempts *un*compressing), installs them to **`/usr/lib/firmware/nvidia/gv11b/`** (nouveau's path scheme `nvidia/<chip>/<name>`, `nvkm/core/firmware.c`), plus **`/usr/share/licenses/<pkg>/LICENSE.nvidia-l4t`** (the full agreement text taken from the deb's `copyright`) and a `NOTICE` that the files are unmodified NVIDIA firmware usable only on NVIDIA Tegra. Same-bytes dedupe with `l4t-firmware` (which installs `/usr/lib/firmware/gv11b/` for nvgpu) via a directory symlink `nvidia/gv11b -> ../gv11b`, not copies, if both packages are installed.
2. `MODULE_FIRMWARE("nvidia/gv11b/<name>")` lines land with the code that loads each file (W3/W4), so `modinfo nouveau` and initramfs generators pick them up.
3. Upstream: submit the same unmodified files to `linux-firmware` (`WHENCE` entry "Licence: Redistributable. See LICENCE.nvidia", as for the other `nvidia/*` chips) **only after NVIDIA confirms** (section 8).
4. Integrity: the nouveau patches log sha256 of each loaded blob at `debug` level so a board log proves unmodified bytes.
5. **Flag for the owner of `packages/l4t`**: its header says "NVIDIA's licence forbids redistributing these binaries: keep the resulting repo private"; the 1.1(d) reading above (also in report 11 §1.3) is more permissive for the *firmware* package only. Re-check before publishing the repo; the userland libraries (`libcuda` etc.) are different debs/terms.

## 8. Upstream strategy

Principle: land **small, individually useful, bisectable** patches first (they have value for GP10B/GM20B users too), post the GV11B enablement as an RFC series only after W5 passes on hardware, and never carry NVIDIA firmware ourselves.

| step | what | where | who |
|---|---|---|---|
| U0 | open an issue "GV11B (Tegra194) support" with this plan, ask whether NVIDIA still maintains the 2019 WIP and wants it finished | `gitlab.freedesktop.org/drm/nouveau/-/issues` + `nouveau@lists.freedesktop.org` | us |
| U1 | **ctor teardown fix** (`patches/0001`): independent bug fix, send now (Fixes: tag to the commit that introduced `nv_devices`) | nouveau list, Cc: Lyude Paul, Danilo Krummrich (MAINTAINERS) | us |
| U2 | aperture series (Reding 1-6/6) revived: `nvkm_memory_aperture`, fault aperture/9-bit engine: useful on any Tegra | nouveau + dri-devel | us, Cc Thierry Reding (author), NVIDIA Tegra (Jon Hunter) |
| U3 | Tegra platform fixes: nonstall IRQ, fuse clock (Sasha Levin's series), `cpu_coherent` from DT, `iommus` in `tegra194.dtsi` (DT tree) | nouveau; `linux-tegra@vger.kernel.org`, `devicetree@vger.kernel.org` (bindings: Rob Herring converted `nvidia,gk20a.yaml`, `d1a7be736ca9`) | us, Thierry Reding / Jonathan Hunter (Tegra tree) |
| U4 | W1 chip table + platform match (`patches/0002,0003`), **with the gate**, as RFC | nouveau list | us |
| U5 | W2-W5 series per subsystem (bar/mmu/fault -> acr/pmu/lsfw -> gr -> fifo/ce/uapi) | nouveau list, `dri-devel` for uapi parts | us |
| U6 | linux-firmware MR with `nvidia/gv11b/*` | `gitlab.com/kernel-firmware/linux-firmware` | NVIDIA (preferred) or us after written OK |
| U7 | Mesa: Tegra/GV11B NVK fixes (`nvk_is_conformant`, NIL layout, coherent flag), driven by the NVK Tegra tracker | `gitlab.freedesktop.org/mesa/mesa` (#14105) | us with Faith Ekstrand / Aaron Kling |

Contacts (all names from sources read this session; roles as of those sources) :
- **nouveau maintainers** (6.18.63 `MAINTAINERS`): Lyude Paul, Danilo Krummrich (also DRM GPUVM/scheduler maintainer per `MAINTAINERS`, so VM_BIND/EXEC reviews), lists `nouveau@lists.freedesktop.org` + `dri-devel@lists.freedesktop.org`; tree `gitlab.freedesktop.org/drm/misc/kernel` (drm-misc-next). Dave Airlie is the most active other committer in 2026 (28 commits v6.18..v7.4-rc2) and the DRM maintainer who merges.
- **Ben Skeggs** (original nvkm author; no longer listed in `MAINTAINERS`; last commit in the range 2025-11-10): current role not stated in any source read [INFERENCE: do not assume he is a maintainer; Cc as author of the nvkm design when a question concerns it].
- **NVIDIA Tegra team**: Thierry Reding (author of the GV11B WIP, Tegra + tegra-drm maintainer), Jonathan Hunter (Tegra maintainer), Mikko Perttunen (tegra-drm/host1x) per `MAINTAINERS`; Timur Tabi is an active nouveau committer (12 commits in range; NVIDIA affiliation from his address [INFERENCE]); Alexandre Courbot (NVIDIA) authored the 2017 GP10B series.
- **Faith Ekstrand** (NVK lead; mesa#14105 Tegra tracker; 2026-07-27 mesa-dev reply on Tegra) and **Aaron Kling** (GP10B reclocking/devfreq 2025, NVK on Tegra X1/X2): coordinate the kernel UAPI cache-maintenance decision (D3) and the GP10B/GV11B clk code (`gp10b_clk`).
- **Sasha Levin**: "Keep the fuse clock enabled while the GPU is powered" series v2 (2026-10, `analysis/04`) that we depend on for the `fuse` clock.

Asks to NVIDIA (single message, after W2): (1) confirm redistribution of `gv11b/*` for nouveau under the 1.1(d) reading and the preferred upstream path (linux-firmware); (2) HS-ACR details nvgpu does not expose: WPR layout/aperture for FBIF of the PMU on T194, meaning of the 16 trailing signature bytes, ACR error codes of the 35.6.x image; (3) GV11B `alpha_nr_max/attrib_nr_max`, comptag/CBC behaviour with `kind_sys`, sector layout of the GPU vs tegra-drm; (4) confirmation that `dma-coherent` + aperture 2 snoops on Xavier (Q1).

Draft cover letter (RFC, `[PATCH RFC 00/NN] drm/nouveau: Add support for GV11B (Tegra194, Jetson AGX Xavier)`):
1. **What**: native mainline support for the Volta iGPU of Tegra194 (chipset 0x15b): modesetting is tegra-drm's job; nouveau provides the render node (VM_BIND/EXEC) so NVK (Vulkan 1.3, sm_72) and Mesa work without NVIDIA's closed stack; firmware stays NVIDIA's (unmodified, from L4T).
2. **Why now / prior art**: builds on Thierry Reding's 2018-2020 WIP (credited; his unposted tree and the 2019 aperture series), Courbot's GP10B port (2017), Kling's Tegra reclocking (2025), NVK Tegra work (mesa#14105). nvgpu (NVIDIA) remains the reference for hardware behaviour; every HAL-derived value is cited in the patch text.
3. **Series layout**: (a) fixes/refactors useful on their own (ctor teardown, aperture plumbing, Tegra IRQ/clk/coherency); (b) device identification + platform match; (c) BAR2/MMU/FB/fault/MC/LTC; (d) secboot: PMU-hosted HS ACR + L4T firmware loaders; (e) GR with netlist parsing; (f) FIFO/CE/usermode; (g) UAPI deltas (none or `GEM_SYNC`); (h) DT: `iommus`.
4. **Firmware**: file list, names, licence text, link to the linux-firmware MR; blobs are loaded unmodified and parsed in the kernel (no converter).
5. **Testing**: hardware, kernel versions, boot log excerpts per W-rung, NVK CTS subset results (`dEQP-VK.compute.*`, `api.smoke`), what is *not* tested (devfreq, runtime PM, ECC error paths, graphics GFXP preemption, 32-bit userspace).
6. **Known limitations / open questions**: coherency model, SMMU path, LS-PMU RTOS absent (no ELPG/perfmon), reclocking fixed rate until devfreq, display via tegra-drm only, kind table/sector layout.
7. **Requests**: review of the aperture/coherency model by someone with Tegra hardware docs; NVIDIA ack on firmware; maintainers' preference on the BAR1-less channel and the `GEM_SYNC` question.

## 9. Risks (ranked)

| # | risk | P | impact | mitigation |
|---|---|---|---|---|
| 1 | HS ACR fails on production-fused silicon with opaque mailbox codes | H | W3 stalls | fuse/dbg facts first (L7-0); diff against nvgpu on the same board; keep the PIO/non-secure path for unfused parts; ask NVIDIA (section 8) |
| 2 | coherency model wrong (stale data, silent corruption) | M-H | W2/W5/W6 | D3 with explicit A/B test on CE/PMU DMA read-back; keep B as fallback; CTS `memory.*coherent*` |
| 3 | virtual BAR2 VM harder than estimated | M | +5 pd | build on `gp100_vmm` with a no-CPU-window instobj mode; isolate in `bar/gv11b.c` |
| 4 | NVIDIA's licence reading wrong or withdrawn | L-M | no distribution of firmware | keep fetch-at-build fallback; ask NVIDIA; no blobs in git |
| 5 | upstream moves (7.4+): nvkm API changes again (runl/chan, vmm fixes) | H | rebase cost 2-5 pd/release | small patches, develop against 6.18.63, test-apply on 7.3.x each month (`tools/build.sh`) |
| 6 | Tegra194 SoC revision differences (T194 A01 errata) | M | W4 | read boot0 rev; gate workarounds as nvgpu does |
| 7 | no interrupt on nonstall line -> fences hang | M | W5 | request both IRQs in W2; test with CE semaphore release |
| 8 | single-engineer bus factor, hardware access contention (board is shared) | H | stall | every WP is shippable alone; read-only probes batched |
| 9 | NVK Tegra support lags (Mesa side) | M | W6 | work upstream with Faith/Aaron; keep the nvkmd_nvgpu route (M2) as the working compute path meanwhile |
