# Xavier OS: Arch Linux ARM + Omarchy + CUDA on a Jetson AGX Xavier

The reproducible port layer (CUDA 12.6 stack, OpenCV, the cuDSS-compatible solver, GPU storage and the validation suites) is described in [PORT-LAYER.md](./PORT-LAYER.md).

**Status: private, unreleased, one board (v0.2.0).** This is a recipe, a fetcher and a validation suite for turning an NVIDIA Jetson AGX Xavier Developer Kit into an Arch Linux ARM machine with the Omarchy desktop (Hyprland), a mainline Linux 7.3.6 kernel (`7.3.6-xavier1-gpu` + `tegra194-p2972-0000-dla.dtb`; `6.18.63-xavier3-gpu` kept as `arch-mainline-L4-prev`) with NVIDIA's out-of-tree R36.5 GPU stack, pure CUDA 12.6.85, open-source NVML, Docker + rootless Podman 6.2.1 (CDI), isolated R36 Vulkan 1.3.251 compute, and a firewall. It runs on the maintainers' board. **It has never been run by anyone else, on any other board, with any other disk, display, network, key or user name.** Nothing in it has been published, pushed, uploaded or sent anywhere, and nothing is public; going public needs a new explicit decision by the owner (`docs/decisions/0017-distribution-model.md`).

Not affiliated with Omarchy, NVIDIA or Arch Linux ARM. "Omarchy" is a registered mark of its owner; this is an unofficial downstream layer (ADR 0015). NVIDIA's software is **not** part of this tree: your machine downloads it from NVIDIA with your own licence acceptance ([LICENSES.md](LICENSES.md)).

## Who it is for

A second person with:
- a Jetson AGX Xavier Developer Kit **32 GB** (other SKUs untested, `[INFERENCE]` they differ), an NVMe SSD installed, wired Ethernet, an HDMI display;
- a **micro-USB data cable** for the debug serial console (**required** for the install and for recovery, see [SAFETY.md](SAFETY.md));
- a real **Linux x86_64** machine with USB and docker (flashing and building; macOS, VMs and WSL cannot flash; aarch64 builders are untested);
- a USB key (55-60 GiB, destroyed), about 120 GB of free disk on the builder, an ssh-reachable place for one backup of about 23 GB;
- several hours: about 3 h of unattended building plus about 3-4 h of attended work; a full day is realistic (INSTALL section 1).

Who it is **not** for: anyone who needs a supported product, a stable system, an update path, TensorRT 10.x, a GPU-accelerated desktop by default, Wi-Fi/Bluetooth, other Jetson models, or a no-serial install. See [SUPPORT-MATRIX.md](SUPPORT-MATRIX.md).

## What you get (on the maintainers' board)

- **OS & Desktop:** Arch Linux ARM rolling (pinned at build time), Omarchy 4.5.0 (`omarchy-desktop` 0.1.0-5) with 12 downstream patches, Hyprland 0.57.2 (CPU rendering via Mesa llvmpipe by default; an experimental GPU-compositing session + sandboxed `chromium-gpu` is opt-in), `200M` journald cap, and weekly `xavier-cve-watch.timer` (`arch-audit`).
- **Kernels:** mainline `7.3.6-xavier1-gpu` + `tegra194-p2972-0000-dla.dtb` (DEFAULT `arch-mainline-L4`, module signing enforced, native DT MAC, NVDLA Core 0/1), `6.18.63-xavier3-gpu` as `arch-mainline-L4-prev` rollback, `7.3.6-xavier4k-gpu` (`64 KiB` pages + `nvidia-fs`) as opt-in `arch-mainline-L5` GDS label, and stock `5.10.216-tegra` as `primary`.
- **Native Compute Stack (Pure CUDA 12.6.85):** runs natively on Tegra R36.5.2 UMD (`driver 12060`, `sm_72` GV11B; legacy CUDA 12.2.2 retired/uninstalled on L4, `4.2 GiB` freed; `nvcc 12.6.85`, cuBLAS 12.6.1.4, cuFFT, cuRAND, cuSPARSE, cuSOLVER, cuDNN 9.10.2, Nsight Systems/Compute, `xavier_lite` native `sm_72` W4A16 server, open-source NVML `xavier_os/nvml/` ABI `12.540.5.0`, isolated R36 Vulkan 1.3.251 compute ICD `/opt/xavier-vulkan/r36/libxavier_vk_icd.so`).
- **Containers & Security:** Docker 29.10.1 and Podman 6.2.1 (rootless `pasta` + rootful bridge NAT) with full GPU/NVML/`nvidia-smi`/`1331 MHz` EMC CDI parity (`/run/cdi/xavier.json`), `ufw` active, and a 139-check read-only validation suite plus functional tests. Counts from the feature matrix: 72 WORKS, 53 WORKS-WITH-CAVEAT, 4 BROKEN, 1 BLOCKED, 27 NOT-TESTED, 12 NOT-PLANNED = 169 rows (`docs/status/FEATURES.md`, 2026-11-28).
- **Future CUDA 13 & `nvdriver` Internal-`GV11B` Path (`volta-forever` & `nvdriver` ports):** upstream NVIDIA CUDA 13.x drops Volta (`sm_70`/`sm_72`), while Tegra R36 L4T UMD stays pinned at `12060`. The `volta-forever` port bridges future CUDA 13 workloads (10 forwarded CUDA 13/12 libraries to `/usr/local/cuda-12.6/lib64`, native `sm_72` `bf16tc` Volta HMMA Tensor Core cuBLAS variants, PTX `8.7+`/`sm_75+` lowering such as `tanh.approx.f32` down to `sm_72`/PTX `8.5`, `sm_75` cubin SASS translation, `LD_AUDIT` driver/NVML spoofing, plus an opt-in CUDA `13.0.2` `FETCH-ONLY` toolchain via `xavier-nvcc-13 -cudart shared`), with explicit limits (no native FP8, TMAs, or Ampere/Hopper+ hardware instructions; static `libcudart_static.a` unsupported). Meanwhile the `nvdriver` ARM64 port supports both discrete PCIe GPUs (DevKit x16 slot) and internal `GV11B` (`0002` Tegra194 platform/sysmem HAL, full Linux `7.3.6-xavier1-gpu` `nvidia_rs.ko` Kbuild + `182/182` ksymtab audit, and live 7-gate `gv11b_bridge/` driving `VOLTA_COMPUTE_A`, `VOLTA_DMA_COPY_A`, `.cubin` AXPY/WMMA, and zero-syscall `USERMODE_SUBMIT` on `GV11B` with zero `libcuda.so.1`). See [PORT-LAYER.md](PORT-LAYER.md) and [SUPPORT-MATRIX.md](SUPPORT-MATRIX.md).

