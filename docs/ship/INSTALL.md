# Install: from a Jetson AGX Xavier devkit to Arch Linux ARM + Omarchy + CUDA 12.6

**Read first:** [README.md](README.md) (what this is, honest status), [SAFETY.md](SAFETY.md) (the never-do list; the board can lock itself out), [SUPPORT-MATRIX.md](SUPPORT-MATRIX.md). Design: `docs/decisions/0017-distribution-model.md` (ADR, Proposed).

## 0. Honest status of this procedure

- The **underlying scripts and Makefile targets** below ran, in this order, on the maintainers' one board with their constants (their reports are cited per step).
- The **`xavier-os` wrapper** (`xavier_os/ship/`), the **parameterisation** (your user name, hostname, key, disk, board address in place of the maintainers' values) and **a second person following this document** have never run on hardware: every wrapper command is `[UNTESTED]`, even where the script it calls is tested. `xavier-os image` itself prints five known blockers for a second person (ADR 0017 D4).
- Nothing here has been run by anybody but the maintainers. Expect to hit problems that are not in [TROUBLESHOOTING.md](TROUBLESHOOTING.md).
- **Nothing is downloaded from, or uploaded to, any project server.** NVIDIA files come from NVIDIA's own servers after *you* accept NVIDIA's licences; all builds happen on *your* machine.

Marker legend (every step carries one):
- `[TESTED on our board by <source>]` the underlying procedure was exercised on the maintainers' board (source: `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`, `ADR` = `docs/decisions/`, `PB` = `docs/setup/flash-playbook.md`, `REPRO` = `xavier_os/REPRODUCE.md`, `FEAT` = `docs/status/FEATURES.md`).
- `[UNTESTED]` not exercised (wrapper, parameterised form, second board, or an alternative route).
- `[INFERENCE]` reasoned only.

## 1. What you will do, and how long it takes

All times are measured on the maintainers' hardware unless marked `[estimate]`; yours will differ.

| Phase | Steps | Where | Unattended | Attended / physical | Time |
|---|---|---|---|---|---|
| A. Prepare the workstation | A1-A8 | builder (Linux, docker) | yes | no | fetch about 5 min (3.5 GB); ALARM snapshot about 7 min; packages about 1.5 h; rootfs about 8 min; kernel + OOT about 70 min at 4 CPUs (REPRO step list, `kernel-mainline/MANIFEST.md` 5) |
| B. Flash the board | B1-B3 | flash host (real x86_64 Linux) | yes | recovery mode, cables | 20-60 min (REPRO step 9) |
| C. Bootstrap USB key | C1-C3 | builder, then board | key write 33 min | serial digit, cold power cycle | about 50 min |
| D. Replace the NVMe root | D1-D5 | board | backup + clone | cold power cycle, serial digit | backup 15-40 min, clone 2.5-25 min, fixup 5-10 min (REPRO step 12; R17 section 11: 22.7 GB backup 495 s + 436 s compare, clone 2.5 min) |
| E. GPU kernel + userland | E1-E4 | builder, then board | no | serial digit | 30-60 min `[estimate]` |
| F. Desktop, firewall, Docker | F1-F3 | board | package install | no | Omarchy install 10-25 min `[estimate]`, about 1.94 GiB / 721+ packages (ADR 0015 T2) |
| G. Accept | G1 | board | validation | yes | see [FIRST-HOUR.md](FIRST-HOUR.md) |

Rough total: **about 3 h unattended building plus about 3-4 h attended**, spread over a day `[INFERENCE from the rows above]`. Disk: at least 80 GB on the builder, +40 GB for the kernel build (`xavier_os/lock/check-host.sh`). Downloads: about 4 GB from NVIDIA, about 1.2 GB others, 1.94 GiB on the board.

## 2. Prerequisites

| Need | Detail | Marker |
|---|---|---|
| Board | Jetson AGX Xavier **Developer Kit, 32 GB**, PSU, NVMe SSD installed (M.2 2280 Key M; tested: 500 GB class), Ethernet to a DHCP network | `[TESTED on our board]`; other SKUs, eMMC-only: `[UNTESTED]` |
| Serial console | micro-USB **data** cable from the devkit's debug port to a computer; a terminal program at 115200 8N1; the Tegra console is the **fourth** of four FTDI ports; log it to a file from before power-on. **Required** for Phases C-E (the boot menu digit is read from it) and for recovery | `[TESTED on our board by PB 6b, ADR 0013]` |
| USB-C data cable | flash host to the devkit's USB-C (recovery port), not charge-only | `[TESTED by PB 6b]` |
| USB key | 55-60 GiB, USB 3 (tested: one specific key); **its contents are destroyed**. Today the script only accepts a "DataTraveler" of that size | `[TESTED on our board by ADR 0006]`; any other key `[UNTESTED]` until the guard is parameterised |
| Flash host | **real Linux x86_64** with USB (not macOS, not a VM, not WSL); tested: Fedora 44; needs OpenSSH >= 10 patch and mke2fs >= 1.47 config (the scripts apply both) | `[TESTED by PB 6b]` |
| Builder | Linux with docker; on x86_64 also `qemu-user` binfmt for aarch64 (package builds run in an aarch64 container); GNU make, GNU tar, zstd, curl, rsync; 80 GB + 40 GB free; capping at 2-4 CPUs. May be the same machine as the flash host. aarch64 Linux builders `[UNTESTED]` (the kernel container is amd64) | x86_64: `[TESTED on our board by REPRO section 0]` |
| Backup target | an ssh-reachable host or large disk for the pre-migration backup of the flashed sample rootfs (about 22.7 GB when the old system was full; the sample rootfs is smaller) | `[TESTED on our board]` |
| Time zone / locale | set in the rootfs build (defaults of `build_rootfs.sh`) | `[TESTED]` for the maintainers' values only |
| Licences | NVIDIA's licences (Jetson Linux, CUDA Toolkit EULA); you accept them yourself at `xavier-os fetch`; see [LICENSES.md](LICENSES.md) | n/a |
| No assumption of | the maintainers' network, ssh keys, signing keys, serial helper, build host or TV | |

Check the workstation: `xavier-os doctor --scope workstation` (read-only) `[UNTESTED]`; the underlying `make -C xavier_os check-host` is `[TESTED on our board by REPRO step 1]`.

## 3. Placeholders and how the installer fills them

Commands below use placeholders; **never paste a value from the maintainers' docs**. `xavier-os init` writes a template config at `~/.config/xavier-os/config` (environment overrides file overrides defaults; nothing is sourced as code; `xavier_os/ship/lib/common.sh`). Everything marked "discovered" is read from your hardware by a script, never typed:

| Placeholder | Meaning | Where it comes from |
|---|---|---|
| `<WORKDIR>` | build/cache area (about 120 GB) | config `XOS_WORK` (default below `~/.local/share/xavier-os`) |
| `<USER>` | login user of the board | config `XOS_USER` (default `xavier`) |
| `<HOSTNAME>` | hostname of the board | config `XOS_HOSTNAME` (default `xavier`) |
| `<SSH_PUBKEY_FILE>` | your ssh **public** key (`ssh-ed25519`, one line) installed for `<USER>` | config `XOS_SSH_PUBKEY` |
| `<BOARD_HOST>` | how your workstation reaches the board: `user@address` or an ssh alias | config `XOS_BOARD_HOST` (you learn the address from your router/DHCP; set once the board is up) |
| `<KEY_DEV>` | the USB key as a whole disk (`/dev/sdX`) | config `XOS_USB_DEVICE`; **check with `lsblk` twice** |
| `<L4T_DIR>` | where the NVIDIA BSP is extracted | config `XOS_L4T_DIR` (default `<WORKDIR>/l4t`) |
| `<KVER>` / `<KREL>` | kernel version (`7.3.6`, or `6.18.63` per `versions.env`) and release (`7.3.6-xavier1-gpu` + `dla.dtb`; `6.18.63-xavier3-gpu` as `L4-prev`; `7.3.6-xavier4k-gpu` as `L5` GDS) | repo (`xavier_os/kernel-mainline/versions.env`, `MANIFEST.md`, ADR 0017 D2) |
| `<BOARD_MAC>` | the NIC's MAC, pinned in userspace on mainline kernels (random otherwise) | discovered from the stock system `[INFERENCE: parameterisation pending]` |
| `<ROOT_PARTUUID>` / `<KEY_PARTUUID>` | PARTUUID of the NVMe `APP` partition / the key's partition | discovered with `blkid` on the board; **the maintainers' migration scripts still hard-code theirs** (ADR 0017 D4) |
| `<SERIAL_DEV>` | your serial adapter's device on your workstation (e.g. `/dev/ttyUSB3`) | you |
| `<BACKUP_HOST>` / `<BACKUP_DIR>` | ssh target and directory for the backup | you; env `BACKUP_DEST_HOST` / `BACKUP_DEST_DIR` of `backup_ubuntu_rootfs.sh` |
| `<DEFAULT_PASSWORD>` | the sample-rootfs user's initial password (set it yourself, from the environment) | you; never stored in the config, never printed |

Run `xavier-os init` once, edit the file, then `xavier-os status` `[UNTESTED]`.

## 4. Phase A: prepare the workstation (no board needed, can run while you do something else)

A1. **Check the builder.** `xavier-os doctor --scope workstation` `[UNTESTED]` ; underlying `make -C xavier_os check-host` `[TESTED on our board by REPRO step 1]`. Fix every FAIL first.

A2. **Fetch every pinned input from its vendor.** `xavier-os fetch --group all` `[UNTESTED]` (add `--accept-nvidia-eula` only after you read the licences). Underlying `make -C xavier_os fetch` (+ `fetch-bsp`) `[TESTED on our board by REPRO step 2]`, about 5 min, 3.5 GB (+ 2.3 GB BSP). Every file is verified against `xavier_os/lock/inputs.lock`; a mismatch is deleted and refetched. NVIDIA's CDN has no retention promise: if a pinned file has vanished, **stop** (we cannot and must not mirror it; R20 gap G2).
- Gap: the GPU-session extras `nvidia-l4t-gbm` / `nvidia-l4t-wayland` 36.5.2 are pinned in the lock and fetched with the rest (`fetch`); the default (software) desktop does not need them, and installing them on the board is the GPU path (ADR 0017 Context 1).

A3. **Mirror the exact Arch Linux ARM packages while the mirror still serves them.** `make -C xavier_os alarm-snapshot` `[TESTED on our board by REPRO step 3]`, 1 min + about 6 min. ALARM keeps only its newest files: **the pinned set of the lock may already be gone**; if the snapshot step fails on a missing file, you are outside the retention window and can only build against the live mirror (`xavier-os build --no-snapshot`, unpinned, results differ from ours; R20 G1/G4). `[UNTESTED]` for that fallback.

A4. **Build the packages.** `xavier-os build --target packages` `[UNTESTED]`; underlying `make -C xavier_os packages` `[TESTED on our board by REPRO step 4; R20 section 5: 23/23 and 18/18 package files bit-identical when built twice]`. About 1.5 h under qemu on x86_64, `nice`d, capped CPUs. `omarchy-desktop` is built separately against the live mirror (it needs `imagemagick`, not in the snapshot; R20 G13, so its icons depend on the day).

A5. **Build the rootfs tarball** for *your* user, hostname and ssh key: `xavier-os build --target rootfs` (reads `XOS_USER`, `XOS_HOSTNAME`, `XOS_SSH_PUBKEY`) `[UNTESTED]`; underlying `make -C xavier_os rootfs` `[TESTED on our board by REPRO step 5]`, about 8 min. The login user gets a locked password and **NOPASSWD sudo** by default (`SUDO_NOPASSWD=1` in `build_rootfs.sh`), sshd is key-only on the key image (`prepare_usb.sh`).

A6. **Compare the lock with what you built**: `xavier-os build --target verify` `[UNTESTED]`; `make -C xavier_os verify-lock ROOTFS=<WORKDIR>/rootfs/rootfs-tree` `[TESTED on our board by REPRO step 6]`.

A7. **Build the kernel with your own module-signing key.** `xavier-os build --target kernel --kernel build --profile gpu` `[UNTESTED]`. Underlying recipe (`kernel-mainline/MANIFEST.md` §5g for `7.3.6-xavier1-gpu` DEFAULT, or §5f for `6.18.63-xavier3-gpu` `L4-prev`): in `xavier_os/kernel-mainline/`, `KVER=7.3.6 PROFILE=gpu ./build.sh keygen` (first time only), then `KVER=7.3.6 PROFILE=gpu ./build.sh all && ./build.sh dla-dtb && OOT_DISPLAY=1 KVER=7.3.6 PROFILE=gpu ./build.sh oot && ./build.sh ootpackage` `[TESTED on our board by MANIFEST §5g, on the maintainers' key]`, about 63 min + 9 min at 4 CPUs, 40 GB. The plain `make kernel-mainline` target does **not** build this kernel (ADR 0017 D2 gap). What this means for you:
- **The key is generated on your builder, never leaves it, and is not recoverable if you lose it.** Back it up now (`<WORKDIR>/mainline/keys/modsign/xavier-module-signing.pem`, mode 0600; encrypted, offline). Never share it, never commit it (SAFETY 21).
- Every kernel, module and OOT module you stage must come from the **same** build (modules of another key do not load; SAFETY 19). Your hashes will differ from the maintainers'; the staging scripts check sha256 pins that are the *maintainers'* by default: you must pass yours (`SHA_BOOT`, `SHA_MODS`, `SHA_OOT`, `SHA_IMAGE`, `SHA_DTB`, `SHA_DEP`, see `scripts/usb/stage_mainline_e4.sh` header) `[UNTESTED]`.
- A **prebuilt** kernel is not provided: `--kernel prebuilt` is intentionally blocked (ADR 0017 D2, D6).
- The boot-profile kernel (28 min) is optional (earlier ladder rungs E1/E2); skip it.

A8. **Stock module tar for the key** (no running board needed): `make -C xavier_os stock-modules BUILD_ROOT=<WORKDIR> L4T_DIR=<L4T_DIR> USB_STATE=<WORKDIR>/usb` `[TESTED on our board by REPRO step 8]`, 10 s. Needs the BSP from Phase B1 extracted first; so run A8 after B1.

## 5. Phase B: flash the bare board (physical)

Skip only if your board **already** runs JetPack 5.1.7 / L4T R35.6.5 *with* NVMe boot priority *and* a UEFI-readable ext4 `APP` (check `xavier-os doctor --scope board` and `dumpe2fs -h`): this shortcut is `[UNTESTED]`; the tested start is a stock JetPack 4.x devkit. **Flashing erases the NVMe (and replaces QSPI firmware).** Back up anything you care about. A flash that dies half-way leaves a board in recovery mode that can be flashed again (PB 6b) `[TESTED on our board by PB 6b]`.

B1. **Get the BSP and the sample rootfs from NVIDIA**: `xavier-os fetch --group bsp` `[UNTESTED]` (underlying `make fetch-bsp`, hashes in `lock/inputs.lock`, 2.29 GB, `[TESTED by REPRO section 3]`). Link into `<L4T_DIR>` and extract: `L4T_DIR=<L4T_DIR> DEFAULT_USER=<USER> DEFAULT_PASSWORD=<DEFAULT_PASSWORD> scripts/flash/extract_bsp.sh` (apply_binaries under qemu; creates `<USER>`; APP set to 64 GiB) `[TESTED on our board by PB]`. `extract_bsp.sh` seeds an ssh key only for a user literally named like the maintainers'; for any other name you log in with `<DEFAULT_PASSWORD>` or the serial console `[UNTESTED]` (known blocker 3 of `xavier-os image`).

B2. **Preflight the flash host and put the board in recovery mode.** `scripts/flash/preflight_host.sh --strict` `[TESTED]`. Physical: power off the board (hold power 5 s), hold the **RECOVERY** button, press and release **POWER**, release RECOVERY; `lsusb | grep 0955:7019` must show the board (PB section 4) `[TESTED on our board by PB 4]`. Use a data-capable USB-C cable to the flash host.

B3. **Flash.** `L4T_DIR=<L4T_DIR> BOARD=jetson-xavier scripts/flash/flash_xavier.sh --nvme --dry-run` (prints the `l4t_initrd_flash.sh` line), then without `--dry-run`, or `xavier-os flash-plan --yes` `[UNTESTED]`; 20-60 min. **NVMe: no `--external-only`** (it would omit the BootOrderNvme overlay and the R35.6.5 UEFI), and the script sets `MKE2FS_CONFIG` so the new ext4 has no `metadata_csum_seed` (ADR 0007) `[TESTED on our board by PB 6b, ADR 0007]`. When it ends the board reboots into Ubuntu 20.04 (the BSP's sample rootfs) on the NVMe. Check: `dumpe2fs -h /dev/nvme0n1p1 | grep -i features` on the board must **not** list `metadata_csum_seed` `[TESTED on our board by ADR 0007]`. Failure notes: [TROUBLESHOOTING.md](TROUBLESHOOTING.md) 1.1, 1.2, 2.1-2.5.

After it boots: find the board's address, `ssh-copy-id`, set `XOS_BOARD_HOST`, run `xavier-os doctor --scope board` (read-only ssh probe) `[UNTESTED]`. If instead of Ubuntu you see the NVIDIA logo and a black screen: lock-out, SAFETY section 4 item 6.

## 6. Phase C: bootstrap USB key and the first boot of Arch

C1. **Write the Arch USB key.** `xavier-os image --yes` (part A only) `[UNTESTED]`; underlying: `scripts/usb/prepare_usb.sh --device <KEY_DEV> --rootfs <WORKDIR>/rootfs/rootfs-tree --modules-tar <WORKDIR>/usb/modules-5.10.216-tegra.tar --pubkey <SSH_PUBKEY_FILE> --hostname <HOSTNAME> --user <USER>` (prints the plan), then with `--yes` `[TESTED on our board by REPRO step 10; 33 min first write at 3-9 MB/s]`. **Destroys `<KEY_DEV>`**: confirm with `lsblk`. Today the script refuses any disk that is not a 55-60 GiB "DataTraveler" (known blocker 1); another key needs the guard changed first `[UNTESTED]`. Note the key's PARTUUID it prints (`<KEY_PARTUUID>`). A random serial-console password for `<USER>` is generated and kept in `<WORKDIR>/usb/serial-password` (mode 0600); never share it.

C2. **Add the key's label on the board**, on the flashed Ubuntu, as root, with the key plugged into a USB-A port **before the board booted** (hot-plug on the stock 5.10 kernel is flaky, TROUBLESHOOTING 3.2): `scripts/usb/apply_extlinux_label.sh add --partuuid <KEY_PARTUUID>` `[TESTED on our board by REPRO step 11, ADR 0006]`. Then `apply_extlinux_label.sh status` prints every label's menu digit; write down the digit of `arch-usb`.

C3. **Boot the key.** **Serial console attached and logging.** Cold power cycle (barrel plug out, wait 10 s, in; POWER if it stays off). When the menu prints `Press 0-N within 3.0 s`, type the digit of `arch-usb`. Expect ssh as `<USER>` in about a minute. `[TESTED on our board by ADR 0006 / REPRO step 11, with the maintainers' automated key-press helper]`; a human typing the digit in a terminal program is the same byte path `[INFERENCE]`. If it does not come: **no RESET**, cold power cycle, again (SAFETY 1-2, 4).
- `xavier-os image` instead prints `set_default_label.sh set arch-usb` so that the key boots without a serial digit: that route was **not run from the flashed Ubuntu** and has no hang recovery without serial `[UNTESTED]`. This document does not recommend it.
- The tested rescue mapping is `0` = `primary`, `1` = `arch-usb` (`set_default_label.sh status`).

## 7. Phase D: replace the NVMe root (verified backup first)

All steps as root on the board booted from the key (`/proc/cmdline` carries `root=PARTUUID=<KEY_PARTUUID>`; the migration scripts refuse otherwise). Details and guards: ADR 0011, `docs/research/omarchy-port/17-ubuntu-exit-runbook.md`. Underlying scripts carry the maintainers' NVMe PARTUUID guard (known blocker 2): **they refuse any other board until parameterised** `[UNTESTED]`.

D1. **Verified backup** of the flashed sample rootfs to your backup target: `BACKUP_DEST_HOST=<BACKUP_HOST> BACKUP_DEST_DIR=<BACKUP_DIR> scripts/migrate/backup_ubuntu_rootfs.sh backup` `[TESTED on our board by R17 section 11: 22.7 GB, 495 s + 436 s compare]`. A restore from the backup has **never** been performed (FEAT S07). The migration refuses without the record.

D2. **Plan, preflight, stage the boot entry**: `migrate_nvme_to_arch.sh plan`, `preflight`, `stage-boot --yes` `[TESTED on our board by R17]`.

D3. **Replace the contents of the NVMe root**, never recreate the filesystem: `migrate_nvme_to_arch.sh wipe-and-extract --yes --confirm <filesystem UUID printed by plan>`, then `fixup --yes`, `verify --deep` `[TESTED on our board by R17 section 11; 2.5 min clone]`. **Destructive to the NVMe root.** Never run `mkfs`/`tune2fs` on it (SAFETY 12).

D4. **Cold power cycle** and boot the NVMe by serial digit (`primary` = `0` on the maintainers' board; read `set_default_label.sh status`). Check `/proc/cmdline` has `root=PARTUUID=<ROOT_PARTUUID>` and `dumpe2fs -h` still has no `metadata_csum_seed`.

D5. **Prove it:** `scripts/migrate/verify_nvme_arch.sh --cuda`, then **ten cycles** with `scripts/migrate/reboot_loop.sh` (serial/menu digit per cycle; needs your serial reader: the maintainers' helper is theirs) `[TESTED on our board by R17: 10/10]`. Between failures: cold power cycle only. Then DEFAULT decisions: see section 10 and ADR 0017 D5 (the recommended newcomer order keeps `primary` as DEFAULT until Phase E is verified).

## 8. Phase E: the GPU kernel and the R36.5.2 userland (the `arch-mainline-L4` entry)

Runs **on the NVMe system booted as `primary`** (stock kernel), as root. Scripts: `scripts/usb/stage_mainline_e4.sh`, `apply_extlinux_label.sh`. The artifacts are *your* build from A7 (copy them to the board with `scp`; never `dd` an image over ssh, SAFETY 11). Marker for the whole phase: `[TESTED on our board by R24 / R30 section 8-10 / MANIFEST 5f, with the maintainers' key, hashes and PARTUUID]`; with your key and hashes `[UNTESTED]`.

E1. **Stage the kernel + modules + OOT set** (verifies three tarballs, then extracts; touches no extlinux): `E4_BUILD=xavier73 SHA_BOOT=<yours> SHA_MODS=<yours> SHA_OOT=<yours> ... scripts/usb/stage_mainline_e4.sh stage --dir <dir with your three tarballs>` (or `E4_BUILD=xavier3` for `6.18.63-xavier3-gpu`). Read the header of the script for the full variable list; `status` is read-only.
E2. **Install the R36.5.2 userland** from your own package build: `stage_mainline_e4.sh pkgs --pkgdir <dir with l4t-r36-*, xavier-userland-select>` (sha256 pins in the script; override with `E4_PKG_PINS` for a rebuild with different hashes) `[UNTESTED]`.
E3. **Install the loader overlay**: `stage_mainline_e4.sh config` (`xavier-gpu-load.service`, `/etc/xavier/gpu.conf`, backend files). It does not touch extlinux. The overlay's default is `GPU_AUTOLOAD=no` (the first boot loads the GPU modules by hand); `stage_mainline_e4.sh autoload on` after the first successful manual load, `status` shows the current value (script header).
E4. **Add the menu entry** (does not change DEFAULT): `apply_extlinux_label.sh add --target mainline-l4 --partuuid <ROOT_PARTUUID> --kdir /boot/omarchy/mainline-7.3.6-gpu --krel 7.3.6-xavier1-gpu --extra-args 'video=HDMI-A-1:e'` (plus `tegra194-p2972-0000-dla.dtb` for NVDLA; preview with `render` first; `status` lists the label and its digit), then **cold power cycle and boot it by serial digit**. Expect: `uname -r` is your release, `systemctl status xavier-gpu-load` active, the pure CUDA 12.6.85 check passes (`make -C xavier_os validate-cuda`). Only when this works three times in a row through the menu with the retry counter back at 3 (`scripts/usb/retry_counter_read.sh`, read-only) may you consider `set_default_label.sh set <label> --i-understand-recovery-needs-serial` (SAFETY section 1, ADR 0013). **DEFAULT stays `primary` until then.**

## 9. Phase F: desktop, firewall, Docker

On the GPU kernel (SDDM and the Omarchy session are enabled only on `xavier` kernels; the stock `primary` entry never starts them, `install_omarchy_desktop.sh` header):

F1. **Install the Omarchy desktop** (Hyprland on CPU rendering; 1080p60 TV mode by default) with the declarative layer: `cd xavier_os/ansible && ansible-playbook site.yml -e @local.yml --check --diff`, then without `--check` `[TESTED in a container only (REPRO section 4) and on our board by R18 with the maintainers' values]`. **Replace the maintainers' inventory and variables first**: `inventory/hosts.yml` (host, user, key), `xavier_hostname`, `xavier_user`, `xavier_eth_mac`, `xavier_root_partuuid`, `xavier_authorized_keys` (`local.yml`, not committed) `[UNTESTED]`. Or `xavier-os install-onboard` `[UNTESTED]`. The underlying `scripts/omarchy/install_omarchy_desktop.sh --user <USER> --autostart l2 --dry-run` first (read-only, resolves against a copy of the pacman DB), then `sudo bash ...` without `--dry-run`: `[TESTED on our board by R18]`, 10-25 min `[estimate]`. **Its default user is the maintainers'**, so always pass `--user <USER>`. It writes the repository order (`[omarchy]` last), our two packages (`omarchy-desktop`, `omarchy-jetson-platform`) via `/var/lib/xavier-repo`, SDDM autologin only with `--autostart l2`, and records everything it changed in `/var/lib/xavier-omarchy/`. Reverse: `remove_omarchy_desktop.sh`.
- Do not `pacman -Syu` afterwards (SAFETY 22); deploy only changed `[xavier-os]` packages with `pacman -U` from `/var/lib/xavier-repo` (REPRO section 5).
- The opt-in GPU-composited session (ADR 0016) is **experimental, off by default and not part of this procedure**.
- `xavier-os install-onboard` (uploads the repo's own scripts and your packages over ssh, needs key login and passwordless sudo on the board) maps onto this document: `--step desktop` = F1, `--step firewall` = F2 (runs `enable_ufw.sh plan`, then apply with an ssh lock-out guard timer and fresh-connection verification), `--step gpu` = E2 + E3 (`stage_mainline_e4.sh pkgs` and `config`). It does **not** stage the kernel or add the menu label (E1, E4); those stay manual. Prints a plan unless `--yes`. `[UNTESTED]`. Run the firewall step only while booted on a `-xavier*-gpu` kernel: the stock kernel cannot load ufw's rules and has no firewall (FEAT X08; `install_omarchy_desktop.sh --firewall auto` skips it there with a warning).

F2. **Firewall.** The install script's `--firewall auto` writes the ufw configuration with `22/tcp` first and starts nothing; it comes up at the next boot, only on a kernel that loads ufw's rules. The live, guarded way is `scripts/omarchy/enable_ufw.sh` (plan first). **Reboot persistence of ufw was not yet exercised** on the maintainers' board (FEAT C06) `[UNTESTED]`. Published container ports stay LAN-reachable (SAFETY 26).

F3. **Containers, NVML, Vulkan, and security hygiene:** Docker 29.10.1 (iptables backend + `--gpus all`) and Podman 6.2.1 (rootless `pasta` + rootful bridge NAT + `/run/cdi/xavier.json`) share full GPU/NVML/`nvidia-smi`/`1331 MHz` EMC CDI parity via `xavier_os/nvml/` (`make -C xavier_os/nvml install`) and `92-xavier-docker-cdi-nvml.conf` `[TESTED on our board by R51-R53]`. Optional isolated R36 Vulkan 1.3.251 compute (`scripts/gpu/install_r36_vulkan_icd.sh`), `xavier-cve-watch.timer` (`scripts/security/install_cve_watch.sh`), and the `200M` journald cap (`20-xavier-journald.conf`) are verified in R53.
F4. **Native CUDA 12.6.85 & hobbyist ports:** L4 runs pure CUDA 12.6.85 natively on Tegra R36.5.2 UMD (`driver 12060`, `sm_72`; legacy 12.2.2 removed). For future CUDA 13 workloads (10 forwarded libraries, `bf16tc` Volta HMMA Tensor Core cuBLAS variants, PTX lowering, `sm_75` cubin translation, `LD_AUDIT` spoofing, plus opt-in `FETCH-ONLY` CUDA `13.0.2` via `xavier-nvcc-13 -cudart shared` — within GV11B ISA bounds: no native FP8, TMAs, Ampere/Hopper+ instructions, or static `libcudart_static.a`), see `xavier_os/ports/volta-forever/`; for the ARM64 dual-bus Rust/C driver port (discrete PCIe eGPU `0001` + internal `GV11B` platform HAL `0002`, verified `7.3.6` `nvidia_rs.ko` Kbuild, and live 7-gate `gv11b_bridge/` with zero `libcuda.so.1`), see `xavier_os/ports/nvdriver/`. Both hobbyist ports are `[UNTESTED]` beyond their port-level suites (and `insmod` into `sig_enforce=Y` / discrete PCIe cards remain untested).

## 10. Phase G: accept, then decide on DEFAULT

G1. Run [FIRST-HOUR.md](FIRST-HOUR.md) (`xavier-os validate` tier 1, then tier 2/3). Site-dependent rows (identity, MAC, PARTUUID, NVMe model, benchmarks) will not match the maintainers' baselines; the document lists which rows must be green regardless `[UNTESTED on a second board]`.

G2. Flip `DEFAULT` to the GPU label **only** after the first-hour checklist and three verified menu boots, with `scripts/usb/set_default_label.sh set <label> --i-understand-recovery-needs-serial` (ADR 0013; guarded, byte-identical restore) `[TESTED on our board by R26 section 10]`. Optional: without it the desktop and CUDA need the serial digit on every boot.

## 11. Upgrade and rollback

- **No update procedure was ever run** (FEAT O13, M02, M03 NOT-TESTED). Do not `pacman -Syu`.
- **New kernel:** rebuild (A7), stage it as a **new** label next to the old one (`stage_mainline_e4.sh stage --build ...`, `apply_extlinux_label.sh add --target mainline-l5 ...`), boot it by serial digit, promote only after the same three-boot check; keep the previous label as `-prev` `[TESTED on our board by R30 section 8-10, MANIFEST 5f: xavier2 -> xavier3 promotion]`.
- **Rollback of a kernel:** menu digit of the previous label, or `primary` (stock 5.10.216 + the same NVMe root) `[TESTED on our board by FEAT B02, M01]`; `set_default_label.sh restore` puts DEFAULT back `[TESTED by R26 section 10]`.
- **Rollback of the desktop:** `remove_omarchy_desktop.sh` (the firewall stays on purpose) `[TESTED on our board by R18]`.
- **Rollback of the NVMe migration:** `migrate_nvme_to_arch.sh rollback --boot-only | --full` from the key; `--full` restores Ubuntu from your backup, which was **never restored** in a real test (FEAT S07) `[UNTESTED]`.
- **Back to stock:** a fresh flash (PB "Reverting") `[TESTED on our board: JP4.3 to JP5.1.7]`.

## 12. What can still go wrong

See [SAFETY.md](SAFETY.md) section 4 (hang) and [TROUBLESHOOTING.md](TROUBLESHOOTING.md). If you get stuck, keep the serial log; there is no public place to send it yet (`<REPORT-DESTINATION: not decided>`).
