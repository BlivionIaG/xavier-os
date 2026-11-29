# 02 - GR engine: topology, netlists, FECS/GPCCS, context image, classes (GV11B on nouveau 6.18.63)

Scope: PGRAPH/GR only (FECS, GPCCS, GPC/TPC/PES topology, netlist, golden context, classes). ACR/PMU/WPR = peer `GvSecboot`; mem/fifo/ltc/fb = `GvMemFifoCore`; uapi/platform/device table = `GvUapiPlatform`.
Cite style: `N:` = nouveau 6.18.63 under `drivers/gpu/drm/nouveau/`; `V:` = nvgpu (L4T R36.5 OE4T) under `drivers/gpu/nvgpu/`; `FW:` = blob parsed locally in `/tmp/gv/fw/gv11b/` (not copied). Anything not read directly: [INFERENCE].
Nothing here was run on hardware. No kernel source/git/board touched.

## 0. Headline findings

1. **Only `NETD_img.bin` is for production GV11B.** `V:hal/netlist/netlist_gv11b.h:32` (`GV11B_NETLIST_IMAGE_FW_NAME = NVGPU_NETLIST_IMAGE_D`), `netlist_gv11b_fusa.c:35-40` (FINAL -> D), `common/netlist/netlist.c:568-590` (FINAL skips the major_v check). NETA/B/C are older bring-up builds selected only by `gr_fecs_ctx_state_store_major_rev_id` (0x40960c) on pre-silicon. [INFERENCE: AGX Xavier = NETD.]
2. **The netlist is parsed in-kernel; no offline converter.** Mainline already has the parser shape (`N:nvkm/engine/gr/ga102.c:218-342`, `gr/NET_img`); a converter's `sw_*.bin`/`fecs_inst.bin` outputs would be modified derivatives of an NVIDIA blob whose licence forbids modification. Rename/relocation of the unmodified file is fine; content rewriting is not.
3. **`fecs.bin`/`gpccs.bin` (528 B) are NOT nouveau `bl.bin`.** They are a 16-byte nvgpu `ctxsw_bootloader_desc` + 512 B BL, no `nvfw_bin_hdr`/`nvfw_bl_desc`. A new lsfw loader is needed (`N:subdev/acr/lsfw.c`).
4. **GR sizing is tiny and tractable:** 1 GPC, 4 TPC, 2 PES, 8 SM (`V:hal/init/hal_gv11b_litter.c`, `hw_proj_gv11b.h:84-98`), so `gp10b` (1 GPC/2 TPC) + `gv100` (Volta ISA/ctx) are the two bases; deltas are in ~12 registers plus ECC scrub and 3 SW methods.
5. **Existing nouveau Volta bug that GV11B inherits:** `gf100_gr_mthd_sw` SET_SHADER_EXCEPTIONS (0x1528) writes `0x419e44/0x419e4c` (`N:engine/gr/gf100.c:250-255`) but Volta moved the report masks to `0x419ea8` (warp) / `0x419eac` (global) (`V:include/nvgpu/hw/gv100/hw_gr_gv100.h:316,978`; `gv11b/hw_gr_gv11b.h:560,1305`).

## 1. What mainline nouveau 6.18.63 has today

