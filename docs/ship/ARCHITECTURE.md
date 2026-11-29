# Architecture: how the pieces fit

Diagrams are Mermaid. Every diagram states its sources. Facts come from the maintainers' repository (evidence key: `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`, `ADR` = `docs/decisions/`, `FEAT` = `docs/status/FEATURES.md`, `REPRO` = `xavier_os/REPRODUCE.md`). What is drawn here describes the maintainers' one board; nothing was observed on any other. See [SUPPORT-MATRIX.md](SUPPORT-MATRIX.md).

## 1. The boot chain (and the one lever we have)

Sources: R05 section 1.1 and 1.2, ADR 0003, ADR 0007, ADR 0013, `L4TLauncher.c` as analysed in R07.

```mermaid
flowchart TD
    PWR["Power on, cold<br/>(retry counter reset)"] --> ROM["BootROM, MB1, MB2, BPMP/SPE/TOS<br/>eMMC boot partitions, signed, flash-only"]
    ROM --> UEFI["UEFI (edk2-nvidia)<br/>DTB selection, overlays incl. BootOrderNvme.dtbo<br/>boot priority pinned to NVMe"]
    UEFI --> VAR{"UEFI variable<br/>RootfsStatusSlotA"}
    VAR -- "0xFF unbootable<br/>after 4 starts without verify" --> REC["Recovery boot loop<br/>needs UEFI menu or flash-initrd repair"]
    VAR -- "normal" --> L4T["L4TLauncher.efi<br/>(eMMC ESP, not touched)"]
    L4T --> EXT["reads /boot/extlinux/extlinux.conf<br/>from NVMe APP, ext4 via UEFI driver<br/>(fails if metadata_csum_seed is set)"]
    EXT --> MENU["Menu, TIMEOUT 30 = 3.0 s<br/>digit read from the SERIAL console only"]
    MENU -- "no key pressed" --> DEF["DEFAULT label"]
    MENU -- "digit" --> LBL["chosen label"]
    DEF --> KRN
    LBL --> KRN
    KRN{"which kernel?"}
    KRN -- "primary / arch-usb" --> STOCK["stock 5.10.216-tegra + stock initrd<br/>R35.6.5 userland"]
    KRN -- "arch-mainline-L4 (DEFAULT)" --> MAIN["mainline 7.3.6-xavier1-gpu + dla.dtb<br/>(6.18.63-xavier3-gpu as L4-prev)<br/>no initrd, R36.5.2 userland"]
    KRN -- "arch-mainline-L5 (opt-in GDS)" --> MAIN5["mainline 7.3.6-xavier4k-gpu (64 KiB)<br/>nvidia-fs.ko + xcufile"]
    STOCK --> SD["systemd: nv-update-verifier runs nvbootctrl verify<br/>retry counter restored to 3"]
    MAIN --> SD
    MAIN5 --> SD
    EXT -. "load error only" .-> KP["falls back to the 'kernel' partition"]
    MAIN -. "boots, then hangs" .-> HANG["No fallback label.<br/>Every boot hangs until you pick another digit<br/>and cold power-cycle"]
```

Points that matter to you:
- The boot firmware and the ESP live on the **eMMC** and cannot be moved (R05 1.1). Only `/boot/...` on the NVMe `APP` is yours to change.
- **One retry counter**: three starts are free; the fourth without `nvbootctrl verify` locks the board (ADR 0003, 0013; measured in R26 section 10). Hence: cold power cycle, never RESET (SAFETY 1-2).
- **Serial-only menu**: a keyboard or HDMI cannot choose a label (ADR 0013 Context 1). A rescue USB stick does not boot by itself because NVMe is pinned first (R05 1.1).
- `DEFAULT` changes only through `scripts/usb/set_default_label.sh` (guards, byte-identical restore; ADR 0013).

## 2. Delivery tiers and where each byte comes from

Sources: ADR 0017, `xavier_os/lock/inputs.lock`, `xavier_os/ship/lib/fetch.sh`, ADR 0015.

