# ADR 0012 - Reproducible OS pipeline: pinned inputs, one Makefile, an Ansible layer beside the old one, rebuild-and-compare

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

- Status: **Accepted** (2026-11-12). Implemented and exercised on the build host; what was not exercised is listed in report 20 section 9.
- Date: 2026-11-12. Author: ReproPipeline. User goal (2026-11-12): "validate all the base things we need also, make it so the install setup is reproducible".
- Parents: ADR 0004 (CUDA 12.2 via compat), ADR 0005 (Omarchy-style OS on the L4T kernel), ADR 0006 (Arch from USB), ADR 0007 (ext4 features for UEFI), ADR 0008/0009 (mainline track and boot ladder), ADR 0011 (Ubuntu retired, NVMe is Arch).
  AGENTS.md: "Ansible is canonical for deployments", idempotent scripts, atomic commits, no secrets.
- Evidence: `docs/research/omarchy-port/20-reproducibility.md` (inventory, gaps, measurements), `xavier_os/REPRODUCE.md` (the step list), `xavier_os/lock/`, `xavier_os/Makefile`, `xavier_os/ansible/`.

## Context

Ubuntu 20.04 is gone from the board (ADR 0011); the system is an Arch Linux ARM userland on NVIDIA's R35.6.5 boot chain with our own packages and kernels. It was
built by hand-run scripts over a week. The pieces are good (idempotent recipes, snapshots, stamps), but nobody could answer "can I rebuild this from a clean checkout, and
will it be the same thing?". Measured facts at the start of this work (2026-11-12):

- **Inputs were pinned unevenly.** The PKGBUILDs verify sha256 of every NVIDIA/Ubuntu deb, the kernel tarballs and OOT revisions are pinned, but the ALARM base was "whatever the
  mirror serves today": `build_rootfs.sh` ran `pacman -Syu` against the live mirror, Arch Linux ARM keeps **no dated archive** (the Tardis snapshot index serves nothing for 2026,
  `mirror.archlinuxarm.org` serves only the newest file of each package), and the generic tarball is a moving `latest` URL. The reference rootfs (241 packages) existed only as one file.
- **Outputs were not deterministic by construction.** Package builds used the wall clock, the rootfs build wrote the wall clock into pacman's `INSTALLDATE`, the pacman log and the
  provenance file, the tarball was not sorted. One `pkgrel` problem: `cuda-nvcc-12-2` and `cuda-runtime-12-2` were rebuilt after the reference tarball with the same version string.
- **One input needed a running board**: `pull_board_inputs.sh` copies `/lib/modules/5.10.216-tegra` off the board to build the key, which is impossible on a bare board.
- **Ansible existed but described the Ubuntu system** (`ansible/`: apt, `jetsons` group, Ubuntu-era variables such as `disable_zram: true`), with roles named `xavier_base` and `xavier_cuda`.

## Decision

1. **Pin everything in `xavier_os/lock/`, three files, TSV, each with a "Gaps" section**:
   `inputs.lock` (90 external inputs: sha256 for downloads, git revisions, docker image IDs, certificate fingerprints, classified `hashed | rev | observed | rolling`; the
   `generated:pkgbuild` block is derived from the PKGBUILDs and compared byte for byte by `make verify-lock`), `packages-base.lock` (the 241 packages of the reference rootfs: name, version,
   repo, file name, sha256) and `artifacts.lock` (outputs with sha256 and a determinism class `bit | content | pinned | reference`). Blobs never enter git; NVIDIA files stay `redistributable=no` and are fetched
   from NVIDIA's CDN.
2. **ALARM is pinned by file, mirrored privately.** Because no archive exists, `lock/alarm-snapshot.sh` downloads exactly the files of `packages-base.lock` (+ signatures) while the mirror still serves them
   and verifies their sha256; `build_rootfs.sh` with `ALARM_SNAPSHOT=DIR` installs only from that snapshot plus the local repo. On 2026-11-12 all 221 files were still available (323 MB). The snapshot is a
   build-host cache (not in git); the lock is what proves a copy is the right one. This turns "rolling" into "pinned, with a fragile upstream", which is the best available.
