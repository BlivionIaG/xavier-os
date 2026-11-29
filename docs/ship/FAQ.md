# FAQ

Evidence key: `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`, `ADR` = `docs/decisions/`, `FEAT` = `docs/status/FEATURES.md`, `REPRO` = `xavier_os/REPRODUCE.md`, `PB` = `docs/setup/flash-playbook.md`. Tags: `[TESTED on our board by <source>]`, `[UNTESTED]`, `[INFERENCE]`. Everything below describes the maintainers' one board; nobody else has run this.

## About the project

**Is this published? Can I download it?**
No. Nothing has been published, pushed, forked or uploaded anywhere; this tree exists only on the maintainers' machines. Going public needs a new explicit decision by the owner (ADR 0017 open question 1, ADR 0015). If you have it, it was handed to you privately.

**What is it, in one sentence?**
A reproducible recipe (v0.2.0) that turns a Jetson AGX Xavier devkit into an Arch Linux ARM machine with the Omarchy desktop, a mainline `7.3.6-xavier1-gpu` (+ `dla.dtb`) kernel (`6.18.63-xavier3-gpu` kept as `arch-mainline-L4-prev`) plus NVIDIA's out-of-tree R36.5 GPU stack, pure CUDA 12.6.85, open-source NVML, Docker + rootless Podman 6.2.1 (CDI), isolated R36 Vulkan 1.3.251 compute, and a firewall (`docs/status/CURRENT.md`, `docs/projects/omarchy-xavier.md`).

**Is it affiliated with Omarchy, NVIDIA or Arch Linux ARM?**
No. "Omarchy" is a registered mark of its owner (USPTO Reg. 8250209, Omacom Foundation); this project is an unofficial downstream layer and must not be presented as Omarchy (ADR 0015 Risks). NVIDIA, Jetson, L4T and CUDA are NVIDIA's marks; Arch Linux ARM is a separate project. Licences: [LICENSES.md](LICENSES.md).

**Is it stable?**
Not claimed. The 12-hour soak never completed (first run aborted at 81 min by a page-cache effect on the CMA reading, relaunch stopped by hand; no result exists). Updates, hang recovery and a second person's install were never exercised (`docs/status/CURRENT.md`, FEAT V06, O13, B09).

## Hardware

**Which boards work?**
Tested: one AGX Xavier Developer Kit **32 GB** with a 500 GB class NVMe. Other SKUs (64 GB, 16 GB, 8 GB, Industrial) `[UNTESTED]`; Xavier NX and any Orin are out of scope ([SUPPORT-MATRIX.md](SUPPORT-MATRIX.md)).

**Do I need an NVMe drive?**
Yes for the tested path. eMMC-only is `[UNTESTED]` (FEAT S06).

**Do I need a serial console? I do not have the adapter.**
For the tested path: yes. The boot menu digit is read only from the debug serial port, so reaching the rescue key, the stock kernel, the previous kernel or the UEFI menu needs it; every recovery (ADR 0013) needs it too. The installer prints a no-serial variant (DEFAULT on the rescue key) that was never run from the flashed system and has no hang recovery: `[UNTESTED]`, not recommended. A micro-USB data cable is all the "adapter" the devkit needs: the FTDI bridge is on the board (PB 6b).

**Why is a USB key involved at all?**
The flash gives a sample Ubuntu rootfs; the project builds the Arch rootfs on a USB key, boots it, and replaces the NVMe contents in place from there (ADR 0006, 0011). Flashing the Arch tarball directly was never tried (`REPRO` section 3, untested alternative).

**Do I need a TV or monitor?**
For the desktop, yes. The tested display is one TV over HDMI at 1080p60; 4K60 is marginal, DisplayPort untested (FEAT D01-D05). Headless operation of the server parts (CUDA, Docker) is exercised over ssh.

**Can I use Wi-Fi/Bluetooth?**
The devkit has none; no USB dongle was tested (FEAT N05).

## Software choices

**Why Arch Linux ARM and a mainline kernel instead of JetPack?**
JetPack 5 means Ubuntu 20.04 on a 5.10 kernel with security debt (6,142 known CVEs against 5.10.216, EOL December 2026; FEAT K02, X08). The project defaults to mainline `7.3.6-xavier1-gpu` (+ `dla.dtb`, with `6.18.63-xavier3-gpu` LTS kept as `L4-prev` and `7.3.6-xavier4k-gpu` for `64 KiB` GDS on `L5`) and carries NVIDIA's R36.5 GPU stack out of tree (ADR 0008, 0009, FEAT K01, K09, R50-R51).

**Is the GPU used for the desktop?**
By default no: Hyprland runs on the CPU (llvmpipe), at 1080p60 (FEAT D06). An opt-in, experimental session puts only the compositor on the GPU (ADR 0016, FEAT D09). Chromium and GL clients still draw on the CPU unless you opt in further (`chromium-gpu` + `chromium-gpu-sandbox` with `libgpuc-fdbroker.so` passed on `7.3.6-xavier1-gpu`, ANGLE/WebGL2, `Seccomp=2`, ADR 0016, FEAT D10, R53).

