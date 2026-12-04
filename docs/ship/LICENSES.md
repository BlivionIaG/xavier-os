# Licences, redistribution and the NVIDIA acceptance step

Status: audit of 2026-11-13, with a CUDA 12.6 / cuFile / Nsight addendum of 2026-11-19 (section 4.5) and a v0.2.0 addendum of 2026-11-28 (`nvml`, `xavier_lite`, `volta-forever`, `nvdriver`). Owner: ShipLicense. **This is an engineering audit of licence texts, not legal advice and not a clearance**; anything marked `[INFERENCE]` is a reading of a text or of repository evidence that a lawyer has not confirmed. Nothing was published, pushed or sent anywhere, and nobody at NVIDIA was contacted.

The machine-readable version of this document is `xavier_os/ship/manifest/components.tsv` (203 rows: id, name, version, licence, source URL, sha256, delivery, verdict, notes), checked by `xavier_os/ship/manifest/check_manifest.sh` (`--verify-lock` cross-checks every hashed pin of `xavier_os/lock/inputs.lock`). The privacy side of an export is `SCRUB.md`.

## 1. The rule in one paragraph

We ship **our own work** (scripts, recipes, patch series, kernel configuration fragments, the validation suite, documentation) under Apache-2.0 (or the licence of the code a patch modifies). NVIDIA's proprietary SDK and driver files are fetched by the user from NVIDIA's own servers after the user has read and accepted the applicable terms; no such vendor binary is in anything we hand out, and packages and images built from those bytes stay on the user's machine. Separately licensed open-source NVIDIA projects, such as NCCL, are fetched from their upstream repositories under their own licences. Everything else (Arch Linux ARM packages, Omarchy's repository, kernel.org sources, toolchains, models) is fetched from its original publisher and is not redistributed by us.

## 2. Verdicts

