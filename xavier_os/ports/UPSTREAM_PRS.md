# Upstream PRs & Synced Port Status (`volta-forever` & `nvdriver`, 2026-12-03)

Both port forks have been synced and rebased onto their current upstream heads, reconciled with upstream improvements, verified live on Jetson AGX Xavier (`15w-stock`), and tracked cleanly against upstream PRs.

---

## 1. `nbald/volta-forever` (`BlivionIaG/volta-forever`)

* **Upstream base:** `main` @ `184a917916a72271dc6fb358d9211096e6c4b3bc` (`v0.1.7`)
* **Integration branch (`feat/aarch64-xavier-sm72`):** `c1e4a76` (rebased onto `pr/vf-sass-target-sm` `e275c65`, plus `9f6ea25` AAPCS64 `vf-fwdgen` / `tests/forward` fixes & tests)
* **Key upstream changes reconciled & community follow-ups:**
  - Updated `crates/vf-adapt`, `crates/vf-sass` (including `e275c65` `VF_DEVICE_SM`), and scoreboard/controls validation (`v0.1.7`), preserving `Policy::cuda_12_6()` cleanly on `feat/aarch64-xavier-sm72`.
  - Opened hardware test report [`nbald/volta-forever#37`](https://github.com/nbald/volta-forever/issues/37) (Jetson AGX Xavier `GV11B` `sm_72`, L4T R36 `540.5.0`, CUDA `12.6`, Arch Linux ARM `aarch64`).
  - Posted CCCL `Policy1000` (`640` threads) vs `Policy600` (`256` threads) root-cause confirmation on [`nbald/volta-forever#34`](https://github.com/nbald/volta-forever/issues/34#issuecomment-7376198248) linking open PR `#29`.

### Stacked & Standalone PR Branches

| Order | Head Branch -> Base | Head SHA | Status | Scope |
|---|---|---|---|---|
| 1 | [`pr/vf-sass-target-sm`](https://github.com/nbald/volta-forever/pull/30) -> `nbald:main` | `e275c65` | **OPEN (`#30`, `MERGEABLE`)** | Parameterize `Options::target_sm` (`sm_70` default, `sm_72` `EF_CUDA_SM72` via `VF_DEVICE_SM`) in `vf-sass`, `vf-adapt`, `reference` |
| 2 (independent) | [`pr/aarch64-fwdgen-bf16tc`](https://github.com/nbald/volta-forever/pull/36) -> `nbald:main` | `9f6ea25` (`12ab7de` + `102d221` + `9f6ea25`) | **OPEN Draft (`#36`)** | AAPCS64 forwarding stubs + ABI probe/stack words (`x0..x7` / `d0..d7`, >16 B composites by pointer), CUDA 12.6 self-forward, `sm_72` `bf16tc`, `libcudart` 13 `cudaDeviceProp` + prefetch/advise ABI adapter, AAPCS64 `tests/forward/stack.sh` |
| 3 | `pr/aarch64-proxy-audit` -> `BlivionIaG:pr/vf-sass-target-sm` (or `nbald:main` once `#30` merges) | `2cc3dc8` | Ready (stacked on `#30`) | AAPCS64 trampolines (`vf-proxy/build.rs`), 644-symbol Tegra R36 export table (`symbols/libcuda-540.5.0-r36-aarch64.txt`), `sm_72` detection, CUDA 13->12.6 compat hooks (`cuGetProcAddress*` `12060`, attrs `136..=147`, `cuEventElapsedTime_v2`, `cuCtxCreate_v4`), `vf-audit` `(7, 0) \| (7, 2)` |
| — | `feat/aarch64-xavier-sm72` (integration branch) | `c1e4a76` | Live-verified | Combines `#30` + `pr/aarch64-proxy-audit` + `#36` + `Policy::cuda_12_6()`, `vf-jitlink`, `vf-cli`, `scripts/vf` AArch64/Xavier defaults & `vf doctor` support |

### Verification Receipts (`volta-forever`)

* Portable crates locally (`macOS`, `pr/aarch64-fwdgen-bf16tc` @ `9f6ea25`): `cargo fmt --all -- --check` PASS, `cargo clippy -p vf-fwdgen -p vf-sass -p vf-adapt -p vf-ptx -p vf-fatbin -p vf-tables --all-targets -- -D warnings` PASS, `cargo test -p vf-fwdgen -- --skip reads_the_system_libc` (`25 passed, 0 failed, 1 filtered out`; `reads_the_system_libc` expects Linux `libc.so.6`).
* Draft PR `#36` (`pr/aarch64-fwdgen-bf16tc` @ `9f6ea25`) on Xavier (`aarch64` Linux `7.3.6-xavier1-gpu`): `cargo fmt --all -- --check` PASS, `cargo clippy -p vf-fwdgen -p vf-sass -p vf-adapt -p vf-ptx -p vf-fatbin -p vf-tables --all-targets -- -D warnings` PASS, `cargo test` on those 6 crates PASS (`26/26` in `vf-fwdgen`), `tests/forward/stack.sh` PASS (`all tests passed`, including `inverse: child signal 11`), `tests/forward/bf16.sh` PASS (`verify: 5 files`, 27 host checks + 31 controls PASS; `package-refusals.sh` skipped without built `dist/`).
* Full workspace on Xavier (`aarch64` Linux, `feat/aarch64-xavier-sm72` @ `c1e4a76`): `cargo test --workspace` (`609 passed, 0 failed, 1 ignored` across all workspace crates: `46+7+9+2+4+15+26+14+97+269+120`), `tests/forward/stack.sh` PASS, `tests/forward/bf16.sh` PASS (pre-existing `build_and_test.sh --install`, `test_xavier_sm72.sh` `4/4` PASS, and `test_cuda13_full.sh` `ALL CUDA 13 FULL STACK GATES PASSED` with `0` dmesg errors and `CmaFree=426772->426772 KiB` verified on `777438a` + refreshed `0001-aarch64-xavier-sm72-cuda126.patch`).

### Next `gh pr create` Command (`nbald/volta-forever`, after `#30` merges)

```bash
# Proxy PR (after PR #30 merges onto nbald/volta-forever:main)
gh pr create --repo nbald/volta-forever --base main \
  --head BlivionIaG:pr/aarch64-proxy-audit \
  --title "vf-proxy,vf-audit: AArch64 AAPCS64 trampolines, Tegra R36 table, sm_72 & CUDA 13->12.6 compat" \
  --body "Adds AAPCS64 proxy assembly trampolines, 644-symbol Tegra R36 libcuda export table, sm_72 detection with device-first caller gating, and pre-13.0 driver compatibility fallbacks (cuGetProcAddress* 12060, attrs 136..=147, cuCtxCreate_v4, cuEventElapsedTime_v2). Verified on Xavier."
```

---

## 2. `QuixiAI/nvdriver` (`BlivionIaG/nvdriver`)

* **Upstream base:** `master` @ `e2923fa9` (already includes 8 merged PRs: `#224`, `#355`, `#356`, `#437`, `#440`, `#443`, `#444`, `#452`)
* **Integration branch (`feat/arm64-xavier-gv11b`):** `138f926a` (`0` conflicts, clean working tree)

### Upstream PR Status (19 PRs Total: 8 Merged, 11 Open `MERGEABLE`)

| PR | Head Branch -> Base | Head Commit | Status | Scope |
|---|---|---|---|---|
| [`QuixiAI/nvdriver#224`](https://github.com/QuixiAI/nvdriver/pull/224) | `pr/arm64-linux7-kbuild-compat` -> `QuixiAI:master` | `69626f6e` | **MERGED** | ARM64 NEON/FP checker regex fix, PAC/BTI ABI mismatch, `--strip-unneeded`, LP64 guards |
| [`QuixiAI/nvdriver#355`](https://github.com/QuixiAI/nvdriver/pull/355) | `pr/gv11b-arch-mmu-fw` -> `QuixiAI:master` | `a30c424a` | **MERGED** | Tegra194 `GV11B` (`0x15b`) `chip_arch` profile, `VoltaIntegrated` MMU, `gv11b_fw` parsers |
| [`QuixiAI/nvdriver#356`](https://github.com/QuixiAI/nvdriver/pull/356) | `pr/gv11b-rmapi-sysmem-userd` -> `QuixiAI:master` | `9994d34a` | **MERGED** | `GV11B` (`0x15b`) Volta controls, `FERMI_VASPACE_A`, channels, `SystemCoherent` USERD |
| [`QuixiAI/nvdriver#437`](https://github.com/QuixiAI/nvdriver/pull/437) | `pr/gv11b-bringup-plan` -> `QuixiAI:master` | `0a7aa537` | **MERGED** | Pre-GSP bring-up stage plan & 40-bit sysmem WPR/BAR2 contract (`gv11b_bringup.rs`) |
| [`QuixiAI/nvdriver#440`](https://github.com/QuixiAI/nvdriver/pull/440) | `pr/volta-3d-2d-engine-classes` -> `QuixiAI:master` | `63e250c3` | **MERGED** | Volta 3D (`0xc397`) & 2D (`0x902d`) graphics engine classes on GR0 |
| [`QuixiAI/nvdriver#443`](https://github.com/QuixiAI/nvdriver/pull/443) | `pr/gv11b-power-limits-nvml` -> `QuixiAI:master` | `33c16c09` | **MERGED** | 10W–30W (`15W` default) Xavier power limits & NVML controls |
| [`QuixiAI/nvdriver#444`](https://github.com/QuixiAI/nvdriver/pull/444) | `pr/gv11b-hwmon-platform` -> `QuixiAI:master` | `b28c77f4` | **MERGED** | Bus-agnostic `hwmon_adapter` `struct device` registration (`"nvdriver"`) |
| [`QuixiAI/nvdriver#452`](https://github.com/QuixiAI/nvdriver/pull/452) | `pr/gv11b-class-db-no-bar0-media` -> `QuixiAI:master` | `5159f2b6` | **MERGED** | Filter discrete GV100 BAR0 NVDEC/NVENC (`0xc3b0`/`0xc3b7`) on `GV11B` (`0x15x`) |
| [`QuixiAI/nvdriver#385`](https://github.com/QuixiAI/nvdriver/pull/385) | `pr/gv11b-platform-driver` -> `QuixiAI:master` | `433d5cee` | **OPEN (`MERGEABLE`)** | Opt-in (`tegra_gv11b=0` default) `nvidia,gv11b` `platform_driver`, `!dev->pm_domain` reset guard (BPMP `MRQ_PG`), bus-agnostic `rmapi_node`, C11 host fixture |
| [`QuixiAI/nvdriver#434`](https://github.com/QuixiAI/nvdriver/pull/434) | `pr/gv11b-fw-bar2-core` -> `QuixiAI:master` | `43b7441a` | **OPEN (`MERGEABLE`)** | 10-blob `/lib/firmware/gv11b/*.bin` validator, sysmem BAR2 bind encoder (`0xe0xxxxxx`), `gv11b_platform.rs` FFI + unit tests |
| [`QuixiAI/nvdriver#435`](https://github.com/QuixiAI/nvdriver/pull/435) | `pr/gv11b-platform-fw-bar2-irq` -> `QuixiAI:master` | `75339ca9` | **OPEN Draft (`MERGEABLE`)** | Stacked on `#385` + `#434`: `tegra_gv11b_bringup=0..2` opt-in FW loader, sysmem BAR2 (`0x1714`) readback, GIC stall/nonstall IRQs, `"nvdriver"` hwmon & BPMP `clk_get_rate` |
| [`QuixiAI/nvdriver#438`](https://github.com/QuixiAI/nvdriver/pull/438) | `pr/gv11b-cuda-rmapi-identity` -> `QuixiAI:master` | `e423f50a` | **OPEN (`MERGEABLE`)** | `sm_72` GR params, Xavier identity strings, and 4-PCE `CeMapping`-derived CE caps |
| [`QuixiAI/nvdriver#439`](https://github.com/QuixiAI/nvdriver/pull/439) | `pr/gv11b-uvm-dma-and-sm72-suite` -> `QuixiAI:master` | `9c3a7015` | **OPEN (`MERGEABLE`)** | `nv_rs_uvm_dma_bits_for_boot0` (40-bit DMA propagation in `rmapi_node`/`uvm_node`) & `tools/cuda_parity_suite.c` `dev:<idx>` + `NV_RS_CUDA_ARCH` |
| [`QuixiAI/nvdriver#441`](https://github.com/QuixiAI/nvdriver/pull/441) | `pr/drm-tegra-render-node` -> `QuixiAI:master` | `7c0bf732` | **OPEN (`MERGEABLE`)** | Opt-in `nvidia_rs_drm.ko tegra_gv11b=1` render-only DRM slot (`gpu_id=0xffff0000`, `modeset=0`) coexisting with `tegra-drm` |
| [`QuixiAI/nvdriver#455`](https://github.com/QuixiAI/nvdriver/pull/455) | `pr/gv11b-docs-bringup-parity` -> `QuixiAI:master` | `d1571266` | **OPEN Draft (`MERGEABLE`)** | `README.md` Xavier row, `docs/PARITY_AND_UNLOCKS.md`, `docs/GPU_BRINGUP_GUIDE.md` Stage 3c (`#385`/`#434`/`#435`/`#441` scoped), `docs/INSTALL.md` FW note |
| [`QuixiAI/nvdriver#467`](https://github.com/QuixiAI/nvdriver/pull/467) | `pr/gv11b-dvfs-clk-policy` -> `QuixiAI:master` | `949f21e8` | **OPEN (`MERGEABLE`)** | `gv11b_dvfs.rs`: 15 Xavier BPMP `GPCCLK` OPPs (`114.75`–`1377 MHz`), `10W`/`15W`/`30W` ceilings, honest `HwmonSample` builder |
| [`QuixiAI/nvdriver#468`](https://github.com/QuixiAI/nvdriver/pull/468) | `pr/gv11b-fb-mmu-privring-core` -> `QuixiAI:master` | `edc0178b` | **OPEN (`MERGEABLE`)** | `gv11b_fb.rs`: privring enum (`0x12004c`), sysmem FB init (`0x100c10`/`cc8`/`ccc`/atomics/`ce4`), PRI FIFO wait + sysmem TLB inv, 9-bit engine fault decode |
| [`QuixiAI/nvdriver#469`](https://github.com/QuixiAI/nvdriver/pull/469) | `pr/gv11b-gr-sysmem-golden` -> `QuixiAI:master` | `a2e25180` | **OPEN (`MERGEABLE`)** | `gr_golden.rs` sysmem aperture bind/save + `gv11b_gr.rs` FECS/GPCCS handshake, GR/MMU deltas, SM ECC scrub (`GV11B_SM_ECC_CONTROL_REGS`) |
| [`QuixiAI/nvdriver#470`](https://github.com/QuixiAI/nvdriver/pull/470) | `pr/gv11b-acr-wpr-pmu-core` -> `QuixiAI:master` | `26cba7af` | **OPEN (`MERGEABLE`)** | `gv11b_acr.rs` + `gv11b_acr_tests.rs`: fuse/SCP state, WPR1 reader (`0x100cd4`), `acr_ucode` parser, sysmem WPR blob composer, PMU HS ACR PIO runner |

### Verification Receipts (`nvdriver`)

* Host CI gates (`macOS`, integration branch `feat/arm64-xavier-gv11b` @ `138f926a`): `cargo fmt --all -- --check`, `cargo clippy --workspace --all-targets -- -D warnings`, `cargo test --workspace` (`nv-rs-abi`: `2 passed`; `nv-rs-core`: `1424 passed, 0 failed, 150 ignored`; integration tests `17 passed, 0 failed`), C11 `platform_driver.c host fixture: PASS`, and `tools/cuda_parity_suite.c` `-Wall -Wextra -Werror` compile clean.
* Live signed ARM64 hardware verification (`[O]`) on Jetson AGX Xavier (`Linux 7.3.6-xavier1-gpu`, `sig_enforce=Y`, `sddm` stopped -> `rmmod nvgpu` -> Stages 0/1/2 -> `rmmod nvidia_rs_drm nvidia_rs` -> `nvgpu` + `sddm` restored):
  - Native ARM64 `nv-rust.o_binary` + 0-warning `modpost` `.ko` link; `check_kernel_module.py` PASS (`no_ARM64_NEON_FP`, `no_ARM64_x18_clobber_under_scs`, `no_unsupported_GOT_relocations`, `largest_stack: 960`).
  - **Stage 0 (`insmod nvidia_rs.ko tegra_gv11b=1 tegra_gv11b_bringup=0` + `nvidia_rs_drm.ko tegra_gv11b=1`):** `boot0=0x15b000a1`, `boot42=0x15ba1000`, `dma=40-bit`, `irq=217`, `/dev/nvidia-rs-{ctl,rmapi-ctl,rmapi-gpu0,uvm}`, `NV_ESC_CARD_INFO` `gpu_id=0xffff0000`, `/dev/nvidia-rs-rmapi-gpu0` open OK, `hwmon` (`name=nvdriver`): `gpc_clock_mhz=318`, `power1_cap=15000000`, `temp1_max=95000`, `temp1_crit=105000`, DRM render node `nvidia-drm 1.0.0` (`DRM_NVIDIA_GET_DEV_INFO: gpu_id=0xffff0000 primary=1 sync_fd=1 alloc=0`) coexisting cleanly with `tegra` DRM.
  - **Stage 1 (`tegra_gv11b=1 tegra_gv11b_bringup=1`):** `bringup=1 fw=1 bar2=0xe0677b3e hwmon=1` (10 `/lib/firmware/gv11b/*.bin` validated, 4 KiB 40-bit coherent sysmem BAR2 alloc, GIC IRQs `217`/`218`).
  - **Stage 2 (`tegra_gv11b=1 tegra_gv11b_bringup=2`):** `bringup=2 fw=1 bar2=0xe07d7b77 hwmon=1` (`NV_PBUS_BAR2_BLOCK` `0x1714` live write/readback OK, clean unload, `nvgpu` + `sddm` restored cleanly).
* `gv11b_bridge/run_live_gv11b.sh` on Xavier (`Linux 7.3.6-xavier1-gpu` over `/dev/nvgpu/igpu0/*` + `/dev/nvmap`): `4/4` unit tests, `0` `libcuda`/`libcudart` linkage, live Gates 1–8 PASS (`Gate 4`: `8.83 GB/s`, `Gate 5`: `wmma_gemm_opt_1024` `0.729 TFLOPS`, `wmma_gemm_128x128_2048` `1.346 TFLOPS` `max_abs_diff=0.000000`, `--swiglu-pipeline` `0.000000`, `--attention-pipeline` `0.000000`, `Gate 6`: `51223 launches/s`, `Gate 7`: `NvStatus::OK` + `sysmem_userd CMD_SCHEDULE=OK`, `Gate 8`: `16/16` rounds, `0` leaks, `0` dmesg errors, `CmaFree 426772->426772 KiB`).
