# Support matrix: what was tested, what was not, what is known broken

**Rule of this document: "supported" means "ran on the maintainers' one board". Everything else is `[UNTESTED]`.** No second board, second network, second NVMe, second TV or second builder has ever been used. Counts and rows come from the maintainers' feature matrix (`docs/status/FEATURES.md`, state 2026-11-28: 72 WORKS / 53 WORKS-WITH-CAVEAT / 4 BROKEN / 1 BLOCKED / 27 NOT-TESTED / 12 NOT-PLANNED = 169 rows). Evidence key: `FEAT <id>` = row of that file; `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`; `ADR` = `docs/decisions/`.

Tags: `[TESTED on our board by <report>]` = exercised by the maintainers on their board with their constants; `[UNTESTED]` = not exercised (reasoned only, marked `[INFERENCE]` where a guess is stated). The `xavier-os` wrapper CLI is new and has never run on hardware (see [DEVELOPER.md](DEVELOPER.md)).

## 1. Tested environment (the only one)

| Item | Tested value | Source |
|---|---|---|
| Board | NVIDIA Jetson AGX Xavier **Developer Kit, 32 GB** (stock DTB `tegra194-p2888-0001-p2822-0000`, SoC Tegra194, GPU GV11B sm_72, 8 Carmel cores) | `docs/status/cuda.md`, FEAT CU02 (31120 MiB, 8 SMs), R05 |
| Firmware / BSP | **JetPack 5.1.7 / L4T R35.6.5** (UEFI + QSPI flashed by `l4t_initrd_flash.sh`, BootOrderNvme overlay); the board came from JetPack 4.3 | `docs/setup/flash-playbook.md`, `AGENTS.md` section 0; ADR 0003 |
| Storage | **KIOXIA EXCERIA G2 500 GB** NVMe (PCIe Gen3 x4); rootfs on NVMe `APP` as ext4; eMMC holds bootloader + ESP (+ a stale copy of the flashed rootfs) | FEAT S01, B11, B12 |
| Rescue / bootstrap medium | **Kingston DataTraveler 3.0**, GPT + ext4 `ARCH-ROOT`, 55-60 GiB (a script guard demands exactly this class of key) | `xavier_os/scripts/usb/prepare_usb.sh`, FEAT S08, B04 |
| Display | **LG TV SSCR2** over HDMI: EDID read (256 B, 51 modes), **1920x1080@60 managed default**, 4K30 clean, 4K60 marginal | FEAT D01-D03, R25 section 11 |
| Input | one **Logitech USB Receiver (046D:C52B, Unifying)** with keyboard + mouse, **only inside the GPU-composited session** | FEAT I01 |
| Network | wired Ethernet, DHCP, 1 Gbps (Marvell 88E1510 PHY, `dwc-eth-dwmac`); no Wi-Fi/Bluetooth hardware | FEAT N01, N05 |
| Audio | HDMI audio on the TV, confirmed audible by the user once; analog output and microphone untested | FEAT A02, A03 |
| Serial console | micro-USB debug port, FT4232H (`0403:6011`) on the build host, Tegra console on the fourth port, 115200 8N1 | `docs/setup/flash-playbook.md` 6b |
| Flash host | **Fedora 44 x86_64**, real hardware, USB passthrough not used (needs OpenSSH >= 10 patch, mke2fs >= 1.47 config) | flash-playbook 6b, ADR 0007 |
| Build host | the same Fedora 44 x86_64 machine, 8 cores, docker + qemu-user binfmt; builds capped at 2-4 CPUs, `nice -n 19` | `xavier_os/REPRODUCE.md` section 0, `MANIFEST.md` |
| Kernel | mainline **7.3.6**, release `7.3.6-xavier1-gpu` + `tegra194-p2972-0000-dla.dtb` (DEFAULT `arch-mainline-L4`), `6.18.63-xavier3-gpu` as `arch-mainline-L4-prev` (menu 5), `7.3.6-xavier4k-gpu` (`64 KiB` GDS) as `arch-mainline-L5` (menu 7); stock `5.10.216-tegra` on `primary` | FEAT K01, K08, K09, B02, R50-R51 |
| NVIDIA userland | L4T **R36.5.2** user-mode libraries with the out-of-tree R36.5 `host1x/nvmap/nvgpu/nvdla/tegra-drm` (L4 label); L4T R35.6.5 userland on the stock-kernel label | `xavier_os/packages/l4t-r36/README.md` |
| CUDA | **Pure CUDA 12.6.85** natively on Tegra R36.5.2 UMD (`driver 12060`, `sm_72` GV11B) on L4/L5 since R53 (legacy CUDA **12.2.2** retired/uninstalled from L4, `4.2 GiB` freed; `12.2` stays only as a stock `primary` fallback / rebuildable recipe). Individual 12.6 capabilities have focused tests, not a full-support claim | `docs/status/cuda.md`, ADR 0024, R37, R53 |
| OS | Arch Linux ARM (rolling, pinned by file at build time), systemd 262, Omarchy **4.5.0** base via our package `omarchy-desktop` 0.1.0-5, Hyprland 0.57.2 on Mesa llvmpipe, `200M` journald cap, `xavier-cve-watch.timer` (`arch-audit`) | `docs/status/CURRENT.md`, FEAT O01, X06, R53 |
| Containers / telemetry / Vulkan / firewall | Docker **29.10.1** (iptables backend + `--gpus` CDI) & **Podman 6.2.1** (rootless `pasta` + rootful bridge NAT + `/run/cdi/xavier.json`); open-source NVML (`xavier_os/nvml/`, ABI `12.540.5.0`, `0 MiB` CMA); isolated R36 Vulkan `1.3.251` compute ICD (`/opt/xavier-vulkan/r36/libxavier_vk_icd.so`); ufw active | FEAT C01, C04, C06, C07, G01, R51-R53 |

