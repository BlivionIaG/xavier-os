# 01 - GV11B HS/LS secure boot, ACR, PMU and falcons: gap analysis

Scope: Jetson AGX Xavier GPU (GV11B, chipset 0x15b). Nouveau = Linux 6.18.63, paths relative to
`drivers/gpu/drm/nouveau` (`nvkm/...`). nvgpu = L4T R36.5 OE4T mirror, paths relative to
`drivers/gpu/nvgpu`. Blob parsing was done locally on `/tmp/gv/fw/gv11b/` (nothing copied to the repo).
`[INFERENCE]` = not directly read in source or blob. Estimates are planning numbers, not measurements.

## 0. Headline findings

1. **The ACR runs on the PMU falcon (not SEC2), once, with no bootloader.** `common/acr/acr_sw_gv11b.c:191` (`acr_flcn = g->pmu->flcn`) and `:205` (`bootstrap_owner = FALCON_ID_PMU`). GV11B follows the GM20B/GP10B hosting model but the gp102/gv100 *struct* generation (v1).
2. **No LS-PMU RTOS is needed for GR bring-up.** `support_ls_pmu` has only one assignment in the mirror, `= false` (`common/pmu/pmu.c:217`). With it false, FECS/GPCCS are non-lazy (`acr_sw_gv11b.c:108-177`), so the single HS ACR run bootstraps both. The host then writes `cpuctl_alias` startcpu. The PMU RTOS only matters for ELPG/perfmon.
3. **Prod and dbg ACR images are different code.** 10973 of the 11008 bytes of the secure code region differ. The image must be chosen by SCP debug bit `0x10ac08[20]` (`pmu_gv11b_fusa.c:193`). Nouveau only swaps the signature today.
4. **L4T LS blobs are not in nouveau's formats.** `fecs.bin`/`gpccs.bin` are a raw 16-byte ctxsw-BL descriptor plus 0x100 B of BL code. `*_sig.bin` are 108 B (nouveau's v1 expects a 192 B `lsf_signature_v1` and WARNs on mismatch). Code/data come from the netlist `NET?_img.bin`. A new loader is required but the WPR struct layouts (wpr_header_v1 / lsb_header_v1 / bl_dmem_desc_v2 / acr_desc_v1) already exist in nouveau.
5. **PMU falcon apertures are the GV11B-specific delta.** `gm200_pmu_flcn_bind_inst` hard-codes FBIF idx0 = 4 (local FB). On GV11B (no VRAM) nvgpu derives idx0/idx2 from the PMU inst-block aperture (sysmem). The WPR is firmware-programmed on Tegra and read from `0x100cd4` idx 2/3 (nouveau already does this).

Estimate (acr + pmu falcon + LS loaders, no LS-PMU RTOS): **~20-35 person-days** incl. board debugging. Optional LS-PMU RTOS: +8-15 pd.

## 1. What mainline nouveau 6.18.63 has today

### 1.1 ACR (nvkm/subdev/acr)
- `acr/gp10b.c:28-59`: `gp10b_acr` = Tegra PMU-hosted ACR. `.load = gp10b_acr_load_fwif` (`:30`), `.wpr_alloc = gm20b_acr_wpr_alloc` (`:40`), `gm200_acr_wpr_*` build helpers, `init = gm200_acr_init`. fwif `{0, gm20b_acr_load, &gp10b_acr}` / `{-1, gm200_acr_nofw, &gm200_acr}` (`:48-51`). **No `.bootstrap_falcons`** (so gp10b depends on the LS PMU, see 1.3).
- `acr/gm20b.c`: `gm20b_acr_load` requests `nvidia/<chip>/acr/bl.bin` + `acr/ucode_load.bin` (via `nvkm_firmware_load`); BL desc is `flcn_bl_dmem_desc` **v0** (code_dma_base >>8 + `*_dma_base1`); `gm20b_acr_load_setup` patches only `ucode_blob_base/size` into the **v0** `flcn_acr_desc` (blob_size @0x250). `gm20b_acr_wpr_alloc` (`:33-46`) = `wpr_check` + `nvkm_memory_new(INST, wpr_size)` for the non-WPR blob; the HS ACR copies it into WPR.
- `acr/gm200.c`: `gm200_acr_wpr_check` (`:52-62`) reads FB register `0x100cd4` idx 2/3 and adds `+0x20000` to the limit. `gm200_acr_wpr_layout` (`:~100-168`, 11 `wpr_header` slots). `gm200_acr_init`/`gm200_acr_0` (`:326-340`) with `.bootstrap_falcons = BIT(FECS)|BIT(GPCCS)` (`:338`). `gm200_acr_load_setup` is dGPU style (region_id=1, no_regions=2, read 0xf / write 0xc / client 0x2).
- `acr/gp102.c:66+`: v1 builders (`gp102_acr_wpr_build_lsb`, `wpr_header_v1`, `lsb_header_v1`, `flcn_acr_desc_v1`); `gp102_acr_wpr_layout` adds a 0x100 sub-WPR gap (nvgpu GV11B has none). `acr/gp108.c`: `flcn_bl_dmem_desc_v2` writer. `acr/gv100.c`: SEC2-hosted, not applicable.
- `acr/base.c`: `nvkm_acr_oneinit` (`:214-358`, creates `acr->inst`+`acr->vmm`, passes them to `nvkm_falcon_fw_oneinit` at `:323-353`; **culls LSFWs not in `bootstrap_falcons` when there is no rtos**, `:~275`), `nvkm_acr_load` (`:88-125`, checks WPR registers against `acr->wpr_start/end`), `nvkm_acr_bootstrap_falcons` (`:134-169`: without an rtos it calls `nvkm_acr_reload`, i.e. re-runs the HS ACR), `nvkm_acr_ctor_wpr` (`:396-417`).
- `acr/lsfw.c`: `nvkm_acr_lsfw_load_bl_inst_data_sig` (`:248-322`, expects `bl` = 0x10de bin_hdr + `nvfw_bl_desc`, separate `inst`/`data`/`sig`), `nvkm_acr_lsfw_load_bl_sig_net` (`:324-397`, BL + sig + netlist for code/data, used from tu102), `nvkm_acr_lsfw_load_sig_image_desc[_v1]`.
- `include/nvfw/{acr.h,flcn.h,hs.h,fw.h,ls.h}`: `nvfw_bin_hdr`, `nvfw_hs_header`, `nvfw_hs_load_header`, `nvfw_ls_desc[_v1/_v2]`, `flcn_acr_desc[_v1]`, `wpr_header[_v1]`, `lsb_header[_v1]`, `flcn_bl_dmem_desc[_v1/_v2]`.

