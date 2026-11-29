# REPRODUCE: from a bare Jetson AGX Xavier to Omarchy on Arch Linux ARM

One page that answers "what do I run, where, how long does it take, when must a human touch the board, how do I go back". Decisions: ADR 0012.
Inventory, pins, gaps, reproducibility measurements: `docs/research/omarchy-port/20-reproducibility.md`. Lock files: `xavier_os/lock/`.
Everything below is driven from `xavier_os/` (`make help` lists the targets). **Nothing in the Makefile flashes, formats, wipes or reboots anything**: the
destructive steps are printed by `make flash-plan`, `make image-key` and `make nvme` and run by you.

## 0. Machines and prerequisites

| Role | Machine | Needs |
|---|---|---|
| builder | the build host (Fedora, x86_64, 8 cores, `<BUILD_USER>@<BUILD_HOST>`), any Linux x86_64 with docker works | docker, qemu-user binfmt for aarch64, GNU make and GNU tar, curl, zstd, rsync, 80 GB free (kernels: +40 GB). `make check-host` tests all of it. the build host had no `make`: `sudo dnf install make` (2 MiB, the only package added for this work) |
| editing host | the Mac | git, rsync, ssh; optional `pip install -r xavier_os/ansible/requirements.txt` for `make ansible-check` (ansible-core 2.19.11, ansible-lint 26.11.0). `make remote TARGET=<t>` runs a target on the builder |
| board | Jetson AGX Xavier, NVMe installed, `ssh <BOARD_HOST>` (`<BOARD_IP>`, user `<USER>`, key `<BOARD_KEY>`) | physical access for recovery mode, cold power-cycle, the serial menu |
| key | USB stick of 55-60 GiB plugged into the build host | `prepare_usb.sh` refuses any other disk |

The builder is a **shared production Docker host**: every recipe runs `nice -n 19`, caps itself at 4 CPUs (`--cpus 4`), writes only below `~/xavier-build/`,
never touches `nvme0n1`, `/dev/sdb` or `/dev/ttyUSB*`, and never stops containers it did not create. Do the same by hand.

Secrets stay out of git: the serial-console password (`~/xavier-build/usb/serial-password`), the kernel/module signing keys
(`~/xavier-build/{kernel,mainline}/keys/`) and the ssh public key you give the roles. Only hashes and fingerprints are committed.

## 1. The step list

`Where`: **H** = builder host, **B** = board, **P** = a person must be at the board. Durations are from this repository's recorded runs unless marked
`[estimate]`. Rollback: what undoes the step.