## 2. Not tested, therefore not supported

| Variation | Status | Why it matters |
|---|---|---|
| Other Jetson modules/SKUs: AGX Xavier **64 GB / 16 GB / 8 GB**, **Industrial**, Xavier NX, any Orin | `[UNTESTED]`, NX/Orin out of scope | The mainline DTB used is the single AGX Xavier devkit DTS `tegra194-p2972-0000`; different modules have different DTs/memory maps `[INFERENCE]` |
| Other JetPack/L4T releases (R35.7 / JetPack 5.1.8, JetPack 4.x, JetPack 6) | `[UNTESTED]` | the packaged `nvbootctrl`/L4T userland, the retry-counter model and the validation baselines are R35.6.5 (FEAT M04, ADR 0013 Residual risks) |
| Booting from **eMMC only** (no NVMe) | `[UNTESTED]` | flash script has `--emmc`; migration, labels and PARTUUID logic never ran on eMMC (FEAT S06) |
| Other NVMe models / sizes | `[UNTESTED]` | only the KIOXIA was used; the NVMe baselines even match the model name |
| Other USB sticks for the rescue/bootstrap key | `[UNTESTED]` | `prepare_usb.sh` only accepts a DataTraveler of 55-60 GiB today (to be parameterised, ADR 0017 D4) |
| Other displays, **DisplayPort**, HDMI CEC, 4K120 | `[UNTESTED]` | DP-1/DP-2 never connected (FEAT D05); the forced HDMI connector (`video=HDMI-A-1:e`) is tuned to the one TV |
| Other keyboards/mice, wired keyboards, typing at SDDM/lock screen, Bluetooth HID | `[UNTESTED]` | one wireless receiver in one session only (FEAT I01, I03) |
| Wi-Fi, Bluetooth, camera, DLA/PVA/OFA, hardware video encode/decode, analog audio, microphone | not planned / `[UNTESTED]` | no hardware, or engines bind but were never driven (FEAT N05, D07, Z02, A03) |
| Flash host: macOS, VM, WSL, aarch64 Linux | **does not work / `[UNTESTED]`** | macOS/VM cannot complete the boot-ROM handshake (reproduced, flash-playbook 6b); aarch64 host `[INFERENCE: x86_64 NVIDIA flash tools]` |
| Build host: aarch64 Linux, non-docker, non-Fedora | `[UNTESTED]` | `check-host.sh` accepts aarch64 but the kernel container is an amd64 image (`kernel-mainline/Dockerfile`) |
| A second person's whole flow, the `xavier-os` wrapper, a **no-serial first install**, a flash on a board already on R35.6.5, any MAXN/`jetson_clocks`/`nvpmodel` change | `[UNTESTED]` | never run; MAXN is not approved (FEAT P05) |
| Updates: `pacman -Syu`, `omarchy-update`, kernel update procedure | `[UNTESTED]` (FEAT O13, M02, M03) | partial-upgrade hazard; weekly `xavier-cve-watch.timer` (`arch-audit`, FEAT X06) is read-only audit logging; only the exercised routes in [INSTALL.md](INSTALL.md) are described |
| Hobbyist ports (`volta-forever` CUDA 13 + `bf16tc`, `nvdriver` ARM64 PCIe + internal `GV11B`) | `[UNTESTED]` on external boards / `insmod` / discrete PCIe card | `volta-forever` (`bf16tc` + opt-in CUDA `13.0.2` `-cudart shared` 10-lib suite) verified live on Xavier `sm_72`; `nvdriver` `nvidia_rs.ko` Kbuild + `check_kernel_module.py` + 7-gate `gv11b_bridge/` (`0` `libcuda`) verified, while `insmod` into `sig_enforce=Y` (offline signing key) and external PCIe eGPUs remain untested |
| Stability claim ("stable") | **not made** | the 12 h soak never completed (first run aborted at 81 min by page cache in the CMA pool, relaunch stopped by hand after 20 min); no result exists (`docs/status/CURRENT.md`, R31 section 5c, FEAT V06) |