## Honest status in five lines

1. Every step in [INSTALL.md](INSTALL.md) carries `[TESTED on our board by <report>]` (the underlying script ran on the maintainers' board with their constants) or `[UNTESTED]`. The `xavier-os` wrapper CLI and the parameterisation have **never run on hardware**.
2. Several scripts still carry the maintainers' board facts (NVMe PARTUUID, key model and size, host names, MAC) and will **refuse** other hardware until parameterised (INSTALL section 3, ADR 0017 D4).
3. Nobody has run a second person's install, an update, a hang recovery, a restore from backup or a 12 h soak.
4. You build your own kernel with your own module-signing key; there is no prebuilt kernel (ADR 0017 D2).
5. The board can lock itself out (retry counter, no fallback boot entry, serial-only boot menu): read [SAFETY.md](SAFETY.md) **before** the first command.

## Quick start (10 lines; read INSTALL.md before running any of it)

```text
 1. xavier-os init; edit ~/.config/xavier-os/config           # your user, hostname, ssh key, USB key device [UNTESTED]
 2. xavier-os doctor                                          # workstation + (read-only) board checks      [UNTESTED]
 3. xavier-os fetch --group all                               # NVIDIA + vendor inputs, sha256-pinned, licence prompt [UNTESTED]
 4. xavier-os build                                           # packages + rootfs, about 1.5 h unattended    [UNTESTED]
 5. xavier-os build --target kernel --kernel build            # about 70 min, generates YOUR signing key      [UNTESTED]
 6. xavier-os flash-plan --yes   (board in recovery mode)     # flashes JetPack 5.1.7 / L4T R35.6.5 + NVMe   [UNTESTED]
 7. xavier-os image --yes; then follow its board-side steps   # USB key, serial digit, NVMe migration       [UNTESTED; underlying scripts TESTED on our board]
 8. stage the GPU kernel, add the menu entry, boot it by serial digit (INSTALL phase E)                       [UNTESTED; TESTED with our values]
 9. xavier-os install-onboard --yes                           # Omarchy desktop, firewall, GPU units         [UNTESTED]
10. xavier-os validate  (then FIRST-HOUR.md)                  # 139 read-only checks; expect identity FAILs  [UNTESTED]
```

## Documents

| Document | Read it for |
|---|---|
| [SAFETY.md](SAFETY.md) | the never-do list with reasons, the lock-out model, what to do on a hang |
| [INSTALL.md](INSTALL.md) | the full numbered procedure, placeholders, timings, rollback |
| [FIRST-HOUR.md](FIRST-HOUR.md) | the checklist that proves the install (validation suite) |
| [SUPPORT-MATRIX.md](SUPPORT-MATRIX.md) | what was tested, what was not, known broken |
| [ARCHITECTURE.md](ARCHITECTURE.md) | boot chain, package layers, kernel and signing, data flow (diagrams) |
| [TROUBLESHOOTING.md](TROUBLESHOOTING.md) | incidents that really happened and their fixes |
| [FAQ.md](FAQ.md) | short answers |
| [LICENSES.md](LICENSES.md), [SCRUB.md](SCRUB.md) | what is shareable and under which licence; what is removed from an export |
| [DEVELOPER.md](DEVELOPER.md) | the `xavier-os` CLI, tests, export |
| `docs/decisions/0017-distribution-model.md` | why it is distributed this way; open questions |

## Evidence

Claims cite the maintainers' repository: `docs/status/{CURRENT,FEATURES}.md`, `docs/decisions/`, `docs/research/omarchy-port/NN-*.md` (reports, abbreviated `R<NN>`), `docs/setup/flash-playbook.md`, `xavier_os/REPRODUCE.md`, `xavier_os/lock/*`. If your copy lacks a cited file, it was removed by the scrub because it carried the maintainers' personal data ([SCRUB.md](SCRUB.md)); the claim stays labelled by its source. Anything not observed is `[INFERENCE]`.

## Where to send results

`<REPORT-DESTINATION: not decided>`: there is no public place. Keep your serial logs and validation output (FIRST-HOUR section 5) and scrub anything personal before sharing it with anyone.
