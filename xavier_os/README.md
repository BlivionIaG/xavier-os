# xavier_os: Arch Linux ARM userland for the Jetson AGX Xavier

Goal (docs/research/omarchy-port/00-*.md, MasterPlanner): an Omarchy-style OS on the AGX Xavier
(Tegra194, sm_72) with **Arch Linux ARM userland on the unchanged NVIDIA L4T R35.6.5 boot chain and
5.10.216-tegra kernel family**, NVIDIA's L4T userland repackaged as pacman packages and CUDA 12.2
(+ `cuda-compat-12-2`) packaged by us. Omarchy is layered on top as a headless "Omarchy-lite"
(GPU Hyprland is not feasible on L4T 5.10, report 04).

This directory is the *build system*. Nothing here changes the board's boot chain, kernel, UEFI
variables, nvpmodel, clocks, partitions or the existing rootfs.

## Layout

| Path | Owner | What |
|---|---|---|
| `packages/l4t/` | RootfsPackager | One split PKGBUILD (`pkgbase=l4t`): `l4t-core l4t-cuda l4t-3d-core l4t-3d-core-gl l4t-firmware l4t-init l4t-nvpmodel l4t-nvfancontrol l4t-tools l4t-jetson-cuda-runtime` from NVIDIA's 35.6.5 debs (+ our units) |
| `packages/cuda/cuda-compat-12-2/` | RootfsPackager | NVIDIA's CUDA 12.2 forward-compat `libcuda` |
| `packages/cuda/cuda-toolkit-12-2/` | RootfsPackager | Split toolkit: `cuda-runtime-12-2 cuda-cublas-12-2 cuda-math-libs-12-2 cuda-nvcc-12-2 cuda-dev-12-2 cuda-cublas-dev-12-2 cuda-math-libs-dev-12-2 cuda-tools-12-2` + meta `cuda-toolkit-12-2` |
| `packages/cuda/cuda-toolkit-12-6/` | RootfsPackager | Native CUDA 12.6.3 toolkit for the R36 userland (default on `*-gpu` boots, ADR 0024) + `xavier-cuda-12.6-env` |
| `packages/cuda/cuda-host-headers-2-35/` | RootfsPackager | glibc 2.35 headers for nvcc 12.6 (the board's glibc 2.43 headers trip the 12.6 front end) |
| `packages/cuda/gcc12/` | RootfsPackager | Host compiler for nvcc 12.2/12.6: GCC 12.3.0 repackaged from Ubuntu 22.04 arm64 debs (ALARM has no gcc12) |
| `packages/omarchy/` | OmarchyLayer | Omarchy platform package(s) (not touched here) |
| `kernel/` | KernelBuild | Kernel build recipe/fragments (not touched here) |
| `scripts/build_packages.sh` | RootfsPackager | Builds the PKGBUILDs in an ALARM aarch64 container, maintains the local repo |
| `scripts/build_rootfs.sh` | RootfsPackager | Assembles the rootfs directory (idempotent) |
| `scripts/verify_packages.sh` | RootfsPackager | Off-board install/ldd/nvcc check of the repo in a throw-away container |
| `scripts/alarm_enter.sh`, `scripts/phase_a_tests.sh`, `scripts/push_rootfs.sh` | RootfsPackager | Phase A: copy the rootfs to the board, enter it (nspawn or unshare+chroot) and test CUDA |
| `scripts/pkg_index.py` | RootfsPackager | Looks up .deb URL/size/sha256 in NVIDIA's apt `Packages` indexes (to bump versions) |

## Package design (short)

* **No network, no maintainer scripts at package build time**: sources (NVIDIA debs) are fetched into
  `SRCDEST` and verified against the sha256 from NVIDIA's apt `Packages` index (feeds
  `repo.download.nvidia.com/jetson/t194/r35.6` and `developer.download.nvidia.com/compute/cuda/repos/ubuntu2004/arm64`);
  `build()`/`package()` only run `bsdtar` + `install`. Debian `preinst`/`postinst` (checks, `modprobe mtdblock`, boot-firmware
  writes) are dropped on purpose; their useful parts are expressed as pacman files (sysusers, tmpfiles, ld.so.conf.d).