## 3. Feature status (honest list, from FEATURES.md)

### Works (evidence-backed)
- Unattended boot into `7.3.6-xavier1-gpu` + `dla.dtb` (`arch-mainline-L4` DEFAULT, 2/2 unattended boots, `RETRY_COUNT_A=3`, DT MAC `addr_assign_type=0` natively) and cold boot without the rescue key (FEAT B01, B11, N02, K09, R51).
- Retry-counter model measured on both kernels; `nvbootctrl verify` effective (FEAT B07, R26 section 10).
- Mainline `7.3.6-xavier1-gpu` (and `6.18.63-xavier3-gpu` as `L4-prev`, `7.3.6-xavier4k-gpu` `64 KiB` GDS as `L5`) with out-of-tree NVIDIA stack, module signing enforced, zram zstd, cgroup v2, KPTI/Spectre/KFENCE runtime hardening (FEAT K01, K03-K05, K08, K09, X07, R53).
- Pure CUDA 12.6.85 natively on Tegra R36.5.2 UMD (`driver 12060`, `sm_72` GV11B; all 12 CUDA 12.6 + R36 packages pass `pacman -Qkk` with `0 altered files`; legacy CUDA 12.2.2 uninstalled on L4): nvcc sm_72, streams, graphs, cooperative groups, NVRTC, tensor cores, cuBLAS/cuFFT/cuRAND/cuSPARSE/cuSOLVER, cuDNN 9.10.2, compute-sanitizer, 16 GiB device stress, `cuda-extended --stress` (`28/0/1w/2s`), llama.cpp Qwen3-8B Q4_K_M pp512 `149.30` / tg128 `8.74` tok/s at the stock 15 W desktop clocks (FEAT CU01-CU12, CU16, CU17, `docs/status/cuda.md`, ADR 0024, R50, R53).
- Open-source NVML / `nvidia-smi` (`xavier_os/nvml/`, ABI `12.540.5.0`, `0 MiB` CMA) and `xavier-smi` (`tegrastats` + live INA3221 GPU power) (FEAT P07, CU14, R50-R53).
- `xavier_lite` (`sm_72` W4A16 paged-attention server): native `libxavier_lite_kernels.so` (`19.03x` AWQ GEMM speedup, `0.000000` paged attention diff, 183 tests + live `uvicorn` CUDA smoke) (FEAT CU26, R52, R53).
- Omarchy/Hyprland session on the TV through SDDM autologin, screenshots, recording, themes, lock screen, notifications, TUIs, Chromium on the CPU (FEAT O01-O09, D08).
- Docker 29.10.1 (iptables backend, compose, build, `--gpus all`) + Podman 6.2.1 (rootless `pasta` + rootful default bridge NAT + `/run/cdi/xavier.json` GPU/NVML/`nvidia-smi`/`1331 MHz` EMC CDI parity) (FEAT C01, C02, C04, C07, R51-R53).
- NVMe (`fio 3.43` `2016 MiB/s` seq read / `1610 MiB/s` seq write), USB 3, Ethernet (native DT MAC), HDMI audio sink, thermals/fan via kernel cooling device, `xavier-cve-watch.timer` (`arch-audit`) (FEAT S01, S04, U01, N01, N02, A02, P06, X06, R52-R53).
- Reproducible packages: 23/23 and 18/18 package files bit-identical when built twice; rootfs content-reproducible; deterministic native C builds (`nvml`, `libxavier_vk_icd.so`) (FEAT R03, R04, R53).