3. **One `SOURCE_DATE_EPOCH`** (`lock/SOURCE_DATE_EPOCH`, bumped with the versions) feeds makepkg, the rootfs provenance, pacman `INSTALLDATE`, the pacman log and the tar mtimes; the rootfs tar is
   sorted, numeric-owner, `--clamp-mtime`. The kernel recipes already pinned `KBUILD_BUILD_USER/HOST/TIMESTAMP`; their determinism is documented, not changed.
4. **One entry point, `xavier_os/Makefile`**: `fetch`, `alarm-snapshot`, `packages`, `rootfs`, `kernel-stock|stage2|mainline`, `stock-modules`, `verify-lock`, `repro-check`, `ansible-check`,
   `ansible-test`, `validate`, `clean`. Targets are idempotent through stamps/artifact files or the scripts' own stamps. **`image-key`, `nvme` and `flash-plan` only print the command**: the
   Makefile never flashes, formats, wipes or reboots. It wraps the existing scripts; it does not replace them.
5. **`stock-modules`** builds the stock kernel's module tree tar from the BSP supplements (`kernel_supplements.tbz2` + `kernel_display_supplements.tbz2`, depmod regenerated by `prepare_usb.sh`),
   so a bare board needs no running system to produce the key. Compared with the board-pulled tar: every `.ko` identical.
6. **Ansible: a second tree, `xavier_os/ansible/`, beside the existing `ansible/`** (not an extension of it). Same ansible-core pin (2.19.11), `ansible.builtin` modules only, six roles
   (`xavier_base`, `xavier_network`, `xavier_boot`, `xavier_cuda`, `xavier_omarchy`, `xavier_validate`), own inventory, own `group_vars`, own `roles_path`, own `ansible.cfg`.
   Roles call the repository's scripts as the single implementation (`stage_mainline_e1.sh print`, `apply_extlinux_label.sh --dry-run`, `install_omarchy_desktop.sh --dry-run`, `xavier-validate`) and
   render their payloads with check-mode support. Syntax check and `ansible-lint` (production profile) were clean. **The container test (`make ansible-test`, ALARM aarch64 container under qemu, ansible-core 2.19.11 = the pin) passes** (2026-11-12): check run 1 `changed=20 failed=0`, apply 1 `changed=24 failed=0`, apply 2 `changed=0`, check run 2 `changed=0`; every change predicted by check mode happened in apply (four tasks changed that check mode cannot predict on a bare system: locale handler, label apply, kernel staging). It found seven role/harness bugs and one bug in `apply_extlinux_label.sh` (`add` moved an existing block behind later blocks on every run), all fixed. **Not covered**: systemd units, running hostname, GPU/CUDA install, Omarchy install, validate, the real board (report 20 sections 6 and 9).
7. **Keys stay out of git and the consequence of a new key is documented** (REPRODUCE.md "New keys"): every kernel and module hash changes, nothing else.
8. **`make repro-check` rebuilds and compares**: packages twice, rootfs twice, with a manifest diff naming every path that differs. Results are recorded in report 20; claims of determinism in
   `artifacts.lock` are limited to what was compared (`bit`) or documented by a recipe (`bit`, with the file named), everything else is `pinned` or `reference`.

## Alternatives considered

- **Extend the top-level `ansible/`.** Rejected: its roles are apt-based and share names with ours (`xavier_base`, `xavier_cuda`); its `inventory/group_vars/all.yml` sets Ubuntu-era values (`disable_zram: true`,
  `nvpmodel_mode: 0` = MAXN) that would silently apply to the Arch system through the same inventory. Two trees with separate inventories cannot leak into each other. The cost is one duplicated `ansible_host` line
  (documented in both inventories). The old tree stays as history until someone retires it; this ADR does not touch it.