| # | Step | Where | Command | Time | Physical | Rollback |
|---|---|---|---|---|---|---|
| 1 | Check the builder | H | `make check-host` | 5 s | no | n/a |
| 2 | Fetch pinned inputs (NVIDIA debs, ALARM generic tarball, mise, omarchy source) | H | `make fetch` | about 5 min, 3.5 GB | no | delete `$XB/dl` |
| 3 | Mirror the exact ALARM packages of `packages-base.lock` (221 files, 323 MB) + pacman dbs | H | `make alarm-snapshot` | 1 min download, about 6 min dbs (qemu) | no | delete `$XB/alarm-snapshot` |
| 4 | Build all PKGBUILDs (l4t, l4t-r36, pure CUDA 12.6 + cuDNN 9 + Nsight, gcc12, Omarchy layer) with `SOURCE_DATE_EPOCH` | H | `make packages` (`omarchy-desktop` separately: `build_packages.sh` with `LIVE_UPGRADE=1`, imagemagick is not in the snapshot) | see report 20 section 5 and 5.1 | no | `make clean` + delete `$XB/repo` |
| 5 | Assemble the rootfs tree and tarball from the pinned snapshot | H | `make rootfs` | see report 20 section 5 | no | `make clean` |
| 6 | Compare the lock with what was built | H | `make verify-lock ROOTFS=$XB/rootfs-tree` | 5 s | no | n/a |
| 7 | (optional) Kernels | H | `make kernel-stock`, `make kernel-stage2`, `make kernel-mainline KVER=6.18.63 PROFILE=boot` / `gpu` | about 45 / 45 / 28 / 63 min | no | artifacts are files, nothing is installed |
| 8 | Stock module tree for the key (no board needed) | H | `make stock-modules` | 10 s | no | n/a |
| 9 | **Flash the bare board** (only if the board has no L4T R35.6.5 yet) | H+B | `make flash-plan` prints it | 20-60 min | **yes**: NVMe, recovery mode, USB-C | `docs/setup/flash-playbook.md` section "Reverting" |
| 10 | Write the Arch USB key | H | `make image-key` prints it | 33 min first write (slow flash 3-9 MB/s) | key plugged in | reformat the key |
| 11 | Boot the key | B | extlinux label via `apply_extlinux_label.sh` (printed by `make image-key`) | 5 min | **yes**: cold power-cycle, serial menu digit | cold power-cycle, Ubuntu/stock stays DEFAULT |
| 12 | Migrate the NVMe to Arch (verified backup first) | B | `make nvme` prints it | 15-40 min backup + 10-25 min clone + 5-10 min fixup | **yes**: cold power-cycle after, menu digit | `migrate_nvme_to_arch.sh rollback --boot-only` / `--full` (restores Ubuntu from the backup) |
| 13 | Prove it: 10-boot loop, then flip DEFAULT | H+B | `reboot_loop.sh`, `verify_nvme_arch.sh --cuda`, `set-default primary` | 30 min | **yes** (serial/menu digit per reboot) | `set-default arch-usb` from the key |
| 14 | Configure declaratively | H | `cd xavier_os/ansible && ansible-playbook site.yml --check --diff`, then without `--check` | 2-5 min (Omarchy install: 10-25 min [estimate]) | no | each role is idempotent; `remove_omarchy_desktop.sh` reverses Omarchy |
| 15 | Validate | H+B | `make validate` (runs `xavier-validate --profile auto` on the board) | 1-2 min | no | read only |

Steps 1-8 and 14 (check mode) can run **while the board is busy**: they never touch it. Steps 9-13 are the physical ones.

## 2. Build everything (steps 1-8)

```bash
# on the build host (or: make remote TARGET=packages from the Mac, which rsyncs the tree and runs make there)
cd ~/xavier-build/<checkout>/xavier_os
make check-host
make fetch                       # = lock/fetch.sh --group build ; sha256 of every file is checked against lock/inputs.lock
make alarm-snapshot              # ALARM has no archive: the exact files of lock/packages-base.lock are mirrored while the mirror still serves them
make packages                    # incremental: one stamp per PKGBUILD directory, rebuilt when a file in it changes
make rootfs                      # $XB/rootfs-tree + $XB/rootfs-<BOARD_HOST>.tar.zst (+ .sha256), ALARM from the snapshot, not from the mirror
make verify-lock ROOTFS=$XB/rootfs-tree
```

Defaults: `BUILD_ROOT=~/xavier-build`, `XB=$BUILD_ROOT/rootfs`, `SOURCE_DATE_EPOCH` from `lock/SOURCE_DATE_EPOCH`. Override per run, e.g. a throw-away
workspace: `XB=~/xavier-build/scratch/xb make packages`. `make -n <target>` shows what would run; `make fetch DRY_RUN=1` lists what would be downloaded.

What is pinned and how strongly: `lock/inputs.lock` (every download with sha256, git revisions, docker image IDs, certificate fingerprints, each marked
`hashed | rev | observed | rolling`), `lock/packages-base.lock` (the 241 packages of the reference rootfs with file name and sha256), `lock/artifacts.lock`
(outputs and their determinism class). Each file has a "Gaps" section listing what cannot be pinned.

### Pure CUDA 12.6.85 toolkit & Report 51–53 declarative components

