# GV11B Direct Hardware Engine (`nv_rs_core` over `/dev/nvgpu/igpu0/*` + `/dev/nvmap`)

Pure-Rust multi-engine hardware driver bridge driving the Jetson AGX Xavier's integrated
`GV11B` (`17000000.gpu`, chip ID `0x15b`) directly through Linux `/dev/nvgpu/igpu0/*` and
`/dev/nvmap` using `QuixiAI/nvdriver`'s `nv_rs_core` and `nv_rs_abi` crates — with **zero**
`libcuda.so.1` or `libcudart.so` linkage or runtime usage.

## Why This Exists

`QuixiAI/nvdriver` targets discrete PCIe NVIDIA GPUs (`nv_rs_core` + `nvidia_rs.ko`). Xavier's
on-die `GV11B` iGPU is wired on Tegra `host1x` / `nvmap` and driven by `nvgpu.ko` rather than
PCIe. This bridge connects `nv_rs_core`'s Volta compute, channel, netlist, MMU, and RM API
modules directly to the live `nvgpu` UAPI on Xavier without modifying `nv_rs_core`.

## Verification Gates

1. **Gate 1 — Live Characteristics (`NVGPU_GPU_IOCTL_GET_CHARACTERISTICS`):**
   Opens `/dev/nvgpu/igpu0/ctrl`, handles both R36+ (`328 B` with `numa_domain_id` + tail) and
   R35 (`312 B`) structs, verifies `chip_id == 0x15b` (`arch = 0x150`, `impl = 0xb`),
   `compute_class == 0xc3c0`, `threed_class == 0xc397`, `gpfifo_class == 0xc36f`,
   `dma_copy_class == 0xc3b5`, and cross-checks against `nv_rs_core::gpu::chip_arch`,
   `nv_rs_core::gpu::gr_golden::method_class_kind`, `nv_rs_core::mmu` (`VoltaIntegrated`),
   and `nv_rs_core::gpu::gv11b_fw::GV11B_POLICY` (`sm_72`).
2. **Gate 2 — Live Firmware Netlist & Descriptor Parse:**
   Reads `/usr/lib/firmware/gv11b/NET{A,B,C,D}_img.bin` (`[31, 31, 31, 34]` regions) plus
   `acr_ucode_prod.bin`, `fecs.bin`, `gpccs.bin`, and `gpmu_ucode_desc.bin` via
   `nv_rs_core::gpu::gv11b_fw`.
3. **Gate 3 — Direct `GV11B` Compute Dispatch (`nv_rs_core::compute::gv100`):**
   Allocates a unified GPU AS (`[0x4000000, 0x2000000000)`), maps write-combined coherent
   buffers (`code`, `constants`, `output`, `qmd`, `completion`, `pushbuf`), binds a TSG +
   channel with `USERMODE_SUBMIT` (`SETUP_BIND` + `mmap(ctrl_fd)` doorbell at `0x90`),
   allocates `VOLTA_COMPUTE_A` (`0xc3c0`), and executes `gv100::CODE` (`native_hello_sm70.bin`)
   across 3 distinct seeds (`0` mismatches).
4. **Gate 4 — Live Hardware Copy Engine (`VOLTA_DMA_COPY_A` `0xc3b5`):**
   Allocates `VOLTA_DMA_COPY_A` (`0xc3b5`), encodes Volta Copy Engine pushbuffer methods on
   subchannel `4` (`SET_OBJECT`, `SET_SEMAPHORE_A/B/PAYLOAD`, `OFFSET_IN_UPPER/LOWER`,
   `OFFSET_OUT_UPPER/LOWER`, `LINE_LENGTH_IN`, `LINE_COUNT=1`, `LAUNCH_DMA` pitch non-pipelined
   with 1-word semaphore release + sysmem flush), transfers `4 MiB` (`1,048,576` u32 words)
   verifying `4194304/4194304` exact bytes (`0` mismatches), and benchmarks 32x `4 MiB` copies
   reporting measured Copy Engine `GB/s` and median latency.