* **Ubuntu glue is not carried**: `nv.service`/`nv.sh` (dpkg probing), `nvzramconfig` (use `zram-generator`),
  `nvgetty`, usb-device-mode, `nv-l4t-bootloader-config` (needs dpkg/lsblk/partx). The UEFI "mark boot good" duty is
  `nv-update-verifier.service` = `nvbootctrl verify` (what `nv-l4t-bootloader-config.sh -v` ends up calling, line 996;
  ADR 0003). `nvbootctrl`'s updater siblings (`nv_update_engine`, `nv_bootloader_payload_updater`, `nv-update-extlinux`,
  `nv_part_update`) are **deliberately not packaged**; `nvidia-l4t-bootloader` and kernel postinsts must never be repacked.
* `/usr/lib/aarch64-linux-gnu/tegra` is on the ld cache via `/etc/ld.so.conf.d/nvidia-tegra.conf` (Debian multiarch dir name kept:
  NVIDIA's units and libs hard-code it). NVIDIA's own `tegra/libdrm.so.2` is parked in `tegra/nvidia-libdrm/` so it cannot
  shadow Arch's libdrm; `tegra-egl` is not on the global ld path (Mesa/libglvnd name collisions).
* **CUDA 12.2** stays under NVIDIA's absolute prefix `/usr/local/cuda-12.2` (matches the Ubuntu install and the board's bind-mount
  path). `cuda-compat-12-2` is **not** in `ld.so.conf.d` (it would shadow the stock L4T libcuda system-wide); `/etc/profile.d/cuda-12.2.sh`
  and `cuda-12.2-env CMD...` (units/cron) prepend `compat` + `lib64`. On the R35 stock kernel this is the default toolkit.
  `cuda-nvcc-12-2` ships `/etc/profile.d/cuda-12.2-nvcc.sh` (`NVCC_APPEND_FLAGS=-ccbin /usr/bin/g++-12` [nvcc ignores `NVCC_CCBIN`], `CUDAHOSTCXX`, `CUDAARCHS=72`) and a `sed`
  fix for glibc >= 2.41 (`rsqrt/sinpi/cospi` noexcept) in `crt/math_functions.h`.
* **CUDA 12.6** lives under `/usr/local/cuda-12.6` and is the default on R36 (`*-gpu`) boots when installed (ADR 0024):
  `xavier-userland-select` points `/usr/local/cuda` and the login profile at it, and `xavier-cuda-env` dispatches to
  `xavier-cuda-12.6-env`; `xavier-cuda-env --cuda 12.2` stays the escape hatch. `cuda-host-headers-2-35` supplies the
  glibc 2.35 headers nvcc 12.6 needs.
* **gcc12**: nvcc 12.2 only works with host gcc <= 12 (`host_config.h:143`), and `-allow-unsupported-compiler` with ALARM's gcc 16.1.1 fails
  in the headers (`0.0bf16`, `_Float32` undefined). ALARM has no `gcc12`, so `packages/cuda/gcc12` repackages Ubuntu jammy's GCC 12.3.0 debs
  (C/C++; Debian-multiarch directories `/usr/lib/gcc/aarch64-linux-gnu/12`, `/usr/include/c++/12`; `/usr/bin/{gcc,g++,cpp}-12`).
  Building 12.x from source was started first and abandoned (slow under qemu, untested bootstrap with gcc 16).
* **glibc 2.43 vs nvcc**: `<bits/math-vector.h>` (glibc >= 2.38, aarch64) typedefs ACLE builtin types that nvcc's EDG front end does not know.
  `cuda-nvcc-12-2` ships `include/xavier-shim/bits/math-vector.h` (only the empty libmvec stubs) and puts it first in `nvcc.profile` `INCLUDES`.
* The NVIDIA binaries are **not redistributable**: keep the repo private (never push `repo/` anywhere public).

## Build (on the build host or any docker host with qemu-user aarch64 binfmt)

