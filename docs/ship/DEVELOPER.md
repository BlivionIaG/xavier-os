# Developer guide: the `xavier-os` tool, the gap analysis, export and tests

Audience: the person who maintains this tree (or a second person who wants to understand what the installer does before running it).
Users read `README.md` and `INSTALL.md` in this directory first; this file is the engineering side.

Status words used below: **exercised** = run by the authors in a way that is described; **[UNTESTED]** = never run on real hardware or on a second
machine. Everything that touches a board, a flash tool, docker builds or NVIDIA downloads is [UNTESTED] on any machine except the authors' own,
because the tool was written and its tests were run without access to a board. See section 6 for the exact list.

---------------------------------------------------------------------------------------------------------------------------------------------

## 1. Gap analysis: what the pipeline assumes about the authors' environment

The pipeline under `xavier_os/` (Makefile, `scripts/`, `lock/`, `kernel-mainline/`, `validate/`, `ansible/`, `packages/`) and `scripts/flash/` grew on one
build host and one board. This section lists every place where that shows, what a stranger needs instead, and how each item is handled.

Classes: **P** parameterise (a value the user states; comes from the config, section 2), **G** generate per user (a value or secret that must be
created on the user's side, never inherited), **D** drop (not part of what is shipped or not needed by a stranger).
"State" says what the tree does today: *handled* (the value comes from the user's config or is generated for the user; no value of the authors is in a committed file or a script
default, and a script that needs it and finds none stops naming the key), *partly* (some part is still the authors' route), *excluded* (kept out of the export), *open*.
Names of the authors' hosts, accounts and keys are deliberately not written here (this file is exported and scrubbed); they are found by the script
names and variable names below, and `docs/ship/SCRUB.md` lists the exact findings.

| # | What is assumed | Where it shows (path, variable) | What a stranger needs | Class | State |
|---|---|---|---|---|---|
| 1 | **A second LAN machine as builder** (a login with a dedicated key at a private address) on which heavy builds, the serial reader and some reachability probes ran | `xavier_os/Makefile` (`remote`), `scripts/push_rootfs.sh`, `scripts/usb/pull_board_inputs.sh`, `scripts/usb/l4_cycle.sh`, `scripts/migrate/reboot_loop.sh`, `scripts/omarchy/test_remove_container.sh`, `packages/*/test/run-validation.sh`, `scripts/omarchy/enable_ufw.sh`, `validate/run_on_board.sh` | Build on the workstation itself (docker + `make`), no second host | D for the builder workflows; P for the probes | *handled*: the builder is `XOS_BUILDER_HOST`/`_KEY`/`_DIR`, the serial reader `XOS_SERIAL_SSH`/`_DEVICE`, the reachability peer `XOS_PEER_SSH` (section 2.2); none has a default and the workflows that need one stop naming it. The CLI builds locally and passes `false` for the two probes |
| 2 | **Build root below the authors' home** (a fixed directory name below `$HOME`) | `xavier_os/Makefile` (`BUILD_ROOT`), `lock/fetch.sh` (`XB`), `kernel-mainline/build.sh` (`WORK`), `scripts/build_packages.sh`, `REPRODUCE.md` | One work area of the user's choosing | P | *handled*: `XOS_WORK` (Makefile: `BUILD_ROOT`, default `~/xavier-build` when run by hand); the CLI exports `BUILD_ROOT`, `XB`, `WORK` and the cache layout (`<work>/rootfs/dl`, `repo`, `<work>/mainline`) consistently, so `make` finds what `fetch` stored |
| 3 | **Identity of the installed system**: default hostname and login name | `xavier_os/Makefile` (`HOSTNAME_`), `scripts/build_rootfs.sh`, `scripts/omarchy/{install,remove}_omarchy_desktop.sh`, `lock/gen-artifacts.sh` (a rootfs file name) | The user's hostname and user name | P | *handled*: `XOS_HOSTNAME`, `XOS_USER` (neutral default `xavier` in the CLI and the Makefile; the scripts that act on a board stop when `XOS_USER` is unset). The rootfs hash depends on hostname, user and public key, so a user's rootfs hash differs from the reference row `rootfs-<hostname>` of `lock/artifacts.lock`; `make verify-lock` checks the package set, not that hash |
| 4 | **The default flashing user was the authors' account**, and only that account got the ssh key seeded | `scripts/flash/extract_bsp.sh` | Any user name, with the user's own public key seeded | P | *handled*: the account is `--user`, `DEFAULT_USER` or `XOS_USER`; `XOS_SSH_PUBKEY` is seeded for any name (no key: a note, log in with `DEFAULT_PASSWORD` or the serial console) |
| 5 | **ssh login to the board**: an alias or `user@address` default in many scripts | `XAVIER_HOST` defaults in `scripts/omarchy/enable_ufw.sh`, `scripts/push_rootfs.sh`, `validate/run_on_board.sh`, `scripts/usb/*`, `scripts/migrate/*`, `scripts/{llm,hacks,post-install,probe}` | The user's own alias/address and key | P | *handled*: `XOS_BOARD_HOST` (env alias `XAVIER_HOST`), `XOS_SSH_KEY`, `XOS_SSH_OPTS`; no script has a default board |
| 6 | **The user's public key** for the installed system | `scripts/build_rootfs.sh` (`SSH_PUBKEY_FILE`; a placeholder file when absent), `scripts/usb/prepare_usb.sh` (`--pubkey`) | A `.pub` file of the user's own | G | *handled*: `XOS_SSH_PUBKEY`; `doctor` warns when unset ("you could not log in over ssh"); `build` warns |
| 7 | **A serial-console password and the key plugged into the board** | `scripts/usb/prepare_usb.sh` generates a password once into its state directory (mode 600) and stores only a hash on the key | The user's own, generated on the user's machine | G | already per-user (`prepare_usb.sh` generates it); never printed by this tool. The operator handbook that holds the authors' console credential in clear text is **excluded** from every export (`AGENTS.md`, replaced by `xavier_os/ship/export/AGENTS-public.md`) |
| 8 | **Module-signing key and kernel artifact hashes**: the authors' kernel was signed with their key and its hashes were constants in the staging scripts | `kernel-mainline/build.sh keygen`, `kernel-mainline/MANIFEST.md`, `scripts/usb/stage_mainline_e*.sh` | A key generated by the user, a kernel built with it, and the user's hashes | G | *handled*: `build --target kernel --kernel build` / `make kernel-mainline-gpu` create the key below `<work>/mainline/keys` (mode 600, never printed, never exported; the release suffix is `XOS_LOCALVERSION`) and the build leaves `SHA256SUMS.kernel` / `SHA256SUMS.oot` next to the artifacts; the stage scripts verify against them (or `--sums FILE`). Staging a kernel on the board is not part of `install-onboard` (blocked on ADR 0017 D2/D6) |
| 9 | **Board-specific guard values in the migration scripts**: partition UUID of the NVMe root and of the rescue key, sha256 of the stock kernel image and initrd, host-key fingerprint, minimum disk size | `scripts/migrate/common.sh` and the scripts that source it | The values of the user's board, detected at run time; a size guard that fits | G / P | *handled*: key PARTUUID = the running USB root, target PARTUUID detected, optional pins `XOS_KEY_PARTUUID`, `XOS_TARGET_PARTUUID`, `XOS_STOCK_IMAGE_SHA`, `XOS_STOCK_INITRD_SHA`, `XOS_HOSTKEY_FP`, minimum size `XOS_MIN_TARGET_GIB` (default 64). They run on the board and read their environment. Exercised only against fixtures [UNTESTED on a second board] |
| 10 | **A specific USB stick**: vendor/model and size window as a hard guard | `scripts/usb/prepare_usb.sh` | Any whole USB disk of sufficient size, chosen by the user; guards: whole disk, USB transport, not mounted, not the system disk | P | *handled*: `--device` / `XOS_USB_DEVICE`, or a by-id glob `XOS_USB_BYID`; size window `XOS_USB_MIN_GIB`..`XOS_USB_MAX_GIB` (default 14..2048); no vendor or model is built in |
| 11 | **Serial capture on the builder** with a fixed device node and a reader that must be the only one | `scripts/usb/e1_serial.sh`, reboot replays in `validate` | A USB serial adapter and any terminal program on the user's machine | P | *handled*: `XOS_SERIAL_SSH`, `XOS_SERIAL_DEVICE`; `doctor` reports adapters it sees and says a serial console is the only recovery for a boot hang. Reboot replays are not exposed by `validate`; the serial-reader helper is still the authors' script, run on a machine of the user's |
| 12 | **Display of the authors' TV**: forced HDMI mode on the kernel command line, a captured EDID of that TV, a default 1080p mode | `scripts/usb/apply_extlinux_label.sh`, `stage_mainline_e4.sh`, `validate`, `install_omarchy_desktop.sh` (`--monitor-mode`) | The user's monitor mode, or none | P | *handled*: scripts add no `video=` argument of their own (`XAVIER_VIDEO_ARGS`, `--extra-args`); `install-onboard --monitor-mode MODE`. The captured EDID file lives only under `docs/research/`, **excluded** |
| 13 | **Static network configuration and the ansible inventory**: fixed addresses and a network role | `xavier_os/ansible/inventory/hosts.yml`, `group_vars`, `roles/xavier_network` | The user's network (DHCP is the default of the base image; static settings are the user's) | P | *handled*: the inventory and group variables read `XOS_BOARD_IP`, `XOS_USER`, `XOS_SSH_KEY`, `XOS_BOARD_MAC`, `XOS_TARGET_PARTUUID` from the environment and a playbook stops naming a missing variable; the ansible tree is a developer path the CLI does not use |
| 14 | **Validation baselines held the authors' board identity**: hostname, MAC, partition UUIDs, storage model, UEFI details, benchmark numbers | `validate/baselines/*.json`, `validate/catalogue.tsv`, `validate/tests/fixtures*.sh` | A baseline generated from the user's own first good boot | G | *handled*: `xavier-os validate --capture-baseline` writes the per-board files outside the tree (section 2.2); the tracked baselines carry the structure only and the identity checks SKIP without a captured file. [UNTESTED on a second board] |
| 15 | **NVIDIA bytes**: L4T userland, BSP, CUDA, firmware, the dsp-egl tree | `lock/inputs.lock` (56 hashed rows from NVIDIA hosts, all `redistributable=no`; 14 other hashed rows from kernel.org, Ubuntu ports, Arch Linux ARM, GitHub, GNU, bootlin, counted on the lock at the time of writing) | The files, from NVIDIA's own servers, under the user's own licence acceptance, verified against our sha256 | G (acceptance) / D (bytes never shipped) | *handled*: `fetch` refuses NVIDIA rows without an acknowledgement (interactive `I ACCEPT` or `--accept-nvidia-eula`), writes the record into the cache, and verifies every file. The test suite asserts that every `redistributable=no` row of the real lock is served from `nvidia.com`, and that `fetch` flags exactly the `nvidia.com` rows, so the gate covers all of them. The BSP and the sample rootfs come from the same lock |
| 16 | **Package recipe that needs a live mirror**: `omarchy-desktop` depends on `imagemagick`, which is not in the pinned date snapshot | `Makefile` default `PKGS`, report 20 G13 (in the research log, excluded) | Build it against the live mirror, accept that it is same-day reproducible only | P | *handled*: `build` builds the other packages from the snapshot and `omarchy-desktop` separately with `LIVE_UPGRADE=1`, and says so |
| 17 | **Host requirements nobody wrote down**: GNU tar, passwordless `sudo -n` for `make rootfs`, docker with an amd64/aarch64 qemu path, 80 GB free (120 GB with kernels), an x86_64 Linux host for NVIDIA's flash tools | `Makefile` (`rootfs` uses `sudo -n tar`), `scripts/flash/preflight_host.sh` | A checker | P | *handled*: `doctor` (workstation and flash sections). macOS is reported as not a supported build or flash host |
| 18 | **Maintainer notes inside the tree**: operator handbook, research log with board dumps and screenshots, status snapshots, upstream-contact drafts, per-run evidence directories | `AGENTS.md`, `docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `*/evidence/`, `*/results/` | None of it | D | *excluded* by `xavier_os/ship/manifest/export-exclude.txt` (ShipLicense) plus a built-in safety net in `lib/export.sh` |
| 19 | **Hostnames, accounts, addresses, MACs, UUIDs inside shipped files** (defaults, comments, fixtures, decision records) | about 180 files at the first audit (`docs/ship/SCRUB.md`) | Placeholders | P / G | *handled*: rewritten by the owners of those files; `export` runs the scrub tool on the staged tree and **refuses** while any finding remains (section 4); the allowlist holds only placeholders and public constants |
| 20 | **References from shipped scripts to documents that are not shipped** (decision records, research reports, the old flash playbook) | comments and messages in scripts and documents | Pointers to `docs/ship/*` | P | *partly*: the tool's own messages point at `docs/ship/*` only; shipped documents that cite an excluded one say so ("not part of an export"); some comments in pipeline scripts still cite reports by number: harmless, but a reader of an export cannot open them |
| 21 | **Hardware**: AGX Xavier 32 GB devkit (module p2972), L4T R35.6.5 bootloader generation, NVMe in the M.2 Key M slot, console on the board's micro-USB (ttyTCU0), the board configuration `jetson-xavier` | whole pipeline | The same hardware; other SKUs are untested | P (`XOS_BOARD_CONF`) | *handled*: `doctor` checks model, memory (other sizes: WARN, "untested"), L4T release, root device, serial console, UEFI boot status |

What this means for the flow, in one place: no committed file or script default carries the authors' environment (the scrub gate, section 4, enforces it on every export). The values
come from the user's config file, per-board baselines are captured from the user's own board, the kernel and its signing key are the user's own. What is **not** proven is any of this on a
second board: the USB key, the on-board migration and the flash of a bare board were run by the authors on one board and by fixtures; `flash-plan` and `image` print their CAVEATS and
run only the host-side steps.

---------------------------------------------------------------------------------------------------------------------------------------------

## 2. The tool

`xavier_os/ship/xavier-os` is one bash (>= 4) script plus libraries in `xavier_os/ship/lib/`. It wraps the existing pipeline; it does not replace it, and it
contains no value of the authors. macOS ships bash 3.2: use `brew install bash` (the script says so and exits 2).

```
xavier_os/ship/
  xavier-os              dispatcher: global flags, config load, command routing
  VERSION                the version (also the default export name)
  lib/common.sh          layout, output helpers, config parser, dry-run runner, ssh helpers, lock reader
  lib/xos-env.sh         the same config keys for scripts run by hand (xos_cfg, xos_cfg_any, xos_need_cfg; sourced by validate/, scripts/, the Makefile)
  lib/doctor.sh          workstation, flash host, board checks (read-only)
  lib/board-probe.sh     the ONE script piped to the board over ssh (POSIX sh, read-only)
  lib/fetch.sh           pinned downloads with the NVIDIA acknowledgement gate
  lib/build.sh           packages, rootfs, kernel: wraps make and the kernel recipe
  lib/image.sh           flash-plan and image: plans, host-side steps, BLOCKERS
  lib/onboard.sh         install-onboard: desktop, firewall, GPU units over ssh
  lib/validate.sh        validate: wraps validate/run_on_board.sh
  lib/export.sh          export: deterministic scrubbed export of committed content
  lib/init.sh, status.sh config template, state summary
  export/AGENTS-public.md   the sanitised AGENTS.md that replaces the maintainers' one in an export
  manifest/, scrub/      owned by ShipLicense (exclusion list, scrub tool and allowlist, licence manifest)
  tests/                 run_tests.sh, fixtures/ (stub ssh, stub curl, probe fixture)
```

### 2.1 Conventions every subcommand follows

* `--help` and `--dry-run` everywhere. `--dry-run` prints what would run and writes, downloads and contacts nothing.
* Mutating commands (`flash-plan`, `image`, `install-onboard`, `validate` tiers other than 1) **print their plan and run nothing unless `--yes`**.
* Exit codes: `0` ok, `1` a check or step failed, `2` usage error, `3` refused (missing consent, unsupported host, missing precondition), `4` blocked on a pending decision
  (an explicit stub, never a silent no-op: `build --kernel prebuilt` is the only one today).
* Idempotent: `init` never overwrites without `--force`; `fetch` skips verified files; `export` refuses an existing target without `--force`; the on-board scripts it calls
  are idempotent by their own design (that is theirs, and [UNTESTED] on a second board).
* Everything it runs is printed first (`+ command` or `[dry-run] command`), quoted so it can be pasted.
* ssh to the board is always `BatchMode`, with a connect timeout; the only thing piped to the board by `doctor`/`status` is `lib/board-probe.sh`.

### 2.2 Config keys

`~/.config/xavier-os/config` (path override: `--config FILE` or `XOS_CONFIG`). Format `KEY=VALUE`, `#` comments, optional quotes; a leading `~/` or `$HOME/` is expanded and
**nothing else**: the file is data, never sourced (a test proves a command substitution in a value is not executed). Precedence: environment > file > default. Unknown keys warn.
`xavier-os init` writes a template in which every key is commented out; it never contains a secret. Create it with mode 600.

**One rule for the whole tree**: a value that belongs to one person, host, disk or account is a key below (or lives in a per-board baseline file, next section) and is **never**
written in a committed file. A script that needs such a value and finds none stops with `set KEY in ~/.config/xavier-os/config or the environment (what it is)`; no script
falls back to anybody's identity, and no built-in default is an address, a login, a key file, a UUID or a hash. Three readers share the file:

* the CLI (`lib/common.sh`, list `XOS_KEYS`; an unknown key warns);
* the Makefile (`xos_cfg` at the top; each key becomes a variable that a command-line `VAR=...` overrides), which reads the file through `lib/xos-env.sh`;
* scripts run by hand (`validate/`, `scripts/`, `xavier_os/scripts/`, `ansible` inventory): `. xavier_os/ship/lib/xos-env.sh`, then `xos_cfg KEY` (prints the value, rc 1 when unset),
  `xos_cfg_any ALIAS KEY` or `xos_need_cfg "what it is" ALIAS KEY` (stops with the message above, rc 2). The environment wins, even when empty; bash 3.2 compatible (macOS).
  Scripts that run **on the board** do not read the file (the board has none): the host-side caller passes values as arguments or environment.

To add a key: name it `XOS_<NOUN>`, add it to `XOS_KEYS` in `lib/common.sh`, to the template in `lib/init.sh` and to this table, and read it with `xos_need_cfg`.

| Key | Meaning | Unset means | Read by | Env alias read first |
|---|---|---|---|---|
| `XOS_WORK` | work area: downloads (`rootfs/dl`), package repo (`rootfs/repo`), rootfs, kernel build (`mainline`), validation results | `~/.local/share/xavier-os` (CLI); `~/xavier-build` when `make` is run by hand | CLI, Makefile | `BUILD_ROOT` (make) |
| `XOS_HOSTNAME` | hostname of the installed system | `xavier` | CLI, Makefile, `build_rootfs.sh`, `prepare_usb.sh`, `verify_nvme_arch.sh`, ansible | `HOSTNAME_` |
| `XOS_USER` | login name of the installed system (also the user of the on-board scripts) | `xavier` (CLI); stop (scripts that act on a board) | CLI, `build_rootfs.sh`, `scripts/omarchy/*`, `scripts/migrate/*`, `scripts/flash/extract_bsp.sh`, ansible | `TARGET_USER`, `DEFAULT_USER` |
| `XOS_SSH_PUBKEY` | public key file installed for that user (without it you cannot log in) | empty; the CLI warns | CLI, `build_rootfs.sh`, `prepare_usb.sh`, `pull_board_inputs.sh`, `extract_bsp.sh` | `SSH_PUBKEY_FILE`, `PUBKEY` |
| `XOS_BOARD_HOST` | ssh alias or `user@host` of the board | stop (every board command) | CLI, Makefile (`BOARD`), `validate/`, `scripts/omarchy`, `scripts/migrate`, `scripts/usb`, `scripts/flash`, `scripts/probe`, `scripts/llm` | `XAVIER_HOST` |
| `XOS_BOARD_IP` | IPv4 address of the board (firewall and reachability checks, ansible inventory) | stop where it is compared; otherwise not needed | `enable_ufw.sh`, `push_rootfs.sh`, `e2_collect.sh`, ansible | `EXPECT_IP` |
| `XOS_BOARD_MAC` | MAC of the board's Ethernet (written into the device tree by the staging scripts) | stop where it is staged | `stage_mainline_e1.sh`, `verify_nvme_arch.sh`, ansible | `ETH_MAC`, `EXPECT_MAC` |
| `XOS_SSH_KEY`, `XOS_SSH_OPTS` | private key path and extra ssh options for the board | empty (ssh default) | CLI | |
| `XOS_BUILDER_HOST` | ssh login of an optional second machine on your LAN that builds (`make remote`, backups, the omarchy container tests) | stop in the workflows that need it; not needed to build on your own machine | Makefile (`remote`), `push_rootfs.sh`, `pull_board_inputs.sh`, `backup_ubuntu_rootfs.sh`, `packages/*/test/run-validation.sh` | `BUILD_HOST` |
| `XOS_BUILDER_KEY` | private key file for that machine | empty (ssh default) | the same | `BUILD_KEY` |
| `XOS_BUILDER_DIR` | directory below the builder's home that holds the work area | `xavier-build` | Makefile (`remote`), `scripts/migrate`, `scripts/usb`, `validate/run_on_board.sh` | |
| `XOS_SERIAL_SSH` | ssh command prefix of the machine that reads the board's serial console | empty: the serial reader is reported "not exercised" (the CLI passes `false`) | `validate/run_on_board.sh`, `l4_cycle.sh`, `reboot_loop.sh` | |
| `XOS_SERIAL_DEVICE` | the serial adapter's device node on that machine | stop where the reader runs | `e1_serial.sh`, `run_on_board.sh` | |
| `XOS_PEER_SSH` | ssh command prefix of a second LAN machine used to probe the firewall result from outside | empty: probe reported "not exercised" (the CLI passes `false`) | `scripts/omarchy/enable_ufw.sh` | |
| `XOS_USB_DEVICE` | whole USB disk for the bootstrap key; **destroyed** by `image --yes` | empty; `image --yes` refuses | CLI | |
| `XOS_USB_BYID`, `XOS_USB_MIN_GIB`, `XOS_USB_MAX_GIB` | guard for `prepare_usb.sh`: `/dev/disk/by-id` glob of your stick, size window in GiB | window 14 to 2048 GiB, no model match | `prepare_usb.sh` | |
| `XOS_TARGET_PARTUUID`, `XOS_KEY_PARTUUID` | optional pins: PARTUUID of the NVMe root (target) and of the rescue key (the running root of the on-board migration, label staging) | unpinned: the target is detected, the key must be a USB disk | `scripts/migrate/*`, `stage_mainline_e1.sh`, `scripts/omarchy/*`, ansible | |
| `XOS_STOCK_IMAGE_SHA`, `XOS_STOCK_INITRD_SHA` | optional pins: sha256 of the stock kernel image and initrd of your board | unpinned: the image must carry the stock kernel banner | `scripts/migrate/*` | |
| `XOS_HOSTKEY_FP` | optional pin: ssh host-key fingerprint that must survive the migration | unpinned: the key's own host key is used | `scripts/migrate/*` | |
| `XOS_MIN_TARGET_GIB` | minimum size of the NVMe target disk, GiB | `64` | `scripts/migrate/*` | |
| `XAVIER_VIDEO_ARGS` | extra kernel `video=` arguments for a label (forced HDMI mode); not `XOS_`-prefixed for historical reasons | empty | `apply_extlinux_label.sh`, `stage_mainline_e*.sh` | |
| `XAVIER_BOARD_BASELINES` | directory of the per-board validation baselines | `baselines/` next to the config file | `validate/` | |
| `XOS_L4T_DIR`, `XOS_BOARD_CONF` | where the NVIDIA BSP is extracted; BSP board configuration | `<work>/l4t`, `jetson-xavier` | CLI, Makefile (`L4T_DIR`) | `L4T_DIR`, `BOARD` (flash scripts) |
| `XOS_KERNEL`, `XOS_PROFILE` | `build` (the only implemented value) and the kernel profile (`boot` or `gpu`) | empty, `gpu` | CLI | |
| `XOS_LOCALVERSION` | release suffix of the kernel you build: `6.18.63<suffix>-gpu` | `-xavier1` | CLI, Makefile (`LOCALVERSION`) | `XAVIER_LOCALVERSION` |
| `XOS_MIN_FREE_GB`, `XOS_CPUS` | free-space check, build parallelism | `80`, `4` | CLI | |

The "read by" column is the state of the tree at the commit that wrote it; `grep -rn KEY xavier_os scripts` is the source of truth. The pins (`XOS_*_PARTUUID`, `XOS_STOCK_*`,
`XOS_HOSTKEY_FP`, `XOS_BOARD_MAC`) are values **read from your board**; they are safety guards and not secrets. Keep them in your config file, never in the repository. Scripts that run
**on the board** (`scripts/migrate/*` run from the rescue key) have no config file there: pass the pins in their environment (`XOS_TARGET_PARTUUID=... sudo -E bash ...`).

#### Per-board validation baselines

The identity checks of `validate` (expected hostname, host-key fingerprint, machine-id, storage model, partition UUIDs, MAC, USB id, benchmark reference numbers) compare against a
baseline of **your** board. It is generated, not shipped: `xavier-os validate --capture-baseline [--profile P]` (read-only ssh; runs `xavier_os/validate/capture_baseline.sh`) writes
`common.env` (board-wide identity) and `<profile>.env` (per boot entry) into `$XAVIER_BOARD_BASELINES`, outside the tracked tree, in `dotted.key=value` lines; `validate` reads them.
Without them the identity checks report SKIP (not PASS, not FAIL). The tracked baseline files hold only the generic structure. Capture once after a first good boot, and again after a
re-flash, a new kernel build or a new disk.

### 2.3 Subcommands

| Command | What it does | Writes anywhere? |
|---|---|---|
| `init` | writes the config template | the config file only |
| `doctor [--scope workstation\|flash\|board\|all] [--no-board]` | checks OS, tools, disk, docker, qemu binfmt, GNU tar, sudo; flash host; and, with `XOS_BOARD_HOST`, one read-only ssh round trip: model, memory, L4T release, root device, NVMe, ext4 features (`metadata_csum_seed` makes UEFI ignore extlinux), free space, serial console, power mode, UEFI `RootfsStatusSlotA`, `nvbootctrl` slots, extlinux entries, sshd. Exit 1 on any FAIL | no |
| `fetch [--group build\|kernel\|bsp\|all] [--id REGEX] [--check] [--accept-nvidia-eula] [--cache DIR]` | downloads pinned inputs from `inputs.lock`, resumable, sha256-verified, wrong files removed; the NVIDIA gate (section 3) | the cache |
| `build [--target all\|packages\|rootfs\|verify\|kernel] [--profile boot\|gpu] [--kernel build\|prebuilt] [--no-snapshot]` | refuses early (non-Linux host, no docker/make, inputs not fetched, no acknowledgement), then wraps `make`; `all` = desktop package built separately, the other packages, rootfs, `verify-lock`; kernel: the recipe of the running kernel with the user's own signing key; `--kernel prebuilt` exits 4 | `XOS_WORK` |
| `flash-plan [--emmc] [--yes]` | the commands to flash a bare board with NVIDIA's BSP; `--yes` runs the host-side steps (fetch BSP, extract, preflight, flash script) | plan: no. `--yes`: `XOS_L4T_DIR`, and **flashes the board in recovery mode** |
| `image [--yes]` | the Arch USB key and NVMe migration plan; `--yes` runs part A only (host side: stock modules, `prepare_usb.sh`) and prints the board-side steps; BLOCKERS listed | plan: no. `--yes`: **erases `XOS_USB_DEVICE`** |
| `install-onboard [--step desktop\|firewall\|gpu\|all] [--autostart off\|l2] [--monitor-mode M] [--yes] [--force]` | over ssh: Omarchy desktop (script's own `--dry-run` first), ufw with ssh allowed first (the existing script with its lockout guard and rollback), R36 userland packages and the loader/unit overlay; probes the board first and refuses on a FAIL unless `--force`; never stages a kernel | plan: no. `--yes`: the board |
| `validate [--tier 1\|functional\|cuda\|all] [--profile P] [--only ID] [--deep] [--out DIR] [--yes]` | wraps `validate/run_on_board.sh`; tier 1 is read-only and runs without `--yes` | results below `XOS_WORK/validation` |
| `export --out DIR` | section 4 | `DIR` |
| `status` | config, cache, licence record, build outputs, optional board summary | no |

---------------------------------------------------------------------------------------------------------------------------------------------

## 3. `fetch` and the NVIDIA licence gate

* Reads `xavier_os/lock/inputs.lock` (12 tab-separated columns). A row is fetchable when it has a `sha256:` pin and an http(s) URL. It does not reuse `lock/fetch.sh`
  because the gate must be per row and that script creates directories even in dry-run; it uses the same cache layout so `make` finds the files.
* A row is NVIDIA's when its URL host is `nvidia.com` or a subdomain. **Before the first download of any row** (not only NVIDIA's) in a run that has at least one NVIDIA
  row to fetch, the user must type `I ACCEPT` at a terminal or pass `--accept-nvidia-eula`; otherwise exit 3 and nothing is downloaded. Rows already verified in the cache need
  no consent; a run that selects only non-NVIDIA rows (`--id`) needs none.
* The text names the three agreements (`FETCH_EULA_URLS` in `lib/fetch.sh`; ShipLicense verified the URLs on 2026-11-13) and points to `docs/ship/LICENSES.md`.
* The record is `<cache>/.xavier-os/nvidia-eula-accepted`: UTC time, user, how (`flag` or `interactive`), tool version, sha256 of the lock file, vendor hosts, one
  `eula_url=... last_seen_by_authors=...` line per agreement. It stays on the user's disk; nothing is sent anywhere. `build` refuses without it.
* Downloads use `curl -fL -C -` into `<dest>.part`; a `.part` that is already complete is verified and moved; one as large as the pin but wrong is discarded; a file whose
  sha256 does not match is removed, never left in the cache (exit 1).
* Not done: mirror fallback, parallel downloads, proxy configuration beyond what `curl` reads from the environment.

---------------------------------------------------------------------------------------------------------------------------------------------

## 4. `export`: a clean, scrubbed, reproducible export

```
xavier_os/ship/xavier-os export --out dist            # dist/xavier-os-<VERSION>/, .tar.gz, .tar.gz.sha256, .excluded-paths.txt
```

**Developer loop (see what the gate still reports on HEAD)**: the export stages the tree, runs the scrub tool on it and, on findings, refuses. To look at the findings and the
staged tree without producing a tarball:

```
xavier_os/ship/xavier-os export --out /tmp/xos --keep-failed          # exit 1 on findings; keeps /tmp/xos/xavier-os-<VERSION>.rejected
xavier_os/ship/scrub/scrub_check.sh /tmp/xos/xavier-os-<VERSION>.rejected            # file:line [CLASS] mask(length) for every finding, then a per-class table
xavier_os/ship/scrub/scrub_check.sh --summary /tmp/xos/xavier-os-<VERSION>.rejected  # counts per class and the busiest files
```

Only committed content is staged (`git archive HEAD`): commit your change first, then re-run (about 40 s). The scrub never prints a matched value, only its first two
characters and its length. A value that identifies a real machine, person, disk or account is **rewritten in the source** (a config key, a placeholder, a generated per-board
value), never allowlisted; `xavier_os/ship/scrub/allowlist.txt` takes only documentation addresses (192.0.2.0/24, 198.51.100.0/24, `00:00:5e:00:53:xx`), public constants
(UUID type GUIDs, EFI vendor GUIDs), placeholder e-mail domains and reviewed synthetic fixtures, each with a comment saying why. Documents that describe the maintainers' own
history (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, the evidence and results directories) are **not part of the export** (`manifest/export-exclude.txt`):
a shipped document that links to one says so ("not part of an export"), it does not repeat its content.

How it works (`lib/export.sh`):

1. **Committed content only.** The file list is `git ls-tree -r -z <rev>` (default `HEAD`); the bytes come from `git archive <rev>`. Untracked files and uncommitted
   edits cannot leak in, whatever is on disk. After extraction each exported regular file is hashed with `git hash-object` and compared with its tree entry (byte-exact
   check); symlinks are compared with their stored target.
2. **Exclusions.** Rules are git-style globs, one per line, `#` comments:
   `/path` is anchored at the root; a name without slash matches a file or, with a trailing `/`, a directory at any depth; `a/b/` is the subtree `a/b/`; `*` also crosses `/`;
   `!rule` re-includes; the last matching rule wins. Sources, in order: a **built-in safety net** (maintainer scratch and tool state, `.github/`, keys and credentials by
   name, binary and NVIDIA-derived payload suffixes), `xavier_os/ship/manifest/export-exclude.txt` (ShipLicense's policy list), and `--exclude-file FILE`.
   `export --list-rules` prints them. The built-in list is deliberately small: what is private or out of scope is ShipLicense's decision, in one file.
3. **A generated `AGENTS.md`.** The maintainers' operator handbook is excluded; `export/AGENTS-public.md` (read from the commit) is written in its place.
4. **`MANIFEST` and `SHA256SUMS`.** `MANIFEST` records name, version, commit, commit time, the tool version, a hash of the rule list, what was generated, the scrub result and
   the scrub tool's sha256, then `[exclusions]` (count, source, rule: a rule with count 0 matched nothing) and `[files]` (sha256, mode, size, path for every exported file; symlinks as
   `path -> target`). `SHA256SUMS` is `sha256sum -c` compatible. The names of excluded files are **not** in the tree; they are written next to it (`.excluded-paths.txt`) for the exporter only.
5. **The scrub hook.** `xavier_os/ship/scrub/scrub_check.sh` runs on the staged tree. Any finding (exit 1) **fails the export**: nothing is produced (`--keep-failed` keeps the
   staged tree as `<name>.rejected`, never a tarball). If the tool is absent the export prints a warning and the MANIFEST says `not-run`. There is no flag that skips the scrub.
6. **Determinism.** Sorted paths (C locale), modes normalised to 755/644, all mtimes set to the commit time, owner 0:0 numeric, no wall-clock value in the MANIFEST,
   `gzip -n`. With GNU tar: `--sort=name --owner=0 --group=0 --numeric-owner --mtime`; otherwise bsdtar from an explicit sorted list with `--format gnutar` (the pax format would
   record per-file atime/ctime) and no macOS metadata entries. Two exports of the same commit are bit-identical on the same machine and tool versions; the `MANIFEST`
   and the file tree do not depend on the tool versions at all.

What `export` does not do: sign anything, upload or push anything, rewrite file contents, or decide that a tree is fit to share. A passing scrub is necessary, not sufficient:
read the MANIFEST and `docs/ship/SCRUB.md`.

**State of the real tree**: the scrub gate **passes on `HEAD`** (680 files staged, 0 findings, checked 2026-11-13 at commit `f7bb6c7`), and two exports of that commit give a byte-identical
tarball (same sha256). The tarball contains no `.git`, no `docs/research`, `docs/status`, `docs/projects`, `docs/upstream`, and the generated public `AGENTS.md`. `scrub_check.sh --history`
(git history) is **expected to report findings**: the history holds the maintainers' identity, so only the export is ever handed out, never a clone. What the gate cannot prove: that a
value it has no pattern for is absent (it knows hostnames, accounts, addresses, MACs, UUIDs, host-key fingerprints, key paths, e-mail), or that a document is fit to share (section 6).

---------------------------------------------------------------------------------------------------------------------------------------------

## 5. Tests

```
make -C xavier_os ship-test          # or: bash xavier_os/ship/tests/run_tests.sh [--no-real-export] [--keep] [--out DIR]
```

No board, no network, no root, no ssh key. Needs bash >= 4 (it re-execs a newer bash if started with 3.2), git, tar, curl, make; shellcheck is used when installed.
Isolation: `HOME`, `XOS_*`, git config and `PATH` are replaced; `ssh` and `curl` on `PATH` are **stubs** (`tests/fixtures/stub-ssh`, `stub-curl`): the ssh stub knows one host,
`fake-board`, exits 255 for anything else, logs every call, and answers the board probe from a fixture; the curl stub serves local files for any URL and cannot reach a network.

| Group | What is asserted |
|---|---|
| static | `bash -n` and shellcheck on every script; header comment present; no personal value of the authors in the tool; the board probe has no state-changing verb, no redirection into a file, and uses `sudo` only for `dumpe2fs -h`, `nvbootctrl dump-slots-info`, `nvpmodel -q`; lib files are not executable |
| help/usage | `--help` and `help CMD` for every command; unknown command/option exit 2 |
| config | precedence, quotes, `~/` expansion, unknown keys, no code execution from values, `init` modes/overwrite/`--force`, the template has no value and loads silently |
| dry-run | every subcommand with `--dry-run` exits 0 (doctor: 0 or 1), creates nothing below the work area, contacts nothing; plans carry the user's values and none of the authors'; `omarchy-desktop` is excluded from the main `PKGS` and built separately; kernel plan; `--kernel prebuilt` exits 4; the NVIDIA-flagged rows of the **real** `inputs.lock` equal its `redistributable=no` rows |
| doctor | workstation section on the test machine; against the stub board: healthy, unbootable UEFI slot, `metadata_csum_seed`, low space, wrong model, other memory size, R36, TIMEOUT 0, no sudo, eMMC root, no serial, unreachable, a host other than `fake-board`; exactly one ssh call; the bytes piped to the board equal `board-probe.sh`; ssh key/options passed |
| fetch | consent gate (exit 3, nothing downloaded), `--id`, flag consent and the record's fields, sha256 verification, no-op rerun, corruption detected and repaired, resume of a partial file, oversized wrong partial discarded, wrong bytes rejected and not kept, unreachable URL, `--check`, `status` |
| mutating commands | in a fake tree whose pipeline scripts only log: `image`, `flash-plan`, `install-onboard`, `validate` print without `--yes` and run nothing; with `--yes` the right scripts run with the user's values; install-onboard probes first, refuses on a FAIL (exit 3), `--force`, a failing remote `--dry-run` aborts before the real install, unreachable board, no packages; the second-machine probe variable is `false` for the firewall and validate steps |
| export rules | a table of path/pattern cases and rule-order cases |
| export fixture repo | committed bytes only (uncommitted edit, untracked file), exclusions and `!`, generated `AGENTS.md`, modes, symlink, spaces, a path longer than 100 characters, MANIFEST fields and per-file hashes, `SHA256SUMS`, tarball extracts to the tree, **two exports with different umask, output directory, working-tree state and time give identical trees, MANIFESTs and byte-identical `.tar.gz` and `.sha256`**, `HEAD` and its hash give the same export, different commits differ, refusals, scrub failure leaves nothing, `--keep-failed`, the real scrub tool on a clean and on a dirty repository |
| export real repo | two exports of `HEAD`: identical result; if refused by the scrub, the staged trees and MANIFESTs of the two runs are identical and no tarball exists; if accepted, tarballs are byte-identical |

**Last recorded run** (2026-11-13, commit `f7bb6c7` plus the PKGBUILD checksum fix; macOS arm64, bash 5.3, bsdtar, shellcheck installed, system make 3.81):
`make -C xavier_os ship-test`: 351 assertions passed, 0 failed, 0 skipped. The real `HEAD` export **passed** the scrub hook and two exports gave the same sha256.
`make -C xavier_os validate-test`: 1785 assertions passed, 0 failed (`bash xavier_os/validate/tests/run_tests.sh --no-static`: 1742 passed, 0 failed). The fixture-repository exports were
byte-identical across runs with different umask, output directory, working-tree state and time. Nothing else was run in those suites: no board, no NVIDIA server, no docker build.
Not covered, by design: anything that needs a board, root, USB, NVIDIA's servers, docker builds, the on-board scripts' real behaviour, GNU tar (the machine used had only bsdtar: the
GNU tar branch of `export_make_tar` is [UNTESTED]), non-Linux `build`/`flash-plan --yes` host guards beyond a stubbed `uname`.

---------------------------------------------------------------------------------------------------------------------------------------------

## 6. What is blocked, and what is [UNTESTED]

**Open decisions and gaps** (the scrub gate is **not** one of them any more)

| Item | State | Owner |
|---|---|---|
| `build --kernel prebuilt` (exit 4) | ADR 0017 D2/D6: no kernel binary is distributed until the licence audit and a user decision | the maintainer |
| Copyright owner, author line, project URL (`docs/ship/OPEN-QUESTIONS.md` 1 to 3) | Owner and author are BlivionIaG; the project URL remains undecided. Platform package `0.1.0-3` was built twice with matching hashes and locked separately from historical `0.1.0-2`; it is not deployed. | the maintainer |
| A second board | `image`, the on-board migration, flash, kernel staging and `validate` were run by the maintainers on one board and against fixtures and stubs; **nobody else's board has ever been tried** | open |
| Per-board baselines | `validate --capture-baseline` writes `common.env` and `<profile>.env` under `~/.config/xavier-os/baselines`; tested against the maintainer's board and fixtures, not against another board; without the files the identity checks SKIP | validation |
| The serial-reader helper | `scripts/usb/e1_serial.sh` is still the maintainers' helper (config keys `XOS_SERIAL_SSH`, `XOS_SERIAL_DEVICE`); a stranger needs his own adapter and any terminal (row 11) | open |
| Staging a self-built kernel on the board | not part of `install-onboard`; the stage scripts read `SHA256SUMS.kernel` / `.oot` of the build output; exercised on fixtures and on the maintainer's board with his own artifacts only | open |
| Comments citing excluded reports | many script comments cite research reports by number; harmless, unreadable in an export (row 20) | cosmetic |
| The package hashes of `lock/artifacts.lock` | `omarchy-jetson-platform` `0.1.0-3` was rebuilt twice and locked; `0.1.0-2` remains historical. The `xavier-userland-select` hash was refreshed after its `url=` change. | done |

**[UNTESTED]**: every real run of `build` (docker, qemu, sudo), `fetch` against NVIDIA's servers, `flash-plan --yes`, `image --yes`, `install-onboard --yes`, `validate` against a real board, the
kernel build with a user's key, the GNU-tar branch of `export`, and any use of this tool on a machine or board other than the authors'. What is exercised: the logic of all of it
against stubs and fixtures (section 5), and a read of the pipeline's scripts to derive the commands and flags used.

## 7. Maintaining

* New subcommand: add `lib/<name>.sh` with `help_<name>` and `cmd_<name>` (dashes become underscores), source it in `xavier-os`, give it `--help` and `--dry-run`, add it to the
  loops in `tests/run_tests.sh`.
* Never add a default that is a value of a person, host, address, key or disk: the static test and the scrub gate fail on it.
* Never run `sudo`, `ssh` or a download from the tool without printing it first (`xos_run`), and keep `board-probe.sh` read-only (the test greps it).
* Keep `lib/*.sh` non-executable and sourced; the dispatcher is the only executable entry point.