| Verdict | Meaning | Rows |
|---|---|---:|
| SHIP-OK | may be in an export / release: our files, patches under their upstream licence, or GPL binaries accompanied by a source offer | 24 |
| FETCH-ONLY | we carry only the URL and the pin; the user fetches from the publisher (for NVIDIA files after accepting NVIDIA's terms) | 164 |
| DO-NOT-SHIP | must never be in an export or release: NVIDIA-derived built packages, rootfs and key images, signing keys, operator secrets, private evidence, locally built Docker images, models with research-only terms | 12 |
| UNKNOWN | needs a legal answer or a rebuild before it may ship; the row says what resolves it | 3 |

Delivery column values: `ship`, `fetch-nvidia`, `fetch-mirror`, `fetch-registry`, `build`, `metadata`, `not-delivered`, `user-fetch-optional`, `display-only`.

## 3. Component groups

| Group | Licence | Verdict | Where the bytes come from | Notes |
|---|---|---|---|---|
| Repository scripts, Ansible layer, lock tooling, validation suite, PKGBUILDs, units, docs | Apache-2.0 (`LICENSE`) | SHIP-OK | this repository, after `SCRUB.md` rewrites | copyright holder: BlivionIaG |
| Kernel patch series (`kernel-mainline/patches/linux`), our OOT patches, `gpu-open/nvhost-ctrl`, display-spec kernel patches | GPL-2.0-only (OOT hunks follow the target file: MIT in nvgpu/nvdisplay) | SHIP-OK | this repository | keep third-party NOTICE files with the patches |
| Third-party kernel patches (Cybrix `armbian-build`, jetson-nixos, NVIDIA R36.5.2 public GitLab backports) | GPL-2.0-only, MIT (nvgpu targets) | SHIP-OK | this repository, origin pinned by git revision | keep `NOTICE.cybrix`, `LICENSE.jetson-nixos`, `NOTICE.nv-r36.5.2`, `COPYING.nvdisplay` and the manifest; author and Signed-off-by lines are preserved |
| Omarchy patch queue 0001-0012 and `omarchy-desktop` recipe | MIT (derivative of Omarchy, "Copyright (c) David Heinemeier Hansson") plus Apache-2.0 for our additions | SHIP-OK | this repository | MIT notice must accompany the patches (section 5.2) |
| `gpu-composite` aquamarine/Hyprland patches | BSD-3-Clause (upstream) | SHIP-OK | this repository | keep upstream copyright; do not use upstream names to endorse |
| `gpu-session` packages: `egl-wayland-xavier` (egl-wayland 1.1.24 + our patches 0002/0003), `egl-gbm-xavier` (egl-gbm 1.1.4 + 0001), `xavier-gpu-session` (session scripts, `libgpuc-modlimit.so`, `libgpuc-fdbroker.so` (our own shim, no third-party code), `chromium-gpu`), PKGBUILD-only `hyprland-xavier-gpu` | MIT (the two NVIDIA-authored EGL external-platform libraries are MIT upstream; no NVIDIA binary inside), Hyprland BSD-3-Clause | SHIP-OK (sources fetched from `github.com/NVIDIA/*` at pinned tags, sha256 in `lock/inputs.lock`) | this repository + upstream tarballs | NVIDIA's R36.5.2 EGL/GLES userland that these libraries talk to stays a private, per-user tree and is never packaged (FETCH-ONLY, NVIDIA Driver License Agreement); keep upstream COPYING files (the packages install them) |
| Linux 6.18.63 (and 7.3.4 canary) source | GPL-2.0-only WITH Linux-syscall-note | FETCH-ONLY | cdn.kernel.org, sha256 pinned | |
| OOT NVIDIA sources (OE4T mirror of Jetson Linux R35.6.5 `nvidia-oot`, `nvgpu`, `nvdisplay`, `hwpm`, `nvethernetrm`, devicetree) | per file: nvidia-oot GPL-2.0-only (some BSD-3/MIT), nvgpu MIT text + GPL-2.0-only files, nvdisplay MIT (dual MIT/GPL-2.0 as a module), hwpm MIT + GPL-2.0-only, nvethernetrm MIT, DTS GPL-2.0 | FETCH-ONLY | GitHub OE4T repositories, git revisions pinned | SPDX/permission-text survey of the tree used for the build: no prebuilt NVIDIA blob inside (the display driver's `nv-kernel.o_binary` is built from source locally) `[INFERENCE: one tree inspected on the build host]` |
| NVIDIA Jetson Linux R35.6.5 BSP, sample rootfs, `public_sources.tbz2` | NVIDIA Driver License Agreement; the sources tarball is mixed (GPL kernel + NVIDIA licences) | FETCH-ONLY | NVIDIA | flash and (optionally) stock-kernel rebuild only |
| `nvidia-l4t-*` debs R35.6.5 (core, cuda, 3d-core, firmware, init, nvpmodel, nvfancontrol, tools, configs, xusb-firmware) and R36.5.2 (core, cuda, 3d-core, gbm, wayland) | NVIDIA Driver License Agreement | FETCH-ONLY | NVIDIA apt feeds `repo.download.nvidia.com/jetson/{t194,t234}` | the deb itself ships the agreement text |
| CUDA 12.2 toolkit debs (cudart, cublas, cufft, curand, cusolver, cusparse, npp, nvrtc, nvvm, cupti, nvtx, nvcc, cuobjdump, nvdisasm, nvprune, cuxxfilt, sanitizer, gdb, cccl, crt, nvjitlink, cudla ...) and `cuda-compat` 12.2 | NVIDIA CUDA EULA 12.2.2 (the Docker/NGC condition on the driver libraries is in this text; for 12.6 see 4.5; 12.9 terms need separate review) | FETCH-ONLY | NVIDIA | section 4.2 explains why repackaged copies must not be shared |
| CUDA 12.6 toolkit debs, including the cuFile 1.11.1.6 runtime and development debs (`libcufile-12-6`, `-dev`) staged separately | NVIDIA CUDA EULA 12.6.x: the archive pages 12.6.0 to 12.6.3 carry the same text; 12.6.3 is the one the fetcher shows. The cuFile debs also contain an older-stamped EULA; applicable terms require review (G5) | FETCH-ONLY | NVIDIA, sha256 pinned in `components.tsv` and `inputs.lock` | Experimental, local builds only; no NVIDIA header modifications in the 12.6 recipe `[INFERENCE: recipe not re-read for this addendum]` |
| Optional CUDA 12.6 debugger backend (`libcudadebugger.so.1`) | NVIDIA agreement and third-party notices bundled in the [Jetson debugger-support deb](https://repo.download.nvidia.com/jetson/common/pool/main/n/nvidia-l4t-cudadebuggingsupport/nvidia-l4t-cudadebuggingsupport_12.6-34622040.0_arm64.deb) | FETCH-ONLY | NVIDIA, SHA-256 pinned in both manifests | `cuda-debugger-12-6` retains the bundled notices and leaves the vendor library unmodified. Do not publish the package or binary. |
| Private diagnostic PyTorch wheel(s) containing NVIDIA `libcufile.so.0` (placed by `scripts/llm/xavier_flash/pytorch/package_diagnostic_wheel.sh` together with a locally rebuilt `libtorch_cuda.so`) | NVIDIA CUDA EULA terms require review (12.6.x Attachment A lists cuFile under section 1.1.2 conditions; the source deb contains an older-stamped EULA), plus PyTorch, bundled NCCL and other upstream notices | DO-NOT-SHIP | local, checksum-pinned cuFile 1.11 library and locally built PyTorch | The wheel and its backups are private experiments, not release inputs; do not infer permission to redistribute from successful tests or from Attachment A (4.5) |
| cuDNN 9.10.2 CUDA 12 debs | NVIDIA cuDNN SDK EULA | FETCH-ONLY | NVIDIA, sha256 pinned | Experimental local build; one convolution tested; do not redistribute the standalone repackaged package |
| Nsight Compute 2024.3.2 | NVIDIA Software License Agreement for Nsight Compute (a separate agreement, not the CUDA EULA; body identical to the Nsight Systems 2024.5 one) | FETCH-ONLY | NVIDIA, sha256 pinned | Local profiling tool; no redistribution grant (s.2.4); the agreement bars its use to develop competing products (s.2.7); see 4.5 for the third-party notices |
| cuDSS wheels and NVIDIA cuDSS sample used in experiments | Separate NVIDIA terms | DO-NOT-SHIP pending review | staged on the board only, not in the release manifest | The sample carries a restrictive notice; neither the sample nor the wheels are part of the current release inputs |
| NCCL 2.27.7 source and Jetson patch | [BSD-3-Clause](https://github.com/NVIDIA/nccl/blob/593de54e52679b51428571c13271e2ea9f91b1b1/LICENSE.txt), [MIT](https://github.com/dusty-nv/jetson-containers/blob/4913f6426570088dae7d66647966aca3ec10e9ba/LICENSE.md) | FETCH-ONLY | GitHub at pinned revisions; patch SHA-256 pinned | Built locally; retain upstream notices, including NVTX notices, and review derivative obligations before any distribution |
| Nsight Systems 2024.5.4 Tegra edition | NVIDIA Software License Agreement for Nsight Systems 2024.5 (same body as Nsight Compute's) plus LGPL-3.0 libelf and other third-party notices | FETCH-ONLY | NVIDIA Jetson repository, sha256 pinned | Do not redistribute the locally built package. The Tegra deb carries the same normalized agreement body as the generic 2024.5 page; see 4.5 for remaining notice review |
| `xusb.bin` (`nvidia/tegra194`, linux-firmware commit `bdeb9f0f`) | LICENCE.nvidia | FETCH-ONLY | linux-firmware (NVIDIA branch on GitHub), sha256 pinned | embedded into the `-gpu` kernel Image: see 5.4 |
| Ubuntu 22.04 gcc-12 debs (CUDA 12.2 host compiler) | GPL-3.0-or-later with GCC runtime exception | FETCH-ONLY | ports.ubuntu.com, sha256 pinned | |
| Ubuntu 22.04 glibc 2.35 development headers | LGPL-2.1-or-later and component notices | FETCH-ONLY | ports.ubuntu.com, sha256 pinned | Isolated compiler headers, not the runtime; review source and notice obligations before distributing built packages |
| Arch Linux ARM packages (241 in `packages-base.lock`), Omarchy package repo (37 packages), Hyprland, aquamarine, quickshell, mesa, docker, chromium ... (923 names in `omarchy-desktop-pkglist.txt`) | per package (Hyprland and aquamarine BSD-3-Clause, quickshell LGPL-3.0, mesa MIT AND BSD-3-Clause AND SGI-B-2.0, docker Apache-2.0, chromium BSD-3-Clause, glibc GPL-2.0-or-later AND LGPL-2.1-or-later, systemd LGPL-2.1-or-later ...) | FETCH-ONLY | the user's pacman, from Arch Linux ARM and Omarchy mirrors | never redistributed by us; Omarchy's repo set includes proprietary apps (e.g. `obsidian`, `superwhisper-bin`) under their own terms `[INFERENCE: not verified]`; `make alarm-snapshot` copies old pinned files only into the user's own build cache |
| Docker base images (`ubuntu`, a third-party Arch Linux ARM image) | mixed | FETCH-ONLY | Docker Hub by digest | |
| Locally built Docker images, rootfs tarball, bootstrap USB key, package repo, NVMe system | contain NVIDIA binaries and GPL packages | DO-NOT-SHIP | built on the user's machine | never uploaded |
| Mainline kernel Image + DTBs (boot tarball) | GPL-2.0-only; contains `xusb.bin` | UNKNOWN | built by the user (default) | 5.4 |
| Module tarballs of a kernel build | GPL-2.0-only / MIT | SHIP-OK in principle | built by the user (default) | signed with the builder's key; useless to another board |
| Module-signing private keys, operator ssh keys, serial password file | n/a | DO-NOT-SHIP | n/a | never exported, never printed |
| Models for benchmarks (Qwen3-8B, Qwen2.5-7B/14B-Instruct: Apache-2.0; gemma-3-12b-it: Gemma terms; Llama-3.2-3B: Llama 3.2 licence; Qwen2.5-Coder-3B: research licence; Llama-2-7b-chat: Llama 2 licence) | various | FETCH-ONLY / DO-NOT-SHIP | Hugging Face, by the user | we never ship or mirror a model (section 5.6) |
| `xavier_os/nvml/` (clean-room NVML `libnvidia-ml.so.1` + `nvidia-smi` CLI) | Apache-2.0 (`LICENSE`) | SHIP-OK | this repository | compiled locally against CUDA 12.6 `nvml.h` (sysfs/procfs/hwmon/debugfs telemetry; no NVIDIA binary inside) |
| `xavier_lite/` (W4A16 inference server + native `sm_72` kernels) | Apache-2.0 (`LICENSE`) | SHIP-OK | this repository | Python dependencies in `pyproject.toml` and `Dockerfile` base image are fetched separately by the user |
| `xavier_os/ports/volta-forever/` (CUDA 13 compatibility port: 10 forwarded sonames, `bf16tc` `sm_72` cuBLAS, PTX lowering, `sm_75` cubin translation, `LD_AUDIT` spoofing, `FETCH-ONLY` CUDA 13.0.2 installer) | Apache-2.0 (port scripts/shims) + LGPL-2.1 (`vf-tables`) | SHIP-OK | this repository (port added in v0.2.0) | retain LGPL-2.1 notices and relinking obligations for `vf-tables`; pure-text patch (`kernels.fatbin` rebuilt locally); `install_cuda13_toolchain.sh` fetches 6 SHA-256-pinned NVIDIA CUDA `13.0.2` `linux-sbsa` `FETCH-ONLY` archives directly from NVIDIA without redistributing them |
| `xavier_os/ports/nvdriver/` (ARM64 open-gpu-kernel-modules + Rust `nv_rs_core` port: PCIe eGPU + Tegra194 internal `GV11B` platform/sysmem HAL + `7.3.6` `.ko` Kbuild + 7-gate `gv11b_bridge/`) | GPL-2.0 (`kernel-open/nvidia/*` + patches) + NOTICE.txt + Apache-2.0/MIT (`gv11b_bridge/`) | SHIP-OK | this repository (port added in v0.2.0) | retain `NOTICE.txt` and GPL-2.0 notices; `gv11b_bridge/` drives `/dev/nvgpu/igpu0/*` + `/dev/nvmap` directly using `nv_rs_core` (`0` NVIDIA blobs bundled); loading `nvidia_rs.ko` into `sig_enforce=Y` requires user's signing key |
| `scripts/llm`, `scripts/post-install`, root `ansible/` | Apache-2.0 `[INFERENCE: not audited]` | UNKNOWN | this repository | not part of the Arch/Omarchy path; ShipDesign decides scope; resolve by auditing dependencies and running the scrub |
| llama.cpp (benchmark build) | MIT `[INFERENCE: licence text not re-fetched]` | FETCH-ONLY | GitHub; the role defaults to the unpinned `master`: pin it (benchmark commit `aa75ff32`) | |

NVIDIA-delivered rows in the manifest: 107 (delivery `fetch-nvidia`). `inputs.lock` marks 107 rows `redistributable=no`; each has a manifest row and none is SHIP-OK (enforced by `check_manifest.sh --verify-lock`).

## 4. NVIDIA: what the fetcher must present, and what we never do

### 4.1 The terms in play

| Document | URL | Covers |
|---|---|---|
| NVIDIA Driver License Agreement (Jetson Linux R35.6.5, version of February 25, 2025) | https://developer.download.nvidia.com/embedded/L4T/r35_Release_v6.5/release/Tegra_Software_License_Agreement-Tegra-Linux.txt | BSP, sample rootfs, `nvidia-l4t-*` 35.6.5 debs |
| same agreement for R36 | https://developer.download.nvidia.com/embedded/L4T/r36_Release_v5.0/release/Tegra_Software_License_Agreement-Tegra-Linux.txt | `nvidia-l4t-*` 36.5.2 debs |
| NVIDIA Software License Agreement and CUDA Supplement, CUDA 12.2.2 | https://docs.nvidia.com/cuda/archive/12.2.2/eula/index.html | CUDA debs, `cuda-compat` |
| NVIDIA Software License Agreement and CUDA Supplement, CUDA 12.6.3 | https://docs.nvidia.com/cuda/archive/12.6.3/eula/index.html | Optional CUDA 12.6 debs, including cuFile (Attachment A lists `cufile.h`, `libcufile.so`, `libcufile_rdma.so` and their static forms) |
| NVIDIA cuDNN SDK EULA, cuDNN 9.10.2 | https://docs.nvidia.com/deeplearning/cudnn/backend/v9.10.2/reference/eula.html | Optional cuDNN debs |
| NVIDIA Nsight Compute 2024.3.2 licence and third-party notices | https://archive.docs.nvidia.com/nsight-compute/2024.3/CopyrightAndLicenses/index.html | Optional Nsight Compute |
| NVIDIA Nsight Systems 2024.5 licence and third-party notices | https://archive.docs.nvidia.com/nsight-systems/2024.5/CopyrightAndLicenses/index.html | Optional Nsight Systems Tegra CLI |
| LICENCE.nvidia (License For Customer Use of NVIDIA Software) | https://raw.githubusercontent.com/NVIDIA/linux-firmware/main/LICENCE.nvidia | `xusb.bin`, firmware in linux-firmware |
| Release page (for orientation, not a licence) | https://developer.nvidia.com/embedded/jetson-linux-r3565 | |

Contacts printed in those documents: `driver-licensing@nvidia.com` (Driver License), `nvidia-compute-license-questions@nvidia.com` and `oss-requests@nvidia.com` (CUDA; Attachment B third-party/GPL source offer, e.g. cuda-gdb).

### 4.2 Clauses that drive the design (as read; not legal advice)

- Driver License s.1.1(d): redistribution of the SOFTWARE is permitted only for use with OSI-licensed kernels, with binaries unmodified and the agreement given to each recipient; s.2.1: use on NVIDIA platforms only (firmware only on NVIDIA platforms); s.2.2/2.3: no reverse engineering, no derivative works of the binaries; s.2.4: modified headers must not be distributed; s.2.7: no sublicensing or distribution except as granted. **We do not rely on s.1.1(d)**: it would require every recipient to receive the agreement and unmodified binaries, our packages modify headers at build time (the CUDA `math_functions.h` edit in the l4t PKGBUILDs), and the userland combination used with the mainline kernel is outside what NVIDIA documents. Using it would be a legal decision `[UNKNOWN: ask NVIDIA at the contact above]`.
- CUDA EULA: the Jetson exception lets a developer distribute the Jetson SDK only "in its entirety, as provided by NVIDIA, without separation of components"; our split repackaging into pacman packages does not qualify. Attachment A lists the libraries that may be shipped **inside an application with material additional functionality** (cudart, cublas, cufft, curand, cusolver, cusparse, npp, nvrtc, nvvm, cupti, nvtx and a few others; in 12.6.x also nvJitLink, nvJPEG and cuFile); developer tools (nvcc, cuobjdump, nvdisasm, nvprune, cuxxfilt, sanitizer, cuda-gdb) are not listed and are for the licensee's own use (s.1.1.2(4)). The 12.2.2 text allows the driver libraries (`libcuda`, `libnvidia-ptxjitcompiler`) only inside Docker Hub/NGC containers; the 12.6.x Attachment A lists them without that condition (4.5). This repository keeps treating them as not distributable by us. Which row falls where is in the `notes` column of each manifest row.
- The existing CUDA 12.2 recipe modifies a proprietary NVIDIA header to accommodate newer glibc declarations. Section 1.2.2 of the CUDA 12.6 EULA (no modification or derivative works of the SDK except as expressly provided) and section 2.3 (Linux object code unmodified) restrict SDK modification; legal review of the 12.2 recipe and its applicable terms is required before public release. The experimental 12.6 recipe leaves NVIDIA headers unmodified and uses separately fetched glibc development headers instead.
- Nsight Systems 2024.5 and Nsight Compute 2024.3 share one agreement body (version stamp March 4, 2024): s.2.4 restricts copying, transfer and distribution, s.2.7 bars use to develop competing products, s.2.9 bars replacing NVIDIA components with software implementing NVIDIA APIs, s.2.11 restricts disclosure of comparisons with non-NVIDIA platforms without prior written permission, and s.8 terminates the licence on breach. The project fetches the unmodified tool locally and does not publish it; have the release owner review the full agreement and third-party notices before release. Benchmark or profiler data derived from these tools that compares against non-NVIDIA platforms falls under s.2.11 `[INFERENCE]`.
- Consequence: **the user's machine fetches, builds and keeps.** Whatever the user builds (`xavier-userland-select`, `l4t-*`, `cuda-*` pacman packages, the rootfs tarball, the USB key, the installed system) contains NVIDIA bytes and stays local: manifest rows `built-l4t-cuda-packages`, `built-rootfs-tarball`, `nvidia-l4t-stock-dsp-egl-tree` are DO-NOT-SHIP.

### 4.3 What the fetcher (`xavier-os fetch`) must present before it downloads a byte from an NVIDIA host

The acceptance is the user's, on their machine; the project never receives it. Required behaviour (the installer's implementation, `xavier_os/ship/lib/fetch.sh`, already has the interactive `I ACCEPT` phrase and the `--accept-nvidia-eula` flag, exit 3 on refusal, and an acknowledgement file inside the cache; read there for the exact flow, not exercised on hardware `[UNTESTED]`):

1. Before the first NVIDIA download, print: that the files come from NVIDIA, are covered by NVIDIA's terms and are not part of this project; the names and URLs of the documents in 4.1 that apply to the selected download group (R35 agreement for the BSP and 35.6.5 debs, R36 agreement when 36.5.2 debs are selected, CUDA EULA when CUDA debs are selected, LICENCE.nvidia when `xusb.bin` is selected); and the three consequences: use only on NVIDIA Jetson hardware, do not re-share the downloaded files or anything built from them, do not remove the licence text that the debs carry.
2. Require an explicit act (typed phrase or `--accept-nvidia-eula`); a non-interactive run without the flag fails closed and downloads nothing from NVIDIA hosts.
3. Record locally, never transmit: UTC time, local user name, how (interactive or flag), the list of licence URLs shown, and the sha256 of the pin file (`inputs.lock` or `components.tsv`) the consent covered. A change of the pin file, or a new document in the list, invalidates the old record.
4. Verify every download against the pinned sha256 before it is used; on mismatch stop and keep the file out of the cache.
5. Never mirror: the fetcher must not offer a "cache server", upload, or copy of downloaded NVIDIA files to any location other than the user's cache directory.

### 4.4 Documents the user should keep

The debs carry the agreement (`/usr/share/doc/nvidia-tegra/Tegra_Software_License_Agreement-Tegra-Linux.txt.gz` in `nvidia-l4t-core`, with a Debian-format `copyright` file whose licence is "NVIDIA EULA"). No separate copy of NVIDIA's text is included in this repository (it is a living document at the URLs above).

### 4.5 CUDA 12.6, cuFile, Nsight Compute and Nsight Systems: cross-check of 2026-11-19

An engineering reading of the version-matched texts, **not legal advice and not a clearance**. The fetch-only / private policy is unchanged. No NVIDIA contact was made.

**Texts read in full on 2026-11-19**

| Text | Stamp on the page | Notes |
|---|---|---|
| CUDA EULA 12.6.3 (URL in 4.1) | body "Last updated: January 12, 2024"; page "Nov 20, 2024" | The 12.6.0, 12.6.1 and 12.6.2 archive pages were compared: body text identical, only the page date differs. The 12.2.2 text (body "October 8, 2021") is different and has the Docker/NGC condition |
| Nsight Compute 2024.3 `CopyrightAndLicenses` (URL in 4.1) | "(v. March 4, 2024)"; page v2024.3.2, "Sep 24, 2024" | agreement body identical to Nsight Systems'; third-party notices: Breakpad, Boost, Flatbuffers, Cascadia Mono, Open Sans and Roboto fonts, libbacktrace, LIBSSH, Mesa 3D, Microsoft Detours, JSON for Modern C++, OpenSSL, Protocol Buffers, xxHASH, yaml-cpp |
| Nsight Systems 2024.5 `CopyrightAndLicenses` (URL in 4.1) | "(v. March 4, 2024)"; page v2024.5, "Jul 31, 2024" | third-party notices include libelf (elfutils 0.187, LGPL-3.0) and further LGPL-2.1, GPL-2.0-or-later and Mozilla-origin notices (not itemised here: headings are not structured on the page) |
| GPUDirect Storage docs (`docs.nvidia.com/gpudirect-storage/`) | current pages only (cuFile API reference v1.20) | no licence text found and not version-matched to cuFile 1.11.1.6; both cuFile debs include a CUDA Toolkit EULA dated March 24, 2021 (G5); its relationship to the 12.6.3 online text requires review |

**What the texts say (as read)**

- CUDA 12.6.x s.1.1.1(3) and s.1.1.2: distribution is only of "those portions of the SDK that are identified in this Agreement as distributable, as incorporated in object code format into a software application", which must have material additional functionality, must be the only code accessing the distributable portions, must be distributed under terms consistent with the Agreement (licence grant, restrictions, protection of NVIDIA's rights), and requires written notice to NVIDIA of any known or suspected non-compliant distribution or use (s.1.1.2(6)). s.1.2.2: no distribution "as a stand-alone product"; s.2.3: Linux object code may be redistributed only unmodified (unzipping excepted).
- Attachment A (12.6.x) lists "NVIDIA CUDA File IO Libraries and Header": `cufile.h` and Linux `libcufile.so`, `libcufile_rdma.so`, `libcufile_static.a`, `libcufile_rdma_static.a`. It also lists the driver libraries (`libcuda.so`, `libnvidia-ptxjitcompiler.so`, `libnvptxcompiler_static.a`) **without** the Docker/NGC condition of 12.2.2. Neither Nsight tool, `cuda-gdb`, `cudla`, `nvfatbin` nor CCCL is listed. The Jetson paragraph is unchanged: whole-SDK redistribution only, to build Jetson-only SDKs.
- Attachment B (12.6.x): CUDA-GDB is GPL-3.0 with a three-year source offer to `oss-requests@nvidia.com` dated from NVIDIA's distribution; the libraries carry BSD/MIT/Apache/Boost/NCSA/zstd/lz4 notices (e.g. cuBLAS routines from Volkov, Barbieri, Tennessee, STFC, KAUST and OpenAI; zstd in nvcc, cuobjdump and nvFatBin). There is no cuFile-specific entry.
- The CUDA EULA names only "NVIDIA Nsight tools (Visual Studio Edition)" in its scope; Nsight Compute and Nsight Systems are governed by their own agreement.
- Both Nsight agreements grant only install and use plus modification of sample source (s.1); s.2.4 forbids distribution; s.7 lets third-party open-source components follow their own licences.

**Corrections made by this addendum**

- The Docker/NGC-only rule for `libcuda`/`libnvidia-ptxjitcompiler` is in the 12.2.2 text, not in the 12.6.x text; sections 3 and 4.2 now say so. The 12.6 and 12.9 manifest notes were corrected to retain FETCH-ONLY without asserting that older restriction.
- The cuFile row of section 3 no longer calls cuFile merely "NVIDIA CUDA terms": Attachment A makes it conditionally distributable, which is why the wheel stays DO-NOT-SHIP until the conditions are examined, not because cuFile is unlisted.
- The Nsight Systems restrictions were cited as s.2.4 and s.2.11 only; s.2.7, s.2.9 and s.8 and the shared Nsight Compute text are now recorded. Section 3's pointer to "section 4.3" for repackaging now points at 4.2.
- The CUDA 12.6 modification restriction is s.1.2.2 (with s.2.3), not "section 1.2" in general.

**Local artifact categories (inventory, not exhaustive)**

| Category | Evidence | Status |
|---|---|---|
| CUDA 12.6 debs and the `cuda-toolkit-12-6`, `-extra` pacman packages built from them | manifest rows with delivery `fetch-nvidia`; PKGBUILDs install the deb copyright files for nvJPEG and nvFatBin | FETCH-ONLY inputs; built packages DO-NOT-SHIP |
| cuFile 1.11.1.6 runtime and development debs, staged under a private build tree on the board | hashes `a47bb7b4...` and `63301a52...` are now recorded in `components.tsv` and `inputs.lock`; not part of a toolkit PKGBUILD | FETCH-ONLY; private |
| Diagnostic wheel(s) with `libcufile.so.0` | `package_diagnostic_wheel.sh` copies the library (pinned sha256 `98ce1811...`) into `torch/lib/` with `cp`; `patchelf` rewrites only the RPATH of `libtorch_cuda.so` and `libtorch_python.so`; script header: "do not redistribute this wheel" | DO-NOT-SHIP, private, with its backups |
| Earlier source-built wheel `f311263d...` | its RUNPATH names the staged cuFile directory (ADR 0018); whether it contains a copy of the library was not checked. The packaging script's input wheel (`9a6a5709...`) is verified to lack `torch/lib/libcufile.so.0` before the copy | private; portability not established |
| `nsight-compute-12-6` package | installs `/opt/nvidia/nsight-compute` and the deb's `copyright` file under `/usr/share/licenses` | local only |
| `nsight-systems-12-6` package | copies `/opt/nvidia/nsight-systems/2024.5.4`, which contains `documentation/CopyrightAndLicenses/index.html`; the installed file matches the deb's copy byte-for-byte | local only; third-party notice completeness still needs review |
| Nsight reports, profiler traces and benchmark data | state snapshots and research files | covered by `SCRUB.md`; s.2.11 applies to comparisons with non-NVIDIA platforms |

**Review gates (legal and release decisions remain open)**

- **G1, cuFile wheel eligibility.** Distribution of a wheel containing `libcufile.so.0` would depend on whether the wheel is an "application with material additional functionality" that alone accesses cuFile (s.1.1.2(1)-(2)), when PyTorch is a general library that other code in the same environment can load, and on whether the wheel's own licence terms are "consistent with" the CUDA EULA (s.1.1.2(5)). Open legal question; no answer is claimed.
- **G2, cuFile bytes: checked.** The private wheel's `torch/lib/libcufile.so.0` and the corresponding member of the pinned NVIDIA runtime deb both hash to `98ce18118307566b66d4a36abe7a1b3a40e1dad51e71c7fd1ae0227fad7ca4b7` ([inventory](../research/omarchy-port/30-evidence/private-wheel-license-inventory-retry-20261119.txt)). This establishes equality of those bytes, not redistribution permission.
- **G3, wheel contents.** The same inventory lists shared-library and licence filenames, including the PyTorch, NCCL and NVTX licences. Their contents and whether other NVIDIA code is statically embedded (for example in `libtorch_cuda.so`) have not been audited; each applicable notice and Attachment A condition remains to be reviewed.
- **G4, pins: recorded.** Both cuFile debs have hash-pinned `fetch-nvidia`, FETCH-ONLY, `redistributable=no` rows in the manifest and input lock. They are not yet integrated into a fetcher or toolkit PKGBUILD.
- **G5, notices: partially inventoried.** Both cuFile debs contain identical `copyright` files (SHA-256 `914cd25373688c84376dcb553e2054c22a9d57f2a7603ec93c46151dc1b4db9f`) beginning with a CUDA Toolkit EULA stamped March 24, 2021, not the January 12, 2024 stamp on the 12.6.3 online text. Both texts mention `cufile.h`, `libcufile.so`, CUDA File IO libraries and material additional functionality; this keyword check is not a clause-by-clause comparison or an assessment of applicable terms. Nsight Systems' installed tree includes the deb's `CopyrightAndLicenses/index.html`, with third-party notices, and the Nsight Compute deb includes its own agreement, notices and copyright files ([inventory](../research/omarchy-port/30-evidence/cuda126-vendor-notices-retry-20261119.txt)). Whether all applicable notices travel with every built artifact, and the relation between the cuFile deb text and the online EULA, remain open.
- **G6, Tegra Nsight Systems terms: compared.** The bundled agreement body from `IMPORTANT NOTICE` through its March 4, 2024 version stamp is exactly equal to the generic 2024.5 page after HTML text extraction and whitespace normalization (19,703 characters; SHA-256 `a3283306669c32d60946fe4125cec56f96683f11abff768e407dc2875e57a62e`). The installed agreement file matches the deb's file byte-for-byte ([evidence](../research/omarchy-port/30-evidence/nsight-tegra-license-20261119.txt)). Third-party notice completeness and redistribution clearance remain open.
- **G7, manifest wording: corrected.** The 12.6 and 12.9 compatibility-driver entries no longer assert the 12.2.2 Docker/NGC-only condition; both remain FETCH-ONLY. Applicable terms and any distribution conditions still require review.
- **G8, point-release match.** The pinned CUDA 12.6 debs carry differing component revisions (for example `libcublas` 12.6.1.4 and `libcufft` 11.2.6.28 beside `cuda-cudart` 12.6.77); the EULA text is identical across 12.6.0 to 12.6.3, so no text difference follows, but which 12.6.x release each deb belongs to was not checked against the release notes.
- **G9, GPL/LGPL duties.** `cuda-gdb` (GPL-3.0) and Nsight Systems' LGPL/GPL components carry source-offer or relinking duties that arise only on redistribution, which this project does not do; keep it that way unless a release owner and a lawyer decide otherwise.
- **G10, export hygiene.** Wheel RPATHs and the build scripts contain private board paths; `SCRUB.md` applies to any export.

## 5. Obligations for what we do ship

### 5.1 Apache-2.0 (our files)

`LICENSE` stays in the root of any export. There is **no `NOTICE` file** in the repository today; Apache-2.0 s.4(d) only requires carrying one that exists. Because we carry third-party notices (5.2 to 5.5), the recommended practice is a root `NOTICE` that lists them (not created by this audit: the owner of the repository root decides) `[RECOMMENDATION]`. Fix the copyright holder line first (section 3).

### 5.2 MIT (Omarchy derivative)

Every copy of the Omarchy patch queue or of files derived from Omarchy must carry the upstream notice:

```
MIT License
Copyright (c) David Heinemeier Hansson
(permission notice of https://github.com/omacom/omarchy/blob/ac2690cd7be4f47e4a255f5e2e78d904d436b068/LICENSE)
```

and that licence text must travel with the patch directory (the text was fetched at the pinned commit on 2026-11-13). "Omarchy" is a registered mark (USPTO Reg. 8250209, owner Omacom Foundation, ADR 0015; no naming policy is published; the foundation lists `foundation@omarchy.org`): no export, image or archive may be named Omarchy, and the README must state that the project is not affiliated with or endorsed by Omacom/Omarchy. The text of that line is ShipDesign's.

### 5.3 BSD-3-Clause (aquamarine/Hyprland patches) and LGPL/MIT mentions

Keep the upstream copyright and the three BSD conditions with the patches; do not use the upstream project names to endorse. quickshell (LGPL-3.0) and the other packages are installed by the user's pacman and are not redistributed by us, so no LGPL relinking or source duty arises for the project `[INFERENCE: holds as long as no image or package of them is distributed]`.

### 5.4 GPL-2.0 kernel binaries (only if a prebuilt kernel is ever shipped)

The default of ADR 0017 D2 is that **every user builds their own kernel**: then no binary is distributed and no source offer is needed; the patches are GPL-2.0-only text and travel with their notices. If a prebuilt Image or module tarball is added later (gated, ADR 0017 D6), all of the following are mandatory:

- Corresponding source for the exact build: the pinned kernel tarball (URL and sha256 in the manifest), our patch series, the configuration fragments and `versions.env`, the OOT git revisions (manifest rows `nvidia-kernel-oot` and its sub-repositories), the build scripts. GPL-2.0 s.3: ship it with the binary or give a written offer valid for at least three years.
- Template for the written offer (fill in the placeholders; do not use a person's name in this repository): "This kernel and these modules are licensed under the GNU GPL v2 (some modules under MIT). The complete corresponding source is available from `<DISTRIBUTOR NAME>` at `<CONTACT OR URL>` for at least three years after the date of this release, on request, for a charge no higher than the cost of the medium."
- The licence texts (GPL-2.0, MIT of nvgpu/nvdisplay/hwpm/nvethernetrm) and per-file notices stay in the source and the notices are not stripped from the binaries' accompanying documentation.
- **The Image embeds `xusb.bin`** (`USB_BUILTIN_FW`, `CONFIG_EXTRA_FIRMWARE`). LICENCE.nvidia 2.1.2 allows redistribution for OSI-licensed operating systems only if the binary is unmodified and the licence text is provided. Whether a blob linked into a GPL Image satisfies that is not answered by the text: manifest rows `kernel-image-boot-tar` and `kernel-image-raw` are **UNKNOWN**. Resolve by: (a) legal review; (b) rebuilding with `USB_BUILTIN_FW=0` and letting the user fetch `xusb.bin` separately `[UNTESTED: whether NVMe boot still works without the built-in blob]`; (c) keeping the build-your-own default.
- Module signatures: GPL-2.0 has no anti-lock-down clause `[INFERENCE]`, but a prebuilt kernel signed by one key makes that key the root of trust for every user; ADR 0017 keeps the signing key private and unshared. Private keys are DO-NOT-SHIP.

### 5.5 Patches carried from third parties

Cybrix (armbian-build), jetson-nixos and the NVIDIA R36.5.2 backports are GPL-2.0-only (nvgpu targets MIT). Their notice files (`NOTICE.cybrix`, `LICENSE.jetson-nixos`, `NOTICE.nv-r36.5.2`, `COPYING.nvdisplay`) must stay beside the patches; the NVIDIA backports are the source diffs as downloaded from NVIDIA's public GitLab with author and Signed-off-by preserved and contain no proprietary binary.

The experimental NCCL 2.30.7 Xavier patch modifies [NVIDIA NCCL](https://github.com/NVIDIA/nccl/blob/73cf112295c33aee2b895f329f592f2a9b4b0f97/LICENSE.txt) Apache-2.0 files and was informed by [jetson-containers](https://github.com/dusty-nv/jetson-containers/blob/4913f6426570088dae7d66647966aca3ec10e9ba/LICENSE.md). Its attribution and MIT-style notice are retained beside the patch in `scripts/llm/LICENSE.jetson-containers`; source notices and the repository Apache-2.0 licence must travel with redistribution. The script fetches source and builds locally; NVIDIA binaries are not included. `scripts/llm` remains outside the audited release scope until reviewed.

### 5.6 Models and benchmark data

We never ship, mirror or recommend-by-download any model file. Licences as reported by the Hugging Face API on 2026-11-13 (the licence in each model repository governs): Qwen3-8B, Qwen2.5-7B-Instruct, Qwen2.5-14B-Instruct and gemma-4-12B-it-qat-q4_0-gguf Apache-2.0; gemma-3-12b-it Gemma Terms of Use (gated); Llama-3.2-3B-Instruct Llama 3.2 Community License (gated; attribution and naming duties apply to anyone redistributing); Llama-2-7b-chat Llama 2 Community License (gated); Qwen2.5-Coder-3B-Instruct a Qwen research licence ("other"). Benchmark result files under `docs/research/` are excluded from exports.

### 5.7 Names

"NVIDIA", "Jetson", "Xavier", "CUDA", "Tegra" are NVIDIA marks; "Arch Linux ARM", "Hyprland", "Omarchy" belong to their owners. Use them only to describe compatibility, with a non-affiliation statement; do not name an image or archive after them.

## 6. Open points (what resolves each)

| Point | Status | Resolution |
|---|---|---|
| Image with built-in `xusb.bin` may be shipped? | UNKNOWN | legal review, or `USB_BUILTIN_FW=0` rebuild `[UNTESTED]`, or stay build-your-own |
| Driver License s.1.1(d) as a basis to ship NVIDIA userland | not used | ask `driver-licensing@nvidia.com`; until answered, fetch-only |
| `xavier_lite`, `scripts/llm`, `scripts/post-install`, root `ansible/` | UNKNOWN (not audited) | ShipDesign scope decision, then audit dependencies and scrub |
| Root `NOTICE`, project URL in two PKGBUILDs | open | review whether a `NOTICE` is required and choose a project URL; copyright holder is BlivionIaG |
| `nvidia-l4t-gbm`, `nvidia-l4t-wayland` 36.5.2 pins, `imagemagick` pin | now in `inputs.lock` (gbm/wayland hashes from NVIDIA's apt index, whose hash matches the signed `InRelease`; imagemagick from the Arch Linux ARM mirror database) | none; the debs are fetch-only like every other NVIDIA row |
| llama.cpp, cuda-samples, ansible-lint, ansible-core | unpinned or PyPI `==` only | pin by commit/hash before shipping a benchmark path |
| Omarchy proprietary default apps, per-package licences of the 923 names | `[INFERENCE]` | check `omarchy-pkg-defaults` against the user's own legal appetite; we only list names |
| cuFile in the diagnostic wheel: Attachment A conditions, wheel contents, notices | UNRESOLVED (4.5 G1/G3; G2 bytes matched) | stays DO-NOT-SHIP and private; lawyer or release owner decides; no NVIDIA contact made |
| cuFile debs and Nsight licence files | PARTIAL (4.5 G5; Tegra agreement compared in G6; G4 pins recorded) | review packaged cuFile versus online terms and notice completeness; integrate a fetcher only if needed |

## 7. Evidence and what was not checked

Verified this session by reading the primary texts: the Omarchy MIT licence at the pinned commit; the licence files of Hyprland, aquamarine and quickshell; the Driver License at both URLs; the CUDA 12.2.2 EULA sections 1.1.2, 1.2, 2.2, 2.3, 2.6 and Attachments A and B; `LICENCE.nvidia` and the linux-firmware `WHENCE` entry for `xusb.bin` (pinned sha256 in the manifest); the `copyright` file of `nvidia-l4t-core` 35.6.5 on the build host; Arch package licence fields through the public Arch package search and the installed package database; the SPDX/permission-text survey of the OOT tree (a `grep -m1` per file). Hugging Face licence fields via the public API.

Not checked: any text not fetched (llama.cpp, ansible-lint, cuda-samples, mise licence files), the per-package licences of the 923 package names, files inside NVIDIA debs beyond `copyright`, trademark registrations other than the one cited in ADR 0015, and anything on a second board or a second user's machine `[UNTESTED]`. No shipped flow was run on real hardware for this audit; the fetcher flow in 4.3 is described from reading its source and was not executed by this audit `[UNTESTED]`.

Addendum of 2026-11-19: read in full the CUDA 12.6.3 EULA (and compared the 12.6.0 to 12.6.2 pages), the Nsight Compute 2024.3 and Nsight Systems 2024.5 agreement pages and the `package_diagnostic_wheel.sh`, `nsight-*-12-6` and `cuda-compat-12-6` PKGBUILD/script sources. A read-only board inventory compared the private wheel's cuFile bytes with the source deb, listed shared-library and licence filenames, identified the packaged cuFile EULA stamp and located the Nsight notices. The Tegra Nsight Systems agreement body matches the generic version after normalization. Not checked: full packaged cuFile licence text against the online EULA, complete Nsight and wheel notice obligations, version-matched cuFile 1.11 documentation, CUDA 12.6 release notes, or statically embedded wheel components. No GPU work or build was part of this audit.

Addendum of 2026-12-03 (Pre-public Hygiene & Standalone Component Alignment):
- **R36.5.2 Multimedia (`l4t-r36-multimedia`):** Added hash-pinned `FETCH-ONLY` (`redistributable=no`, `LicenseRef-NVIDIA-L4T`) rows in `inputs.lock` and `components.tsv` for `nvidia-l4t-nvsci`, `nvidia-l4t-multimedia-utils`, and `nvidia-l4t-multimedia`. `xavier_os/scripts/media/install_r36_multimedia.sh` requires explicit NVIDIA L4T Driver License acceptance (`--accept-nvidia-eula` / `ACCEPT_NVIDIA_EULA=1` or interactive prompt) before `--from-debs` downloads any `.deb`, and extracted libraries remain local-only inside `/opt/xavier-media/r36`.
- **First-party Apache-2.0 alignment (`SHIP-OK`):** `xavier-nvml`, `xavier-media` (`xavier_nvcodec.c` + `xavier-video`), `xavier-power` (`xavier-power.sh`, `xavier-smi`, `xavier-fancontrol`, `xavier-powerd`), `xavier_lite`, and `xcufile` are aligned under `Apache-2.0` with `SPDX-License-Identifier` headers and non-affiliation notices (`NVIDIA`, `Jetson`, `Xavier`, `CUDA`, `NVML`, `nvidia-smi`, `Tegra` remain trademarks of NVIDIA Corporation). `xcufile/nvfs_abi.h` was re-authored cleanly as a minimal Linux wire-ABI header (`ADR 0022`).