**Which CUDA, and what about CUDA 13?**
**Current native stack — Pure CUDA 12.6.85:** L4 runs pure CUDA 12.6.85 natively on Tegra R36.5.2 UMD (`driver 12060`, `sm_72` GV11B; legacy CUDA 12.2.2 was retired and uninstalled from L4 in R53, freeing `4.2 GiB`, and remains only as a stock `primary` fallback recipe). cuBLAS 12.6.1.4, cuFFT, cuRAND, cuSPARSE, cuSOLVER, cuDNN 9.10.2, Nsight Systems/Compute, `xavier_lite` (`sm_72` W4A16 server), open-source NVML (`xavier_os/nvml/`), ONNX Runtime 1.22.0 CUDA EP, OpenCV 4.11 CUDA, and Docker/Podman GPU CDI all run on this stack; TensorRT 10.3/10.4 still fail on T194 (legacy TRT 8.5.2/8.6.2 runs GPU/DLA engines). Sample llama.cpp result: Qwen3-8B Q4_K_M about `149.30` tok/s prompt, `8.74` tok/s generation at the stock desktop power mode (`docs/status/cuda.md`, R50).
**Future CUDA 13 compatibility path (`volta-forever` & `nvdriver`):** upstream NVIDIA CUDA 13.x drops Volta (`sm_70`/`sm_72`) while Tegra R36 L4T UMD stays pinned at `12060`. The `volta-forever` Xavier port bridges future CUDA 13 workloads (10 forwarded libraries to `/usr/local/cuda-12.6/lib64`, native `sm_72` `bf16tc` Volta Tensor Core cuBLAS variants, PTX `8.7+`/`sm_75+` lowering such as `tanh.approx.f32` down to `sm_72`/PTX `8.5`, `sm_75` cubin SASS translation, `LD_AUDIT` NVML spoofing, and an opt-in `FETCH-ONLY` CUDA `13.0.2` toolchain via `xavier-nvcc-13 -cudart shared`). Explicit limits: no native FP8, TMAs, or Ampere/Hopper+ hardware instructions on GV11B, and static `libcudart_static.a` is unsupported. For open Rust GPU driver control, the separate `nvdriver` ARM64 dual-bus port supports both discrete PCIe GPUs in the DevKit's PCIe x16 slot (`0001`) and internal `GV11B` (`0002` `VoltaIntegrated` sysmem MMU + `nvidia,gv11b` platform HAL, verified `7.3.6-xavier1-gpu` `nvidia_rs.ko` Kbuild, and live 7-gate `gv11b_bridge/` with zero `libcuda.so.1`; loading an unsigned `.ko` into `sig_enforce=Y` requires the user's signing key).

**Can I use MAXN or `jetson_clocks`?**
Not tested and not approved (FEAT P05). The GPU clock cap and EMC pin reproduce the stock 15 W desktop mode.

## Building and licences

**Do you ship NVIDIA's files?**
Never. Your machine downloads them from NVIDIA's own servers with *your* acknowledgement of NVIDIA's licences, checked against pinned sha256 values (`xavier-os fetch`, `xavier_os/lock/inputs.lock`; ADR 0017 D1). If NVIDIA removes a file we cannot replace it (R20 G2).

**Do you ship a kernel?**
No. You build it (about 70 min at 4 CPUs, 40 GB disk) with a signing key generated on your machine, so no key is shared and no binary is redistributed. A prebuilt GPL kernel is a possible later, private step that needs a licence audit, a dedicated release key and a two-build reproducibility check first (ADR 0017 D2, D6).

**Why do I need to keep a signing key?**
The kernel enforces module signatures (`MODULE_SIG_FORCE=y`): modules signed by another key do not load, and DKMS cannot work. Lose the key and you can still run the installed kernel, but any new kernel or module must be rebuilt together with a new key (REPRO "New keys", FEAT K03). The maintainers' own backup/restore of theirs was only recently made and never restore-tested (R32 section 8).

**Will my build be identical to yours?**
No. A different key changes every kernel and module hash; Arch Linux ARM keeps no archive, so the exact package set may no longer exist (R20 G1, G4); the Omarchy dependency closure is unpinned (G6). What *is* reproducible: 23/23 and 18/18 package files built twice are bit-identical, and the rootfs tarball is content-reproducible (FEAT R03, R04). No kernel was ever built twice (FEAT K10).

**Can I build on macOS or in a VM?**
No for flashing (boot-ROM handshake fails; PB 6b). Builds need Linux with docker; x86_64 is the tested builder, aarch64 `[UNTESTED]`. `xavier-os doctor`, `export` and ssh-based steps work from a Mac `[UNTESTED]`.

## Operation

**The board will not boot after I pressed RESET a few times.**
Probably the retry counter ran out: `RootfsStatusSlotA = 0xFF`. See [SAFETY.md](SAFETY.md) section 1 and [TROUBLESHOOTING.md](TROUBLESHOOTING.md) 1.1.

**How do I go back to the stock firmware/Ubuntu?**
A fresh flash of the NVIDIA BSP (PB "Reverting"; the maintainers went JetPack 4.3 to 5.1.7 that way). The in-place migration's own rollback restores Ubuntu from *your* backup; a restore was never performed (FEAT S07).

**Can I update the system?**
No tested procedure exists (FEAT O13, M02, M03). Do not run `pacman -Syu`. A new kernel is staged as a new label and tried by serial digit before promotion; changed packages are deployed with `pacman -U` (INSTALL section 11).

**Is it secure?**
Partly. Module signing is enforced; the kernel is current LTS; the sysctl hardening is partial; ufw is on (reboot persistence was not yet proven); published Docker ports stay LAN-reachable; the login user has NOPASSWD sudo by default; the package repository is unsigned (FEAT X01-X08, K03). The `primary` stock-kernel entry has no firewall (FEAT X08).

**Why does the first boot after a power-off need the POWER button?**
After a soft `poweroff` the board is in soft-off and the barrel plug alone does not power it on (`docs/status/CURRENT.md`).

**Where do I report problems?**
There is no public place yet: `<REPORT-DESTINATION: not decided>`. Keep the serial log and the output of `xavier-os doctor`.

**What does "[TESTED on our board by ...]" mean?**
That the underlying procedure ran on the maintainers' board with their hardware, their user name, hostname, MAC, disk identifiers and keys, and the cited report records the result. It does **not** mean the `xavier-os` wrapper or your parameterised values were tested.