Since Report 53 (`cuda-*-12-2` removed from the live NVMe rootfs and `build_rootfs.sh` / `Makefile`), `make packages` and `make rootfs` include the complete bit-reproducible CUDA 12.6 + R36 package set directly (`cuda-host-headers-2-35`, `cuda-toolkit-12-6`, `cuda-toolkit-12-6-extra`, `cudnn-9-cuda-12-6`, `cuda-debugger-12-6`, `nsight-compute-12-6`, `nsight-systems-12-6`, `l4t-r36-jetson-cuda-runtime`, `xavier-userland-select`, `gcc12`).

To rebuild or install the CUDA 12.6 packages standalone in a private workspace with the ALARM builder image and pinned snapshot prepared above, obtain the selected recipes' pinned source archives from `lock/inputs.lock` into `$XB/dl`:

```bash
# From xavier_os/ on the Linux builder; override the snapshot path as needed.
export XB="$HOME/xavier-build/private-cuda126"
export ALARM_SNAPSHOT="$HOME/xavier-build/rootfs/alarm-snapshot"
export SOURCE_DATE_EPOCH="$(cat lock/SOURCE_DATE_EPOCH)"
NOREPO=1 scripts/build_packages.sh build \
  cuda/cuda-host-headers-2-35 cuda/cuda-toolkit-12-6 cuda/cuda-toolkit-12-6-extra \
  cuda/cudnn-9-cuda-12-6 cuda/cuda-debugger-12-6 cuda/nsight-compute-12-6 cuda/nsight-systems-12-6
```

To replay the live board helpers declaratively after the base rootfs is booted on `7.3.6-xavier1-gpu`:
- **Base + CUDA Ansible roles:** `cd xavier_os/ansible && ansible-playbook site.yml --tags base,cuda --check --diff` (deploys hardening sysctls, journald cap, `xavier-cve-watch.timer`, Podman/Docker NVML CDI, and verifies the pure CUDA 12.6 + R36 package set while removing legacy `cuda-*-12-2`).
- **Deterministic open-source NVML / `nvidia-smi`:** `cd xavier_os/nvml && make && sudo make install && make test` (compiled with `-ffile-prefix-map` and `-Wl,--build-id=none` for bit-identical outputs across build paths).
- **Isolated R36 Vulkan 1.3.251 ICD shim:** `sudo bash xavier_os/scripts/gpu/install_r36_vulkan_icd.sh install --fetch` (or pass a local copy of pinned `nvidia-l4t-3d-core_36.5.2-20260716114719_arm64.deb`, SHA-256 verified against `lock/inputs.lock`).

Artifacts are in `$XB/repo`. GCC 12 is also required on the board; if `pacman -Q gcc12` shows it is absent, build `cuda/gcc12` with the same script and install it separately. On the workstation, capture a board snapshot before and after installing. Transfer the chosen packages privately, then pass **board-local paths** to `XAVIER_HOST=xavier bash scripts/post-install/install_cuda126.sh HEADERS TOOLKIT [OPTIONAL_PACKAGE ...]`. The installer does not change the default CUDA symlink or driver. To use this toolkit, run `xavier-cuda-12.6-env COMMAND` on the board.

Two builds from 45 SHA-256-verified sources produced byte-identical headers, toolkit, extra libraries and cuDNN packages, using the same builder image and snapshot. Those exact four artifacts passed [install, GPU smoke tests and removal on Xavier](../docs/research/omarchy-port/30-evidence/cuda126-rebuilt-gpu-20261120.txt) in a disposable root without replacing live CUDA. Both Nsight packages independently [rebuilt byte-for-byte](../docs/research/omarchy-port/30-evidence/cuda126-nsight-repro-20261121.txt) from their two pinned DEBs with that builder and snapshot. [`lock/artifacts.lock`](lock/artifacts.lock) records the hashes. These comparisons did not rebuild PyTorch or the builder image itself.