| Item | Where | Facts |
|---|---|---|
| Chipset table | `N:nvkm/engine/device/base.c:2302,3242,3340` | Only `case 0x140: nv140_chipset` (GV100). No `0x15b`. Need `nv15b_chipset` with `.gr = {1, gv11b_gr_new}`, `.ce` (mask = peer). |
| gv100 GR | `N:nvkm/engine/gr/gv100.c:281-341` | `.gpc_nr=6 .tpc_nr=7 .ppc_nr=3`; `gv100_gr_oneinit_sm_id` (L227, "TODO sm_per_tpc != 1" L266, sets sm_nr=tpc_total); `gv100_gr_trap_mp` (L49; sm0/sm1 at +0x80); `init_419bd8` L82; `gv100_gr_fwif` L332 (gp108 ACR, `gm200_gr_load`-style split files). Classes: FERMI_TWOD_A, KEPLER_INLINE_TO_MEMORY_B, VOLTA_A (&gf100_fermi), VOLTA_COMPUTE_A. |
| gp10b GR (Tegra) | `N:nvkm/engine/gr/gp10b.c:41-102` | `.gpc_nr=1 .tpc_nr=2 .ppc_nr=1`; `gp10b_gr_fwif = {0, gm200_gr_load, &gp10b_gr, &gm20b_gr_fecs_acr, &gp10b_gr_gpccs_acr}`; wants `nvidia/gp10b/gr/{fecs,gpccs}_{bl,inst,data,sig}.bin` + `sw_{ctx,nonctx,bundle_init,method_init}.bin` (L78-89). GPCCS ACR carries `FORCE_PRIV_LOAD`. |
| gv100 grctx | `N:nvkm/engine/gr/ctxgv100.c:196-214` | `bundle_size 0x3000, bundle_min_gpm_fifo_depth 0x180, token_limit 0x1680, pagepool_size 0x20000, attrib_nr_max 0x6c0, attrib_nr 0x480, alpha_nr_max 0xc00, alpha_nr 0x800, gfxp_nr 0xd10`. |
| Split-file loader | `N:nvkm/engine/gr/gm200.c:~215-243`, `gk20a.c:277-302` | `nvkm_acr_lsfw_load_bl_inst_data_sig` for `gr/fecs_`,`gr/gpccs_`; `gk20a_gr_load_sw` reads `sw_nonctx, sw_ctx, sw_bundle_init, sw_method_init`. |
| Netlist loader (GA102) | `N:nvkm/engine/gr/ga102.c:218-342` | Same on-disk header as NETx (`netlist_image_header{version,regions}` + `{region_id,data_size,data_offset}[]`). Switch handles regions 0-3 (ucode), 4 bundle, 5 sw_ctx (aiv), 7 method, 28 veid (`tu102_gr_av_to_init_veid`), 34 bundle64, 48-51 nonctx1-4. **No region 6** (sw_nonctx) and no region 33. FECS/GPCCS go through `nvkm_acr_lsfw_load_bl_sig_net` (`N:subdev/acr/lsfw.c:325-390`), whose BL is a `{magic,ver,size,header_offset,header_size}` file and `bootloader_imem_offset = func->bl_entry`. |
| Converters | `N:gk20a.c:37-130` | `gk20a_gr_av_to_init_(blob,count,pitch)` (8 B av), `gk20a_gr_aiv_to_init` (12 B aiv, drops `index`), `gk20a_gr_av_to_method` (class changes -> packs, max 16 classes). |
| Golden ctx | `N:ctxgf100.c:1342-1431 (main), 1436-1550 (generate)` | Uses `sw_ctx`, `bundle`, `bundle_veid`, `bundle64`, `method`. `gf100_gr_icmd` (`gf100.c:1096`: 0x400208/0x400204/0x400200), `gf100_gr_mthd` (`:1136`: 0x40448c/0x404488). |
| FECS init | `N:gf100.c:1751-1830` (`init_ctxctl_ext`) | Wait `0x409800&1`, then `gf100_gr_fecs_set_watchdog_timeout(gr, 0x7fffffff)` (L1799; method, PASS not checked), discover 0x10 (image), 0x16 (zcull), 0x25 (pm). No 0x1a (preempt/GFXP size). ELPG bind compiled out (`if (0)`). |
| Exceptions | `N:gp100.c gp100_gr_init_fecs_exceptions`, `tu102.c` | `0x409c24` = `0x000e0002` (gp100) / `0x006e0003` (tu102). |
| Classes | `N:include/nvif/class.h` L64,71,87,200,247,272 | VOLTA_USERMODE_A 0xc361, VOLTA_FAULT_BUFFER_A 0xc369, VOLTA_CHANNEL_GPFIFO_A 0xc36f, VOLTA_A 0xc397, VOLTA_DMA_COPY_A 0xc3b5, VOLTA_COMPUTE_A 0xc3c0 all defined. |
| Firmware naming | `N:nvkm/core/firmware.c:72-102` | `nvidia/<chip->name lowercased>/<name>[-ver].bin`; so a GV11B chip named `GV11B` requests `nvidia/gv11b/gr/...`. 6.18 `MODULE_FIRMWARE` lists contain no gv11b. [INFERENCE: linux-firmware has no gv11b dir; a web search found nothing.] |
| History | `/tmp/gv/nv-2019-September.txt` "Preparatory work for GV11B" 0-6/6 | T. Reding got GV11B through probe (aperture field in fault/instance/BAR, patch 6/6) but "have not made much progress on secboot" - **no GR work was ever posted**. |

## 2. What GV11B needs (nvgpu evidence)

### 2.1 Topology (answers question a)
Static (litter): `V:hal/init/hal_gv11b_litter.c`, `include/nvgpu/hw/gv11b/hw_proj_gv11b.h:84-98`

| Item | GV11B | GV100 in nouveau | GP10B in nouveau |
|---|---|---|---|
| GPC | 1 (`proj_scal_max_gpcs`=0x20 is register stride room only) | 6 | 1 |
| TPC/GPC | 4 | 7 | 2 |
| PES(PPC)/GPC, TPC/PES | 2, 2 | 3 | 1 |
| SM/TPC (SM total) | 2 (8) | 2 (nouveau sets sm_nr=tpc_total, see TODO) | 1 |
| FBP / FBPA / ZCULL banks | 1 / 1 (HW reports 1; ucode leaves space `hal_gv11b_litter.c:128-133`) / 4 | - | - |
| LTS sets/ways | 0x40/0x10 | - | - |
| Host engines / PBDMA | 4 / 3 | - | - |

Register geometry (`hw_proj_gv11b.h`): GPC base 0x500000, shared 0x418000, stride 0x8000; TPC-in-GPC base 0x4000 stride 0x800 shared 0x1800; PPC-in-GPC base 0x3000 stride 0x200 shared 0x3e00; ROP base 0x410000 shared 0x408800 stride 0x400; SM stride 0x80 (unique 0x700, shared 0x680); LTC stride 0x2000, LTS stride 0x200. These equal nouveau's `GPC_UNIT/TPC_UNIT/PPC_UNIT` macros (`N:gf100.h`) - [INFERENCE: macro values not re-read, but gv100 uses identical geometry].