### Works with a named caveat
- **Desktop renders on the CPU** (llvmpipe) by default; GL clients and Chromium never use the GPU (FEAT D06 BROKEN). An **experimental, opt-in** SDDM session ("Omarchy (GPU compositing, experimental)") puts the compositor on the GV11B (`D09`, `0` llvmpipe maps) and enables packaged sandboxed `chromium-gpu` (`D10`, ANGLE/WebGL2, `Seccomp=2`); explicit sync (`wp_linux_drm_syncobj`) hangs in NVIDIA 540.5.0 (FEAT D09, D10, R53).
- **Isolated R36 Vulkan 1.3.251 compute** via `/opt/xavier-vulkan/r36/libxavier_vk_icd.so` (`65536/65536 bad=0` zero-env); `vulkaninfo` fails probing `VK_KHR_display` because `/dev/tegra_dc_ctrl` is absent on `tegra-drm` (FEAT G01, R53).
- **GPUDirect Storage (`xcufile`)**: reads/writes NVMe data into pinned host memory through `nvidia-fs` (`0.80 GiB/s`, `100` cycles `0 bad`) on the `64 KiB` opt-in `arch-mainline-L5` (`7.3.6-xavier4k-gpu`) kernel only; NVIDIA `libcufile` refuses Xavier (FEAT CU29, R50).
- **DLA & DeepStream 7.0**: DLA Core 0/1 probe via `dla.dtb` + signed `nvhost-nvdla` (`TRT 8.6.2` `ForeignNode` + `dla_irq_placement.py` `EVIDENCE`) and DeepStream 7.0 HW video (`134.51 FPS` avg in R36 Ubuntu 22.04 container); TensorRT 10.x builder fails on T194 (FEAT Z02, D07, CU11, R49-R50).
- **ONNX Runtime 1.22.0 CUDA EP & OpenCV 4.11 CUDA**: built from source for `sm_72` / CUDA 12.6 + cuDNN 9.10.2 (PyPI ORT 1.29/1.32+ require CUDA 13 `libcublasLt.so.13`; upstream ORT repo removed from GitHub 2026-11-17) (FEAT CU24, `docs/status/cuda.md`).
- **4K60 is marginal** (SCDC character errors on one channel); **1080p60 is the default**, 4K30 is clean (FEAT D03).
- CMA (display buffer pool): `DESTROY_DUMB` render-allowed fix in both `6.18.63-xavier3-gpu` and `7.3.6-xavier1-gpu` (`0 KiB` leak across DeepStream/DISP-32); read `CmaFree` after `sync; echo 1 > /proc/sys/vm/drop_caches` (FEAT CU21, V06 note).
- ufw is active (reboot persistence verified); published container ports stay reachable from RFC1918 LAN addresses (ufw-docker default) (FEAT C06, X03).
- `primary` (stock 5.10.216-tegra) has **no firewall**, 6,142 known CVEs against that kernel and reaches EOL in Dec 2026 (FEAT X08, K02).
- Hardening is partial: ssh password auth on the maintainers' board is a recorded accepted risk; NOPASSWD sudo for the login user; `/dev/host1x-fence` 0666; rootless Podman GPU containers require `--group-add keep-groups` for `root:video 0660` nodes (FEAT X01-X05, C07).
- UEFI runtime services are off (`efi=noruntime`): `efivarfs` is empty on the mainline kernel and `nvbootctrl dump-slots-info` cannot read slots there (FEAT B08, B10).
- Hyprland `--verify-config` crashes whenever the config uses `hl.timer` (upstream bug); the real session is unaffected (FEAT O04).