For install/removal and GPU smoke coverage, see [CUDA status](../docs/status/cuda.md#cuda-126-opt-in); the disposable-root validator uses a copy of the live pacman database, so pass any installed dependent packages it supports. A fresh, network-disabled ALARM builder container also passed install, `sm_72` compilation and package removal; it had no GPU or R36 driver.

For 8-bit three-channel NPP copies, applications can include [`npp_copy_checked.h`](validate/cuda-portability/npp_copy_checked.h) and opt in to `xavier::checked_copy_8u_c3`. It rejects null pointers, nonpositive ROI dimensions and byte strides shorter than the ROI before calling NVIDIA's original `nppiCopy_8u_C3R_Ctx`. Valid calls remain asynchronous on the supplied stream. Callers must ensure valid, nonoverlapping allocations and that ROI offsets fit; the helper does not infer allocation bounds. No toolkit files or NVIDIA symbols are replaced.

To replay imaging checks, copy `validate/cuda-portability/` to a private directory on the R36 board with the toolkit and extra CUDA 12.6 package installed. From that directory, with before/after snapshots, run:

```bash
export CUDX_CUDA_HOME=/usr/local/cuda-12.6 CUDX_ENV_CMD=xavier-cuda-12.6-env
flock -xn /var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock bash ./run.sh --imaging-only
```

The runner still exercises raw NPP calls. Check the `npp.checked_copy.*` results separately from the raw stride contract and the `nppiResize` mapping hypothesis.

For a resize that requires specified pixel placement, use `nppiResizeSqrPixel` and its documented transform. The plain `nppiResize` diagnostic compares paired U8/FP32 data and x/y coordinate ramps; it reports observed offsets, not a guaranteed mapping.

With the private CUDA 12.6 PyTorch wheel installed under `~/.local/venvs/xavier-torch-cuda126` and cuDNN 9.10.2 present, `XAVIER_HOST=xavier bash scripts/llm/validate_pytorch_cudnn.sh` verifies grouped convolution training without rebuilding or reinstalling anything. It checks FP32 contiguous and FP16 channels-last against a CPU reference, requires native cuDNN forward and both backward traces and runs an explicit cuDNN-disabled control. Take before/after board snapshots.

For a separate TensorRT comparison baseline, review the NVIDIA licence terms and run `XAVIER_HOST=xavier bash scripts/llm/xavier_tensorrt/validate_trt85.sh --accept-nvidia-eula`. It downloads eight pinned JetPack 5 packages to private board staging, uses the original CUDA 11.4 runtime and the already installed R36 driver, verifies GPU engine serialization and inference, and removes the staging tree. The L4 board's existing DLA compiler and `libcudla` also appear in its link closure, but the test does not use DLA. This is not a CUDA 12.6 TensorRT installation.

For experimental NCCL 2.30.7 on this board, `XAVIER_HOST=xavier NCCL_BUILD_MODE=canonical-object bash scripts/llm/build_nccl230_cuda126.sh` builds the real `common.cu.o` at a stable path in a private mount namespace. Two clean runs matched byte-for-byte.

To replay the full library build without keeping SSH connected, launch this command twice, waiting for the first run to finish before launching the second:

```bash
XAVIER_HOST=xavier NCCL_BUILD_MODE=canonical NCCL_DETACH=1 bash scripts/llm/build_nccl230_cuda126.sh
```

Take before/after board snapshots. Each launch prints a separate private board directory containing `build.log` and, on shell exit, `build.exit`. Check `build.exit` for `0` and the log for the single-rank and NVML fault checks; submission alone is not a pass. If a service is killed before it can write `build.exit`, inspect the printed unit with `journalctl -u`. Compare SHA-256 for **both** `src/build/lib/libnccl.so.2.30.7` and `src/build/lib/libnccl_static.a` across the two runs. The launcher builds as the SSH user under a transient system service; no installed CUDA or NCCL files are replaced. A foreground canonical run interrupted with no existing log or status files can be resumed by supplying its exact `NCCL_RESUME_DIR` with `NCCL_BUILD_MODE=canonical-resume NCCL_DETACH=1`; do this only with the original flags, patch and toolchain.

Plain nvcc 12.6 output is not byte-reproducible for FP8 and integer min/max device kernels: the second hash and the trailing six digits of `__nv_module_id` change on every invocation. For a byte comparison, run `python3 scripts/llm/xavier_nccl/normalize_module_id.py <build-root>` on both trees, then relink each tree with `bash <build-root>/canonical_make.sh <build-root> resume` as the SSH user while holding the shared build/GPU lock, and only then compare hashes. After this step both `libnccl.so.2.30.7` and `libnccl_static.a` matched byte-for-byte and passed the single-rank, graph-replay and NVML error-path checks; without it, 23 of 303 objects differ, all in that identifier. Evidence: `docs/research/omarchy-port/30-evidence/cuda126-nccl-normalized-repro-20261121.txt`. The normalized libraries are not byte-identical to an unmodified natural build, and this is single-rank evidence only.

### Optional CUDA 12.6 PyTorch build inputs (offline)

The sm_72 PyTorch source build takes two pinned, optional offline inputs. The launcher validates both fully before any board contact and refuses a mismatch instead of falling back to the network.

1. Build wheelhouse: the 30 build-environment wheels are pinned by filename, URL and SHA-256 in `scripts/llm/pytorch-cuda126-build-wheelhouse.tsv`.

```bash
python3 scripts/llm/verify_pytorch_build_inputs.py fetch DIR          # downloads and checks every SHA-256
python3 scripts/llm/verify_pytorch_build_inputs.py check-wheelhouse DIR
XAVIER_PYTORCH_WHEELHOUSE=DIR XAVIER_HOST=xavier bash scripts/llm/build_pytorch_cuda126.sh
```

The closure was verified on the board with uv 0.13.8: a fresh venv installed the 30 wheels with `--no-index`, `uv pip check` reported every package compatible, and the installed set equalled the pin exactly.

2. Source archive: a private tar of PyTorch `5c4886908584029761b579af026dcfb627c84070` with its 65 recursive submodules, pinned in the launcher by SHA-256 `c166473d26dd2baa21aff93633bc3747d8c446f82e704e79c6d8f5042c668a4b`.

```bash
XAVIER_PYTORCH_SOURCE_ARCHIVE=/abs/source-git.tar XAVIER_HOST=xavier bash scripts/llm/build_pytorch_cuda126.sh
```

The archive restored through `prepare_pytorch_cuda126_sources.sh` with exit 0 and both reviewed Kineto and NCCL patches, without GitHub access. With both offline inputs the launcher ran the source and build phases without network access on 2026-11-21, but that run was interrupted before the wheel phase (the board's Ethernet link dropped and a power cycle ended the build), so no wheel from the offline path has been validated yet. Keep the archive and wheelhouse outside the repository; they are private inputs, not release artifacts.

### Optional CUDA 12.6 GPU debugger

Build on a Linux builder with the ALARM builder image and pinned ALARM snapshot. Use a separate private workspace, not the default package repo. Obtain the [pinned NVIDIA Jetson debugger DEB](https://repo.download.nvidia.com/jetson/common/pool/main/n/nvidia-l4t-cudadebuggingsupport/nvidia-l4t-cudadebuggingsupport_12.6-34622040.0_arm64.deb), review its bundled EULA, and keep both the DEB and resulting package private.

```bash
# From xavier_os/ on the builder. Copy the DEB to $XB/dl/ before running the check.
export XB="$HOME/xavier-build/private-cuda126-debugger"
export ALARM_SNAPSHOT="$HOME/xavier-build/rootfs/alarm-snapshot"
lock/fetch.sh --check --dest "$XB/dl" --id '^nvidia-l4t-cudadebuggingsupport_12\.6-34622040\.0_arm64\.deb$'
NOREPO=1 SOURCE_DATE_EPOCH="$(cat lock/SOURCE_DATE_EPOCH)" scripts/build_packages.sh build cuda/cuda-debugger-12-6
```

Two builds using the same builder image and snapshot produced byte-identical `cuda-debugger-12-6-12.6.34622040.0-1-aarch64.pkg.tar.zst`; see `lock/artifacts.lock` for the digest. Verify the package hash, transfer it privately, and on an R36 Xavier with `cuda-toolkit-12-6` installed, run `sudo pacman -U /path/to/cuda-debugger-12-6-12.6.34622040.0-1-aarch64.pkg.tar.zst`. Capture before/after board snapshots. Use `xavier-cuda-12.6-gdb ./program` on the board, or run the guarded breakpoint test from the checkout root:

```bash
XAVIER_HOST=xavier bash scripts/llm/validate_cuda126_debugger.sh --installed
```

Removal is `sudo pacman -R cuda-debugger-12-6`; this package does not own or remove the toolkit. The backend stays off the global library path. See [build and installed evidence](../docs/status/cuda126-validation-queue.md#7-reusable-cuda-feature-coverage-and-129-comparison).

### Kernels (step 7)

```bash
make kernel-mainline KVER=6.18.63 PROFILE=boot     # E1/E2 kernel: Image + DTB tar and modules tar under $MAINLINE_WORK/out/6.18.63-boot/
make kernel-mainline KVER=6.18.63 PROFILE=gpu      # E3 kernel (release 6.18.63-xavier1-gpu at build time; as of 2026-11-13 the board runs -xavier3-gpu, built with XAVIER_LOCALVERSION=-xavier3, see kernel-mainline/MANIFEST.md 5f) + OOT nvgpu compute modules
make kernel-stage2                                  # 5.10.216 with tegra_defconfig + arch.config, signed
make kernel-stock                                   # rebuild of NVIDIA's stock tree (parity reference only, not shipped)
```

These are file targets: an existing artifact means "up to date" (delete it to force a rebuild; the recipes keep their own source/build trees below
`~/xavier-build/{kernel,mainline}`). A kernel is **not** installed by make: stage it with the Ansible role `xavier_boot` (`xavier_boot_kernels`, sha256-checked
against `lock/artifacts.lock` before extraction) or the older `stage_mainline_e1.sh`.

### New keys (module signing)

Every kernel embeds the public certificate of its module-signing key and every module is signed with it; the keys are generated once and live only on
the build host (`~/xavier-build/mainline/keys/modsign/xavier-module-signing.pem`, `~/xavier-build/kernel/keys/signing_key.pem`, mode 0600, never in git).
If they are lost or you rebuild on another machine, `make kernel-mainline` runs `build.sh keygen` **and prints a NOTE**. What changes: the certificate
fingerprint (`lock/inputs.lock` rows `modsign-*`), **every Image and module hash** (all `kernel-*` rows of `lock/artifacts.lock`), the `SHA_BOOT`/`SHA_MODS`
defaults of `scripts/usb/stage_mainline_e1.sh` and `xavier_boot_kernels` in your vars. What does not change: sources, config, behaviour. Old kernels signed
with the old key keep working on the board (the key only matters when building and loading *new* modules into a kernel that embeds the old certificate:
modules of a new key do NOT load into an old kernel and vice versa, so always stage a kernel and its modules together). After a key change: run the
recipe's `check-config`, update the fingerprints and hashes in `lock/`, commit.

## 3. The board path (steps 9-13)

`make flash-plan`, `make image-key`, `make nvme` print the exact commands with this machine's paths. Summary and the traps they encode:

1. **Flash** (`docs/setup/flash-playbook.md`): BSP R35.6.5 + sample rootfs (`make fetch-bsp`, hashes in `lock/inputs.lock`), `patch_bsp_openssh10.sh` on hosts with OpenSSH >= 10,
   `MKE2FS_CONFIG` from `make_mke2fs_conf.sh` so the flashed filesystem has no `metadata_csum_seed` (ADR 0007: UEFI would ignore extlinux), NVMe flash **without**
   `--external-only`. Physical: recovery mode (`lsusb` shows 0955:7019).
2. **Key**: `make packages rootfs stock-modules`, then `prepare_usb.sh --device /dev/sdX --rootfs $XB/rootfs-tree` (plan), then `--yes`. `stock-modules`
   builds the 5.10.216 module tar from the BSP supplements, so **no running board is needed** (before this pipeline the tar was pulled from the running board by
   `pull_board_inputs.sh`; the two differ only in depmod products). Then on the board: `apply_extlinux_label.sh add`, `stage_mainline_e1.sh stage|config`.
3. **NVMe**: boot the key (physical), `backup_ubuntu_rootfs.sh` (a record is REQUIRED by the next script even for the freshly flashed sample rootfs, which is much
   smaller than the 22.7 GB backup of the old system), `migrate_nvme_to_arch.sh plan|preflight|stage-boot|wipe-and-extract|fixup|verify`. The filesystem is never recreated (ADR 0011):
   the NVMe root becomes a clone of the key's rootfs, so identity (hostname, host key, user, machine-id) is the key's.
4. **Prove**: 10 cold/warm boots (`reboot_loop.sh`), `verify_nvme_arch.sh --cuda`, then `set-default primary`.

Untested alternative [not exercised]: flashing the Arch tarball directly as the flash rootfs instead of Ubuntu's sample rootfs would skip steps 10-12; nobody has tried it
and the BSP's `apply_binaries.sh`/`nv_tegra` assumptions about the rootfs are Debian-shaped.

## 4. Declarative configuration (step 14)

`xavier_os/ansible/` is the Ansible layer for the Arch system (ADR 0012: separate tree from the Ubuntu-era `ansible/`). Roles, idempotent, `--check`-aware:
`xavier_base` (hostname, locale, user, sudoers, zram, base services; password ssh is left as it is, reported as WARN), `xavier_network` (networkd profile, `10-eth0.link` MAC pin,
EMC pin overlay, rendered by `stage_mainline_e1.sh print`), `xavier_boot` (mainline extlinux labels via `apply_extlinux_label.sh`, nv-update-verifier, optional kernel staging),
`xavier_cuda` (CUDA 12.2 compat stack from the local `[xavier-os]` repo), `xavier_omarchy` (`install_omarchy_desktop.sh`, previewed with `--dry-run` in check mode),
`xavier_validate` (ships and runs `xavier-validate`).

```bash
cd xavier_os/ansible
pip install -r requirements.txt            # ansible-core 2.19.11 + ansible-lint 26.11.0 (venv recommended)
printf 'xavier_authorized_keys:\n  - %s\n' "$(cat <BOARD_KEY>.pub)" > local.yml     # local.yml is not committed
ansible-playbook site.yml -e @local.yml --check --diff        # what would change
ansible-playbook site.yml -e @local.yml                       # converge
ansible-playbook site.yml -e @local.yml --tags cuda           # one role
```

Variables: board facts in `group_vars/all.yml`; role knobs in `roles/*/defaults/main.yml` (each commented). `make ansible-check` = syntax check of every playbook + ansible-lint;
`make ansible-test` = the container test below.

### Testing the roles without the board

`ansible/test/container-test.sh` (on the builder; `CT_CPUS=2` limits the container, default 1; ~30-45 min under qemu) starts an aarch64 Arch container from the same builder image, installs the ansible-core pinned in `ansible/requirements.txt` into a venv (the other tools are rolling ALARM), and runs `site.yml` with
`-c local`: check mode, apply, apply again (must change nothing), check again (must report no drift); it also proves the network overlay equals `stage_mainline_e1.sh config --root`
byte for byte, applies the mainline extlinux labels to a fixture `extlinux.conf`, and stages the real mainline kernel artifacts. **Not covered by the container**: systemd units (hostname,
enabling services, `nv-update-verifier`), the GPU, the real Omarchy install and `xavier-validate` (needs the board). These run only on the board, in check mode first.

## 5. Validate (step 15)

`make validate` copies `xavier_os/validate/` (owner: BaseValidation) to the board and runs `xavier-validate --profile auto` as root; it is read only. Run it after every
kernel, package or rootfs change; the JSON result of the Ansible role is kept in `/var/lib/xavier-os/validate/last.json`.

### Deploy rebuilt packages to a running board (no reboot)

Used 2026-11-13 for the `l4t` pkgrel 2 set (report 20 section 5.1). It is the route `scripts/omarchy/install_omarchy_desktop.sh` (`local_repo()`) already uses: the board pulls from `file:///var/lib/xavier-repo`, there is no other repo.

```bash
# builder: only files whose sha256 matches lock/artifacts.lock; copy them to the board
# board (sudo):
install -m 644 <pkg>.pkg.tar.zst /var/lib/xavier-repo/
(cd /var/lib/xavier-repo && repo-add -q xavier-os.db.tar.zst <pkgs> \
  && { sha256sum -- *.pkg.tar.*; sha256sum -- xavier-os.db.tar.zst xavier-os.files.tar.zst; } > SHA256SUMS && chmod 644 *)
install -m 644 /var/lib/xavier-repo/xavier-os.db.tar.zst /var/lib/pacman/sync/xavier-os.db   # refresh only this db: no -Sy, so core/extra stay as they are
pacman -U --noconfirm --needed /var/lib/xavier-repo/<pkg>.pkg.tar.zst ...                     # only the xavier-os packages whose content changed
```

Never `pacman -Syu` (full or partial) and never touch kernel, `linux`, hyprland or cuda packages this way. Compare content first with `lock/pkg-content-diff.sh <installed-build> <new-build>` (ignores mtime and owner): a pkgrel bump with identical content only needs the repo and `packages-base.lock` updated. Then `make validate` and `pacman -Qk <our packages>`.
Not done by this route: `omarchy-desktop` (built with `LIVE_UPGRADE=1`, report 20 G13) and anything that needs a reboot.

## 6. Monthly bump (kernel and ALARM)

See report 20 section 7 for the full procedure; in short: (1) kernel: change `KVER` pins in `kernel-mainline/versions.env`, fetch + hash, rebuild with the same key, `lock-inputs`, update `artifacts.lock`, boot-test on a spare label, never replace `primary`; (2) ALARM: re-run
`make lock-packages ROOTFS=<new tree>` after a `make rootfs SNAPSHOT=0` (live mirror), then `make alarm-snapshot` for the new lock; bump `lock/SOURCE_DATE_EPOCH`; (3) `make repro-check WHAT=packages`.

## 7. Rollback summary

| You did | Undo |
|---|---|
| any `make` target on the builder | `make clean`, delete the work dirs; nothing on the board changed |
| wrote the key | reformat it; the board still boots stock/Ubuntu by default |
| added extlinux labels | `apply_extlinux_label.sh remove [--target T]` (marker-delimited, backups next to the file) |
| migrated the NVMe | `migrate_nvme_to_arch.sh rollback --boot-only` or `--full` from the key |
| ran an Ansible role | re-run with the previous variables; `remove_omarchy_desktop.sh`; `stage_mainline_e1.sh unconfig` for the overlay; backups `*.xavier-orig` next to extlinux |
| staged a kernel | delete `/boot/omarchy/mainline-<KVER>` and `/usr/lib/modules/<krel>` (nothing else references them) and the label |
| deployed rebuilt packages to the board | `sudo pacman -U /var/lib/xavier-repo/<old-file>` (the previous files stay in the repo directory; the l4t -1 files are still there); never `-Syu` |