Runtime discovery (nvgpu): max counts `top_num_gpcs 0x22430, top_tpc_per_gpc 0x22434, top_num_fbps 0x22438, top_ltc_per_fbp 0x22450, top_num_ltcs 0x22454, top_slices_per_ltc 0x2245c, top_num_pes_per_gpc 0x22460` (`V:hal/top/top_gm20b_fusa.c`); active GPCs `0x120078`, FBPs `0x120074`, LTCs `0x12006c` (`priv_ring_gm20b_fusa.c:103-108`, `ltc_gv11b_fusa.c:48-50`); TPC mask `fuse 0x21c38+4*gpc` inverted (`gr_config_gm20b_fusa.c`); PES mask `fuse 0x21dbc+4*gpc` inverted (`gr_config_gv11b_fusa.c:33-43`); GPC mask = BIT(gpc_count)-1 (`fuse_status_opt_gpc` is NULL, `hal_gv11b.c:~1500`; `gr_config.c:533-547`). nouveau equivalents already in `gf100_gr_oneinit` (`N:gf100.c:1990`): `GPC_UNIT(i,0x2608)` TPC count, `0xc30+4j` PES TPC masks, `0x409604` fs (gpc_nr `&0x1f`, rop_nr `[20:16]`).
Software values for GV11B nouveau: `.gpc_nr=1 .tpc_nr=4 .ppc_nr=2`. Tile map: `gm200_gr_oneinit_tiles` -> `gf100_gr_oneinit_tiles` is trivial for 1 GPC (GPC_MAX 32, TPC_MAX_PER_GPC 8 - ok).
Note: AGX Xavier = 8 SM (512 CUDA cores) matches 4 TPC x 2 SM; Xavier NX is a floorswept GV11B (6 SM, [INFERENCE]); the fuse registers, not the litter, decide the TPC mask.

### 2.2 Netlist format and A/B/C/D (answers question b)
Header (`V:common/netlist/netlist_priv.h:103-120`): `u32 version(=0 in all four files); u32 regions; {u32 region_id, data_size, data_offset}[regions]`. Entry structs: av {addr,value}=8 B, aiv {addr,index,value}=12 B, av64=12 B.

Region ids (`netlist_priv.h:34-100`) - those GV11B uses/ignores:

| Id | Name | Use by nvgpu GV11B | Nouveau consumer |
|---|---|---|---|
| 0/1/2/3 | FECS_DATA/FECS_INST/GPCCS_DATA/GPCCS_INST | falcon images | lsfw loader |
| 4 | SW_BUNDLE_INIT (av) | icmd replay | `gr->bundle` |
| 5 | SW_CTX_LOAD (aiv) | golden ctx writes | `gr->sw_ctx` |
| 6 | SW_NON_CTX_LOAD (av) | written once at GR init (`gr.c:238-321`) | `gr->sw_nonctx` (**ga102 loader skips 6**) |
| 7 | SW_METHOD_INIT (av) | mthd replay (classes 0xc397, 0x902d, 0xc3c0) | `gr->method` |
| 28 | SWVEIDBUNDLEINIT (av, 22 entries) | replayed per VEID `gr_init_gv11b_fusa.c:803-822` | `gr->bundle_veid` (64 x 0x00100000; `gr_pipe_bundle_address_veid_f = (v&0x3f)<<20`, `hw_gr_gv11b.h:537`) |
| 8-14,19-27,29-33,35-58 | ctxreg/PM/perf lists | debugger/perfmon/ELPG reglist only | not needed for first light |
| 15/16/17/18 | MAJORV/BUFFER_SIZE/CTXSW_REG_BASE_INDEX/NETLIST_NUM | version checks (not for FINAL) | ignore |
| 34 | SW_BUNDLE64_INIT | **GV11B HAL has no `load_sw_bundle64`** (only `hal_tu104.c:592`) | **must NOT be set for gv11b**; `gf100_grctx_generate_main` replays `gr->bundle64` if set |

Parsed with local script (`/tmp/gv/parse.py`, not committed):

| File | Bytes | Regions | MAJORV(15) | NETLIST_NUM(18) | Notes |
|---|---|---|---|---|---|
| NETA | 103995 | 31 | 0x39027124 | 0xd7 | offsets unaligned (odd) |
| NETB | 103987 | 31 | 0x38908591 | 0x0d | FECS_INST 25802 |
| NETC | 103995 | 31 | 0x39015338 | 0x0e | differs from A only in FECS/GPCCS_DATA + ids |
| **NETD** | **100280** | **34** | **0** | **0x0f** | 8-byte aligned offsets; has 29,30,31,32,34; lacks 27 |

NETD layout (id: size @ offset): 1 FECS_INST 23588 @0x1a0; 0 FECS_DATA 4496 @0x5dc8; 3 GPCCS_INST **12073** @0x6f58 (size % 4 = 1, last byte 0x00 so truncating to 12072 is lossless); 2 GPCCS_DATA 2308 @0x9e88; 4 BUNDLE_INIT 7672 (959 av, 4 go-idle 0xe100); 28 VEID 176 (22 av, identical to nouveau's hardcoded `gv100_grctx_init_sw_veid_bundle_init_0`); 34 BUNDLE64 24 (2 av64: {0x1000,0,4},{0x1e100,0,1}); 5 CTX_LOAD 9468 (789 aiv, 0x400204..0x481fc4); 6 NON_CTX 2600 (325 av, 0x400080..0x41bfdc, first `0x400080=0x3003d2`, `0x400088=0xfe07bfe7`); 7 METHOD_INIT 12296 (1537 av: 0xc397 x1512, 0x902d x17, 0xc3c0 x8; 3 class packs, inside nouveau's 16-pack limit); ctxreg/PM/perf: 8 3600, 9 1740, 10 768, 33 2028, 11 672, 19 708, 12 168, 13 240, 14 48, 20 36, 21 4032, 22 3360, 26 36, 23 6720, 24/25/29 84 each, 30 492, 31 156, 32 12; 15=0, 16=4, 17=0, 18=0xf.
A/B/C vs D: A/B/C share identical BUNDLE/CTX_LOAD/NON_CTX(359 av)/METHOD/ctxreg regions; D differs. A/B/C NON_CTX contains extra SM ECC-scrub-control writes (0x419b54, 0x419b68, 0x419e20, 0x419e34, 0x419e48) plus 0x4041e0/ec, 0x407024, 0x419040/44, 0x418300/08/10/28, 0x419d6c/74, 0x419b00/78, 0x419cf0-fc, 0x40880c, 0x408910, 0x408984, 0x4181ec; D omits them and `0x419bc8` is 0x18a2c (D) vs 0x18a42 (A). Consequence: D expects the driver to do ECC scrub itself (`gv11b_gr_init_ecc_scrub_reg`, section 2.5). av64 word order on disk = (addr, hi, lo): it matches nouveau's `tu102_grctx_init_unknown_bundle_init_0`; irrelevant to GV11B since 34 is not replayed.