5. **Gate 5 — Pure-Rust ELF Cubin Loader & Parameterized QMD 2.2 (`--cubin`):**
   `src/cubin.rs` parses 64-bit `EM_CUDA` ELF cubins with zero external crates (extracting
   `.text.<kernel>`, register count via `sh_info >> 24` / `EIATTR_REGCOUNT`, `.nv.shared.<kernel>`,
   `.nv.constant0.<kernel>`, and `.nv.info.<kernel>` `EIATTR_PARAM_CBANK` / `EIATTR_KPARAM_INFO`),
   and `src/qmd.rs` encodes parameterized QMD 2.2 descriptors (`NVC3C0_QMDV02_02`).
   `run_live_gv11b.sh` compiles two `sm_72` fixtures offline via `/usr/local/cuda-12.6/bin/nvcc -arch=sm_72 -cubin`:
   - **Kernel A (`axpy_kernel`):** Multi-block FP32 AXPY (`64 blocks x 256 threads = 16,384`
     elements, `0` mismatches).
   - **Kernel B (`wmma_matmul_16x16x16`):** Volta FP16 WMMA Tensor Core `16x16x16` HMMA
     (`wmma::mma_sync`), verified against CPU FP32 reference (`max_abs_diff < 1e-2` across `256`
     output elements), **Kernel C (`wmma_gemm_256`)**, a tiled `256x256x256` (`16x16` blocks)
     Volta FP16 WMMA Tensor Core GEMM verified elementwise across all `65,536` outputs (`max_abs_diff < 1e-2`)
     with HMMA TFLOPS reporting, **Kernel D (`wmma_gemm_smem_512`)**, a shared-memory-tiled
     4-warp (`128` threads/block, `4 KiB` static SMEM, `__syncthreads()`) `512x512x512` FP16 WMMA
     Tensor Core GEMM verified across all `262,144` outputs with timed average TFLOPS reporting,
     **Kernel E (`wmma_gemm_smem_1024`)**, a bank-free `1024x1024x1024` SMEM-tiled FP16 WMMA
     Tensor Core GEMM (`1,048,576` elements, `0.177–0.179 TFLOPS`), **Kernel F (`wmma_gemm_opt_1024`)**,
     a double-buffered `64x64` CTA (`4` warps, `2x2` = `4` independent `16x16` WMMA accumulators per warp,
     `uint4` loads, `19 KiB` double-buffered SMEM) reaching **`0.460–0.474 TFLOPS`** (`2.58–2.65x`,
     `max_abs_diff=0.000000`), **Pipeline F (`--swiglu-pipeline`)**, a 4-kernel chained Transformer
     SwiGLU MLP (`256x256` Gate / Up / SiLU / Down), and **Pipeline G (`--attention-pipeline`)**,
     a 3-kernel chained Multi-Head Causal Scaled Dot-Product Self-Attention (`H=4, S=128, D=64`:
     `attn_qk_scores` -> `attn_causal_softmax` -> `attn_pv_matmul`) executed on a single `GpuChannel`
     via `USERMODE_SUBMIT` (`32,768` elements, `max_abs_diff=0.000000`, `fd_delta=0`, `CmaFree` delta
     `0 KiB`, zero `libcuda`).
6. **Gate 6 — Zero-Syscall Batched `USERMODE_SUBMIT` Stress Benchmark:**
   Pre-binds one `USERMODE_SUBMIT` channel + `VOLTA_COMPUTE_A` with 100 pre-populated
   CB0/QMD/pushbuffer/GPFIFO slots, executes 100 consecutive hardware launches with **zero**
   `ioctl` syscalls inside the hot loop, reports median / p95 / min / max latency (`us`) and
   launches/sec, and verifies `0/100` output mismatches, `fd_delta=0`, and `CmaFree` drift.
7. **Gate 7 — `nv_rs_core::rmapi` Authentic `GV11B` Channel/Engine Lifecycle Self-Test:**
   Instantiates `ControlNode<8, 64, StdRmAlloc>` populated with live `GV11B` (`0x15b`, `sm_72`,
   `fb_size = 0`, `video = None`) characteristics and floorsweeping metadata, verifying `NV_ESC_CARD_INFO`,
   `gpu_open`, full `RM_ALLOC` (`0x41` / `0x80` / `0x2080` / `0x2081` / `0x90f1` `FERMI_VASPACE_A` /
   `0x3e` `CLASS_SYSTEM` USERD + notifier / `0xa06c` TSG / `0x9067` share / `0xc36f` channel /
   `0xc3c0` compute / `0xc3b5` copy / `0xc361` usermode), client controls (`CMD_PROBED_IDS`,
   `CMD_ATTACHED_IDS`, `CMD_ID_INFO_V2`), `rmapi::gpu::{arch_info, grmgr_fs_info}`, unlocked `GV11B`
   device/subdevice `RM_CONTROL` (`CMD_NUM_SUBDEVICES`, `CMD_VA_CAPS`, `CMD_MC_GET_MANUFACTURER`,
   `CMD_ARCH_INFO`, `CMD_CLASS_ENGINE_ID`, `CMD_WORK_SUBMIT_TOKEN` = `0x10`, `CMD_SCHEDULE`), and
   reverse-order `RM_FREE` teardown all return `NvStatus::OK`.