### Broken / Blocked
- **TensorRT-LLM (`CU35`, `BLOCKED`):** requires `sm_80+` Ampere/Hopper MMA instructions absent on Volta `GV11B sm_72`.
- **Upstream `vllm-main` (`CU25`, `BROKEN`):** hits `ptxas` `.target sm_75` `tanh` ISA wall (`gdn_prefill_conv.cu`), while `v0.8.5` gates Python `<= 3.12`/`torch 2.6`; use `xavier_lite` (`CU26`) for native `sm_72` serving or the `volta-forever` CUDA 13/PTX-lowering port.
- **TensorRT 10.3/10.4 (`CU11` partial):** builder configuration fails on T194; use legacy JetPack 5 TRT 8.5.2/8.6.2 baseline for DLA/TensorRT experiments.
- **CUDA does not work on the L1/L2 labels** by design (no nvgpu) (FEAT CU22).
- **CPU-rendered desktop (`D06`)** as above; stock 5.10 security debt (`X08`).

### Future CUDA 13 compatibility path (`volta-forever` & `nvdriver` ports)
- **Why a port is needed:** Current native workloads run on **pure CUDA 12.6.85** over Tegra R36.5.2 UMD (`driver 12060`, `sm_72`). Upstream NVIDIA CUDA 13.x drops Volta (`sm_70`/`sm_72`) completely while Tegra R36 L4T UMD remains pinned at `12060`.
- **`volta-forever` compatibility port:** Bridges future CUDA 13 workloads onto Xavier's native CUDA 12.6 / R36 `12060` stack by forwarding all 10 CUDA 13/12 runtime/math libraries (`libcudart.so.13`, `libcublas.so.13`, `libcublasLt.so.13`, `libcufft.so.12`, `libcurand.so.10`, `libcusolver.so.12`, `libcusparse.so.12`, `libnvrtc.so.13`, `libnvJitLink.so.13`, `libcudnn.so.9` to `/usr/local/cuda-12.6/lib64`), accelerating BF16 TN GEMMs via native `sm_72` `bf16tc` Volta HMMA Tensor Cores (`VF_CUBLAS_BF16_TC=1`), lowering PTX `8.7+` / `sm_75+` instructions (such as `tanh.approx.f32`) down to `sm_72` / PTX `8.5`, translating `sm_75` cubin SASS, spoofing NVML via `LD_AUDIT`, and providing an opt-in `FETCH-ONLY` CUDA `13.0.2` toolchain (`xavier-nvcc-13 -cudart shared`).
- **Explicit boundaries & `nvdriver` port:** Software lowering cannot add missing silicon units — there is **no native FP8, no TMAs, and no Ampere/Hopper+ hardware instructions** on GV11B (`sm_72`), and static `libcudart_static.a` is unsupported on Tegra `12060`. For open-source Rust GPU control, the separate **`nvdriver` ARM64 dual-bus port** supports both discrete PCIe GPUs (`0001` for DevKit x16 slot) and internal `GV11B` (`0002` `VoltaIntegrated` sysmem MMU + `nvidia,gv11b` platform HAL, verified full `7.3.6-xavier1-gpu` `nvidia_rs.ko` Kbuild + `182/182` ksymtab audit, and live 7-gate `gv11b_bridge/` running compute, `VOLTA_DMA_COPY_A`, `.cubin` AXPY/WMMA, and zero-syscall `USERMODE_SUBMIT` on Xavier with zero `libcuda.so.1`; `insmod` into `sig_enforce=Y` requires the board signing key and discrete PCIe cards remain untested).

