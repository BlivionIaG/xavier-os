# 04 - UAPI for NVK, Tegra platform glue, clocks/power, display (GV11B / Xavier)

Scope: what NVK needs from the nouveau DRM UAPI on GV11B (chipset 0x15b), what the Tegra194
platform glue (clk/reset/power-domain/DT/IRQ/IOMMU) must do, and the display path.
FIFO/MMU/BAR/GR/secboot internals are owned by the peer notes; they are only referenced where the UAPI
depends on them.

Conventions: nouveau paths are relative to `drivers/gpu/drm/nouveau` in Linux **6.18.63** (`/tmp/gv/k`).
`nvgpu:` = `/tmp/gv/nvgpu/drivers/gpu/nvgpu` (L4T R36.5 OE4T). `mesa:` = Mesa `main` read from gitlab raw
(Nov 2026, "26.2-era"). Anything not read directly is tagged **[INFERENCE]**.

## 1. What mainline nouveau 6.18.63 has today

### 1.1 UAPI surface (chip-agnostic part - already sufficient for NVK)
- Version: `DRIVER_MAJOR/MINOR/PATCHLEVEL` = 1.4.0 (`nouveau_drv.h:11-13`). Mesa needs >= 0x01000301
  (`mesa:src/nouveau/winsys/nouveau_device.c`). The 1.4.1-1.4.3 gates (transfer queue, compression, video) are
  Turing+ features, irrelevant to Volta.
- Ioctl table `nouveau_drm.c:1266-1283`: GETPARAM, CHANNEL_ALLOC/FREE, GEM_NEW/PUSHBUF/CPU_PREP/CPU_FINI/INFO,
  VM_INIT, VM_BIND, EXEC, SVM_INIT/BIND, all `DRM_RENDER_ALLOW`. `driver_stub` features (`:1329-1359`):
  `GEM | SYNCOBJ | SYNCOBJ_TIMELINE | GEM_GPUVA | MODESET | RENDER`. NVK also needs the NVIF ioctl
  (`DRM_NOUVEAU_NVIF`) - present.
- `DRM_NOUVEAU_GET_ZCULL_INFO` is NOT in the 6.18 uapi header; Mesa tolerates its failure. No `exec_error`/
  "device lost" ioctl either; NVK uses an empty EXEC + `-ENODEV` (`nouveau_exec.c:379-380`).
- GETPARAM (`nouveau_abi16.c:246-334`): CHIPSET_ID = `info.chipset`; PCI_VENDOR/DEVICE return 0 and BUS_TYPE=3 for
  `NV_DEVICE_INFO_V0_SOC` (`:262-272`, platform device is fine); HAS_BO_USAGE=1, HAS_VMA_TILEMODE=1;
  EXEC_PUSH_MAX = `ib_max/2-1` (`nouveau_exec.h:50-58`); GRAPH_UNITS via `nvkm_gr_units` -> `gf100_gr_units`
  = `gpc_nr | tpc_total<<8 | rop_nr<<32` (`nvkm/engine/gr/gf100.c:1161-1171`).
- CHANNEL_ALLOC (`nouveau_abi16.c:337-494`): disables legacy uvmm-less path (`__nouveau_cli_disable_uvmm_noinit`),
  `fb_ctxdma_handle==~0 && tt_ctxdma_handle==NOUVEAU_FIFO_ENGINE_GR` selects the GR engine; creates sched only with
  uvmm. **For `family >= VOLTA` (`:451-457`) it must construct a `VOLTA_DMA_COPY_A` (0xC3B5) object on the channel
  ("abi16CeWar")** - a CE engine with that class is therefore mandatory on GV11B or CHANNEL_ALLOC fails.
- VM_INIT (`nouveau_uvmm.c:1831-1904`): `kernel_managed_end <= NOUVEAU_VA_SPACE_END` (= 1<<47, `:35-37`),
  `drm_gpuvm_init`, `nvif_vmm_ctor(... RAW ...)`. NVK passes `{1<<39, (1<<40)-(1<<39)}` (`mesa:nouveau_device.c`).
- VM_BIND/EXEC: every PTE operation uses `PAGE_SHIFT` (`nouveau_uvmm.c:96-166`, `nvif_vmm_raw_map(..., PAGE_SHIFT,
  ...)` at `:166`), so mappings are host-page-sized (4K on a 4K kernel) and `nvkm_uvmm_page_index`
  (`nvkm/subdev/mmu/uvmm.c:330-351`) requires 12 to be a `vmm->func->page` entry. VMM classes accepted by
  `nouveau_uvmm_vmm_map` (`:147-164`): GF100/GM200/GP100; `nouveau_cli_init` (`nouveau_drm.c:236-325`) tries GP100
  (0x8000c00d) -> GM200 -> GF100. Sparse = VALID_FALSE+VOL (`vmmgp100.c:162-167`) - same encoding as nvgpu
  (`gmmu_gp10b_fusa.c:208-231`). EXEC rejects non-uvmm clients and `chan->user.oclass < NV50_CHANNEL_GPFIFO`
  (`nouveau_exec.c:366-383`).
