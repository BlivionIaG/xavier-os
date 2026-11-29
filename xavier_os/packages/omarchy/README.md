# Omarchy layer for the Jetson AGX Xavier

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Two pacman packages (plus one vendored dependency) that put a headless
**Omarchy-lite** on top of an Arch Linux ARM userland running on NVIDIA's
unchanged L4T boot chain and 5.10.216-tegra kernel family. Full GPU Hyprland is
not feasible on L4T 5.10 (`docs/research/omarchy-port/04-display-and-desktop.md`),
so this layer is the terminal half of Omarchy: shell, mise, git, Neovim, tmux,
Docker, themes, and the `omarchy-*` commands that make sense without a compositor.

| Package | Version | What |
| --- | --- | --- |
| `omarchy-lite` | 0.1.0-1 | Omarchy 4.5.0 (`omacom/omarchy` @ `ac2690c`, tag v4.5.0) minus Hyprland/Quickshell/SDDM/uwsm, plus 4 patches (below). MIT. |
| `omarchy-jetson-platform` | 0.1.0-1 | Boot entries for L4TLauncher (`omarchy-jetson-boot`), Tegra udev rules, power stubs, foreign-package guard, Omarchy lifecycle entrypoints. Depends on `l4t-init` + `l4t-tools` (private repo, `xavier_os/packages/l4t`) for `nv-update-verifier.service`, `nvbootctrl` and `/etc/nv_boot_control.conf`. Apache-2.0. |
| `mise-bin` | 2026.11.5-1 | Vendored from `omacom/omarchy-pkgs` (jdx's recipe); Arch Linux ARM has no `mise`. MIT. |

Nothing here touches the boot chain, UEFI variables, partitions, `nvpmodel`
or `jetson_clocks`. Nothing here has run on the board yet (see "What is not validated").

## Layout

```
xavier_os/packages/omarchy/
  README.md
  omarchy-lite/
    PKGBUILD                 source = GitHub archive of the pinned commit + the four patches (sha256 pinned)
    omarchy-lite.install     copies Omarchy's bashrc to /etc/skel; touches nothing else
    80-omarchy-lite.preset   services the headless edition wants (applied by `systemctl preset-all`)
    000[1-4]-*.patch         git format-patch series against v4.5.0 (the "fork")
  omarchy-jetson-platform/
    PKGBUILD, omarchy-jetson-platform.install, LICENSE
    omarchy-jetson-boot      extlinux writer/verifier (update|verify|status|render|remove)
    boot.conf, cmdline, power.conf      -> /etc/omarchy-jetson/*
    95-omarchy-jetson-boot.hook, 00-omarchy-jetson-guard.hook, guard
    omarchy-jetson-power, omarchy-jetson-{nvpmodel,clocks}.service
    lifecycle                (the /usr/lib/omarchy/jetson-boot/<op> wrappers are generated in package())
    99-omarchy-jetson-tegra.rules, omarchy-jetson.sysusers
  mise-bin/PKGBUILD
  test/
    Dockerfile.builder, Dockerfile.clean     pinned ALARM images (build / clean install)
    run-validation.sh                        drives everything on the build host, logs to evidence/
    container/{build,upstream-tests,install-test}.sh
    boot-fixture-test.sh, fixtures/          omarchy-jetson-boot against a fake rootfs + the board's stock extlinux.conf
    evidence/                                logs of the validation runs
```

## Build and test

Needs an aarch64 environment (a Jetson, an ALARM chroot, or `docker run --platform
linux/arm64` with qemu-user binfmt as on the build host). As a non-root user:

```sh
cd omarchy-lite && makepkg -s          # downloads the pinned GitHub archive (sha256 checked), applies the patches
cd ../omarchy-jetson-platform && makepkg -s
cd ../mise-bin && makepkg -s
```

`OMARCHY_SRC=/path/to/patched/checkout makepkg` builds `omarchy-lite` from a local tree
instead (patches are then *not* applied; the tree is taken as is), as upstream's recipes do.

Full validation (builds, namcap, clean-rootfs install, unit checks, fixture and upstream tests):

```sh
xavier_os/packages/omarchy/test/run-validation.sh      # rsyncs to the build host, runs in docker, logs to test/evidence/
```

`test/boot-fixture-test.sh [omarchy-jetson-boot]` runs on any Linux with GNU coreutils and needs no root or board.

## omarchy-lite: what is in, what is out

Upstream ships two packages: `omarchy` (commands, install/, themes, migrations, shell/) and
`omarchy-settings` (the `/etc` and `/etc/skel` payload). `omarchy-lite` replaces both
(`conflicts=omarchy omarchy-dev omarchy-settings omarchy-settings-dev`), because
upstream's settings payload is not safe on this machine: `omarchy_hooks.conf` (plymouth, kms,
encrypt, btrfs-overlayfs mkinitcpio hooks), Limine entry-tool config, SDDM and plymouth config, `oomd`
(needs PSI, which the stock L4T kernel lacks: `03-l4t-kernel-and-userland.md`).