```mermaid
flowchart LR
    subgraph T1["Tier 1: recipes (the shareable tree)"]
        R1["scripts, Makefile, lock/ pins,<br/>PKGBUILDs, kernel fragments and patch series,<br/>Ansible layer, validation suite, docs/ship"]
    end
    subgraph V["Vendors (you download; you accept their licences)"]
        NV["NVIDIA CDN<br/>BSP, L4T debs, CUDA 12.6 (+ legacy 12.2) debs<br/>(about 6 GB, sha256 pinned)"]
        KO["kernel.org, GitHub, linux-firmware<br/>Ubuntu ports (gcc-12, glibc-dev), mise, Omarchy source"]
        AL["Arch Linux ARM mirror<br/>(no archive: pinned files may vanish)"]
    end
    subgraph T2["Tier 2: fetcher on YOUR machine"]
        F["xavier-os fetch<br/>sha256 check against lock/, licence prompt for NVIDIA"]
    end
    subgraph T3["Tier 3: image, built locally, never distributed"]
        PK["package repo"] --> RF["rootfs tarball"] --> KEY["USB key / NVMe system"]
        KB["kernel + modules signed with YOUR key"] --> KEY
    end
    R1 --> F
    NV --> F
    KO --> F
    AL --> F
    F --> PK
    F --> KB
    X["NEVER shared: NVIDIA bytes, any built package, kernel, module, rootfs, image, any key, any personal datum"]:::bad
    T3 -.-> X
    classDef bad fill:#fee,stroke:#c00,color:#600
```

## 3. Package and repository layers on the board

Sources: `xavier_os/scripts/omarchy/install_omarchy_desktop.sh` header, `xavier_os/packages/*/README.md`, R20, ADR 0015.

```mermaid
flowchart TB
    subgraph Base["Arch Linux ARM base (pinned by file at build time)"]
        ALARM["core, extra, alarm repos<br/>241 packages in the reference rootfs"]
    end
    subgraph Local["[xavier-os] local repo, /var/lib/xavier-repo<br/>built by you, SigLevel Optional (unsigned)"]
        L35["l4t 35.6.5 userland<br/>(stock-kernel label)"]
        L36["l4t-r36 36.5.2 userland<br/>(mainline -gpu labels)<br/>xavier-userland-select picks one per boot"]
        CU["Pure CUDA 12.6.85 (gcc12 + glibc-dev repack),<br/>cuDNN 9.10.2, xavier-cuda-env<br/>(12.2 retired from L4, ADR 0024 + R53)"]
        OM["omarchy-desktop, omarchy-jetson-platform<br/>Omarchy 4.5.0 base + 12 downstream patches"]
    end
    subgraph Up["[omarchy] repo, appended LAST"]
        OU["Omarchy dependency closure<br/>rolling, not locked"]
    end
    ALARM --> Local
    Local --> Up
    NVB["NVIDIA debs (from NVIDIA, never redistributed)"] -. "repackaged locally at build time" .-> L35
    NVB -.-> L36
    NVB -.-> CU
    classDef n fill:#eef,stroke:#339
```

- Updates go only through `pacman -U` of packages you rebuilt into `/var/lib/xavier-repo`; no `pacman -Syu` (SAFETY 22).
- The Omarchy `[omarchy]` repository is deliberately last so Arch Linux ARM's Hyprland (0.57 or later, software-renderer detection) wins (script header, ADR 0015 patch 0009).
- The repository is **unsigned** (`SigLevel` Optional); signing it ("Gate B") is an open item (`docs/status/FEATURES.md` open-items list item 10, FEAT R05/K10).

## 4. Kernel, modules and signing

Sources: `xavier_os/kernel-mainline/README.md` and `MANIFEST.md`, REPRO "New keys", FEAT K03, ADR 0008, ADR 0009, ADR 0017 D2.