- GEM: `nouveau_gem_new` (`nouveau_gem.c:232-296`): NO_SHARE needs uvmm; kind = `(tile_flags&0xff00)>>8`
  validated by `nvif_mmu_kind_valid` (`nouveau_bo.c:211-342`) against `gm200_mmu_kind`
  (`nvkm/subdev/mmu/gm200.c`). VM_BIND `op->flags & 0xff` carries the PTE kind into
  `gf100_vmm_map_v0.kind` (`nouveau_uvmm.c:158`); `vol=1` for all non-VRAM (`:152-155`).
  dma-buf import (`nouveau_prime.c:39-60`): `nouveau_bo_alloc(GART, tile_mode=0, tile_flags=0)` - kind is
  supplied at VM_BIND time, so imported scan-out buffers can carry any kind.

### 1.2 Device identification
- `nvkm/engine/device/base.c`: card_type switch keyed on `chipset & 0x1f0` (`:3215-3249`): `0x130` -> GP100,
  `0x140` -> GV100, `0x160` -> TU100; **no `0x150` case** (card_type stays 0 -> `family=0` in
  `device/user.c:135-157`). The chip table has `case 0x13b` (`:3337`) and `0x140` (`:3338`) but **no `0x15b`**;
  unknown ids hit "unknown chipset" / `-ENODEV` (`:3371-3375`).
- `nv13b_chipset` (`:2277-2299`, GP10B) = acr, bar `gm20b_bar_new`, bus, fault `gp10b_fault_new`, fb
  `gp10b_fb_new`, fuse, imem `gk20a_instmem_new`, ltc `gp10b_ltc_new`, mc `gp10b_mc_new`, mmu `gp10b_mmu_new`,
  pmu `gp10b_pmu_new`, privring, timer, top, ce `gp100_ce_new`, dma, fifo `gp100_fifo_new`, gr `gp10b_gr_new`, sw.
  **No clk, volt, therm** subdevs. `nv140_chipset` (`:2301-2334`) = GV100 (PCI; vfn, gsp/ce mask 0x1ff ...).
- `device/user.c:101-170`: platform -> `NV_DEVICE_INFO_V0_SOC` (`:125-126`), `GV100` -> `VOLTA` (`:147`),
  `ram_size=ram_user=0` when `fb->ram` is NULL (`:161-166`; Tegra has no ram object - NVK asserts
  `vram_size_B==0` for SOC, see 2.1).

### 1.3 Memory types / coherency
- `nvkm_mmu_host` (`nvkm/subdev/mmu/base.c:277-312`): the coherent-cached host type exists only
  `if (device->func->cpu_coherent)` (`:306-308`). Tegra sets `.cpu_coherent = false`
  (`nvkm/engine/device/tegra.c:243`), leaving only {cached-noncoherent, uncached+coherent}. Then
  `nouveau_drm_use_coherent_gpu_mapping()` (`nouveau_drv.h:318-322`) is false -> `nvbo->force_coherent = true`
  for COHERENT-domain BOs (`nouveau_bo.c:234-244`) and `nouveau_sgdma.c:66-86` maps them write-combined
  (`ttm_write_combined`); `nouveau_bo_sync_for_device/cpu` (`nouveau_bo.c:692-762`) skip when `force_coherent`.
  `nouveau_ttm_init_host` (`nouveau_ttm.c:159-178`) needs both a coherent and a non-coherent host type.
- Host target selection: `mem.c:157-161` -> `NVKM_MEM_TARGET_HOST` if the type is COHERENT else `NCOH`.
  VMM aperture maps: `gf100_vmm_aper` (`vmmgf100.c:324-333`): HOST->2, NCOH->3, VRAM->0 (PTE `aper<<1` ->
  0x4 sys_mem_coh / 0x6 sys_mem_ncoh, `vmmgp100.c:480-483`); **`gk20a_vmm_aper` (`vmmgk20a.c:26-33`) returns 0 for
  NCOH only** - i.e. gp10b writes "aperture 0" because on GP10B DRAM is "video memory".
- The sysmem-aperture preparatory series (Reding, Sep 2019 "Preparatory work for GV11B", 0/6..6/6) is NOT in 6.18
  (`nvkm_memory_aperture` absent, `gk20a_vmm_aper` still the only gp10b aper hook).
- Pending newer-tree commit "drm/nouveau: Use write-combined maps for coherent" (Faith Ekstrand/Aaron Kling,
  applied by Danilo, `774b73428e6e`, drm-misc-fixes, Sep 2026) fixes the Tegra SIGBUS (uncached == Device memory
  on arm64 -> unaligned userspace access faults; nouveau issue 452). 6.18.63's `nouveau_sgdma.c` already has the
  `force_coherent || agp.bridge -> WC` form. [INFERENCE] 6.19+ trees need the same check.

### 1.4 Tegra platform glue
- `nouveau_platform.c:44-75`: `gk20a` (iommu_bit 34, vdd), `gm20b` (34, vdd, ref clk), `gp10b` (36, no vdd,
  "power provided by generic PM domains"). OF table has gk20a/gm20b/gp10b only - **no `nvidia,gv11b`**. The platform
  driver has no `.pm` ops (`:80-87`): no system-suspend or runtime-PM hooks. `nouveau_pmops_runtime()`
  (`nouveau_drm.c:1108`) is false for platform devices.