### Not tested
- Docker/Podman multi-tenant isolation and full CUDA library coverage; upstream PyTorch wheels (lack `sm_72` kernels; a clean reproducible source build of the private `sm_72` wheel remains open).
- Real HDMI/USB hotplug, typing at the lock screen/SDDM, wired keyboards, NVMe throughput vs stock, SATA, eMMC, USB device mode (FEAT D04, I01, S05-S06, U02).
- Update flows, suspend (not planned), Secure Boot (not available), MAXN, runtime UEFI services, hang recovery (never needed, never rehearsed), **a full 12 h soak** (FEAT O13, B09, B10, B17, P05, V06).

### Not planned
Wi-Fi/Bluetooth/NetworkManager panel, suspend/hibernate, snapshots (ext4, no snapper), Steam/Proton, the open Mesa/NVK/nouveau GPU stack (research only), Spotify/1Password/Signal launchers (FEAT N05, N06, P09, O15, Z01, Z03, G02-G05).

## 4. What "green" means on another board

`xavier-os validate` (the replay suite, [FIRST-HOUR.md](FIRST-HOUR.md)) was written against one board: its baselines encode that board's hostname, host-key fingerprint, machine-id, NVMe model, MAC, PARTUUIDs, rescue-key USB id and benchmark numbers (`xavier_os/validate/baselines/common.json`). Until the installer generates a per-site baseline, expect identity rows to differ; the first-hour checklist lists exactly which rows are site-dependent and which must be green regardless. Maintainer reference runs: GPU kernel 109 pass / 0 fail / 12 warn / 1 skip (tier 1, 2026-11-12), tier 2 52 pass / 0 fail on `-xavier2-gpu` and 51/1 on `-xavier3-gpu` (one VNC timing flake, test since fixed) (`docs/status/CURRENT.md`).

## 5. Version table

| Component | Version | Source |
|---|---|---|
| Kernel (default label) | `7.3.6-xavier1-gpu` + `tegra194-p2972-0000-dla.dtb` (`arch-mainline-L4`) | FEAT K01, K09, R51 |
| Kernel (previous label) | `6.18.63-xavier3-gpu` (`arch-mainline-L4-prev`) | FEAT K08 |
| Kernel (opt-in 64 KiB GDS) | `7.3.6-xavier4k-gpu` (`arch-mainline-L5`) | FEAT K09, R50 |
| Stock kernel (fallback label) | `5.10.216-tegra` (`primary`) | FEAT K02 |
| L4T (flash, UEFI, `primary` userland) | R35.6.5 / JetPack 5.1.7 | `lock/inputs.lock` |
| GPU userland (default label) | L4T R36.5.2 | `l4t-r36/README.md` |
| CUDA toolkit | **Pure CUDA 12.6.85** (`driver 12060`) on `*-gpu` boots (legacy 12.2.2 retired/uninstalled on L4); 12.2.140 fallback recipe for `primary` | `docs/status/cuda.md`, ADR 0024, R53 |
| Omarchy / Hyprland | 4.5.0 base (`omarchy-desktop` 0.1.0-5) / 0.57.2 | `CURRENT.md` |
| Docker / Podman | Docker 29.10.1 / Podman 6.2.1 (CDI parity) | FEAT C01, C07, R52, R53 |
| Open-source NVML / Vulkan | `xavier_os/nvml/` ABI `12.540.5.0` / isolated R36 Vulkan `1.3.251` compute | FEAT CU14, G01, R51, R53 |
| llama.cpp (benchmark tool) | b12282 (`aa75ff323`), CUDA 12.6 build: Qwen3-8B Q4_K_M pp512 `149.30` / tg128 `8.74` tok/s | `docs/status/cuda.md` section 1 |