### 2.3 FECS/GPCCS firmware files (answers question d)
- `fecs.bin`, `gpccs.bin` = 528 B each = `struct nvgpu_ctxsw_bootloader_desc {u32 start_offset, size, imem_offset, entry_point}` (`V:common/gr/gr_falcon_priv.h:135-144`; read `common/gr/gr_falcon.c:323-337`; names `gr_falcon_gm20b_fusa.c:55-65`) + 512 B BL (~224 B non-zero). FW: FECS `(0, 0x100, 0x7e00, 0x7e00)`, GPCCS `(0, 0x100, 0x3400, 0x3400)` -> start tag 0x7e / 0x34. Consistency: FECS_INST 23588 <= 0x7e00 (32256); GPCCS_INST 12073 <= 0x3400 (13312).
- `fecs_sig.bin`, `gpccs_sig.bin` = 108 B = `struct lsf_ucode_desc` (`V:common/acr/nvgpu_acr_interface.h:210-240`: prd_keys[2][16], dbg_keys[2][16], b_prd_present=1, b_dbg_present=1, falcon_id 2=FECS/3=GPCCS, bsupports_versioning=1, version=1). Nouveau requires `lsfw->sig->size == sizeof(hdr.signature)` (`N:nvkm/subdev/acr/gm200.c:118-121`) -> [INFERENCE] same size, usable unmodified; verify on board.
- Image the ACR consumes (`V:common/gr/gr_falcon.c:259-373`, `acr/acr_blob_construct.c:~255-275`; `APP_IMEM_OFFSET/ENTRY/DMEM_OFFSET/RESIDENT_CODE_OFFSET = 0`, `acr_blob_construct.h:32-35`): `[BL ALIGN256][inst from NETD ALIGN256][data from NETD ALIGN256]`. This is the layout produced by `nvkm_acr_lsfw_load_bl_inst_data_sig` (`N:subdev/acr/lsfw.c:249-322`) and `..._bl_sig_net` (`:325-390`), so the *packing* logic exists; only the BL-header parse and the file names differ.
- Files GV11B nouveau must request (all unmodified NVIDIA bytes, installed e.g. as `nvidia/gv11b/gr/<same names>`): `NETD_img.bin`, `fecs.bin`, `fecs_sig.bin`, `gpccs.bin`, `gpccs_sig.bin`. Do not ship derived `fecs_inst.bin`/`sw_*.bin`. ACR files (`acr_ucode_prod.bin`, `pmu_bl.bin`, `pmu_sig.bin`, `gpmu_ucode*.bin`) belong to GvSecboot.
- Boot per nvgpu: `NVGPU_GR_USE_DMA_FOR_FW_BOOTSTRAP=false` (`hal_gv11b.c:1662`); secure path `nvgpu_gr_falcon_load_secure_ctxsw_ucode` (`gr_falcon.c:~700-755`); ACR HS bootstraps FECS+GPCCS (GPCCS `is_priv_load=true`, FECS false: `acr_sw_gv11b.c`); then `start_gpccs`/`start_fecs`: STARTCPU via alias `0x409130` (GPCCS = same alias + 0x10000 -> `0x419130`), `start_fecs` clears ctxsw mailbox 0 (0x409800), sets ctxsw mailbox 1 (0x409804) = 1, clears mailbox 6 (0x409818) (`gr_falcon_gm20b_fusa.c:83-110`); `wait_ctxsw_ready` (`:484`): poll ctxsw mailbox0 == 1 (pass; 2 = fail), set `gr_fecs_current_ctx` invalid, then the set_watchdog_timeout *method* with 0x7fffffff and (gv11b) expect PASS.