- `nvkm_device_tegra_new` (`tegra.c:246-338`): `devm_reset_control_get("gpu")`; `devm_clk_get("gpu")`
  (`clk_set_rate(ULONG_MAX)` if rate==0); `clk_ref` only if `require_ref_clk`; `devm_clk_get("pwr")` mandatory;
  `dma_set_mask(DMA_BIT_MASK(iommu_bit))`; `power_up` (`:31-79`): enable gpu/ref/pwr clocks,
  `clk_set_rate(clk_pwr, 204000000)` (return ignored), reset pulse + `tegra_powergate_remove_clamping(3D)` only
  `if (!pdev->dev.pm_domain)`. IOMMU domain setup `nvkm_device_tegra_probe_iommu` (`:101-168`) only if
  `iommu_bit && device_iommu_mapped`. IRQ (`:219-225`): only `"stall"` is requested; DT also has `"nonstall"`.
  The T194 `"fuse"` clock is never enabled (no `clk_fuse` member in `nvkm/core/tegra.h`).
- Not in 6.18.63: `nvkm/subdev/clk/gp10b.c` (only gk20a.c/gm20b.c exist), devfreq, fuse clock handling. Pending on
  the list: (i) Aaron Kling Aug 2025 v2 "Support reclocking on gp10b" - 13 pstates 114750..1300500 kHz,
  `clk_set_rate(tdev->clk, rate*GK20A_CLK_GPC_MDIV)` on the BPMP gpcclk; (ii) Kling Sep 2025 v2 "Support devfreq for
  Tegra" (PMU idle counters 0x10A508.., author states offsets valid for gk20a/gm20b/gp10b/gv11b); (iii) Sasha Levin
  Oct 2026 v2 6/6 "Keep the fuse clock enabled while the GPU is powered" (`devm_clk_get_optional("fuse")`).
- DT (`arch/arm64/boot/dts/nvidia/tegra194.dtsi:2796-2828`): `gpu@17000000` `compatible="nvidia,gv11b"`; reg
  0x17000000/0x1000000 (BAR0) + 0x18000000/0x1000000 (BAR1); IRQs SPI 70 "stall", SPI 71 "nonstall"; clocks
  `BPMP GPCCLK(41), GPU_PWR(42), FUSE(40)` = "gpu","pwr","fuse"; reset `TEGRA194_RESET_GPU`(19) "gpu"; `dma-coherent`;
  `power-domains = <&bpmp TEGRA194_POWER_DOMAIN_GPU(27)>`; 12 interconnects `NVL1R..NVL4W` (0xb8..0xe8).
  **No `iommus`** (while `TEGRA194_SID_GPU` = 0x10 exists in `tegra194-mc.h`). Binding
  `Documentation/devicetree/bindings/gpu/nvidia,gk20a.yaml` already allows `nvidia,gv11b` (power-domains required,
  12 interconnects, clocks gpu/pwr/fuse).

### 1.5 Display
nouveau has no GV11B display engine (`nouveau_display_create` -> `nvif_disp_ctor` fails -> `num_crtc=0`, "no
display hw"). KMS is tegra-drm (`tegra194_dc_soc_info`: block-linear + **sector layout** + nvdisplay,
`drivers/gpu/drm/tegra/dc.c` ~3041; `hub.c:55-75` advertises LINEAR + 16BX2_BLOCK(0..5) with/without
`DRM_FORMAT_MOD_NVIDIA_SECTOR_LAYOUT`, comment "GPU sector layout only supported on Tegra194"; `plane.c:107-130`
rejects sector layout where unsupported, single-plane formats only) [v6.18 read via GitHub raw].

## 2. What GV11B / NVK need

### 2.1 NVK-side contract (mesa)
- Identification: `NV_DEVICE_V0_INFO` (chipset, `ram_user`, platform->`NV_DEVICE_TYPE_SOC`); PCI id = 0 -> name from
  `info.name`. `sm_for_chipset(>=0x14b)=72`, `mp_per_tpc=2 (>=0x140)`, `max_warps_per_mp(72)=64`,
  `max_blocks_per_mp=32`, smem configs {0,8,16,32,64,96}K (SM>=70). Vulkan 1.3 for `cls_eng3d < TURING_A`
  (`nvk_physical_device.c:73-79`); `nvk_is_conformant()` false for non-DIS (`:86-93`, "Tegra not supported");
  ASTC/ETC only on `SOC && cls_eng3d >= KEPLER_C` (`:107`). `nvkmd_nouveau_pdev.c`: accepts
  `DRM_BUS_PLATFORM` whose compatible starts with "nvidia," (so `nvidia,gv11b`); requires VM_BIND +
  syncobj; `bind_align_B = OS page`; `nc_atom_size_B = util_cache_granularity()`.