```bash
# once: sync this tree to the build host, then
export XB=~/xavier-build/rootfs                      # dl/ + repo/ live here
xavier_os/scripts/build_packages.sh image            # ALARM tarball (md5 + gpg checked) -> builder image
xavier_os/scripts/build_packages.sh build l4t cuda/cuda-compat-12-2 cuda/cuda-toolkit-12-2 cuda/gcc12 cuda/cuda-host-headers-2-35 cuda/cuda-toolkit-12-6
xavier_os/scripts/verify_packages.sh                 # pacman -S the stack, -Qkk, ldd, nvcc sm_72 compile
SSH_PUBKEY_FILE=<YOUR_PUBKEY>.pub xavier_os/scripts/build_rootfs.sh --tar   # -> $XB/rootfs-tree (+ tar.zst)
```

`build_rootfs.sh` is idempotent (a stamp over tarball, repo checksums, script and settings decides whether to rebuild).
It: extracts the ALARM tarball, initialises/populates the pacman keyring offline, drops ALARM's kernel/u-boot, installs
`l4t-jetson-cuda-runtime cuda-toolkit-12-2 cuda-toolkit-12-6 cuda-host-headers-2-35 gcc12` + a base set from the local repo, writes machine config
(hostname `<BOARD_HOST>`, user `<USER>` (locked password, key-only ssh, `authorized_keys` placeholder unless
`SSH_PUBKEY_FILE` is given), networkd DHCP, zram-generator, `serial-getty@ttyTCU0`), removes ALARM's default `alarm`/`root`
passwords and calls an optional `OMARCHY_HOOK` (OmarchyLayer's installer) inside the chroot. **No secrets are written.**
The local repo is copied to `/var/lib/xavier-repo` and registered as `[xavier-os]` in the target `pacman.conf`.

## Phase A: prove CUDA in the Arch rootfs (unshare+chroot) on the running board (no boot changes)

Gate (shared board): do not start while `pgrep -af "llama-bench|llama-server|cmake|nvcc|cc1plus|docker run"` shows
another agent's job. All board writes go under `/srv/alarm` only.

```bash
# 1. copy: one rsync via the operator's forwarded ssh agent (refuses while the board is busy)
xavier_os/scripts/push_rootfs.sh                       # -> /srv/alarm/root on the board
# 2. enter + test (RUNNER=unshare default = works; RUNNER=nspawn uses the nspawn 245 extracted into /srv/alarm/host-tools but
#    its device cgroup hides /dev/nv*: cuInit returns 100, see 06)
scp xavier_os/scripts/{alarm_enter.sh,phase_a_tests.sh} xavier:/srv/alarm/
ssh xavier 'sudo cp /srv/alarm/phase_a_tests.sh /srv/alarm/root/root/ && /srv/alarm/alarm_enter.sh -- bash -lc /root/phase_a_tests.sh'
```

**Status (2026-11-11): Phase A PASSED** with unshare+chroot: `cuInit`=0 / `cuDriverGetVersion`=12020 (compat), `deviceQuery`, vector add and cuBLAS SGEMM built in the rootfs
with packaged nvcc 12.2 + gcc 12 at sm_72, and `llama-bench` Qwen3-8B Q4_K_M within 0.3 % of the host (tg128 9.04, pp512 151 at `-fa 1`, MODE_15W_DESKTOP).
Details, failures (nspawn cuInit=100) and artifact hashes: `docs/research/omarchy-port/06-phase-a-results.md`.


**Rollback = `sudo rm -rf /srv/alarm`**. Nothing else on the
board was written; the nspawn scope disappears with the process.

## Known issues / caveats

* ALARM is rolling: `systemd` in the rootfs is far newer than 5.10 supports as an init (systemd's baseline moves to
  Linux >= 5.14-ish, see report 03 §3 item 5). Phase A does **not** boot it (nspawn without `--boot`); a real boot needs a pinned
  `systemd` or the newer-kernel track (report 05).
* `cuda-compat-12-2` only works while the kernel driver is 35.x (user-mode forward compatibility).
* No cuDNN/TensorRT for CUDA 12 on JetPack 5 (report 03 §1.3.4): llama.cpp (cuBLAS) is the target workload.