```mermaid
flowchart LR
    SRC["kernel.org linux 7.3.6 / 6.18.63 (PGP-verified)"] --> PATCH["patch series + config fragments<br/>(DT, hardening, nvgpu hooks)"]
    OOT["OE4T nvidia-kernel-oot<br/>R36.5 host1x, nvmap, nvgpu, tegra-drm<br/>pinned revisions, GPL-2.0"] --> OPATCH["patch series for mainline"]
    KEYGEN["build.sh keygen<br/>YOUR module-signing key<br/>(0600, never leaves the builder)"]
    PATCH --> BUILD["docker build, amd64 cross compiler<br/>about 63 min at 4 CPUs"]
    OPATCH --> OBUILD["OOT build against that tree<br/>6-11 min"]
    KEYGEN --> BUILD
    KEYGEN --> OBUILD
    BUILD --> IMG["Image + DTB + in-tree modules<br/>(certificate baked into the Image)"]
    OBUILD --> OMOD["OOT modules, signed with the same key"]
    IMG --> TAR["three tarballs + sha256"]
    OMOD --> TAR
    TAR --> STG["stage_mainline_e4.sh stage (on the board)<br/>verifies sha256, extracts to /boot/omarchy/... and /usr/lib/modules/KREL"]
    STG --> LBL["apply_extlinux_label.sh add<br/>new label next to the old ones"]
    LBL --> ENF["Boot: module.sig_enforce=Y<br/>modules of another key are rejected"]
```

- **Everything must come from one build.** A kernel embeds one certificate; every module it loads must carry a signature from that key. There is no DKMS, no module added later, and no Secure Boot/MOK path (FEAT K03, B17).
- A different key changes every kernel and module hash, and the maintainers' sha256 pins in the staging scripts do not apply to your build (REPRO "New keys").
- `xusb.bin` (USB 3 firmware, redistributable licence) is built into the mainline Image; the stock kernel needs the stock initrd for it (AGENTS.md, ADR 0006).

## 5. Install journey and data flow between your machines

Sources: REPRO steps 1-15, ADR 0006, 0011, 0013, `xavier_os/ship/lib/image.sh`.

```mermaid
flowchart TD
    subgraph WS["Your workstation (Linux, docker)"]
        A["fetch, packages, rootfs, kernel + signing key"]
        FL["flash host tools (x86_64 Linux)"]
        SER["serial terminal, logs everything"]
    end
    subgraph BD["Jetson AGX Xavier devkit"]
        S0["stock JetPack 4.x (eMMC)"]
        S1["flashed R35.6.5 + Ubuntu sample rootfs (NVMe)"]
        S2["Arch on the USB key (rescue)"]
        S3["Arch on the NVMe, stock kernel, label primary"]
        S4["GPU kernel label, DEFAULT still primary"]
        S5["DEFAULT flipped to the GPU label (optional)"]
    end
    BK["Backup host / disk<br/>(pre-migration, verified)"]
    S0 -- "USB-C recovery flash" --> S1
    FL --> S1
    S1 -- "extlinux label, key plugged in, serial digit" --> S2
    A -- "prepare_usb.sh" --> S2
    S2 -- "verified backup" --> BK
    S2 -- "migrate_nvme_to_arch.sh, in place" --> S3
    S3 -- "stage_mainline_e4.sh, new label, serial digit" --> S4
    A -- "tarballs via scp" --> S4
    S4 -- "three clean menu boots + validation" --> S5
    SER -. "menu digits, recovery" .-> S2
    SER -.-> S3
    SER -.-> S4
    S4 -- "rollback: other digit" --> S3
    S3 -- "rollback --boot-only / --full" --> S1
```

Nothing in this flow talks to any project server; the only network operations are HTTP(S) downloads from the vendors and ssh/scp between your own machines (`xavier_os/ship/lib/fetch.sh` header).

## 6. What runs on the board once installed

Sources: FEAT sections C, D, G, O, `docs/status/CURRENT.md`, ADR 0016.