- Channel (`nouveau_context.c`): `CHANNEL_ALLOC{fb=0xffffffff, tt=NOUVEAU_FIFO_ENGINE_GR}`, then NVIF SCLASS
  (<=16 classes) and picks by low byte: 0xb5 copy, 0x2d 2D, 0x97 3D, 0x40|0x39 M2MF, 0xc0 compute -> on Volta the
  channel must expose **0x902D, 0xA140, 0xC397, 0xC3C0, 0xC3B5** (matches `gv100_gr` sclass
  `nvkm/engine/gr/gv100.c:309-313` + `gv100_ce`). `gp10b_gr` exposes the Pascal numbers only (0xC097/0xC0C0) - the
  GV11B GR object must advertise the Volta classes; nvgpu agrees (`include/nvgpu/class.h:65-83`: 0xC36F GPFIFO_A,
  0xC397 VOLTA_A, 0xC3C0, 0xC3B5).
- Submit (`nvkmd_nouveau_ctx.c`): `EXEC` with `drm_nouveau_exec_push{va,va_len,NO_PREFETCH}`, <= 256 syncs,
  push < 1<<23, 4-byte aligned. VA heap [4096, 1<<38) + replay heap, kernel reservation from 1<<39
  (`nvkmd_nouveau_va.c`). Sparse regions: `VM_BIND MAP|SPARSE`, UNMAP twice.
- Memory (`nvkmd_nouveau_mem.c`): on SOC, coherent maps only via `NOUVEAU_GEM_DOMAIN_COHERENT` (or
  `NVK_DEBUG=force_coherent`); LOCAL placement -> GART when `vram_size_B==0`. `nvk_queue.c:333`
  `assert(event_heap.mem_flags & NVKMD_MEM_COHERENT)` - the event heap hard-requires a working COHERENT BO.
  Query pools on SOC use ALIGNED_INTERLEAVED + stride = `nc_atom_size_B` (`nvk_query_pool.c:122-159`).
- Tiling: NIL picks `GOBType::TegraColor` for non-depth formats when `SOC && FERMI_A <= cls_eng3d < TURING`
  (`nil/tiling.rs:120-160`); modifiers `SectorLayout::TegraK1=0 / Desktop=1` (`nil/modifiers.rs`). WSI:
  `supports_scanout=false`, modifiers iff `HAS_VMA_TILEMODE` (`nvk_wsi.c`).
- Cache maintenance (Mesa issue 14105 tracker; nouveau issues 452/453; MR 33959, 37803, 37824): NVK flushes CPU
  caches from userspace on AArch64 (DC CVAC/CIVAC); 32-bit userspace has no way to do that -> kernel needs a
  `BO_SYNC`-style ioctl taking BO+range (issue 453; reference design: Panfrost/Panthor `BO_SYNC`, patchwork
  155990). Reason: the legacy submit path flushed BOs on the validation list (`nouveau_bo_sync_for_device`), but
  VM_BIND/EXEC only validates on (re)placement, never per submit. Issue 452: coherent-map SIGBUS (see 1.3).