### 2.4 Context image / FECS methods
- Method ids used: discover image size 0x10, zcull 0x16, preempt (GFXP) 0x1a, pm 0x25; bind pointer 0x03, golden save 0x09, halt pipeline 0x04, stop/start ctxsw 0x38/0x39, reglist 0x30/0x31/0x32 (ELPG).
- Header offsets (`V:include/nvgpu/hw/gv11b/hw_ctxsw_prog_gv11b.h`) match what `N:gf100.c:~334-350` (`gf100_gr_chan_bind`) writes: 0x10 patch_count, 0x14/0x18 patch_adr, 0x1c zcull, 0x20 zcull_ptr, 0x28 pm, 0x2c pm_ptr, 0xf4 num_save_ops, 0xf8 num_restore_ops. GV11B adds: `ctl` 0x0c with `type_per_veid_header=0x21` (`gv11b_ctxsw_prog_set_type_per_veid_header`, called from `common/gr/subctx.c:158`), context_buffer_ptr 0x78/0x7c, full-preemption ptrs 0x64-0x74, magic 0x600dc0de at 0xfc. [INFERENCE: nouveau's gv100 path works without the subctx header, so GV11B probably works with a single subctx; board test below.]
- `fecs_host_int_enable` = 0x1|0x2|0x10000|0x20000|0x40000|0x80000|0x100000|0x200000|0x400000 = **0x007f0003** (`V:hal/gr/falcon/gr_falcon_gv11b_fusa.c`) vs nouveau 0x000e0002 / 0x006e0003.

### 2.5 Init-order and register deltas vs `gf100_gr_init` (answers question c, init part)
nvgpu order (`V:common/gr/gr.c:238-321, 563-610, 721-950`): engine reset -> enable interrupts/fifo access -> write `sw_non_ctx_load` list -> wait mem scrub (0x40910c / 0x41a10c `&6`) + idle -> `set_live_pes_mask` (errata 200075440; reads `0x500c50` per GPC, writes `0x5001d0`; `gr_config_gv11b_fusa.c:48-75`; same as `N:gp102.c:86-97`) -> load ctxsw ucode -> `wait_ctxsw_ready` -> `init_ctx_state` -> `setup_hw`: gpc_mmu, pes_vsc_stream, `fecs_host_int_enable`, hww/gpc/exception enables, **ecc_scrub_reg**, zcull, zbc, preemption_state, fs_state, wait_idle. `sm_id_config_early/load_sm_id_config` are NULL on GV11B (GA10B only), so no extra ordering constraint. nouveau instead does nonctx -> zcull/ltcs/rops/pes -> exceptions -> zbc -> `init_ctxctl` last.

Register deltas (GV11B vs what gv100/gp10b nouveau writes):

| Reg | GV11B (nvgpu) | nouveau gv100/gm200 | Cite |
|---|---|---|---|
| 0x418880 gpc_mmu | `fb_mmu_ctrl(0x100c80) & 0xfb00087f` (vm_pg_size, vol/comp fault, miss_gran, cache_mode, use_pdb_big_page, atomic caps, aperture, vol, disable), plus 0x418890/94=0, 0x4188b0/b4/b8 <- 0x100cc4/c8/cc | `& 0xf0001fff` (gm200) / `0xf8001fff` (tu102) | `V:gr_init_gv11b_fusa.c:367` |
| 0x419bd8 texio_control | oor_addr_check_mode (mask 0x700) = `arm_63_48_match` **0x100** | `gv100_gr_init_419bd8` clears 0x700 | `V:gr_init_gv11b_fusa.c:531-610`; `N:gv100.c:82` |
| 0x419ba4 | re_suppress (mask 0x3<<11) = 0x1000 | - | same |
| 0x400080 | bit 11 `scg_force_slow_drain_tpc` = 1 | - | same |
| 0x408850 / 0x408958 | = num_active_ltcs | same (`gp100_gr_init_rop_active_fbps`) | same |
| 0x419c04 | bit 13 `cta_subpartition_skew` = disable | - | same |
| 0x409658 | optional FECS ecc feature override | - | same |
| T194 A01 only | 0x41bec4 (cbm_debug inv alpha/beta disable), 0x408000 (pagepool invalidates disable), 0x418e9c (swdx spill cache_mgmt disabled) | - | same |
| 0x409c24 | 0x007f0003 | 0x000e0002/0x006e0003 | `gr_falcon_gv11b_fusa.c` |
| SM ESR report masks | after `sw_ctx_load`: RMW 0x419ea8 (warp) / 0x419eac (global) via `set_hww_esr_report_mask`, then ESR clear | nouveau writes `0x419e44/0x419e4c` for SW method only | `V:gr_intr_gv11b_fusa.c:~900-926`; `N:gf100.c:250-255` |
| ROP mapping | 0x418bb8/0x418b08, 0x41bfd0/0x41bf00/0x41bfb0, 0x4078bc/0x40780c | same set (`gv100_grctx_generate_rop_mapping`) | `V:gr_init_gv11b_fusa.c:1121-1215` |
| timeslice | 0x41980c|0x10, 0x41be08|4, 0x4064c0|0x80000000, 0x405800|0x08000000, 0x419c00|8 | same (`gv100_grctx_generate_unkn`) | `V:gr_init_gv11b_fusa.c:611+` |

ECC scrub (new in nouveau; gated by `NVGPU_ECC_ENABLED_*` from fuse `0x21228` (`gp10b_fuse_is_opt_ecc_enable`) with FECS override 0x409658, `V:hal/ecc/ecc_gp10b.c`): control regs gpcs/gpc0 - SM LRF `0x419b54/0x504354`, L1 data `0x419b68/0x504368`, L1 tag `0x419e20/0x504620`, CBU `0x419e34/0x504634`, ICACHE `0x419e48/0x504648`; status LRF 0x504358, L1 data 0x50436c, L1 tag 0x504624, CBU 0x504638, ICACHE 0x50464c; falcon ecc FECS 0x40968c/0x409678, GPCCS 0x50268c/0x502678; GCC L1.5 0x501044/48; MMU L1TLB 0x500310/14. D-netlist omits the scrub writes that A/B/C had (2.2), so **skipping scrub with ECC enabled risks uncorrectable-ECC on first SM use** [INFERENCE].

Golden context (`V:common/gr/obj_ctx.c:610-770`): fe_pwr_mode force on -> override_context_reset -> FECS BIND_PTR (0x03; mbox ok 0x10/fail 0x20) -> wait idle -> `sw_ctx_load` -> **`set_hww_esr_report_mask`** -> preemption_state -> blcg -> commit (fe_go_idle off, global CBs, timeslice, fs_state, bundles: bundle_init -> veid; no bundle64, fe_go_idle on, method_init). Analogous to `gf100_grctx_generate` except the ESR-mask step and per-VEID bundle ordering [INFERENCE: ordering matches since `bundle_veid` is already handled].

Global CB constants (`V:hw_gr_gv11b.h` vs `hw_gr_gv100.h`; gv100 column equals nouveau `gv100_grctx`, validating the mapping):

| Constant | GV11B | GV100 (= nouveau) | GP10B |
|---|---|---|---|
| bundle_size (0x30*0x100) | 0x3000 | 0x3000 | n/a |
| pagepool (0x200*0x100) | 0x20000 | 0x20000 | n/a |
| bundle token_limit | **0x380** | 0x1680 | 0x1c0 |
| min_gpm_fifo_depth | **0x302** | 0x180 (nouveau) / 0x1680 (hw hdr) | 0x182 |
| attrib (beta) default | **0x800** | 0x480 | 0x30000 |
| beta GFXP | **0x1100** | 0xd10 | n/a |
| alpha default | 0x800 | 0x800 | n/a |
| swdx spill default | 0x170 | 0x4b0 | n/a |
| cbes_reserve_gfxp | 0x100 | 0x100 | n/a |

nvgpu attrib CB size = (beta+alpha)*0x20*max_tpc(4) = (0x800+0x800)*0x20*4 = 0x80000 (512 KiB) [from the formula, not run]; nouveau's `gp102_grctx_generate_attrib_cb_size` = `((alpha_nr_max*tpc_total + gfxp_nr*ppc_nr*ppc_tpc_max)*0x20 + 127) & ~127` needs GV11B `alpha_nr_max`/`attrib_nr_max` - **nvgpu does not expose them** (open question).

### 2.6 SW methods and interrupts
- nvgpu handles on VOLTA_COMPUTE_A: 0x1528 SET_SHADER_EXCEPTIONS (-> `0x419ea8/0x419eac`, `gr_intr_gv11b_fusa.c:2040-2052`), 0x23c SET_SKEDCHECK (RMW `0x407024` skedcheck18_l1_config_too_small), 0x250 SET_SHADER_CUT_COLLECTOR (RMW `0x419bf0` `gpcs_tpcs_sm_l1tag_ctrl always_cut_collector`); VOLTA_A adds 0x10c0/0x10c8, circular buffer size, alpha CB, go-idle timeout, coalesce size, tex_in_dbg, BES crop debug 3/4 (`V:gr_intr_gv11b_fusa.c:183-260`; defs `gr_intr_gv11b.h:38-56`). Nouveau `gf100_gr_mthd_sw` (`N:gf100.c:258-282`) only knows 0x1528 for classes `&0xff` in {0x97,0xc0}. Un-handled SW method -> ILLEGAL_MTHD trap -> channel kill; compute (`0xc3c0`) is the first path CUDA/NVK compute hits [INFERENCE on which methods userspace emits].
- Interrupt enables (`gr_intr_gv11b_fusa.c:794-926`): exception_en = FE|MEMFMT|PD|SCC|DS|SSYNC|MME|SKED|GPC; exception1_en = BIT(gpc_count)-1; exception2_en = BE; gpc_exception_en = TPC mask(BIT(4)-1)|GCC|GPCCS|GPCMMU; tpc_exception_en = SM|PE|MPC. No ECC/GCC/MMU/GPCCS handlers in nouveau.

### 2.7 Classes (answers question e)
`V:hal/class/class_gv11b_fusa.c`: valid = VOLTA_COMPUTE_A 0xC3C0, VOLTA_DMA_COPY_A 0xC3B5, VOLTA_CHANNEL_GPFIFO_A 0xC36F, VOLTA_A 0xC397, else `gp10b_class_is_valid` (PASCAL_*) -> `gm20b` (MAXWELL_*, KEPLER_DMA_COPY_A, KEPLER_INLINE_TO_MEMORY_B, FERMI_TWOD_A) (`class_gp10b.c:35-44`, `class_gm20b.c:50-62`). Litter: TWOD=0x902d, THREED=0xc397, COMPUTE=0xc3c0, GPFIFO=0xc36f, I2M=KEPLER_INLINE_TO_MEMORY_B, DMA_COPY=0xc3b5. Method init lists exactly 0xc397/0x902d/0xc3c0 (2.2). Nouveau's `gv100_gr` sclass already exposes TWOD, I2M_B, VOLTA_A, VOLTA_COMPUTE_A, so the class table is **reusable unchanged**; DMA_COPY via `gv100_ce_new` (mask = peer GvMemFifoCore).

## 3. GAP TABLE

est. = person-days of coding+review, excluding board iteration (see last row).

| # | Component | Nouveau base to reuse | GV11B delta | Work needed | Risk | est. pd |
|---|---|---|---|---|---|---|
| G1 | Chipset + `gv11b_gr_new`/func table | `gv100_gr` (`gv100.c:281`) + `gp10b_gr` (Tegra specifics) | `0x15b`, `.gpc_nr=1 .tpc_nr=4 .ppc_nr=2`, rest of the vtable per 2.5 | add `nv15b_chipset` entry (GR part), new `gv11b.c` with `gv11b_gr`, `gv11b_gr_fwif`, `gv11b_gr_new`; MODULE_FIRMWARE lines for the 5 files | M | 1.5 |
| G2 | Netlist parser | `ga102_gr_load` + `gk20a_gr_*_to_init/_method` + `tu102_gr_av_to_init_veid` | regions 0-3, 4, 5, **6**, 7, 28; ignore 34 and ctxreg/PM/perf lists; file `gr/NETD_img`; unaligned-safe; tolerate GPCCS_INST size %4==1; bounds-check offsets (A-C unaligned) | generalise/copy `ga102_gr_load` into a `gv11b_gr_load`; add region 6 -> `gr->sw_nonctx`; validate region bounds (hardening); log `NETLIST_NUM`(18) | L | 2.5 |
| G3 | FECS/GPCCS lsfw loader | `nvkm_acr_lsfw_load_bl_sig_net` (`lsfw.c:325`) packing | `fecs.bin`/`gpccs.bin` = 16 B nvgpu desc + 512 B BL; `bootloader_imem_offset = desc.imem_offset (0x7e00/0x3400)`, `bootloader_size = ALIGN(desc.size 0x100, 256)`; `*_sig.bin` 108 B `lsf_ucode_desc`; no `nvfw_bin_hdr` | new `nvkm_acr_lsfw_load_nvgpu_bl_net()` (parse 16 B desc, still reuse inst/data packing); verify `bld_write`/`bld_patch` (`gm20b_gr_acr_bld_write`, `gr/gm20b.c:34-71`) emit the same `flcn_bl_dmem_desc` nvgpu does; GPCCS keeps `FORCE_PRIV_LOAD` | M (depends on GvSecboot ACR) | 2.5 |
| G4 | Topology/oneinit | `gf100_gr_oneinit`, `gv100_gr_oneinit_sm_id`, `gm200_gr_oneinit_tiles` | 1 GPC/4 TPC/2 PES; 2 SM/TPC; sm_id = tpc*sm_per_tpc and `0x405b60/0x405ba0` like `gp100_grctx_generate_smid_config` | validate `sm_nr` and the "sm_per_tpc != 1" TODO for 8 SM; `trap_mp` loops sm 0..1 (`gv100_gr_trap_mp`) already; confirm ROP/LTC counts from `0x409604`/`0x12006c` | L | 1.5 |
| G5 | grctx constants & CB sizing | `gv100_grctx` (`ctxgv100.c:196`) | token_limit 0x380, fifo depth 0x302, attrib_nr 0x800, gfxp_nr 0x1100, alpha_nr 0x800; `alpha_nr_max`/`attrib_nr_max` unknown | new `gv11b_grctx` (or `ctxgv11b.c`) reusing `gv100_grctx_generate_*`; derive attrib CB size from the nvgpu formula (512 KiB) if max values are unavailable; check pagepool/bundle commits | M-H | 3 |
| G6 | Ctx image header / subctx | `gf100_gr_chan_bind` (`gf100.c:320`) | `ctl` 0x0c (type_per_veid_header 0x21), cb ptr 0x78/0x7c, preemption ptrs 0x64-0x74, magic 0xfc | decide whether to write `ctl`; add GFXP preempt size query (FECS 0x1a) only if graphics preemption is wanted (not for compute-only) | M | 1.5 |
| G7 | GR init register deltas | `gm200_gr_init_gpc_mmu`, `gv100_gr_init_419bd8`, `gp100_gr_init_rop_active_fbps`, `gp102_gr_init_swdx_pes_mask` | gpc_mmu mask 0xfb00087f + 0x418890/94/b0-b8; 0x419bd8=0x100; 0x419ba4; 0x400080 b11; 0x419c04 b13; T194 A01 workarounds; 0x409c24=0x007f0003 | new `gv11b_gr_init_*` hooks in `gv11b.c`; chip-rev gate for A01 (read `0x000` boot0 rev) | M | 3 |
| G8 | ECC scrub + fuse/override | none in nouveau | 5 SM scrub blocks, falcon/GCC/L1TLB ECC, fuse 0x21228, override 0x409658 | port `gv11b_gr_init_ecc_scrub_reg` (`gr_init_gv11b_fusa.c`) as `init_ecc_scrub` hook; poll status regs; honour fuse | M | 2.5 |
| G9 | SM ESR report mask | `gv100_gr_init_shader_exceptions` | masks live at 0x419ea8/0x419eac; RMW after `sw_ctx_load` | add `set_hww_esr_report_mask` call in golden ctx path; fix SW method 0x1528 for Volta (shared fix with gv100) | L-M | 1 |
| G10 | FECS handshake | `gf100_gr_init_ctxctl_ext` | check watchdog PASS (mailbox), mailbox 1/6 init, optionally query 0x1a | small `gv11b` ctxctl variant or hook | L | 1.5 |
| G11 | Compute SW methods | `gf100_gr_mthd_sw` | 0xc3c0 0x23c/0x250, 0xc397 0x10c0/0x10c8/circular buffer/alpha/go-idle/tex_in_dbg/crop debug | extend `mthd_sw` with per-chip hook; implement register RMWs from 2.6 | L-M | 1.5 |
| G12 | Exception/ECC interrupt handling | `gf100_gr_intr` + `gp100` handlers | `exception_en` mask incl. SKED, GCC, GPCCS, GPCMMU; SM/L1/ICACHE/CBU ECC | bring-up: keep enables minimal and print; later port `gv11b_gr_intr_handle_*` | L (bring-up) | 3 (optional) |
| G13 | ZBC / zcull | `gp102_gr_zbc`, `gf117_gr_init_zcull` | swdx_dss ZBC tables, 4 zcull banks | verify only; graphics path | L | 0.5 |
| G14 | Board bring-up iteration | n/a | first-light GR hang debugging (FECS stalls, golden-save mismatch) | on-board loop with register diff against nvgpu trace | H | 10-15 [INFERENCE] |

Total coding: ~21 pd (+3 optional G12) ; with bring-up **~30-40 pd**. G2+G3+G5 are the critical path (they gate the first FECS boot).

## 4. Open questions (only board or NVIDIA can answer)

1. Actual floorsweeping on this board: TPC fuse `0x21c38`, PES fuse `0x21dbc`, `0x21c1c`, active GPC `0x120078`, `top_*` 0x22430-0x22460 (AGX Xavier should be 4 TPC/8 SM; NX differs).
2. ECC enabled on Xavier? (`0x21228`, `0x409658`) - decides whether G8 is mandatory.
3. Silicon revision (T194 A01 vs later): gates the three workaround writes.
4. Is `ctl` type 0x21 / the per-VEID subctx header required by FECS for a single-subctx channel?
5. GV11B `alpha_nr_max`, `attrib_nr_max`, and whether nouveau's gfxp-based CB formula is valid (nvgpu uses a different formula).
6. Does NETD `MAJORV` = 0 match `0x40960c` (`ctx_state_store_major_rev_id`) on this silicon, and does the PMU-less (no LS PMU) ACR path accept `fecs_sig.bin`/`gpccs_sig.bin` under nouveau's ACR (GvSecboot)?
7. Redistribution: licence permits unmodified blobs, so can nouveau accept in-tree firmware names `nvidia/gv11b/gr/{NETD_img,fecs,gpccs,fecs_sig,gpccs_sig}.bin`? Maintainer/NVIDIA decision.
8. Are the ctx reglists (regions 8-14,19-33,35+) needed for anything on non-debug use (ELPG/PM)? nvgpu loads them for ELPG & perfmon only [INFERENCE].

## 5. Test method per item (nothing run now)

| Gap | On-board readback / log |
|---|---|
| G1 | `nvkm_debug` chip name, boot0 (0x000000 `0x15b`, rev), enabled engines; check firmware request path `nvidia/gv11b/gr/...` in dmesg. |
| G2 | Log version, region count (34), `region_id/offset/size`, parsed pack counts: bundle 959, veid 22, sw_ctx 789, nonctx 325, method 1537 (3 packs); verify `bundle64 == NULL`; compare md5 of the unmodified file against the L4T package. |
| G3 | Log lsfw fields (`bootloader_size 0x100`, `imem_offset 0x7e00/0x3400`, `app_resident_code_size ALIGN(inst)`, `data`); after the ACR run read FECS cpuctl `0x409100`, falcon mailbox0 `0x409040`, ctxsw mailbox0 `0x409800`; GPCCS cpuctl `0x41a100`; dump the WPR LSB headers and compare with an nvgpu WPR trace on the same board (GvSecboot). |
| G4 | Read `0x22430..0x22460`, `0x120078/74/6c`, `0x21c38`, `0x21dbc`, `0x502608`, `0x500c30..`, `0x500c50`, `0x409604`; print resulting `gpc_nr, tpc_nr, ppc_nr, sm_nr, tpc_total, ppc_mask`; read back `0x405b60`/`0x405ba0` after sm_id config; compare against `NVGPU_GPU_IOCTL_GET_TPC_MASKS`/`VSMS_MAPPING` output from the stock nvgpu driver on the same board. |
| G5 | After golden save read FECS image size via method 0x10 (`0x409500/0x409504` -> `0x409800`), zcull 0x16, pm 0x25, preempt 0x1a; compare the CB-related registers written by `gv11b_gr_init_commit_global_*` (`V:gr_init_gv11b_fusa.c`) with a register trace of nvgpu on the same board (exact addresses taken from that trace; not enumerated here). |
| G6 | Dump the first 0x100 bytes of the golden image: expect 0x600dc0de at 0xfc, `ctl` at 0x0c, `num_save_ops/num_restore_ops` at 0xf4/0xf8; try both `ctl` values. |
| G7 | Read back `0x418880`, `0x418890/94`, `0x4188b0/b4/b8`, `0x419bd8`, `0x419ba4`, `0x400080`, `0x419c04`, `0x408850`, `0x408958`, `0x409c24` after init; diff vs the same readback under nvgpu (kernel module on stock L4T). |
| G8 | After scrub: read the status regs (0x504358, 0x50436c, 0x504624, 0x504638, 0x50464c, 0x50268c/0x40968c) for zero error counts; read `0x21228` and `0x409658` before/after. |
| G9 | Read `0x419ea8/0x419eac` and per-SM `0x504728/0x50472c`; deliberately launch a bad compute kernel and expect a warp ESR trap rather than a silent hang. |
| G10 | Trace the FECS handshake: ctxsw mailbox0 `0x409800` after each method (expect 1 = pass, 2 = fail per `hw_gr_gv11b.h` `mailbox_value_pass/fail`), mailbox1 `0x409804`, mailbox6 `0x409818` after `start_fecs`, falcon mailbox `0x409040`; confirm the set_watchdog_timeout method (0x409500/0x409504) completes with pass. |
| G11 | Log every ILLEGAL_MTHD (`0x400108`/`0x400100`, class, mthd, data); run a minimal compute channel (NVK or userspace test) and confirm no 0x23c/0x250 traps remain. |
| G12 | Dump `0x400108` (gr_exception), `0x400100` (gr_intr), `0x400130/0x400138` (exception1/exception_en readback), `0x41ac94` (gpcs_gpccs_gpc_exception_en), `0x502c90` (gpc0 gpccs exception); run with the minimal enable set first and add bits one at a time. |
| G13 | Per-GPC zcull count from `gr_gpc0_fs_gpc` 0x502608 (field layout [INFERENCE]) and the `zcull` image size from FECS method 0x16 (0x409500/0x409504 -> 0x409800); ZBC table read-back through the nouveau ZBC path. |
| G14 | Boot with nvgpu first and capture a register-write trace of its GR init (kprobe/tracefs on `gk20a_writel` equivalents or mmio trace) to diff with nouveau's `NvDebug` register log. |