8. **Gate 8 — Concurrent Dual-Channel `VOLTA_DMA_COPY_A` + `VOLTA_COMPUTE_A` Overlap:**
   Opens two independent `USERMODE_SUBMIT` channels (`0xc3b5` Copy Engine + `0xc3c0` Compute) inside
   one GPU address space, enqueues both engines concurrently before polling either completion
   semaphore across `16` rounds (`1 MiB` copy + compute payload), verifies `0` mismatches,
   `fd_delta=0`, and `CmaFree` stability.

## Files

- `Cargo.toml`: Standalone pure-Rust crate depending only on `nv-rs-core` and `nv-rs-abi`
  (pinned fork commit `5bef734b08d4d752fba52a2c259ba859d750cc0f` on `BlivionIaG/nvdriver` `feat/arm64-xavier-gv11b`, rebased on `f983e916f70311a1de6dcc215885957e5dcf1b07`, zero crates.io dependencies).
- `src/nvgpu_abi.rs`: Hand-written MIT ABI structs, ioctl encodings, Volta CE/compute method
  constants, compile-time size/request assertions, and minimal libc FFI bindings.
- `src/gpu_ctx.rs`: Shared RAII `/dev/nvgpu/igpu0/ctrl` + `/dev/nvmap` session, bulk WC writes, buffer mapping,
  channel setup, and capacity-guarded batched/zero-syscall usermode doorbell submission helpers.
- `src/qmd.rs`: Parameterized Volta QMD 2.2 (`NVC3C0_QMDV02_02`) and pushbuffer encoder + unit tests.
- `src/cubin.rs`: Zero-dependency 64-bit CUDA ELF cubin parser and CB0 packer + unit tests.
- `src/util.rs`: FP16 conversion, FD/CmaFree helpers, and unit tests.
- `src/dispatch.rs`: Single-page DMA control slot packing and batched/single cubin submission + layout tests.
- `src/pipelines.rs`: Gate 5 `sm_72` cubin, GEMM, SwiGLU MLP, and Causal Self-Attention pipelines.
- `src/gates.rs`: Hardware gates 1–4, 6, and 8.
- `src/rmapi_gate.rs`: Gate 7 `nv_rs_core::rmapi` unified system-memory USERD & channel lifecycle checks.
- `src/main.rs`: CLI entry point (`nvdriver-gv11b-runner`).
- `run_live_gv11b.sh`: Board verification script (`ldd`, live gates 1–8, offline `nvcc -arch=sm_72 -cubin`
  fixture builds including `wmma_gemm_256`, `wmma_gemm_smem_512`, `wmma_gemm_smem_1024`,
  `wmma_gemm_opt_1024`, `--swiglu-pipeline`, and `--attention-pipeline`, `dmesg` check, `--rebuild`).

## Usage

Run all 8 live gates on Xavier from a host with SSH configured:

```bash
ssh xavier 'bash -s' < xavier_os/ports/nvdriver/gv11b_bridge/run_live_gv11b.sh
```

Rebuild from source on Xavier, run unit tests, reinstall `/opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner`,
and run all gates:

```bash
ssh xavier 'bash -s -- --rebuild' < xavier_os/ports/nvdriver/gv11b_bridge/run_live_gv11b.sh
```

Select a specific gate, submission path, pipeline, or cubin directly on Xavier:

```bash
/opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner [--gate1..--gate8] [--usermode|--submit-ioctl]
/opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner --cubin <file.cubin> [--kernel <name>] [--grid XxYxZ] [--block XxYxZ]
/opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner --swiglu-pipeline <gemm_cubin> <swiglu_cubin>
/opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner --attention-pipeline <cubin_dir>
```