### 2.2 GV11B hardware/nvgpu facts that shape the UAPI
- Id: `NVGPU_GPUID_GV11B = 0x15B` (`include/nvgpu/gk20a.h:1075`) = boot0 arch 0x15 / impl 0xb -> nouveau chipset 0x15b.
- Usermode doorbell at BAR0 `0x810000`, class 0xC361 (`include/nvgpu/hw/gv11b/hw_usermode_gv11b.h`:
  `usermode_cfg0_r=0x00810000`, `notify_channel_pending=0x00810090`) = same as nouveau `gv100_vfn`
  (`nvkm/subdev/vfn/gv100.c:28`: `{0x810000,0x10000, VOLTA_USERMODE_A}`). `nouveau_accel_init`
  (`nouveau_drm.c:529-534`) does `nvif_user_ctor("drmUsermode")` for family >= VOLTA and, on failure, returns
  BEFORE creating the GR/CE channel (-> `drm->channel` NULL -> CHANNEL_ALLOC `-ENODEV`, `nouveau_abi16.c:351`).
  So GV11B needs a vfn-like usermode provider but not the GV100 vfn interrupt tree [INFERENCE: GV11B routes
  interrupts via classic MC `gp10b_mc`, like `hal_gv11b.c`'s mc ops; owned by MemFifoCore peer].
- No BAR1: `gv11b_mm_is_bar1_supported() == false` (`hal/mm/mm_gv11b_fusa.c:90-94`); Reding's Nov-2019 RFC says the GV11B
  "is DMA coherent and therefore doesn't need BAR1" and builds a BAR1-less FIFO channel variant.
  nouveau Tegra still reserves BAR1 WC in `nouveau_ttm_init` (`nouveau_ttm.c:315-325`) and nv13b uses `gm20b_bar`.
- Apertures (nvgpu `hw_gmmu_gv11b.h:115-124`): video 0x0, **sys_mem_coh 0x4, sys_mem_ncoh 0x6**, vol 0x8, kind<<24
  (word 1). `gv11b_tegra_platform.honors_aperture = true` (`os/linux/platform_gv11b_tegra.c`), so
  `nvgpu_aperture_mask_raw` (`common/mm/nvgpu_mem.c:37-66`) does NOT collapse sysmem to vidmem as on GP10B. If DT has
  `dma-coherent` (`module.c:1826-1828`, `of_dma_is_coherent`) nvgpu sets `NVGPU_USE_COHERENT_SYSMEM`
  + `NVGPU_SUPPORT_IO_COHERENCE`; PMU inst-block target then uses sys_coh (`hal/pmu/pmu_gv11b.c:165-173`).
  => on GV11B the PTE aperture must be 0x4/0x6, never 0 (gk20a_vmm_aper). The nouveau page tables for 2M/64K pages
  are the gp10b host-capable form (`SxHC`), not gv100's `SVxC` (`vmmgv100.c`), so a gv11b VMM = gv100 PDE format
  + gp10b page flags + `gf100_vmm_aper`-style aper (peer MemFifoCore owns).
- IOMMU: nvgpu ORs `1<<36` into the phys address when `nvgpu_iommuable()` (`common/mm/nvgpu_mem.c:99-100`;
  `GP10B_MM_IOMMU_BIT=36`, `hal/mm/gmmu/gmmu_gp10b_fusa.c:36-43`, "36th bit = l3_alloc or iommu bit"), DMA mask
  `DMA_BIT_MASK(38)` (`platform_gv11b_tegra.c:307`). So `iommu_bit = 36` (GP10B pattern) is the right value for
  nouveau's `nvkm_device_tegra_func`. GV11B VA width: 49 bits in nvgpu (`gmmu_gp10b_fusa.c:318-325` pde3 hi_bit 48);
  NVK only needs < 1<<40, uvmm caps at 1<<47 - OK.
- Clocks/power (nvgpu `platform_gv11b_tegra.c`): `ptimer_src_freq=31.25 MHz`, `ch_wdt_init_limit_ms=5000`,
  `railgate_delay_init=500`, `can_railgate`, `devfreq_governor="nvhost_podgov"`, `unified_memory`,
  `secure_buffer_size=667648`; railgate/unrailgate via `gp10b_tegra_clks_control` + BWMGR EMC floor; fuse clock listed
  in DT. nvgpu's "reset" is the BPMP `TEGRA194_RESET_GPU` (`devm_reset_control_get`, `module.c:1904`).
  nvgpu requests BOTH "stall" and "nonstall" lines (`module.c:1838-1870`).
- Device-tree compat: `module.c` `tegra_gk20a_of_match` includes `nvidia,gv11b` -> `gv11b_tegra_platform`.

## 3. GAP TABLE

Person-days (pd) = one engineer who knows nouveau, excluding board bring-up waiting time. "peer" = number owned
by another analysis file; included here only as dependency.

| # | component | nouveau base to reuse | GV11B delta | work needed | risk | pd |
|---|-----------|-----------------------|-------------|-------------|------|----|
| 1 | chipset 0x15b classification | `nv13b_chipset` (base.c:2277) + `nv140` classes; `case 0x140` (base.c:3240) | `chipset&0x1f0 == 0x150` unhandled; no `0x15b` table entry | add `case 0x150: card_type = GV100`; `nv15b_chipset` (no vfn/gsp/disp/devinit/bios; keep fifo/gr/ce/mmu from peers); name "GV11B"; `info.family=VOLTA` then flips `nvif_user_ctor`, `gv100_fence`, CE WAR (all desired) | L | 0.5 |
| 2 | platform match | `gp10b_platform_data` (nouveau_platform.c:63-75) | new compat `nvidia,gv11b` | `gv11b_platform_data{.iommu_bit=36,.require_vdd=false,.require_ref_clk=false}`; OF entry; no Kconfig change (`ARCH_TEGRA` already) | L | 0.25 |
| 3 | clocks/reset/power-domain | `nvkm_device_tegra_new/power_up` (tegra.c:246-338,31-79) | 3 BPMP clocks (gpu/pwr/fuse), reset `gpu`, genpd 27; `clk_set_rate(pwr,204M)` on BPMP `GPU_PWR` unverified | add `clk_fuse` (take Levin 6/6 patch), keep reset pulse skipped under genpd, check return of `clk_set_rate(clk_pwr)`; confirm `pm_domain` is attached before `power_up` (genpd powers on at probe attach) | M | 1 |
| 4 | SMMU / DMA mask | `nvkm_device_tegra_probe_iommu` (tegra.c:101-168) | DT has no `iommus`; SID 0x10 exists; nvgpu mask 38, iommu bit 36 | add `iommus = <&smmu TEGRA194_SID_GPU>` (DT, upstream) ; verify iommu path vs bypass; mask 36 is sufficient for 32 GB DRAM at 0x8_0000_0000 [INFERENCE] | M-H | 1-3 |
| 5 | host coherency & PTE aperture | `nvkm_mmu_host` (mmu/base.c:277), `gf100_vmm_aper`, `gk20a_vmm_aper` | HW is IO-coherent (`dma-coherent`); PTE aper must be 0x4 (coh) / 0x6 (ncoh); `gk20a_vmm_aper`=0 is wrong; `cpu_coherent=false` (tegra.c:243) hides the coherent type | set `.cpu_coherent = dev_is_dma_coherent(dev)` (see 6.2), unmerged Reding aperture series (`nvkm_memory_aperture`) + gv11b vmm; ensure instmem/fifo/falcon DMA targets use HOST vs NCOH consistently (gk20a instmem returns NCOH only, `instmem/gk20a.c:118`) | H | 3 (peer MemFifoCore: +, not counted) |
| 6 | BAR1 absence | `gm20b_bar`; Reding RFC "BAR1 optional" | no BAR1; VRAM_BAR_SIZE param is `resource_size(BAR1)` | BAR-less path in fifo chan/ttm init (`nouveau_ttm.c:315-325`); keep GETPARAM from touching BAR1 on SOC (NVK ignores for non-PCI) | M-H | 2 (peer) |
| 7 | GETPARAM / device info | `nouveau_abi16.c:246-334`, `gf100_gr_units` | GRAPH_UNITS must be real: gpc_nr, tpc_total (Xavier 2 GPC? / 4 TPC / 8 SM, **[INFERENCE]**) | verify values from GV11B gr fuses/`gf100_gr` init; `ram_user=0` already | L | 0.5 |
| 8 | usermode doorbell + channel_alloc | `gv100_vfn` user (vfn/gv100.c:28), `nouveau_accel_init` (:529) | doorbell BAR0+0x810000 identical; CE WAR requires `VOLTA_DMA_COPY_A` | provide usermode object for GV11B (vfn-lite); CE class 0xC3B5 on the channel (gv100_ce); gv100_fence works | M | 1.5 |
| 9 | GR object classes | `gv100_gr` sclass (gr/gv100.c:309) | GV11B GR must advertise 0x902D/0xA140/0xC397/0xC3C0 | reuse sclass table from gv100_gr in the gv11b gr (peer GrNetlist) | L | 0.25 |
| 10 | VM_INIT / VM_BIND raw VMM | `gp100_vmm_new_` (vmmgp100.c:603), uvmm.c, `nouveau_uvmm.c` | PTE flags: gp10b host-capable large pages, sparse VOL, kind in bits 56+ (gp100) / 24 of word1 (nvgpu naming) | expose VMM class 0x8000c00d from gv11b mmu; 4K page entry must be `SVHx`-like; **no uapi change** | M | 2 |
| 11 | EXEC / syncobj / fence | `gv100_fence_create`, `nouveau_exec.c` | fence = GPU semaphore + doorbell; completion IRQs | nonstall IRQ (row 12); WFI/semaphore release; verify `exec_error` absence ok | M | 2 |
| 12 | IRQ lines | `nvkm_device_tegra_irq` (tegra.c:219-225) | DT "stall"(70) + "nonstall"(71); `gp10b_mc.intr_nonstall=true` | request both lines and route nonstall to `nvkm_intr` (fence/uevent) or prove stall alone suffices | M-H | 1 |
| 13 | cache maintenance for VM_BIND | `nouveau_bo_sync_for_{device,cpu}` (nouveau_bo.c:692-762) | issues 452/453; AArch64 userspace flush exists | (a) if `cpu_coherent=true` (row 5) no flush needed; (b) else add `DRM_NOUVEAU_GEM_SYNC`(BO,offset,len,TO_DEVICE/FROM_DEVICE) for 32-bit userspace; bump minor to 1.4.x | M-H | 2-3 |
| 14 | GEM kinds / tiling | `gm200_mmu_kind` (mmu/gm200.c:30) | Volta kind table = same GM200 table? plus TEGRA_RAW kind? | verify kind table vs `hw_gmmu_gv11b.h`; NIL TegraColor vs sector layout (Q4) | M | 1 |
| 15 | clk subdev / reclock | Kling `gp10b_clk` (pending), `gk20a_clk` | BPMP gpcclk is the only knob; no PMU DVFS; max rate 1377 MHz? **[INFERENCE]** | add `nvkm/subdev/clk/gv11b.c` `nv_clk_src_gpc` + pstates from board `clk_summary`; set default pstate to a safe mid rate | M | 2 |
| 16 | devfreq / railgate / PM | Kling devfreq (pending, PMU counters 0x10A508) | no `.pm` in platform driver; PMU counters need PMU/ELPG state | optional: runtime-PM + suspend/resume; v1 may keep GPU always-on (genpd) | L | 3-5 (defer) |
| 17 | thermal/voltage | none (nv13b has none) | BPMP/SOC_THERM own it; no vdd regulator | none; do not add `therm`/`volt` subdevs | L | 0 |
| 18 | DT | `tegra194.dtsi:2796-2828`, binding gk20a.yaml | missing `iommus`; fuse clock consumption | upstream DT patch (iommus); local overlay for tests | L | 0.5 |
| 19 | NVK identification | `device/user.c:101-170`; mesa `nouveau_device.c` | none beyond rows 1,7 | check `vulkaninfo`: deviceName, 1.3, `NV_DEVICE_TYPE_SOC`, no vram heap | L | 0.5 |
| 20 | display (PRIME) | `nouveau_gem_prime_import_sg_table` (nouveau_prime.c:39), tegra-drm | no nouveau KMS; modifier/sector-layout + cache coherency of scan-out | see section 6.3 | M-H | see W7 |

## 4. Open questions (board or NVIDIA only)
- Q1 `dma-coherent` semantics: does every GV11B DMA (PTE aperture 0x4) snoop CPU caches, and does a PTE with
  aperture 0x6 bypass them? What does the GPU do with aperture 0x4 on Xavier given SCF/L3? (nvgpu only encodes the
  flag; the Linux `nvgpu_mem` aperture choice file is not in the mirror).
- Q2 Is the GPU behind the Tegra194 SMMU on mainline (SID 0x10)? DT has no `iommus`; with
  `arm-smmu.disable_bypass=1` unmatched SIDs fault. Does bit 36 still mean "IOMMU on" (nvgpu says yes,
  `nvgpu_mem.c:99`)?
- Q3 Does BPMP accept `clk_set_rate(gpu_pwr, 204 MHz)` and what rates can `gpcclk` take (steps, max under the
  current nvpmodel)? Is the fuse clock needed for GPU register reads or only for fuse access?
- Q4 Which sector layout does GV11B produce (Tegra-K1 `TegraColor` vs "desktop")? NIL assumes TegraColor for all
  SOC < Turing; tegra-drm T194 exposes both, and its comment says GPU sector layout exists on T194 only.
- Q5 Is the nonstall interrupt required for fences/uevents, and which MC enable register gates it
  (`gp10b_mc` single-line IRQF_SHARED model)?
- Q6 ASTC/ETC hardware support on GV11B (NVK advertises it for SOC >= KEPLER_C), `TEGRA_RAW` kind semantics.
- Q7 Can CPU-cached coherent mappings (WB) of BOs be used safely by NVK (event heap, query pools) once
  `cpu_coherent` is true? Which NVK paths assume non-coherent SOC and add redundant flushes?
- Q8 Does genpd power-up of domain 27 deassert the GPU reset and release clamps (so the `!pm_domain` branch in
  `power_up` can be skipped)? Does BPMP require the pwr/fuse clocks at specific rates before BAR0 reads?
- Q9 Does the GPU keep its state across BPMP power-gating (needed for any future runtime PM)?

## 5. Test methods per item (no board access now)
- Row 1: log `nvkm_device_ctor` boot0; expect `(boot0 & 0x1ff00000)>>20 == 0x15b`; `NvChipset=0x15b` is the test
  override for the pre-table state; `cat /sys/class/drm/renderD128/device/uevent` -> `OF_COMPATIBLE_0=nvidia,gv11b`.
- Row 2/3: dmesg `nouveau 17000000.gpu: NVIDIA GV11B`; `cat /sys/kernel/debug/clk/clk_summary | grep -E 'gpc|pwr|fuse'`
  before/after probe; `cat /sys/kernel/debug/pm_genpd/pm_genpd_summary` -> domain 27 active; log `clk_get_rate`
  for all 3 clocks; read BAR0 0x000000 (BOOT_0) before and after `clk_prepare_enable` to detect the fuse requirement.
- Row 4: `ls /sys/devices/platform/17000000.gpu/iommu_group`, `dmesg | grep -i smmu`; module param to bypass;
  DMA test: write pattern to a GEM BO, read via GPU copy (CE) and compare.
- Row 5/13: `dEQP-VK.memory.zero_initialize_device_memory.clear_buffer.indirect_buffer_1` (repro of issue 452),
  `dEQP-VK.memory.*coherent*`; log `info.platform`, `nvkm_mmu` type list (`nvkm_mmu_host` prints types: add
  `nvkm_debug`), aperture bits read back from the PDE/PTE dump (`NvDebug=mmu=debug`).
- Row 7: `nouveau_ws` via `vulkaninfo --summary` + `NVK_DEBUG=` prints; or `drm_nouveau_getparam` GRAPH_UNITS ->
  expect gpc/tpc consistent with GR fuse dump (log `gpc_nr`, `tpc_total`).
- Row 8/9: Mesa `nouveau_ws_context_new` sclass dump (6 classes: 0x902D,0xA140,0xC397,0xC3C0,0xC3B5 + chan); log
  `nvkm_usermode` object creation; ring doorbell offset 0x810090 with GPFIFO put.
- Row 10: crucible/`vkcube` is not required; use `NVK_DEBUG=push_dump` + CPU readback through a compute shader
  (vecadd) writing to a VM_BIND'd BO; sparse test `dEQP-VK.sparse_resources.buffer.*`.
- Row 11/12: `cat /proc/interrupts | grep -i gpu` (stall=70, nonstall=71 counters); `vkWaitForFences` loop for 1e5
  submissions; check `gpu_sched` timeout log (`job timeout, channel %d killed`, `nouveau_exec.c:189`).
- Row 14: crucible `re.nvidia-gob.2d.r32` (reverse-engineer sector order) against NIL TegraColor/Desktop tables.
- Row 15: on the **L4T** system (old kernel): `cat /sys/devices/gpu.0/devfreq/17000000.gpu/available_frequencies`;
  mainline: `cat /sys/kernel/debug/clk/gpcclk/clk_rate` while NVK runs a 10 s compute loop at fixed pstate.
- Row 19/20: `vulkaninfo --summary`, `kmscube`/Wayland compositor with dmabuf imports; `drm_info` shows tegra-drm planes
  with the sector-layout modifiers.

## 6. Analysis by requested topic

### 6.1 (a) NVK UAPI features -> mainline code path on GV11B
| NVK feature | mainline path | GV11B blocker |
|---|---|---|
| NVIF device info/sclass/subchannel NEW | `nvkm_udevice_info` (user.c:73-171), uchan sclass | rows 1, 9 |
| VM_INIT (kernel reserve 1<<39..1<<40) | `nouveau_uvmm_ioctl_vm_init` (:1831) -> `nvif_vmm RAW` | gv11b VMM class (row 10) |
| VM_BIND MAP/UNMAP/SPARSE, 4K | `nouveau_uvmm.c:96-166` (`PAGE_SHIFT`) | page table 12-bit `SVHx` (row 10) |
| EXEC + timeline syncobj | `nouveau_exec.c:359-` + `gv100_fence` | doorbell (row 8), IRQ (row 12) |
| GEM_NEW(GART, COHERENT, kind) | `nouveau_gem_new`, `nouveau_bo_alloc` | aperture (row 5), kind (row 14) |
| GEM_CPU_PREP/FINI | `nouveau_gem_ioctl_cpu_prep` -> TTM wait + `sync_for_cpu` | row 13 |
| dma-buf import/export | `drm_gem_prime_*`, `nouveau_prime.c:39` | row 20 |
| GETPARAM set | `nouveau_abi16.c:246-334` | row 7 |

### 6.2 Tegra cache maintenance (issues 14105 / 452 / 453)
Two independent defects, one decision. (i) 452: uncached CPU maps = Device memory on arm64 -> SIGBUS on unaligned
access; already WC in 6.18.63's `nouveau_sgdma.c`; confirm in the final base tree (`774b73428e6e`). (ii) 453: no
kernel-side flush for VM_BIND BOs; 32-bit userspace unaffected only if flush is available. Since `dma-coherent`
makes arm64 `dma_sync_*` no-ops for this device (it is IO-coherent per DT), the clean options are: A) declare the
host as coherent (`nvkm_device_func.cpu_coherent = dev_is_dma_coherent(&pdev->dev)`, tegra.c:243) **and** make
the GV11B PTEs use `aper=2` (0x4) for HOST targets - then `nouveau_drm_use_coherent_gpu_mapping()` is true,
`force_coherent` is false, BOs are normal WB-cached and neither 452 nor 453 applies; NVK's `COHERENT` flag becomes a
no-op. B) keep NCOH (aper 3 -> 0x6) + WC maps + new `GEM_SYNC` ioctl. nvgpu evidence supports A for the whole
GPU (inst blocks, PMU, buffers use sys_coh when DT `dma-coherent`) but only Q1 (board) can confirm. A is cheaper
(~0 uapi); B is required for non-coherent boards and 32-bit userspace. Recommendation: A first, keep B as fallback.