### 1.2 Falcon core (nvkm/falcon)
- `falcon/fw.c:214-305` `nvkm_falcon_fw_ctor_hs`: parses the 0x10de bin + `nvfw_hs_header` + `nvfw_hs_load_header`; with `bl == NULL` it is a no-BL image (dma=false, kmalloc'ed copy).
- `falcon/gm200.c`: PIO IMEM `0x180+port*0x10` (aincw BIT24, secure BIT28, data 0x184, tag 0x188), DMEM `0x1c0/0x1c4`; `gm200_flcn_fw_load` (`:248-315`): if `fw->inst == NULL` it does direct PIO (nmem non-secure, imem secure) else binds the inst block; `gm200_flcn_fw_signature` (`:323-342`) swaps prod/dbg *signature* using `.debug` reg; `gm200_flcn_enable` writes `0x084` = PMC id; scrub wait `0x10c & 6`; `gm200_flcn_bind_inst` writes `0x604/0x054/0x090/0x0a4`.
- `falcon/gp102.c:67-80` `gp102_flcn_reset_eng`: toggles **`0x3c0` bit0** and waits for scrub. This is exactly nvgpu's `pwr_falcon_engine` (0x10a3c0) reset.
- `falcon/v1.c:90-100` `nvkm_falcon_v1_start`: uses `0x130` (cpuctl_alias) when cpuctl bit 6 is set. FECS/GPCCS falcons are created at `0x409000`/`0x41a000` (`engine/gr/gf100.c:2642/2649`), PMU at `0x10a000` (`subdev/pmu/base.c:144-145`). All three bases match nvgpu.

### 1.3 PMU (nvkm/subdev/pmu)
- `pmu/gm200.c:33-56`: `gm200_pmu_flcn_bind_inst` writes FBIF `0xe00..0xe10` = {4, 0, 4, 5, 6} (idx0 UCODE=4 *local FB*; idx3=5 coherent sys; idx4=6 non-coh sys), then `0x480 = BIT30 | target<<28 | addr>>12`. `gm200_pmu_flcn`: `.debug=0xc08`, `.reset_pmc=true`, cmdq `{0x4a0,0x4b0,4}`, msgq `{0x4c8,0x4cc,0}`. `gm200_pmu_nofw` (`:66-85`) = no-firmware PMU subdev.
- `pmu/gp102.c:29-50`: `gp102_pmu_flcn` = same but `.reset_eng = gp102_flcn_reset_eng` and `gm200_pmu_nofw` (a good template for GV11B).
- `pmu/gp10b.c:36-95`: `gp10b_pmu_acr` implements `NV_PMU_ACR_CMD_BOOTSTRAP_MULTIPLE_FALCONS` (`gp10b_pmu_acr_bootstrap_multiple_falcons`, wpr_lo/wpr_hi "XXX"=0) and needs `nvidia/gp10b/pmu/{desc,image,sig}.bin` (`gm20b_pmu_load`, `pmu/gm20b.c:251`); `gm20b_pmu_acr_init_wpr` (`pmu/gm20b.c:143-157`) sends `INIT_WPR_REGION` region_id=1. nouveau-gp10b therefore *requires* the LS PMU RTOS. nvgpu GV11B does not (see 2.1).
- `device/base.c:2278-2299`: `nv13b_chipset` (GP10B) wires `.acr=gp10b_acr_new`, `.pmu=gp10b_pmu_new`, `.gr=gp10b_gr_new`; no 0x15b entry exists (`:3337` switch has 0x13b, 0x140, 0x162...).

### 1.4 GR-side hooks
- `engine/gr/gm20b.c:34-80` (`gm20b_gr_acr_bld_write`/`patch`, v0 BL desc), `engine/gr/gp108.c` (v2 BL desc writer/patcher), `engine/gr/gp10b.c:33-94` (`gp10b_gr_gpccs_acr`, fwif lists `fecs_bl/inst/data/sig` style names). `engine/gr/gf100.c:1751-1829` `gf100_gr_init_ctxctl_ext`: `nvkm_falcon_start` on gpccs then fecs + handshake. `gm20b_gr_init_gpc_mmu` skips the `0x100ce4` bypass when ACR is present.

## 2. What GV11B needs (nvgpu evidence)

### 2.1 Boot sequence (answer to (a))
Order (`common/init/nvgpu_init.c:974-1020`): `gr_alloc` -> `gr_enable_hw` -> **`acr_construct_execute`** (only if `NVGPU_SEC_PRIVSECURITY`) -> `ltc_lts_set_mgmt_setup` -> `fb.set_atomic_mode` -> `cg_ltc_load_gating_prod` -> [LS-PMU `pmu_rtos_init`, only `CONFIG_NVGPU_LS_PMU`] -> `gr_init_support` (FECS/GPCCS start + handshake). Comments at `:979-1003`: **the HS ACR run lowers PLMs for LTC registers**, so LTC `lts_set_mgmt`, atomic mode and LTC CG must be programmed *after* ACR (bug 200601972 / 3268664 / 3469873). `nvgpu_init_fb_support` and `init_mm_support` (PMU inst block + VM) are prerequisites of ACR boot.

1. `nvgpu_acr_init` (`common/acr/acr.c:116-190`) -> `nvgpu_gv11b_acr_sw_init` (non-legacy `acr_blob_construct.c`; gm20b/gp10b use `acr_blob_construct_v0.c` under `CONFIG_NVGPU_ACR_LEGACY`). Loads image name `acr_ucode_dbg.bin` if `pmu.is_debug_mode_enabled` else `acr_ucode_prod.bin` (`acr_sw_gv11b.c:179-197`, names `acr_priv.h:77-78`). Debug detection `gv11b_pmu_is_debug_mode_en` = `pwr_pmu_scpctl_stat` `0x10ac08` bit 20 (`hal/pmu/pmu_gv11b_fusa.c:193`; nouveau `.debug=0xc08` mask `0x00100000` is the same bit).
2. `nvgpu_gr_falcon_init_ctxsw_ucode` (`common/gr/gr_falcon.c:300-390`) builds the LS surface for FECS and GPCCS: `[BL | netlist inst | netlist data]`, each segment 256-aligned. BL comes from `fecs.bin`/`gpccs.bin`, code and data from the netlist (`nvgpu_netlist_get_fecs_inst_list` etc.).
3. `nvgpu_acr_prepare_ucode_blob` (`acr_blob_construct.c:1399-1472`): `get_wpr_info` (reads `0x100cd4`), discover LS images (loop `i=0..FALCON_ID_END`, `:780-809`; each node is **pushed at list head**, `:729-730`, so the in-blob order is GPCCS, FECS, [PMU]; whether the ACR cares about order is unknown `[INFERENCE]`, probably not), `lsf_gen_wpr_requirements`, `nvgpu_acr_alloc_blob_space_sys` (`NVGPU_DMA_PHYSICALLY_ADDRESSED` sysmem), `lsfm_init_wpr_contents`.
4. `nvgpu_acr_bootstrap_hs_ucode` (`acr_bootstrap.c:231-311`): patch `flcn_acr_desc` into the HS DMEM (`acr_sw_gv11b.c:58-105`), patch signature (`:189-225`), then `nvgpu_falcon_hs_ucode_load_bootstrap` (`common/falcon/falcon.c:373-440`): falcon reset -> `gv11b_pmu_flcn_setup_boot_config` -> IMEM non-secure block at 0 (`OS_CODE_*`) -> secure code at `GET_NEXT_BLOCK(os_code_size)` tag `GET_IMEM_TAG(app0_code_off)` -> DMEM at 0 -> mailbox0 = 0xdeadbeef -> `gk20a_falcon_bootstrap` (writes **`dmactl = 0` (require_ctx=0)**, bootvec 0, cpuctl startcpu; `hal/falcon/falcon_gk20a_fusa.c:357-370`). Nouveau's inst path does not write `0x10c`; add it.
5. Completion (`acr_bootstrap.c:92-184`): wait for halt (100 ms silicon / 10 s otherwise), check `pwr_pmu_bar0_error_status` (0x10a7b0) and PMU ECC (0x10a6b0), success iff **mailbox0 == 0**; mailbox1 = detail. Nouveau: `gm200_flcn_fw_boot` expects `boot_mbox0` (0 for gm20b/gp10b tables), irqsclr 0x10 - compatible.
6. Who starts FECS/GPCCS: with `support_ls_pmu == false` both are non-lazy, so the HS ACR itself loads them from WPR (`gr_falcon.c:622-651` "GR falcons bootstrapped by ACR"); the host then writes `cpuctl_alias` (FECS `0x409130`, GPCCS `0x41a130`) startcpu (`hal/gr/falcon/gr_falcon_gm20b_fusa.c:83-110`, FECS first clears mailboxes and sets `ctxsw_mailbox[1]=1`), waits for `FALCON_UCODE_HANDSHAKE_INIT_COMPLETE` and writes `gr_fecs_current_ctx` valid=false for secure GPCCS (`:484-507`). Recovery (railgate) re-runs the HS ACR with `nonwpr_ucode_blob_size = 0` (`gr_falcon.c:602-620`, `acr_sw_gv11b.c` `RECOVERY_UCODE_BLOB_SIZE`). No FBIF setup is done by nvgpu for FECS/GPCCS (grep: only PMU/GSP FBIF writes), so the HS ACR programs them `[INFERENCE]`.
7. If the LS PMU were enabled (`CONFIG_NVGPU_LS_PMU`): PMU is added as LS (`lazy=false`, DMACTL_REQ_CTX), FECS/GPCCS become lazy and are started with PMU commands via `nvgpu_gp10b_lsfm_sw_init` (`common/pmu/lsfm/lsfm.c:216`, `lsfm_sw_gp10b.c:107-117`), i.e. the same command set as nouveau's `gp10b_pmu_acr`. PMU fw app version `APP_VERSION_GV11B = 25005711 = 0x17D8E8F` (`common/pmu/fw/fw_ver_ops.c:46`) matches `gpmu_ucode_desc.bin`.

### 2.2 `flcn_acr_desc` patching (DMEM at os_data offset)
`acr_sw_gv11b.c:58-105`: `acr_desc_offset = 2` (`ucode_header[2]`). Sets `nonwpr_ucode_blob_start = phys addr of blob`, `nonwpr_ucode_blob_size`, `regions.no_regions = 1`, `wpr_offset = 0`, **leaves `region_props` zero** (the ACR reads WPR1 from HW, comments `nvgpu_acr_interface.h:650,714-727`). Layout (`:696-744`) = nouveau `flcn_acr_desc_v1`: reserved 0x200, signatures[4] (0x200), wpr_region_id @0x210, wpr_offset 0x214, mmu_mem_range 0x218, no_regions 0x21c, props[2] (7 words each) 0x220, nonwpr_blob_size @0x258, u64 blob_start @0x260, dummy[4], total 0x278. v0 (gm20b/gp10b; 6-word props, blob_size @0x250) does not match.

### 2.3 WPR
Not programmed by the GPU driver. `gm20b_fb_read_wpr_info` (`hal/fb/fb_gm20b_fusa.c:262-290`, `hal_gv11b.c:805`): `fb_mmu_wpr_info` `0x100cd4`, index in [3:0]: idx 2 = wpr1 lo, idx 3 = wpr1 hi (`hw_fb_gv11b.h:180-184`), value `(v & ~0xf) << 8`. Identical to nouveau `gm200_acr_wpr_check`. Reding's 2019-09-16 patch 03 comment: on Tegra the WPR is allocated from sysmem by secure firmware, locked, and exposed via `0x100cd4`; hi reads 128 KiB-1 short (the `+0x20000`). No reserved-memory/WPR node exists in `tegra194.dtsi` (GPU node `:2796-2822`: `nvidia,gv11b`, regs 0x17000000/0x18000000 (+16 MiB each), SPI 70/71, clocks gpu/pwr/fuse, reset `gpu`, `dma-coherent`, PD `TEGRA194_POWER_DOMAIN_GPU`). `0x100ce4` (`mmu_phys_sec`) bypass only when `!NVGPU_SEC_PRIVSECURITY` (`fb_gv11b_fusa.c:113`).

### 2.4 Fuse/secure-mode detection
`hal/fuse/fuse_gp10b_fusa.c:35-90` (`gp10b_fuse_check_priv_security`, `hal_gv11b.c:1496`): `fuse_opt_priv_sec_en` `0x21434` != 0 => `NVGPU_SEC_PRIVSECURITY` + `NVGPU_SEC_SECUREGPCCS`, requires gcplex_config `wpr_enabled && !vpr_auto_fetch_disable` else `-EINVAL`; `fuse_opt_sec_debug_en` `0x21218`. If `priv_sec_en == 0`: no ACR, `load_ctxsw_ucode` = non-secure PIO/BL path and `gm20b_pmu_ns_setup_apertures` (`hal_gv11b.c:1665-1680`). **Nouveau gm20b already has an equivalent "no ACR" PIO path (`gf100_gr_init_fw`)**, which would be the cheapest bring-up route on an unfused part. Whether retail Xavier is `priv_sec_en=1` is a board question (likely 1 `[INFERENCE]`).

### 2.5 PMU falcon boot config (`pmu_gv11b_fusa.c:200-263`)
FBIF `0x10ae00 + 4*i`: idx0 UCODE = physical | aperture of `mm->pmu.inst_block` (coherent sysmem when `NVGPU_USE_COHERENT_SYSMEM`, which `os/linux/module.c:1825-1826` sets from DT `dma-coherent`; else non-coherent sysmem; else local FB); idx1 VIRT; idx2 PHYS_VID = physical | inst aperture; idx3 PHYS_SYS_COH; idx4 PHYS_SYS_NCOH. `itfen |= ctxen`; `pwr_pmu_new_instblk` `0x10a480` = ptr>>12 | valid BIT30 | target (sys_coh `0x20000000`, sys_ncoh `0x30000000`, FB 0) - same encoding as nouveau `0x480`. For contrast, `gm20b_pmu_setup_apertures` (`hal/pmu/pmu_gm20b.c:164-182`) forces idx0 = local FB (what nouveau copies). Reset: `gv11b_pmu_engine_reset` (`:278`) toggles `0x10a3c0` bit0 ("From GP10X onwards"); `nvgpu_pmu_reset` uses `reset_engine`, **not** the PMC_ENABLE bit13 (`mc_enable_pwr`) (`common/pmu/pmu.c:138-195`).

### 2.6 WPR blob layout (`acr_blob_construct.c:964-1048`, struct defs `nvgpu_acr_interface.h`)
`wpr_header` array: 24 B x (cnt+1), terminator falcon_id `0xFFFFFFFF` (sub-WPR disabled: `hal_gv11b.c:1702`). Per falcon: LSB header at 256-align (240 B), ucode at 4096-align, BL data at 256-align (`bl_data_size = ALIGN(84,256)`). `lsf_wpr_header` = nouveau `wpr_header_v1`; `lsf_ucode_desc` 192 B = `lsf_signature_v1`; `lsf_lsb_header` 240 B = `lsb_header_v1`; `flcn_bl_dmem_desc` 84 B (`code_dma_base` full 64-bit, no >>8) = `flcn_bl_dmem_desc_v2`. BL descriptor (`:1051-1125`): `ctx_dma = 0`, `code_dma_base = wpr_base + ucode_off + app_start_offset`, `data_dma_base = code + app_resident_data_offset`, `non_sec_code_size = app_resident_code_size`, `code_entry_point = 0`, `argc = 0` for FECS/GPCCS. LSB: `ucode_size = ALIGN(app_resident_data_offset,256) + bl_code_size`, `data_size = full - ucode_size`; flags PMU `DMACTL_REQ_CTX`, GPCCS `FORCE_PRIV_LOAD` (BIT3), FECS 0 (`:548-605`, nouveau `acr.h:117-119`). `wpr_header.bin_version = signature.version` (`:722-728`). FECS desc: `bootloader_start_offset=boot.offset`, `app_start_offset=code.offset`, `app_resident_code_size=code.size`; GPCCS: BL start 0, `app_start_offset=bl_size`, code size aligned 256. ACR-interface comments: FECS IMEM 32K/DMEM 8K, GPCCS IMEM 16K/DMEM 5K. `NVGPU_PKC_LS_SIG_ENABLED` is only set for ga10b (`acr_sw_ga10b.c:556`), so GV11B uses the AES-era 192-B signature.

### 2.7 SEC2 / GSP absence (answer to (d))
Confirmed absent. `hal_gv11b.c` has no `sec2`/`gsp`/`nvdec` ops; `falcon_sw_gk20a.c:46-71` `gk20a_falcon_sw_init` knows only PMU/FECS/GPCCS; `NVGPU_SUPPORT_SEC2_RTOS` is dGPU-only (`gr_falcon.c:574-586`); the DT GPU node has no GSP/SEC2 resources. `gv100_acr`/`gv100_gsp` are not reusable. (GP10B in nouveau also has no SEC2.)

### 2.8 Falcon register map (hw_*_gv11b.h)
- PMU base 0x10a000: mailbox0 0x040, mailbox1 0x044, itfen 0x048, idlestate 0x04c, os 0x080, engctl 0x0a4, cpuctl 0x100 (startcpu b1, sreset b2, hreset b3, halt_intr b4, stopped b5, alias_en b6), bootvec 0x104, hwcfg 0x108 (imem [8:0], dmem [17:9], 256 B units), dmactl 0x10c (require_ctx b0, dmem_scrub b1, imem_scrub b2), dmatrfbase 0x110, **dmatrfbase1 0x128 (new vs gm20b)**, sctl 0x240, engine 0x3c0, new_instblk 0x480, ecc_control 0x484, msgq 0x4c8, ecc_status 0x6b0, bar0_{addr,data,ctl,error} 0x7a0/7a4/7ac/7b0, scpctl_stat 0xc08 (abs 0x10ac08), fbif_transcfg 0xe00+4i. imemc/imemd/imemt 0x180/0x184/0x188 (+16 per port), dmemc/dmemd 0x1c0/0x1c4 (+8): same as nouveau PIO.
- FECS 0x409000, GPCCS 0x41a000 (same offsets as nouveau). FECS/GPCCS ECC regs 0x409678-0x40968c.
- No VRAM: `NVKM_MEM_TARGET_INST` on Tegra is `NVKM_MEM_TARGET_NCOH` (`subdev/instmem/gk20a.c:118`), so `0x480` target = 3 (ncoh) unless the instmem is changed to coherent.

## 3. Blob inventory (answer to (b)) - parsed from `/tmp/gv/fw/gv11b/`

| file | bytes | format (parsed) | nouveau struct | closest nouveau loader |
|---|---|---|---|---|
| `acr_ucode_prod.bin` | 24832 | `nvfw_bin_hdr` 0x10de/ver1/size 0x6100/hdr_off 0x100/data_off 0x200/data_size 0x5f00; `nvfw_hs_header` @0x100: sig_dbg {0x120,0x10}, sig_prod {0x130,0x10}, patch_loc->0x140 (val 0x3d00), patch_sig->0x144 (val 0), hdr_off 0x148 (size 0x24); `hs_load_header`: non_sec {0,0x100}, os_data {0x2c00,0x1200}, 1 app {code 0x100/0x2b00, data 0x100/0} | `nvfw_hs_header` + `nvfw_hs_load_header` (exact) | `nvkm_falcon_fw_ctor_hs(bl=NULL)` (`falcon/fw.c:214`) |
| `acr_ucode_dbg.bin` | 24832 | identical headers and sig fields; differs only in the secure code region (0x300..0x2e00, 10973/11008 B) + the 16 B at patch_loc | same | same; select by debug bit |
| `pmu_bl.bin` | 1280 | bin_hdr 0x10de/1/size 0x500/hdr 0x100/data 0x200/0x300; `nvfw_bl_desc` {start_tag 0x100, dmem_load 0, code_off 0, code_size 0x200, data_off 0x200, data_size 0x100} | `nvfw_bl_desc` | **unused** by nvgpu GV11B (`HSBIN_ACR_BL_UCODE_IMAGE` only defined at `acr_priv.h:76`; legacy gp10b artifact) |
| `pmu_sig.bin` / `fecs_sig.bin` / `gpccs_sig.bin` | 108 each | 0x00 prd_keys 2x16, 0x20 dbg_keys 2x16, 0x40 b_prd=1, 0x44 b_dbg=1, 0x48 falcon_id (PMU 0 / FECS 2 / GPCCS 3), 0x4c supports_versioning=1, 0x50 version=1, 0x54 dep_map_count=0, 0x58 u32 0, **0x5c 16 B** = `e931c2b{6,4,5}` d777b203 69a0320e 62804e8f (low dword = 6 pmu / 4 fecs / 5 gpccs) | first 108 B of `lsf_signature_v1` (192 B) | **new**: copy + zero-pad to 192 (nvgpu: `memcpy(min(192,108))` into a zeroed struct, then overwrite falcon_id) |
| `fecs.bin` / `gpccs.bin` | 528 | **not** 0x10de: `nvgpu_ctxsw_bootloader_desc` {start_off, size, imem_off, entry} (`common/gr/gr_falcon_priv.h:135`) = fecs {0, 0x100, 0x7e00, 0x7e00}, gpccs {0, 0x100, 0x3400, 0x3400}, then BL code (0x100 B + pad) | none (nouveau expects `nvfw_bin_hdr+nvfw_bl_desc`) | **new** parser; semantics = `bootloader_size=ALIGN(size,256)`, `bl_imem_offset=imem_off` |
| `NETA..NETD_img.bin` | ~100 KB | netlist (inst/data/ctx regs) - see peer `GvGrNetlist` | `nvkm_acr_lsfw_load_bl_sig_net` consumer | netlist parser required |
| `gpmu_ucode_desc.bin` | 656 | `nvfw_ls_desc_v1` layout (0x290): image_size 0xc600, tools_version 2, app_version 0x17d8e8f, date "Wed Sep 26 23:16:52 2018", bl {0,0x109,imem 0x5e00,entry 0x5e00}, app_start 0x200, app_size 0x17700, resident code {0,0x1c9c}, resident data {0x7600,0x1124}, 14 imem / 20 dmem overlays | `nvfw_ls_desc_v1` | `nvkm_acr_lsfw_load_sig_image_desc_v1` (LS-PMU only) |
| `gpmu_ucode_image.bin` | 96512 | = 0x200 + 0x17700 | image | same |
| `gpmu_ucode.bin` | 97168 | **byte-exact concatenation** `gpmu_ucode_desc.bin` + `gpmu_ucode_image.bin` (verified) | - | redundant; skip |

HS ACR image facts: IMEM = [0,0x100) non-secure tag 0 + [0x100,0x2c00) secure tags 1..43 (`0x2b00` B); DMEM 0x1200 B at 0 holds the zeroed `flcn_acr_desc` at `os_data_off 0x2c00`; sig patch lands at DMEM +0x1100 (`loc 0x3d00 - 0x2c00`). Both files already contain their own signature at `patch_loc`, so nouveau's `gm200_flcn_fw_signature` swap is a no-op if the matching image is chosen (and harmful only if mismatched). Nouveau fw ctor derived values: nmem {0, 0x100}, imem_base ALIGN 0x100, imem_size 0x2b00, `dmem_base_img = 0x2c00`, `dmem_size = 0x1200`, `boot_addr = 0`.

### 3.1 Proposed firmware layout (unmodified blobs)
Nouveau resolves `nvidia/<chip->name>/<name>.bin` (`nvkm/core/firmware.c:73-92`), chip name = `gv11b`. Request the L4T file names verbatim so the NVIDIA tree can be copied 1:1 and nothing is symlinked/renamed:
```
nvidia/gv11b/acr_ucode_prod.bin   nvidia/gv11b/acr_ucode_dbg.bin
nvidia/gv11b/fecs.bin  fecs_sig.bin  gpccs.bin  gpccs_sig.bin
nvidia/gv11b/NETA_img.bin .. NETD_img.bin          (netlist, owner: GvGrNetlist)
optional LS-PMU: gpmu_ucode_desc.bin gpmu_ucode_image.bin pmu_sig.bin
never loaded:    pmu_bl.bin  gpmu_ucode.bin
```
Rejected alternative: renaming into nouveau's `acr/ucode_load.bin`, `gr/fecs_bl.bin` scheme - it needs a second `dbg` name anyway and `fecs.bin` is not a `nvfw_bl_desc` file, so renaming does not remove the need for new parsers. Licence: blobs must stay byte-identical (sha256 prefixes: fecs `db7262128a8627bc`, gpccs `06d61e7b8cc74aae`, acr_prod `50e984d1bfe5ce03`, acr_dbg `7c593a6cde9d62e1`, gpmu_ucode `99f161a2fe5c`).

### 3.2 PMU RTOS required? (answer to (c))
No for GR. `gv11b_is_pmu_supported` is true only with `CONFIG_NVGPU_LS_PMU` (`pmu_gv11b_fusa.c:305-315`); `nvgpu_pmu_early_init` returns early without `support_ls_pmu`; `nvgpu_pmu_disable_features` clears `can_elpg/elpg_enabled/aelpg_enabled` (`common/pmu/pmu.c:215-227`); ELPG/AELPG/perfmon/PG code is gated at `common/pmu/pg/pmu_pg.c`, `pmu_rtos_init.c:67/87`, `nvgpu_init.c:362`. The Kconfig/Makefile default for `CONFIG_NVGPU_LS_PMU` is not in the mirror `[INFERENCE]`. The PMU *falcon* is still needed as ACR host. What nouveau gp10b does: it hosts the LS PMU RTOS and sends it `BOOTSTRAP_MULTIPLE_FALCONS` for FECS/GPCCS (1.3). For GV11B: no-fw PMU (`gm200_pmu_nofw` pattern) + `bootstrap_falcons = FECS|GPCCS`.

## 4. GAP TABLE

| component | nouveau base to reuse | GV11B delta | work needed | risk | est. pd |
|---|---|---|---|---|---|
| chipset/device wiring (acr, pmu entries for 0x15b) | `nv13b_chipset` (`device/base.c:2278`) | new `nv15b_chipset`; no bios/devinit/gsp/sec2 | add table entry + `gv11b_acr_new`/`gv11b_pmu_new` (shared with other peers) | L | 0.5 |
| `gv11b_acr` func + fwif | `gp10b_acr` + gp102 v1 helpers + gp108 v2 BL desc | host=PMU, no BL, v1 structs, no sub-WPR gap, `no_regions=1/wpr_offset=0/props=0`, `bootstrap_falcons=FECS\|GPCCS` | new `acr/gv11b.c`: `wpr_layout`/`wpr_build` (v1, no 0x100 gap), `load_setup` (patch blob base/size only, v1 desc), `wpr_alloc = gm20b_acr_wpr_alloc`, `wpr_check = gm200`, `bootstrap_falcons`; confirm LSB order GPCCS-before-FECS is irrelevant | H | 5-8 |
| HS fw no-BL ctor + prod/dbg image pick | `nvkm_falcon_fw_ctor_hs(bl=NULL)`, `gm200_flcn_fw_load` | two images (`load`, `load_dbg`); image choice by `0x10ac08[20]`; write `0x10c=0` before start; ensure inst-bind path vs `fw->inst==NULL` PIO | gv11b hsfw ctor/fwif that registers both images; `gv11b_acr_init` boots `load` or `load_dbg`; expect mbox0==0 | M | 3-4 |
| LS FECS/GPCCS loader for L4T blobs | `nvkm_acr_lsfw_load_bl_sig_net` (`lsfw.c:324`) + `bl_inst_data_sig` (`:248`) | 16-B ctxsw BL desc instead of bin_hdr; 108-B sig; inst/data from netlist | new `nvkm_acr_lsfw_load_ctxsw_bl_sig_net`: parse desc, zero-pad sig to 192, build `[BL,code,data]` 256-aligned image | M-H | 4-6 (+ netlist peer) |
| BL descriptor writers | `gp108_gr_acr_bld_write/patch` | `flcn_bl_dmem_desc_v2`, ctx_dma 0, argc 0, full 64-bit code/data base | reuse; verify WPR-base patch via `bld_patch` | L | 1 |
| PMU falcon funcs (ACR host) | `gp102_pmu_flcn` (`reset_eng=0x3c0`) + `gm200_pmu_nofw` | FBIF idx0/idx2 = sysmem physical (coh/ncoh), not FB; `0x480` target; maybe no PMC bit; ECC/BAR0 status regs | new `pmu/gv11b.c` with own `bind_inst` (write `0xe00..0xe10` as nvgpu), post-boot check of `0x10a7b0`/`0x10a6b0`, no rtos | H | 3-5 |
| WPR / secure-mode detection | `gm200_acr_wpr_check`, `gm20b_acr_wpr_alloc` | `0x100cd4` idx2/3 same; fuse `0x21434`/`0x21218`; non-secure fallback | read fuses in `gv11b_acr_new`: no ACR when `priv_sec_en==0` (use gf100 PIO path); dump WPR idx0-3 | M | 2-3 |
| post-ACR ordering | n/a | HS ACR lowers PLM for LTC regs: LTC `lts_set_mgmt`, atomic mode, LTC CG after ACR | order GR/LTC/FB init after `nvkm_acr_bootstrap_falcons` (cross-peer) | M | 1-2 |
| FECS/GPCCS start & handshake | `gf100_gr_init_ctxctl_ext`, `nvkm_falcon_v1_start` | `cpuctl_alias` 0x130 same; extra `0x409800` handshake init | verify only | L | 1 |
| board bring-up/debug of HS boot (mbox codes, aperture, WPR) | - | no debugger; ACR errors are opaque mailbox codes | iterate using section 6 checklist | H | 5-12 |
| LS-PMU RTOS (optional) | `gp10b_pmu_acr`, `gm20b_pmu_load` | desc is `ls_desc_v1`, sig 108 B, app 0x17D8E8F, cmd interface version `[INFERENCE]` | only if ELPG/perfmon wanted | H | 8-15 (defer) |

Subtotal (without LS-PMU): 24-40 pd gross; with overlaps between rows ~20-35 pd. All estimates are planning guesses.

## 5. Open questions (board / NVIDIA only)
1. Is the retail module `priv_sec_en = 1` (fuse `0x21434`)? `sec_debug_en` (`0x21218`) and `0x10ac08[20]` value? (decides ACR vs plain PIO, prod vs dbg image).
2. What WPR1 range does firmware program (`0x100cd4` idx 2/3, also idx 0/1 allow-masks)? Is it inside DRAM, and is its size >= the ~100 KB blob `[INFERENCE from BL offsets]`? Do the 128 KiB-1 fixup and the TOS interplay hold on T194?
3. PMU FBIF idx0 target for the HS ACR: coherent (5) vs non-coherent (6) sysmem given DT `dma-coherent` and a Linux `dma_alloc_coherent` blob; is a Linux IOVA acceptable or is a physical address required (nvgpu allocates `PHYSICALLY_ADDRESSED`, `NVGPU_MM_BYPASSES_IOMMU` true on GV11B `hal_gv11b.c:1721`)?
4. Is PMC_ENABLE bit13 sufficient for PMU reset or is `0x10a3c0` mandatory (nvgpu uses the latter)?
5. Meaning of the 16 trailing signature bytes (kdf vs dep_map position) and whether `lsb.signature` beyond byte 108 must be zero; whether WPR header order (GPCCS, FECS) or the sub-WPR gap matter to this ACR build.
6. Exact ACR mailbox error codes for this image (`acr_priv.h:118-121` are next-core codes `[INFERENCE]` for this older build).
7. `CONFIG_NVGPU_LS_PMU` default in the shipped R35/R36 kernels (R35 firmware package ships `gpmu_ucode*` - suggests R35 used it `[INFERENCE]`).
8. FECS/GPCCS IMEM/DMEM sizes from `hwcfg` (nvgpu comments: FECS 32K/8K, GPCCS 16K/5K; BL offsets 0x7e00/0x3400 imply 0x8000 and 0x3600?).
9. Does revocation/versioning (`bsupports_versioning=1`, `version=1`) ever reject a blob on production-fused parts?

## 6. Test method per item (board only; nothing run now)
- **Fuse/mode** (Q1): before any falcon access read `0x021434`, `0x021218`, `0x10ac08`; log priv_sec/debug decisions. Compare with the nvgpu dmesg of the same board.
- **WPR** (Q2): dump `0x100cd4` for idx 0-3 (write idx to [3:0], read back) before ACR, check inside `/proc/iomem`; use `gm20b_fb_dump_wpr_info`-style log.
- **Blob build**: after `wpr_build`, dump the non-WPR blob (wpr_header[], per-falcon LSB 240 B, BL desc 84 B, desc 0x278 B) and diff the field values against section 2.6; log sha256 of every loaded firmware to prove unmodified.
- **HS boot**: log PMU `hwcfg 0x10a108`, `sctl 0x10a240`, `cpuctl 0x10a100`, mailbox0/1 (0x10a040/044) after halt (expect mbox0==0), `0x10a7b0` BAR0 error status, `0x10a6b0` ECC status, `0x10a168` exterraddr. Try idx0 aperture 5 then 6; try engine reset (`0x10a3c0`) vs PMC bit.
- **FECS/GPCCS**: after ACR, read `cpuctl` (halted?), `sctl` (bit HS/LS), `0x409108`/`0x41a108` hwcfg, `0x409100` bit 6 alias_en; start via `0x409130`/`0x41a130`; wait `0x409800` handshake; log mailbox0/1.
- **Recovery**: runtime suspend/resume, re-run `nvkm_acr_reload`, repeat checks; compare with nvgpu `blob_size=0` semantic.
- **Ordering** (PLM): read LTC `lts_set_mgmt` regs before/after ACR to confirm privilege is only writable after ACR.
- **LS-PMU (optional)**: with desc v1 + sig, check PMU init message in msgq (`0x10a4c8`) and `BOOTSTRAP_MULTIPLE_FALCONS` reply.
