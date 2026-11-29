# omarchy-desktop

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

The full Omarchy 4.5.0 desktop (Hyprland, Quickshell shell, SDDM, uwsm, the `omarchy-*` commands, themes, the settings payload) for the Jetson AGX Xavier on a **mainline kernel**, where the GV11B has no Mesa driver and Hyprland renders on the CPU (llvmpipe over `tegra-drm`). Research and evidence: `docs/research/omarchy-port/10-omarchy-full-desktop.md`.

It is the desktop sibling of `../omarchy/omarchy-lite` (headless server edition) and is built the same way: upstream's pinned release plus a patch series, replacing upstream's `omarchy` + `omarchy-settings` pair (`provides` both, `conflicts` with them and with `omarchy-lite`).

| | |
|---|---|
| Upstream | `omacom/omarchy` tag v4.5.0, commit `ac2690cd7be4f47e4a255f5e2e78d904d436b068`, archive sha256 `9e50de71792bff128070905a48258171e5a482c540f515e96ced30a50f88ddc6` |
| Version | `0.1.0-1` (ours, not upstream's) |
| `/etc/omarchy-edition` | `desktop` |
| Needs | `omarchy-jetson-platform` (boot entries, `nvbootctrl`, udev) on a Jetson; the board's kernel with `tegra-drm`, `PSI` (for `systemd-oomd`) |

## Patch series

`0001`-`0004` are omarchy-lite's, **shared by symlink** (`../omarchy/omarchy-lite/`): the `aarch64-jetson` platform, the edition and server guards, the lite package name. `0005`-`0012` are this edition's:

| Patch | What | Origin |
|---|---|---|
| `0005-hyprland-software-rendering-upstream` | Animations, blur and shadows off when Hyprland renders on the CPU (runtime probe) | `omacom/omarchy` quattro `cfd8106f`, PR #17035, unmodified (author Scott Jones, MIT). On the `quattro` branch it is already applied (`patch` says "Reversed ... patch detected"); v4.5.0 does not have it, so it stays until the pinned tag contains #17035 |
| `0006-jetson-excluded-packages` | `install/omarchy-<platform>-excluded.packages`: a platform names base packages it cannot install, with the reason beside each. Jetson: `nvim`, `vi` (no aarch64 build), `omarchy-hyprland-titlebars` (pinned to hyprland 0.56.2). Adds `neovim`, `wf-recorder` | ours, upstreamable |
| `0007-jetson-software-rendering-defaults` | Install-time `no-animations` and `window-opaque` toggles and `screensaver-off` on a Jetson, so the first session is already light | ours, upstreamable (VM precedent) |
| `0008-omarchy-desktop-package-name` | `omarchy-version` and `omarchy-update-available` find `omarchy-desktop` | ours |
| `0009-jetson-pacman-repository-order` | `default/pacman/aarch64-jetson/`: Arch Linux ARM first, from Omarchy's current mirror, Omarchy last | ours, Jetson policy |
| `0010-jetson-no-nvidia-driver-step` | `install/hardware/nvidia.sh` stops on a Jetson (lspci matches the PCIe root ports) | ours, upstreamable |
| `0011-jetson-session-client-gl-env` | On a Jetson, `LIBGL_ALWAYS_SOFTWARE=1` for everything Hyprland starts (the shell, terminals), added at `hyprland.start` once its own renderer exists: Hyprland needs `MESA_LOADER_DRIVER_OVERRIDE=kms_swrast` and breaks with `LIBGL_ALWAYS_SOFTWARE`, its clients crash (Quickshell loop) without it. The new file `default/hypr/jetson-session.lua` is required from `default/hypr/omarchy.lua` just before `autostart` (re-cut in 0.1.0-5: the old anchor in `autostart.lua` moved on the `quattro` branch) | ours, Jetson-specific (measured on the board, report 18) |
| `0012-first-run-network-without-networkmanager` | First-run "Setup Wi-Fi" step asks the kernel for a route (not `nm-online`) when NetworkManager is neither enabled nor active: on a networkd machine the toast fired forever and held every later first-run prompt. Re-cut in 0.1.0-5: a NetworkManager that is enabled but still starting keeps the `nm-online` path (no early toast on x86); the test extends `test/shell.d/first-run-test.sh` | upstream candidate (generic: any networkd/iwd machine; report 25, 29) |

## Repository order and the Hyprland version

The package depends on `hyprland>=0.57.0`. 0.56.2, which Omarchy's stable repository carries, classifies a software renderer by DRM driver name and does not know `tegra` (hyprwm/Hyprland#16343 fixed that in 0.57.0). Omarchy's stable repository, listed first as upstream does, cannot be combined with Arch Linux ARM's *current* packages (aquamarine `libaquamarine.so` 14 vs 15, `libhyprgraphics.so` 4 vs 5), and Omarchy's *stable* mirror of Arch Linux ARM is an older snapshot. So patch 0009's Jetson templates list `core`, `extra`, `alarm` (current mirror, every channel) and then `omarchy`. Consequences:

- Hyprland, aquamarine, Qt, Mesa follow Arch Linux ARM; Omarchy supplies the 34 names Arch Linux ARM lacks (`gliff`, `herdr`, `ttfx`, `owe`, `omarchy-nvim`, ...).
- `quickshell>=0.3.2.r7` pulls Omarchy's build (master past 0.3.2) instead of Arch Linux ARM's 0.3.2.
- `omarchy-hyprland-titlebars` is excluded (depends on `hyprland=0.56.2`).
- The vendored `mise-bin` in `../omarchy/mise-bin` is redundant once Omarchy's repository is configured (it ships 2026.11.6-1 for aarch64).

To go back to stock (Hyprland 0.56.2, no CPU-render detection): use `default/pacman/aarch64` templates and remove the versioned depends.

## Contents

- Everything `omarchy` + `omarchy-settings` install for a desktop, minus Limine, mkinitcpio and plymouth payloads (boot is L4TLauncher + extlinux), the zswap and I/O-scheduler rules and USB autosuspend. `/etc/docker/daemon.json` ships as reference under `/usr/share/omarchy/docker/` because the NVIDIA container runtime owns it.
- libalpm hooks (update guard, Hyprland reload pause/resume, passwordless-sudo revocation) renamed to this package.
- `omarchy-remote-vnc` + `omarchy-remote-vnc.service`: wayvnc on a private unix socket, on a headless Hyprland output when no monitor is attached (`ssh -L 5900:/run/user/$UID/omarchy-vnc.sock`). `omarchy-remote-vnc setup-tcp` for TLS + password on TCP. `gliff` is the Omarchy-native alternative.
- `80-omarchy-desktop.preset`: NetworkManager, resolved, sddm, docker.socket, sshd, ufw, timesyncd, avahi, cups, oomd. Not power-profiles-daemon, not bluetooth. Pacman never runs presets: the image builder runs `systemctl preset-all`.
- `/usr/share/omarchy/jetson/sddm-autologin.conf.example` for a monitor-less machine.
- Theme intro videos are not packaged (`omarchy-themes-intros`, optional).

## Build and validate

On the build host (x86_64, docker + qemu-user), from the repo:

```
xavier_os/packages/omarchy-desktop/test/run-validation.sh
```

It rsyncs this directory and omarchy-lite's patches to `~/xavier-build/desktop/pkgs/`, builds `omarchy-desktop` in `xavier-omarchy-builder` (`makepkg --nodeps`, then namcap), runs the upstream `test/shell.d` tests that cover the patches on the patched tree, installs the package into `xavier-omarchy-clean` with the Jetson repository order and real dependency resolution (keyring bootstrapped from the Omarchy repository), and checks files, hooks, units, presets, `omarchy-pkg-defaults aarch64-jetson` resolution and `omarchy-remote-vnc` against stand-ins. Other scripts in `test/container/`: `t1-installability.sh` (repository order experiments), `t3-hyprland-config.sh` (`Hyprland --verify-config` on the Omarchy Lua config), `t4-wayvnc-sway.sh` (wayvnc + Sway pixman, no DRM). Logs: `test/evidence/`.

`SRCDEST` needs `omarchy-ac2690c.tar.gz` (GitHub's archive of the pinned commit). `OMARCHY_SRC=<dir> makepkg` builds from a local patched checkout instead (patches are then not applied).

## Not verified here (needs the board)

Hyprland actually starting on `tegra-drm`, frame rates and CPU cost, the Quickshell shell and SDDM greeter on llvmpipe, audio, nvpmodel integration, `omarchy update` on the Jetson repository order, real `omarchy-remote-vnc` against Hyprland. See section 9 of the research report.