```mermaid
flowchart TB
    KL["mainline 7.3.6-xavier1-gpu + dla.dtb<br/>module signing enforced, DT MAC"] --> GL["xavier-gpu-load.service<br/>ordered load: host1x, nvmap, nvgpu, nvdla, tegra-drm<br/>GPU clock cap + EMC pin units"]
    GL --> CUDA["Pure CUDA 12.6.85 on R36.5.2 UMD (12060)<br/>+ open-source NVML + isolated R36 Vulkan 1.3.251<br/>(+ volta-forever port for CUDA 13 workloads)"]
    GL --> DRM["tegra-drm: HDMI scanout, CMA 512M pool"]
    DRM --> SDDM["SDDM autologin<br/>only on 'xavier' kernels"]
    SDDM --> HYPR["Hyprland (Omarchy 4.5.0)<br/>CPU rendering (llvmpipe) by default"]
    SDDM -. "opt-in, experimental (ADR 0016)" .-> HG["compositor on the GPU + chromium-gpu<br/>X11 GLX clients still on CPU"]
    KL --> DOCK["Docker 29.10.1 + Podman 6.2.1 (CDI/NVML parity)<br/>ufw + xavier-cve-watch.timer + 200M journald cap"]
    KL --> VER["nv-update-verifier: resets the retry counter"]
```

### Native CUDA 12.6.85 vs future CUDA 13 compatibility (`volta-forever` & `nvdriver`)

- **Native stack:** `7.3.6-xavier1-gpu` runs pure CUDA 12.6.85 natively on Tegra R36.5.2 UMD (`driver 12060`, `sm_72` GV11B; legacy CUDA 12.2.2 is removed from L4).
- **Future CUDA 13 bridge (`volta-forever`):** because upstream CUDA 13.x drops Volta (`sm_70`/`sm_72`) while Tegra R36 L4T UMD stays pinned at `12060`, the `volta-forever` port forwards 10 CUDA 13/12 libraries (`libcudart.so.13`, `libcublas.so.13`, `libcublasLt.so.13`, `libcufft.so.12`, `libcurand.so.10`, `libcusolver.so.12`, `libcusparse.so.12`, `libnvrtc.so.13`, `libnvJitLink.so.13`, `libcudnn.so.9`) to `/usr/local/cuda-12.6/lib64`, adds native `sm_72` `bf16tc` Volta HMMA Tensor Core cuBLAS variants (`VF_CUBLAS_BF16_TC=1`), lowers `PTX 8.7+`/`sm_75+` instructions (such as `tanh.approx.f32`) to `sm_72`/PTX `8.5`, translates `sm_75` cubin SASS, spoofs NVML via `LD_AUDIT`, and offers an opt-in `FETCH-ONLY` CUDA `13.0.2` toolchain (`xavier-nvcc-13 -cudart shared`).
- **Hardware boundaries & `nvdriver`:** software translation cannot provide native FP8, TMAs, or Ampere/Hopper+ hardware instructions, and static `libcudart_static.a` requires a native CUDA 13 kernel/UMD driver. The separate `nvdriver` ARM64 dual-bus port supports both discrete PCIe GPUs in the DevKit's PCIe x16 slot (`0001`) and internal Tegra194 `GV11B` (`0002` `VoltaIntegrated` sysmem MMU + `nvidia,gv11b` platform HAL + full `7.3.6-xavier1-gpu` `nvidia_rs.ko` Kbuild + live 7-gate `gv11b_bridge/` driving `GV11B` compute/DMA Copy Engine/WMMA with zero `libcuda.so.1`).

## 7. Where things live

| What | Where | Source |
|---|---|---|
| Boot firmware, ESP, UEFI variables | board eMMC | R05 1.1 |
| `extlinux.conf`, kernels, DTBs | NVMe `APP`: `/boot/extlinux/`, `/boot/omarchy/<kernel dir>/` | `apply_extlinux_label.sh`, `stage_mainline_e4.sh` |
| Kernel modules | `/usr/lib/modules/<release>/` (never touch another kernel's tree; `linux-modules-cleanup` is masked) | `install_omarchy_desktop.sh` header |
| Our local package repo | `/var/lib/xavier-repo` | script header |
| Omarchy install state and log | `/var/lib/xavier-omarchy/`, `/var/log/xavier-omarchy-install.log` | script header |
| GPU loader config | `/etc/xavier/gpu.conf`, `/usr/local/sbin/xavier-gpu-load` | `stage_mainline_e4.sh` header |
| Your config, keys, builds (workstation) | `~/.config/xavier-os/config`; `<WORKDIR>` (fetch cache, packages, rootfs, kernel, **module-signing key**, USB state incl. the serial-console password file) | `xavier_os/ship/lib/common.sh`, `prepare_usb.sh` |