In (`omarchy-lite/PKGBUILD`):

- all of upstream's `bin/` except `omarchy-sudo-passwordless` (its revocation hook and boot cleanup
  live in upstream's `omarchy-settings`; without them a grant would never expire),
- `install/` (package lists, setup scripts), `themes/` (no backgrounds exist in v4.5.0's tree), `migrations/` and
  fresh-user migration markers in `/etc/skel`,
- `default/` subset: `agents bash bashrc gpg i18n omarchy pacman regions settings-runtime-profile snapper systemd themed`,
- `config/` subset seeded into `~/.config`: `btop git herdr lazygit omarchy opencode starship.toml tmux`,
- `/etc` subset: fastfetch, gnupg dirmngr, mise conf, `profile.d/omarchy.sh`, the two sysctl files, systemd
  timeout/nofile drop-ins, resolved multicast-off, docker `no-block-boot`, two sudoers files (passwd tries, timeout),
  `/etc/omarchy-edition` = `server`,
- the zram-generator drop-in (swap on zram; the L4T Ubuntu already uses zram).

Out: `shell/` (Quickshell), `applications/`, desktop `default/` and `config/` trees, SDDM/uwsm/Hyprland,
plymouth, Limine/mkinitcpio/UKI, oomd, NetworkManager connectivity and Wi-Fi drop-ins, `logind` power-button drop-ins,
the I/O-scheduler and zswap rules. **Docker's `daemon.json` and the resolved docker-DNS drop-in are shipped only as reference**
(`/usr/share/omarchy/docker/`): `/etc/docker/daemon.json` also carries the NVIDIA container runtime, owned by another package.

Hard dependencies are Arch Linux ARM packages only (verified present 2026-11-11 against the pinned ALARM base image).
Missing from ALARM and handled: `mise` (vendored `mise-bin`), `ufw-docker` and `omarchy-nvim` (optdepends; `neovim` is the
hard dependency because ALARM provides neither `nvim` nor `vi`).

## Divergence from upstream (the whole fork)

Base: `omacom/omarchy` tag `v4.5.0` = `ac2690cd7be4f47e4a255f5e2e78d904d436b068` (2026-11-04). Branch `quattro` was 357 commits
further at `7a9a1e93` when checked; see "Patches against the branch tip" below. Four patches, each
a complete commit (code, docs, tests) and offered upstream under MIT:

| Patch | Touches | Why |
| --- | --- | --- |
| `0001-aarch64-jetson-platform` | `omarchy-hw-platform` (detect `nvidia,tegra194`; contradiction rules; manifest regex), new `omarchy-hw-aarch64-jetson`, `omarchy-pkg-defaults`, `install/omarchy-aarch64-jetson.packages`, `install/helpers/{pacman,image-target}.sh` (shared aarch64 templates, stable channel), `omarchy-lifecycle-dispatch` (register `/usr/lib/omarchy/jetson-boot`, package `omarchy-jetson-platform`, required boot/provisioning ops), `AGENTS.md`, `docs/lifecycle-dispatch.md`, tests (detector fixtures, dispatch, package list, templates, image names) | AGENTS.md asks for a new `aarch64-<family>` platform once it needs code of its own; without registration the Limine flows would run on an extlinux machine. |
| `0002-omarchy-edition-and-server-packages` | new `omarchy-edition`, `omarchy-edition-server`, `install/omarchy-server.packages`, `omarchy-pkg-defaults`, test | Upstream `plans/server.md` already calls for both; this is a minimal implementation, `/etc/omarchy-edition` = `desktop` (default, absent) or `server`. |
| `0003-server-edition-update-and-theme-guards` | `omarchy-update`, `omarchy-update-restart`, `omarchy-theme-set`, `omarchy-snapshot` | Do not call the Quickshell shell / Hyprland on a server; theme set retints only terminal things (tmux, btop, helix, opencode, hunk) and runs the theme hook; `snapshot restore` explains the missing `limine-snapper-restore`. |
| `0004-omarchy-lite-package-name` | `omarchy-version`, `omarchy-update-available` | They only knew packages named `omarchy`/`omarchy-dev`. |

Applying order matters (0002 and 0003 use `omarchy-edition-server`). The package `prepare()` applies them with `patch -Np1`.

**Upstream PR candidates**: 0001 (new platform; the Jetson detector token and dispatch registration are self-contained),
0002 (what `plans/server.md` asks for), 0003 (needs 0002), 0004 (trivial). Open questions for upstream:
(a) `install/omarchy-base.packages` lists `nvim`/`vi` which ALARM does not provide; (b) migrations are not edition-aware, so a
desktop-only migration will fail on a server and, since a failed migration holds back every later one, block updates (`plans/server.md`
discusses it; not solved here).

Not patched, by design: the `default/libalpm/hooks` desktop hooks are not shipped; `omarchy-channel-set` is not changed (the
lite package is not channel-managed; do not use it); factory reset, owner provisioning and LUKS slot recording are Limine-flow
features and **fail closed** on the Jetson through the dispatcher (the entrypoints exit 1 with an explanation).

## omarchy-jetson-platform

### Boot chain facts this is built on

UEFI -> `L4TLauncher` (in the UEFI capsule, not on a disk we write) -> `/boot/extlinux/extlinux.conf` read from the rootfs
partition (A/B chain) -> kernel via `LoadImage()` -> Linux. Read from NVIDIA's source
(<https://github.com/NVIDIA/edk2-nvidia/blob/main/Silicon/NVIDIA/Application/L4TLauncher/L4TLauncher.c>, `ProcessExtLinuxConfig`,
`ExtLinuxBoot`, `CleanExtLinuxLine`; and `L4TLauncher.h`):

- everything after the first `#` on a line is a comment (so the kernel command line can never contain one);
- keys match as case-sensitive line prefixes: `TIMEOUT DEFAULT "MENU TITLE" LABEL "MENU LABEL" LINUX INITRD FDT OVERLAYS APPEND`;
- at most `MAX_EXTLINUX_OPTIONS` = 10 `LABEL` entries; `DEFAULT` selects by label;
- `${cbootargs}` inside `APPEND` is replaced by the firmware's arguments;
- the kernel is started with `gBS->LoadImage()` on the file path, so it must be a raw arm64 **EFI-stub** `Image`
  (`MZ` header + `ARM\x64` magic), not `Image.gz`;
- the initrd is read whole into memory; the `FDT` file replaces the device tree **only when the firmware did not hand over ACPI tables**.

The board's stock `/boot/extlinux/extlinux.conf` (read-only `ssh xavier`, 2026-11-11) has one `LABEL primary`, `LINUX /boot/Image`,
`INITRD /boot/initrd`, **no `FDT` line**, `APPEND ${cbootargs} root=/dev/nvme0n1p1 ...`; it is saved byte for byte as
`test/fixtures/extlinux.conf.stock`. With no FDT line the device tree comes from NVIDIA's kernel-dtb partition, which matches NVIDIA's
kernel, not necessarily ours; so **every entry this package writes has an FDT line, and `verify` fails an entry without one**.

### `omarchy-jetson-boot`

`update` picks the newest `/usr/lib/modules/*/vmlinuz` (`sort -V`), its initramfs (`/boot/initramfs-<pkgbase>.img`) and the board device tree
(`tegra194-p2888-0001-p2822-0000.dtb` from `/usr/lib/modules/<kver>/dtb`, `/usr/share/dtbs`, `/boot/dtbs`, `/boot`), stages them in
`/boot/omarchy/` as `Image`, `initramfs.img`, `kernel.dtb` (a gzip kernel is unpacked), keeps the previous generation as `*.prev`, and adds a
marked block to `extlinux.conf`:

```
# BEGIN omarchy-jetson (managed by omarchy-jetson-boot; ...)
LABEL omarchy
      MENU LABEL Arch Linux ARM (Omarchy)
      LINUX /boot/omarchy/Image
      FDT /boot/omarchy/kernel.dtb
      INITRD /boot/omarchy/initramfs.img
      APPEND ${cbootargs} root=... rw rootwait rootfstype=ext4 console=ttyTCU0,115200n8 ...
LABEL omarchy-prev ...                 # when a previous generation exists
# END omarchy-jetson
```

Everything outside the block is kept byte for byte; `remove` gives the original back exactly; the first-seen file is kept as
`extlinux.conf.omarchy-orig`, the one before each change as `extlinux.conf.omarchy-last`; the file is replaced atomically. `DEFAULT` stays
whatever it was unless `SET_DEFAULT=yes` in `/etc/omarchy-jetson/boot.conf` (the old line is stored in the block and restored). It never writes
the ESP, UEFI variables or partitions, refuses paths under `/boot/efi` or `/efi`, and in `--hook` mode a problem it cannot fix (no
`root=` device in a chroot, no initramfs yet) is a loud warning with exit 0, so a kernel update never fails the pacman transaction
(by hand the same problem is an error). `verify` re-reads the file the way L4TLauncher does and checks: one `DEFAULT` naming a `LABEL`,
`MENU TITLE`, <= 10 entries, per entry: `Image` is a PE/arm64 image, `FDT` present and a device tree, `INITRD` present, `${cbootargs}` and `root=`
in `APPEND`; plus `/etc/nv_boot_control.conf`, the verifier unit enabled, and (read only) `RootfsStatusSlot*` UEFI variables.

The pacman hook `95-omarchy-jetson-boot.hook` (PostTransaction, after mkinitcpio's own hook) runs `update --hook` when
`usr/lib/modules/*/vmlinuz`, `usr/lib/initcpio/*`, `usr/share/dtbs/*` or `usr/lib/modules/*/dtb/*` change.
`post_install` does **not** write boot entries: run `omarchy-jetson-boot update` (the image builder, or by hand).

### Verifier, `nv_boot_control.conf`, udev, power, guard, lifecycle

- **Owned by the L4T packages, not here** (agreed with RootfsPackager after a file conflict): `nv-update-verifier.service` (`nvbootctrl verify`, enabled by a
  `multi-user.target.wants` symlink; `l4t-init`), `nvbootctrl` and the board's `/etc/nv_boot_control.conf` (`l4t-tools`; `TNSPEC 2888-400-0004-L.0-1-2-jetson-xavier-` ... `TEGRA_CHIPID 0x19`,
  identical to the file I read from the board 2026-11-11). Same job as OE4T's `nv_update_verifier.service`
  (<https://github.com/OE4T/meta-tegra/blob/kirkstone/recipes-bsp/tegra-binaries/tegra-redundant-boot/nv_update_verifier.service>):
  UEFI counts boot attempts of the rootfs slot in `RootfsStatusSlot*` and falls back when the counter runs out. `nvbootctrl` needs `/dev/mem`
  (`DEVMEM=y`, `IO_STRICT_DEVMEM` unset), the conf and efivars. `omarchy-jetson-boot verify` checks that the conf exists and the unit is enabled; this package `depends` on both.
- `99-omarchy-jetson-tegra.rules`: own rules, written from the ownership seen on the board (`ls -l /dev/nvhost*`: `root:video 0660`, `root:debug` for
  ctxsw/dbg/prof, `root:root` for `nvhost-sched-gpu`); NVIDIA's `99-tegra-devices.rules` is proprietary-licensed and not copied. A `debug` group via sysusers.
- Power stubs: `omarchy-jetson-nvpmodel.service` / `omarchy-jetson-clocks.service` are **not enabled**; they read `/etc/omarchy-jetson/power.conf`, whose
  shipped values (`NVPMODEL_MODE=` empty, `JETSON_CLOCKS=0`) make them do nothing. The names differ from the root-fs layer's `nvpmodel.service` on purpose.
- `00-omarchy-jetson-guard.hook` (PreTransaction, `AbortOnFail`): refuses `linux-aarch64*`, `linux-rpi*`, `cuda`, `cudnn`, `nvidia-utils`, `nvidia-open-dkms`,
  `opencl-nvidia`, `ollama-cuda`, `limine*`, `grub`, `nvidia-l4t-bootloader*`... when the package comes from any repository other than `xavier-os`/`xavier` (so
  the private repo's own `cuda` still installs). Bypass: `sudo env OMARCHY_JETSON_ALLOW_FOREIGN=1 pacman ...` or `touch /etc/omarchy-jetson/allow-foreign`.
  The guard accepts packages from the pacman repo `xavier-os` (RootfsPackager's name) and its alias `xavier`; `OMARCHY_JETSON_REPO="a b"` replaces the accepted names. This is the hook form of the `IgnorePkg` set in ADR 0005, which needs that repo to exist.
- Lifecycle: `/usr/lib/omarchy/jetson-boot/<op>` are regular root-owned wrappers (the dispatcher refuses symlinks) around `/usr/lib/omarchy-jetson/lifecycle`:
  `setup-boot` -> `omarchy-jetson-boot update`, `setup-system` -> sysusers, `update-verify` -> `verify`, `update-takeover` refuses boot-chain paths,
  `provision-*`, `reset-*`, `luks-slots` exit 1 "not supported on a Jetson" so the Limine flows can never fall through.

## Overlap with the root-fs layer

`00-master-plan.md` also assigns an extlinux renderer (`xavier-l4t-boot`) to the RootfsPackager; `omarchy-jetson-boot` is that renderer and lives here (decision for Main: drop the
duplicate task). The verifier unit and `nv_boot_control.conf` collided on file names and were resolved in favour of `l4t-init`/`l4t-tools` (above). `l4t-init` also ships NVIDIA's own
`99-tegra-devices.rules`; `99-omarchy-jetson-tegra.rules` here is an independent Apache-2.0 equivalent with the same modes (it sorts earlier, so NVIDIA's wins), redundant while `l4t-init` is
installed. `l4t-nvpmodel`'s `nvpmodel.service` applies a power mode at boot; the `omarchy-jetson-*` power units are separate, not enabled and no-ops by default.

## Validation results (the build host, `test/run-validation.sh`, run 7; full log `test/evidence/validation.log`)

Everything ran in `linux/arm64` containers under qemu-user (`menci/archlinuxarm@sha256:0a3d8d3fd20fac254dca6bfb67be99a74db1743ccbc77503762a8b3f2e2d0c8f`, `pacman -Syu` first).
ALARM's `PKGEXT` is `.pkg.tar.xz`. Build as a non-root `builder` user (`makepkg --nodeps`); install into a clean container with `pacman -U` of all packages together (dependency resolution is real).

| Artifact | sha256 (run 7; the builds are not bit-reproducible, mtimes differ) |
| --- | --- |
| `omarchy-lite-0.1.0-1-aarch64.pkg.tar.xz` | `d901d785eeace096632eb9f7d30ffc76325027e0a85a3a39fd91c2ddcfe86f9d` |
| `omarchy-jetson-platform-0.1.0-1-aarch64.pkg.tar.xz` | `8ddd654dc0b6196cd82b7b63d9663a52e6c4149d31bba4adf2bd5e97fdcd287f` |
| `omarchy-jetson-platform-0.1.0-2-aarch64.pkg.tar.zst` (DisplayCuda's fix, deployed on L4; built in `~/xavier-build/DisplayCuda/xb/repo/`) | `282ba03aca4b9fc98774bbfad0e8d01af5e04744321e41b05ce75cd0455d9bd1` |
| `mise-bin-2026.11.5-1-aarch64.pkg.tar.xz` | `9b98de1cfcb819b19244372c383c520f3121421713c4ad2bffd686a437c1ffa6` |
| test doubles `l4t-init`, `l4t-tools`, `linux-xavier-fake` (not shippable) | `3c613e7e…`, `125f99a3…`, `b4aaceb8…` |

Artifacts live on the build host in `~/xavier-build/omarchy/out/` (not committed), with `.SRCINFO` files.

- **Build:** all three packages built; source checksums verified (GitHub archive `9e50de71…ddc6`, vendored mise `bc4db889…c19a`, four patches, preset, local files).
- **Upstream shell tests on the patched tree: 7/7 ok** (`aarch64-jetson-dispatch`, `server-edition`, `hw-platform`, `lifecycle-dispatch`, `pacman-templates`, `platform-packages`, `image-target-platform`).
- **Patches vs. upstream tip** (`origin/quattro` @ `7a9a1e93`): all four applied in an earlier run (run 2); the tip extract was deleted from the build host afterwards, so run 7's log does not repeat it. Rebase risk: tip's `omarchy-pkgs` has a `00-omarchy-platform-guard.hook` that v4.5.0 lacks.
- **Clean-install tests: 61 passed, 0 failed** (run 6 had one failure, a wrong state path in the test; fixed and re-run green). That includes the guard accepting repos `xavier-os` and `xavier` and refusing `extra` (via a stub `pacman`; the real `xavier-os` repo does not exist yet).
  Passing: `pacman -Qkk` clean, no desktop packages pulled in, `systemd-analyze verify` (the two power units + the double's verifier unit), `udevadm verify`, sysusers, guard refuses `linux-aarch64` from ALARM and honours the bypass/repo override, boot hook with a fake kernel package (stock entry untouched, payload staged, `verify` passes, removal leaves `/boot` alone), the 60-case `boot-fixture-test.sh`, skel contents, headless `omarchy-*` commands as a non-root user, dispatcher resolution under `OMARCHY_PROC_ROOT`.
- **namcap** (full output in the log): `mise-bin`: no PIE, glibc libs not in depends (it is a prebuilt upstream binary). `omarchy-jetson-platform`/`omarchy-lite`: "No ELF files and not an any package" (aarch64-only on purpose), over-declared depends reported "may not be needed" (the scripts call them), `etc/sudoers.d` not world-readable (restrictive modes from upstream's sudoers drop-ins [INFERENCE: intentional]), and python-module false positives for `omarchy-agent-usage-*`.
- **Quirks found:** `runuser -l user -c cmd` does not start a login bash in the container, so `OMARCHY_PATH` is unset; use `bash -lc` (real SSH/console logins are fine). On a fresh account `omarchy-theme-list` prints a harmless `find: ~/.config/omarchy/themes/: No such file` to stderr (upstream behaviour). `omarchy-channel-current` prints `unknown`.
- The fake kernel hits mkinitcpio's "invalid kernel" error only when `linux-aarch64` was dragged in; with the guard working mkinitcpio is absent and the test is clean.

## What is not validated (needs the board, or a future image)

Everything that talks to hardware or firmware is untested: `nvbootctrl verify` and `/dev/mem`, the real `RootfsStatusSlot*` variables,
that L4TLauncher stays in DIRECT mode and honours our entry and FDT line on this board [INFERENCE until a serial log shows it], that the new
kernel + DTB boot with our command line, kernel 5.10 against the systemd in ALARM (systemd 262 here: older kernels may miss features), the
udev rules on the real device nodes, `zram`/`sysctl` (BBR, `vm.swappiness=150`) on the L4T kernel config, `docker` on that kernel, and any
snapshot/rollback story (Limine's is not available; nothing replaces it). Also untested: the real `xavier-os` repository (the guard's repo-name matching is tested with a stub `pacman`), the IgnorePkg include, image-build-time
`setup-boot`, and what a failed migration does on a server. The `omarchy-jetson-boot` tests run against a fixture rootfs plus the board's stock file, not a board.

## Effort left

- Add the board test: nothing here has run against real firmware. In the validation container `l4t-init`/`l4t-tools` are test doubles (`test/fixtures/fake-l4t`), not the real packages.
- Run on the board: `omarchy-jetson-boot update --dry-run` then `update` (written when Ubuntu was `DEFAULT primary`; as of 2026-11-12 the DEFAULT is `arch-mainline-L4` and only `set_default_label.sh` may change it, ADR 0013, so do not use `SET_DEFAULT=yes`), first boot with a serial console attached.
- Edition-aware migrations upstream (or ship a filtered `migrations/` here); `omarchy-nvim` and `ufw-docker` in the private repo.
- Rebase the patches when a new upstream release is cut (cheap: 4 small patches).
- Upstream the patches (0001-0004), starting with the platform.