- **Nix / mkosi / Packer / a full image builder.** Rejected: the base is ALARM binary packages, NVIDIA's closed userland and the L4T boot chain; none of these tools can pin ALARM better than the
  snapshot does, and the team would learn a new system to rebuild a 7 GB tarball. Revisit if ALARM disappears.
- **`pacman -Syu` against the live mirror with `packages-base.lock` as a post-hoc check.** Rejected: detects drift after the fact but cannot rebuild the old state when the mirror moves on.
- **Chasing bit-identical rootfs tarballs.** The measurements (report 20 section 5) show which paths break it (local pacman keyring and similar); the tarball is declared `content`-reproducible
  and the manifest comparison is the check. Removing the keyring from the production image to make the hash match was rejected: it would weaken `pacman -S` on the board for a cosmetic number.
- **Hardening the board in this pipeline** (password ssh off, firewall). Out of scope and declined by the owner on 2026-11-12: `xavier_base` leaves sshd alone by default and reports the policy as WARN.
- **Pinning the builder Docker images by rebuilding them from pinned bases.** Not done here: the Dockerfiles belong to the package/kernel recipes' owners; images are pinned by ID (`observed`).
  Recorded as a gap, with the exact change that would close it (digest-pinned `FROM`, dated package mirror) in report 20 section 4.

## Consequences

- A clean checkout on a Linux builder with docker, make, GNU tar, zstd and 80 GB can fetch, build the packages and the rootfs and compare them with the lock. `make verify-lock` fails loudly when a PKGBUILD,
  a recipe pin or a cache file moves away from the lock.
- Remaining non-reproducible or unpinned parts (all in the "Gaps" sections): the ALARM mirror is still a single fragile upstream (the private snapshot is the mitigation); NVIDIA CDN has no retention promise;
  makedepends of PKGBUILDs come from the live ALARM mirror at build time (they end up in `.BUILDINFO`); builder images are observed, not rebuilt; the Omarchy dependency closure installed on the board
  is rolling and not yet in `packages-base.lock`; the kernel rows are `pinned`, not proven; signing keys exist once.
- Each ALARM or kernel bump becomes a short, mechanical procedure (report 20 section 7) that ends with `make lock-packages`, `make lock-inputs`, `make verify-lock` and a commit, instead of an unrecorded
  `pacman -Syu`.
- Two Ansible trees exist until the old one is retired. The new one is deliberately small: it converges what the image bakes in (identity, user, network, CUDA environment), the boot labels, Omarchy and the
  validator, and leaves packages to the rootfs build.
- The Makefile needs `make` on the builder; the build host did not have it and `sudo dnf install make` (2 MiB) was the only package installed on that host for this work.

## Update 2026-11-13

- `inputs.lock` now has 90 rows: the `l4t-r36` debs/tarball (`l4t-r36/*`, `cuda-compat-12-6/-12-9`) were added to `gen-inputs.sh` and the Makefile's `PKGS`. 18 package files (l4t pkgrel 2, platform, r36, userland-select, compat) were rebuilt twice bit-identically; `omarchy-desktop` needs `LIVE_UPGRADE=1` (imagemagick is not in the snapshot, gap G13) and is only same-day identical. Report 20 section 5.1 has the numbers.
- `lock/pkg-content-diff.sh` compares two package files by path/type/mode/size/sha256 and ignores owner/mtime; a pkgrel bump with identical content (the l4t -1 -> -2 case) needs no reinstall of the unchanged files' content beyond the version change.
- Deployment to a running board uses the repo route of `install_omarchy_desktop.sh` (`/var/lib/xavier-repo`, `repo-add`, then `pacman -U` of the changed packages only; never `-Syu`): REPRODUCE.md section 5.
- `artifacts.lock` `--write` merges rows by id, so the `reference` rows of the 2026-11-11 rootfs stay beside the new `bit` rows.
