# Xavier OS (`v0.2.5`)

**Reproducible Arch Linux ARM + Omarchy + Mainline Linux `7.3.6-xavier1-gpu` + CUDA `12.6.85` / `13.0.2` + Open Driver Recipes for NVIDIA Jetson AGX Xavier (`32 GB` DevKit, `Tegra194` / `GV11B sm_72`)**

> **Disclaimer:** NVIDIA, Jetson, Xavier, Volta, CUDA, NVML, nvidia-smi, and Tegra are trademarks of NVIDIA Corporation. This independent community project is not affiliated with or endorsed by NVIDIA Corporation and **never redistributes proprietary NVIDIA binaries, `.deb` packages, firmware blobs, or CUDA SDK headers**. Vendor components are strictly fetch-only under upstream EULAs after explicit user acceptance ([docs/ship/LICENSES.md](./docs/ship/LICENSES.md)).

**Read [`AGENTS.md`](./AGENTS.md) and [`docs/ship/README.md`](./docs/ship/README.md) first.**

---

## Start Here (Ship Documentation)

| Document | Purpose |
|---|---|
| [`docs/ship/README.md`](./docs/ship/README.md) | Overview, scope, hardware requirements, and current boundaries |
| [`docs/ship/INSTALL.md`](./docs/ship/INSTALL.md) | Step-by-step installation, flashing, and kernel staging procedure |
| [`docs/ship/SAFETY.md`](./docs/ship/SAFETY.md) | UEFI retry counter, lock-out prevention, serial recovery rules |
| [`docs/ship/SUPPORT-MATRIX.md`](./docs/ship/SUPPORT-MATRIX.md) | Tested vs. untested subsystems and known caveats |
| [`docs/ship/PORT-LAYER.md`](./docs/ship/PORT-LAYER.md) | Mainline kernels, CUDA `12.6`/`13.0`, open NVML/GDS, `nvdriver` & `volta-forever` ports |
| [`docs/ship/ARCHITECTURE.md`](./docs/ship/ARCHITECTURE.md) | Boot chain, package layering, kernel signing, and data flow |
| [`docs/ship/LICENSES.md`](./docs/ship/LICENSES.md) | SPDX manifests and third-party fetch-only rules |
| [`docs/ship/SCRUB.md`](./docs/ship/SCRUB.md) | Deterministic export and secret/vendor-binary scrub policy |
| [`docs/decisions/`](./docs/decisions/) | Architecture Decision Records (ADRs) |

---

## What Is Included in `Xavier OS`

- **CLI & Reproducible Build Pipeline (`xavier_os/ship/xavier-os`, `xavier_os/Makefile`):** Deterministic package recipes (`PKGBUILDs`), pinned inputs (`xavier_os/lock/`), Ansible/bootstrap tooling (`ansible/`), and the scrubbing exporter (`xavier-os export`).
- **Mainline Kernels:** Linux `7.3.6-xavier1-gpu` (`4 KiB` default + NVDLA DTB), `6.18.63-xavier3-gpu` LTS rollback, and opt-in `7.3.6-xavier4k-gpu` (`64 KiB` GPUDirect Storage).
- **Compute & AI Toolchains:** Pure CUDA `12.6.85` host stack, opt-in CUDA `13.0.2` via [`BlivionIaG/volta-forever`](https://github.com/BlivionIaG/volta-forever), isolated Vulkan `1.3.251` compute ICD, and `xavier_lite/` (`sm_72` W4A16 inference server + `pytest` suite).
- **Open-Source Driver & Clean-Room Utilities:**
  - `xavier_os/ports/nvdriver/` — `gv11b_bridge` zero-`libcuda.so.1` Rust CUDA Driver API shim over `/dev/nvgpu/igpu0/*` + `/dev/nvmap` (supporting Volta QMDs, Copy Engine `0xc3b5` coherence, usermode doorbells `0xc361`, persistent CUDA Graphs, and `NVC3C0_SET_SKEDCHECK` for `96 KiB` shared-memory kernels) plus `nvidia_rs.ko` ARM64 Kbuild patches.
  - `xavier_os/nvml/` — Clean-room `libnvidia-ml.so.1` & `nvidia-smi` (`0 MiB` CMA).
  - `xavier_os/gds/xcufile/` — Clean-room synchronous GPUDirect Storage (`cuFile*`) client over `nvidia-fs`.

---

## Companion Public Repositories

| Repository | Scope |
|---|---|
| [`BlivionIaG/xavier-forall`](https://github.com/BlivionIaG/xavier-forall) | Ecosystem manifest, coverage matrix (`COVERAGE.md`), and cross-repo license audit CLI |
| [`BlivionIaG/nvdriver`](https://github.com/BlivionIaG/nvdriver) | Open-source Rust GPU driver fork (`ARM64` PCIe + internal `GV11B` Stages `0..5` + upstream PR stack) |
| [`BlivionIaG/volta-forever`](https://github.com/BlivionIaG/volta-forever) | Run CUDA `13.0.2` applications (`bf16tc` + ABI translation) on Volta (`sm_70`/`sm_72`) |
| [`BlivionIaG/TensorFold`](https://github.com/BlivionIaG/TensorFold) | Volta `sm_72` inference compute & multimodal kernels (`Inkling-2`, `LFM3` W8A8, `LFM3-Omni`) |
| [`BlivionIaG/xavier-nvml`](https://github.com/BlivionIaG/xavier-nvml) | Standalone clean-room `libnvidia-ml.so.1` & `nvidia-smi` |
| [`BlivionIaG/xcufile`](https://github.com/BlivionIaG/xcufile) | Standalone clean-room synchronous `cuFile*` GDS client |
| [`BlivionIaG/xavier-tools`](https://github.com/BlivionIaG/xavier-tools) | Standalone V4L2 M2M `NVENC`/`NVDEC`/`VIC` & power/fan/EMC utilities |
| [`BlivionIaG/xavier-lite`](https://github.com/BlivionIaG/xavier-lite) | Standalone PagedAttention-lite W4A16 `sm_72` inference server |