### 6.3 (e) Display (short)
NVK WSI: `supports_scanout=false` -> render offscreen, present via X11/Wayland dma-buf (PRIME) to a compositor
on tegra-drm (`nvkm` has no KMS; `display_fd` = nouveau primary node, no CRTCs). nouveau side is import/export only
(`nouveau_gem_object_pin` pins to GART; every GV11B BO is sysmem). Kernel work: none structural; modifier
agreement NVK<->tegra-drm (`DRM_FORMAT_MOD_NVIDIA_16BX2_BLOCK(n)` +/- `SECTOR_LAYOUT`, `hub.c:55-75`) depends on
Q4; scan-out buffers may need NCOH PTEs if the display engine does not observe GPU writes held in SCF [INFERENCE].

### 6.4 (f) UAPI risks and estimates
Risks: R1 [H] aperture/coherency (Q1, row 5); R2 [H] SMMU/DMA path (Q2); R3 [M-H] nonstall IRQ missing -> fence hangs
(Q5); R4 [M] NIL TegraColor vs GV11B layout (Q4) - misrender, not a crash; R5 [M] CE WAR/usermode ordering in
`nouveau_accel_init` makes CHANNEL_ALLOC `-ENODEV` if any step fails (`nouveau_drm.c:529-534`, `nouveau_abi16.c:351`);
R6 [M] GRAPH_UNITS values -> NVK shader limits (wrong `tpc` -> `max_warps` sizing, hangs); R7 [M] 32-bit userspace
flush missing (453) if option B; R8 [L] DRM minor 1.4.0 enough; R9 [L] GET_ZCULL_INFO absent - tolerated; R10 [M]
no suspend/resume or runtime-PM: GPU stays powered (genpd) and does not survive system sleep [INFERENCE].

- **W5 "channel + compute class + vm_bind"**: rows 1,2,3,8,9,10,11,12,7,14 = 0.5+0.25+1+1.5+0.25+2+2+1+0.5+1 = 10 pd
  for the UAPI plumbing + 4-6 pd NVK vecadd bring-up/bisect on the board => **14-16 pd** (range 10-22), assuming the
  FIFO/MMU/GR/secboot peers deliver bootable engines. Not counted: rows 5,6 (peer MMU/FIFO, 5 pd) and 13 (2-3 pd).
- **W7 "display renderonly" (PRIME to tegra-drm)**: dma-buf import/export validation + modifier agreement 3-4 pd;
  GOB/sector-layout verification with crucible + NIL fix if Desktop 3-5 pd; compositor integration + stale-line/NCOH
  scan-out tests 2-3 pd => **8-12 pd** (range 6-16). Blocked on W5 and Q4.
