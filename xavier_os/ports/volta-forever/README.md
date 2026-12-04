# volta-forever port for Jetson AGX Xavier (`aarch64`, `sm_72`)

Reproducible source port of [`BlivionIaG/volta-forever`](https://github.com/BlivionIaG/volta-forever)
(pinned upstream commit `184a917916a72271dc6fb358d9211096e6c4b3bc` on `main`, matching [`nbald/volta-forever`](https://github.com/nbald/volta-forever)) for NVIDIA Jetson AGX Xavier
(`aarch64`, GV11B `sm_72`, Tegra R36 driver `12060`, CUDA `12.6.85`), plus an opt-in
CUDA `13.0.2` (`linux-sbsa`) compiler toolchain installer and full 10-library live verification suite.

## What the patch changes

`patches/0001-aarch64-xavier-sm72-cuda126.patch` keeps `x86_64` behavior intact and adds
`aarch64` / `sm_72` / CUDA 12.6 support across the workspace (pure text; `kernels.fatbin` is
rebuilt from `kernels.cu` via `scripts/build-bf16-kernels.sh`):

- **`crates/vf-proxy`**:
  - Extracts and selects the 644-symbol Tegra R36 export table (`symbols/libcuda-540.5.0-r36-aarch64.txt`) on `aarch64`, gating `x86_64`-only `cuCtxSynchronize_v2` and `cuCtxGetDevice_v2`.
  - Adds AAPCS64 naked pass-through and atomic-counting trampolines in `build.rs` touching only `x16`/`x17` (saving `x9` transiently in `counted_*` and preserving `x0`–`x8`, `v0`–`v7`, `x30`, and `sp`).
  - Adds AAPCS64 `noting_caller!` and caller-passing `naked_asm!` wrappers in `src/hooks.rs`, queries `cuGetProcAddress*` with `12060` fallback for CUDA `12.7+`/`13.0` queries, returns `0` for unsupported CUDA `12.7+` device attributes (`136..=147`) on valid devices, falls back `cuCtxCreate_v4(..., NULL, ...)` to `cuCtxCreate_v2` on pre-`13000` drivers, aliases `cuEventElapsedTime_v2` to `cuEventElapsedTime` on `aarch64`, and uses `config().policy.device_sm` instead of hardcoded `(7, 0)` in capability hooks, `fit.rs`, and `lazy.rs`.
  - Adds `/usr/lib/aarch64-linux-gnu/nvidia` and `/usr/lib/aarch64-linux-gnu` to `REAL_LIBCUDA_PATHS` on `aarch64`, queries `cuDriverGetVersion` (`12060 -> ptx_max=(8,5)`, `12020 -> (8,2)`, `13000 -> (9,0)`), and defaults runtime `device_sm` to `72` on `aarch64`.
- **`crates/vf-sass` & `crates/vf-adapt`**:
  - Adds `target_sm` (`70` default, `72` on Xavier) to `vf_sass::translate::Options` so translated cubins are tagged with `EF_CUDA_SM72` (`0x48` low byte) — empirically required on Tegra R36 `nvgpu` (which rejects `sm_70` `e_flags` with `CUDA_ERROR_INVALID_SOURCE = 300`, while executing `sm_70` SASS cleanly once tagged `72`).
  - Updates `vf_adapt::Policy` (`runs`, `lower_ptx`, `translatable`, `adapt_cubin`, `Policy::cuda_12_6()`).
- **`crates/vf-audit`**:
  - Matches physical compute capability `(7, 0) | (7, 2)` in `nvml_device_get_cuda_compute_capability` for compatibility with `/usr/local/lib/libnvidia-ml.so.1` on Xavier under `LA_SYMB_NOPLTENTER | LA_SYMB_NOPLTEXIT`.
- **`crates/vf-fwdgen` & `bf16tc` Volta Tensor Core Acceleration**:
  - Adds AAPCS64 forwarding assembly in `common.S`, `bf16_variant.S`, `emit.rs`, and `bf16.rs`.
  - Builds `bf16tc` (`forward/bf16tc/{libcublas.so.13,libcublasLt.so.13,libvf_cublas_bf16.so}`) with native `sm_72` machine code in `kernels.fatbin` (`scripts/build-bf16-kernels.sh`, CUDA 12.6 `nvcc -arch=sm_72`) and `runtime.c` support for `sm_72` + cuBLAS `12.6.1`, enabling `VF_CUBLAS_BF16_TC=1` (Volta HMMA Tensor Core path for TN BF16 GEMMs) and `VF_CUBLAS_BF16_SKINNY=1`.
  - Adds `cudart` (`libcudart.so.13 -> libcudart.so.12`) and `cudnn` (`libcudnn.so.9 -> libcudnn.so.9`) specs in `libs.rs`, remaps `cudaMemPrefetchAsync*` / `cudaMemAdvise` to `*_v2` and translates `cudaGetDeviceProperties{,_v2}` between CUDA `12.6` (`1032 B`) and `13.0` (`1008 B`) `cudaDeviceProp` ABI layouts via `vf_cudart13_get_device_properties`, plus optional `--new` self-forward mode in `main.rs` / `verify.rs` for generating CUDA 13 -> `/usr/local/cuda-12.6/lib64` forwarders (`libcudart.so.12`, `libcublas.so.12`, `libcublasLt.so.12`, `libcufft.so.11`, `libcurand.so.10`, `libcusolver.so.11`, `libcusparse.so.12`, `libnvrtc.so.12`, `libcudnn.so.9`).
  - Fixes `elf.rs` `.dynsym` parsing to skip `STB_LOCAL` / unnamed section entries emitted by modern GNU `ld` on `aarch64`, and fixes the `reads_the_system_libc` test path.
- **`crates/vf-jitlink`, `crates/vf-cli`, `scripts/`**:
  - Defaults `vf-jitlink`, `vf-translate`, and `vf-ptxas` to `sm_72` / CUDA 12.6 (`/usr/local/cuda-12.6`) on `aarch64`.
  - Updates `scripts/build.sh`, `scripts/build-forwarders.sh`, and `scripts/vf` (`find_cuda12` + `vf doctor` Xavier recognition + installing `dist/bin/vf`).

## Opt-in CUDA `13.0.2` Toolchain & Boundaries

`install_cuda13_toolchain.sh` fetches and SHA-256-verifies 8 pinned NVIDIA `linux-sbsa` `FETCH-ONLY` archives (`cuda_nvcc 13.0.88`, `libnvvm 13.0.88`, `cuda_cudart 13.0.96`, `cuda_cccl 13.0.85`, `cuda_crt 13.0.88`, `libnvjitlink 13.0.88` headers, `cuda_cuobjdump 13.0.85`, `cuda_nvdisasm 13.0.85`) into `/opt/cuda-13.0`, wires link-time `.so` stubs to `/opt/volta-forever/forward/*`, creates `/opt/cuda-13.0/bin-wrap/nvcc -> /usr/local/bin/xavier-nvcc-13` (pass `--wrappers-only` to refresh wrappers offline), and installs `/usr/local/bin/xavier-nvcc-13` (transparently rewriting `-arch=sm_72`/`compute_72` -> `sm_75`/`compute_75`, `-std=c++14` -> `c++17`, and passing `-Xlinker -rpath-link=/opt/volta-forever/forward`), `/usr/local/bin/xavier-cuda-13-env` (with `VF_CUBLAS_BF16_TC=1` and `VF_CUBLAS_BF16_SKINNY=1` enabled by default; override with `=0`), and reversible `/usr/local/bin/xavier-cuda-select [12.6 | 13.0 | status]` without modifying `/usr/local/cuda-12.6` (login default stays `12.6`; toggling `13.0` sets login `PATH="/opt/cuda-13.0/bin-wrap:..."` + `LD_LIBRARY_PATH` without global `LD_AUDIT`, and `cuda-extended` achieves `27 pass / 0 fail / 2 warn / 2 skip` on CUDA `13.0.2`).

**Real-world LLM build & `VF_CAPABILITY=7.5` (`bench_llama_cuda13.sh`):**
- Projects that compile CUDA kernels with `__launch_bounds__` keyed on `__CUDA_ARCH__` (such as `llama.cpp`'s `mmvq.cu`, where `sm_75` compiles `MMVQ_PARAMETERS_TURING` 64 threads while host `computeCapability == 7.2` picks 128 threads) must run under `VF_CAPABILITY=7.5` when compiled with `xavier-nvcc-13` (`-arch=sm_75`).
- With `FORCE_CUBLAS=ON` (`-DGGML_CUDA_FORCE_CUBLAS=ON`, default in `bench_llama_cuda13.sh`), cuBLAS Tensor Core GEMM prefill reaches full native `12.6.85` parity+: `Llama-3.2-3B-Instruct-Q4_K_M.gguf` `pp512 = 357.24` (`2.40x` vs MMQ `148.76`) / `tg128 = 17.65–17.97 tok/s`, and `Qwen3.8-27B-UD-Q4_K_M.gguf` (`15.42 GiB`, `qwen35`) `pp128 = 23.45` (`+44.4%` vs MMQ `16.24`) / `tg32 = 2.68 tok/s` (`0` kernel/dmesg errors).

**Honest scope & requirement:**
- **Use `-cudart shared` (default in `xavier-nvcc-13`):** dynamically linked binaries bind `libcudart.so.13`, which `vf` forwards to `libcudart.so.12` on Tegra R36 (`driver 12060`). Statically linking `libcudart_static.a` embeds CUDA 13 internal `cuGetExportTable` checks that fail on Tegra driver `540.5.0` (`cudaErrorSoftwareValidityNotEstablished = 103`).
- **ISA bounds:** `GV11B` executes `sm_72` (Volta) machine code only; there is no native hardware FP8, TMA, or Ampere/Hopper+ silicon instructions.

## Build, verify, and install on `<BOARD_HOST>`

On the Xavier board (with Rust and CUDA 12.6 installed):

```bash
# Build volta-forever + native sm_72 bf16tc, run workspace unit tests, and run smoke tests:
bash xavier_os/ports/volta-forever/build_and_test.sh

# Build, test, and install to /opt/volta-forever + /usr/local/bin/vf:
bash xavier_os/ports/volta-forever/build_and_test.sh --install

# Install opt-in CUDA 13.0.2 toolchain (/opt/cuda-13.0 + xavier-nvcc-13 + xavier-cuda-13-env + xavier-cuda-select):
bash xavier_os/ports/volta-forever/install_cuda13_toolchain.sh

# Toggle login default cleanly without touching CUDA 12.6:
xavier-cuda-select status

# Run full CUDA 13 + bf16tc (cuBLAS + cublasLt) + 10-library + Gate E live verification suite:
bash xavier_os/ports/volta-forever/test_cuda13_full.sh

# Run standalone live sm_72 smoke tests against /opt/volta-forever:
bash xavier_os/ports/volta-forever/test_xavier_sm72.sh

# Build & benchmark llama.cpp under CUDA 13.0.2 (sets VF_CAPABILITY=7.5) vs native CUDA 12.6.85:
bash xavier_os/ports/volta-forever/bench_llama_cuda13.sh
```

## Licensing

Upstream `volta-forever` is licensed under Apache-2.0 (`LICENSE`), with `crates/vf-tables`
licensed under LGPL-2.1-only (`crates/vf-tables/LICENSE`). See `NOTICE` for full attribution
preserved verbatim from upstream. NVIDIA CUDA `13.0.2` archives fetched by
`install_cuda13_toolchain.sh` are strictly `FETCH-ONLY` and never redistributed.
