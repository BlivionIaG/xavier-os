# ADR 0005: Omarchy-style OS: Arch Linux ARM userland on NVIDIA's L4T 5.10 kernel and boot chain

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Status: Accepted (2026-11-11). Proposed the same day; accepted after Phase A (CUDA 12.2 in an Arch chroot,
`docs/research/omarchy-port/06-phase-a-results.md`) and Phase C (Arch booted from a USB key on the stock 5.10.216-tegra
kernel through an added extlinux label, `docs/decisions/0006-arch-usb-boot-phase-c.md`) passed on the real board: the core
bet of this ADR (Arch userland on NVIDIA's unchanged boot chain and kernel, with `nvgpu`, CUDA 12.2 compat and `nvbootctrl verify`
working, llama-bench within 0.3 % of Ubuntu) is now measured, not inferred. It still authorises only what the master plan's gates
allow: every further board-changing step needs its own ADR (0006 Phase C boot label, 0007 ext4 `metadata_csum_seed` finding and fix,
then the next free numbers for the `APP` shrink and the stage-2 kernel) per `AGENTS.md` §6. Ubuntu stays `DEFAULT`
(decision D8 of `00-master-plan.md` §7, flipping it, is still open).

## Context
The user wants an Omarchy-style OS on the AGX Xavier. Research (`docs/research/omarchy-port/01..05`,
synthesis in `00-master-plan.md`) found:
- Omarchy 4.x is Arch Linux ARM + its own package repo + ~590 bash commands; aarch64 is supported, Jetson
  is not (Thor and Orin community ports exist, none for Xavier). Hyprland needs a DRM render node and
  dmabuf-renderable GBM buffers that R35's `tegra-udrm`/`libdrm_nvdc`/NVGBM stack does not give; mainline
  `nouveau` has no GV11B. GPU Hyprland is not feasible (report 04).
- CUDA on Xavier exists only through NVIDIA's `nvgpu` + closed L4T userland. ADR 0004 reaches CUDA 12.2 via
  `cuda-compat-12-2`; ALARM's own `cuda` is 13.x and cannot target sm_72.
- The board boots through UEFI -> `L4TLauncher` -> `/boot/extlinux/extlinux.conf`; `RootfsStatusSlotA`
  and the retry counter (ADR 0003) lock the board out if userspace never runs `nvbootctrl verify`.
- 5.10 reaches upstream EOL in December 2026; JetPack 5 is EOL. A mainline-6.18 + patched-OOT-`nvgpu`
  route (AkosSeres/jetson-nixos) exists for Xavier but is AI-written, headless-only, unreproduced by us.

## Decision
1. Target stack: **Arch Linux ARM userland + headless "Omarchy-lite"** on NVIDIA's unchanged boot chain
   and 5.10.216-tegra kernel family. L4T 35.6.5 userland (extracted from NVIDIA debs, no Ubuntu
   maintainer scripts) and CUDA 12.2.2 + `cuda-compat-12-2` are repackaged as pacman packages in a
   private signed `[xavier]` repo; `IgnorePkg` blocks ALARM's CUDA 13/`nvidia-utils`/`linux-aarch64`.
2. Stays NVIDIA: MB1/MB2/UEFI/L4TLauncher, UEFI variables, `kernel`/`kernel-dtb`, `nvgpu`/`nvmap`, closed
   libs, `nvbootctrl`. We own: rootfs build, packages, units (including `xavier-nvbootctrl-verify`),
   `xavier-l4t-boot` extlinux renderer, Omarchy layer, optional CIP-5.10 merge.
3. Boot only by **adding extlinux labels** on `APP`; Ubuntu stays `DEFAULT` until Arch passes 10
   consecutive reboots. No Limine/GRUB/systemd-boot primary loader, no UEFI variable, ESP or partition-table
   change except the `APP` shrink of Phase D under its own ADR.
4. Phases A (chroot in `/srv/alarm`) -> B (packages, repo, build script) -> C (USB rootfs, stock kernel) ->
   D (NVMe btrfs) -> E (stage-2/CIP kernel) -> F (Omarchy-lite, update pipeline, optional headless
   Sway/wayvnc), each with a gate and the stop rules G1-G6 of the master plan. Phase G (mainline 6.18
   Track B) is an off-board research spike only.
5. CUDA ceiling stays 12.2; display is headless-first; cuBLAS is pinned to `12.2.5.6`.

## Consequences
- Keeps CUDA/llama.cpp on the GPU and the existing flash/recovery tooling; failure is cheap (`rm -rf /srv/alarm`,
  delete one extlinux label, or select `ubuntu` over serial).
- Not a desktop: no GPU Hyprland, display bug stays a separate low-priority issue; Omarchy's value is the
  update/snapshot/theme pipeline and curated CLI environment. A derivative of Omarchy must be renamed.
- 5.10 security debt remains until Phase E; mitigated by LAN-only exposure and legacy xtables until
  `NF_TABLES` lands. Kernel, `libnvrm_*` and `nvgpu` stay lockstep at R35.6.x.
- NVIDIA binaries cannot be redistributed: packages are built at install time from NVIDIA's feed; the repo is private.
- Effort 28-50 person-days (31-58 with a CIP kernel merge), about 8-15 weeks for one person.
- Serial console on the build host (`ttyUSB3`) is a hard prerequisite for every boot step.
- Rejected alternatives: NixOS jetpack-nixos (not Omarchy-shaped, kept as hedge), Armbian/Fedora/Debian
  (mainline, loses GPU), Yocto/OE4T (appliance, reference only), Limine/UKI first stage (overwrites
  `BOOTAA64.efi`, bypasses L4TLauncher validation), NVIDIA rootfs A/B (full reflash).
