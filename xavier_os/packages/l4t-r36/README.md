# l4t-r36: the R36.5 userland for the E3 kernel (`6.18.63-xavier1-gpu`; as of 2026-11-13 every `*-gpu` kernel incl. the DEFAULT `-xavier3-gpu` uses it), next to the R35 one

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Why: the out-of-tree `nvgpu`/`nvmap`/`host1x` modules on the mainline gpu-profile kernel are NVIDIA's **R36.5** driver; its ioctl ABI is not the R35.6.5 one that
`../l4t` ships for the stock 5.10 kernel (`docs/research/omarchy-port/13-board-probe-x1.md`: four request codes changed size, `NVGPU_GPU_IOCTL_OPEN_TSG`,
`NVGPU_IOCTL_CHANNEL_SETUP_BIND`, `NVMAP_IOC_ALLOC`, `NVMAP_IOC_QUERY_HEAP_PARAMS`; report 21 section 4 re-checked them against the R36.5.2 libraries).
So E3 boots the new kernel with the R36.5.2 UMD, while `primary` (stock kernel, serial-menu only since 2026-11-12; the DEFAULT is the `*-gpu` L4 label) keeps R35. Report: `docs/research/omarchy-port/21-e3-prep.md`.

| package (dir) | contents | depends |
|---|---|---|
| `l4t-r36-core` (`l4t-r36/`) | everything of `nvidia-l4t-core`'s `usr/lib/aarch64-linux-gnu/nvidia/` except its `ld.so.conf`: `libnvrm_{gpu,mem,host1x,sync,chip,stream,surface}`, `libnvos`, `libnvsocsys`, `libnvsciipc`, `libnvtegrahv`, `libnvidia-rmapi-tegra`, DLA/PVA/nvgov/nvphs libs | `glibc gcc-libs libglvnd` |
| `l4t-r36-cuda` | `nvidia-l4t-cuda`: `libcuda.so.1(.1)` (R36.5.2, CUDA 12.6 driver), `libnvcucompat`, `libnvcudla` | `l4t-r36-core l4t-r36-3d-core` |
| `l4t-r36-3d-core` | the CUDA subset of `nvidia-l4t-3d-core` (`libnvidia-ptxjitcompiler`, `libnvidia-nvvm`, `libnvidia-rtcore`, `libnvidia-gpucomp`); the other ~150 MB (GL/EGL/Vulkan) is not packaged (E4) | `l4t-r36-core l4t-firmware` |
| `l4t-r36-jetson-cuda-runtime` | meta: the three above + `xavier-userland-select` + the R35 `l4t-firmware` (gv11b blobs) | |
| `xavier-userland-select` (`xavier-userland-select/`) | per-boot selector (`/etc/ld.so.conf.d/00-xavier-userland.conf` symlink, `/usr/local/cuda` symlink), `xavier-cuda-env`, `/etc/profile.d/xavier-userland.sh`, `/etc/xavier/userland.conf`; since 1.1.0 the GPU clock cap (`xavier-gpu-cap`, `xavier-gpu-cap.service`, udev rule, `/etc/xavier/gpu-cap.conf`); 1.2.0 makes CUDA 12.6 the default on R36 boots (ADR 0024) | `glibc sh` |
| `cuda-compat-12-6` (`cuda-compat-12-6/`) | NVIDIA `cuda-compat-12-6` 12.6.36890662 (common apt feed) in `/usr/local/cuda-12.6/compat`: **optional A/B** libcuda for the R36.5.2 libs | `l4t-r36-core` |
| `cuda-compat-12-9` | the CUDA 12.9 redist `cuda_compat` 12.9.40580548 in `/usr/local/cuda-12.9/compat`: optional A/B | `l4t-r36-core` |

GV11B firmware: reused from the R35 `l4t-firmware` 35.6.5 (t194 feed). The R36.5.2 t234 `nvidia-l4t-firmware` has no `gv11b/`/`tegra19x` blobs (checked). cuBLAS: reused
from `../cuda` (`cuda-cublas-12-2` 12.2.5.6). Jetson cuBLAS 12.6.1.4 also contains sm_72 and passed staged tests; 12.6.4.1 fails on Xavier ([report](../../../docs/research/omarchy-port/37-cuda-126-native.md)).

## How the two userlands coexist

R36 files live only under `/usr/lib/aarch64-linux-gnu/nvidia/`; R35 stays in `.../tegra/` (nothing is shipped on top of an R35 file: not the deb's `tegra -> nvidia` symlink, not
`libcuda.so`, `libnvcucompat.so`, `libnvcudla.so`, `ld.so.conf.d/nvidia-tegra.conf`, `nv_tegra_release`, `nvphsd`; the container test proves `pacman -U` raises no file conflict).
Installing the packages changes nothing for the running system: no `ld.so.conf.d` entry points to `nvidia/` and `ld.so.cache` is byte-identical.

`xavier-userland-select.service` (oneshot, `Before=sysinit.target`, after `local-fs.target`) decides once per boot:

* kernel release matching `R36_KERNEL_GLOB` (`/etc/xavier/userland.conf`, default `*-gpu`) -> symlink `/etc/ld.so.conf.d/00-xavier-userland.conf` -> `/usr/share/xavier/userland/r36.conf`
  (`/usr/lib/aarch64-linux-gnu/nvidia`), `ldconfig` once. `00-` sorts before `nvidia-tegra.conf` and glibc lists same-soname entries in conf order, so `libnvrm_*`/`libcuda.so.1` resolve to `nvidia/`
  (measured in the ALARM aarch64 container with glibc 2.43, report 21 section 5);
* any other kernel (stock 5.10, `-xavier1` display kernels L1/L2) -> the symlink is removed again, `ldconfig` only if the cache differs; R35 as before;
* override on the kernel command line: `xavier.userland=r35|r36`; if `l4t-r36-core` is missing the choice falls back to r35; it never fails the boot and never touches a foreign file;
* state is written to `/run/xavier/userland` (read by `xavier-cuda-env` and the profile snippet);
* `/usr/local/cuda` is a convenience symlink owned by the selector: `/usr/local/cuda-12.6` on an R36 boot when 12.6 is installed (ADR 0024),
  `/usr/local/cuda-12.2` on an R35 boot or when 12.6 is absent. A real directory is never replaced.

`xavier-cuda-env CMD...` replaces `cuda-12.2-env` on R36 boots: `cuda-12.2-env` and `/etc/profile.d/cuda-12.2.sh` (packages `cuda`) prepend the R35-paired `/usr/local/cuda-12.2/compat`
unconditionally, which would put a libcuda built for R35 on top of the R36 `libnvrm_*`. On R35 boots it just execs `cuda-12.2-env`. On R36 boots with `cuda-toolkit-12-6` installed the
default is CUDA 12.6 (ADR 0024): the profile and `xavier-cuda-env` set `CUDA_HOME=/usr/local/cuda-12.6`, `LD_LIBRARY_PATH` to the 12.6 `lib64` and the R36 `nvidia/` driver directory,
and the 12.6 nvcc host flags; `xavier-cuda-env --cuda 12.2` is the escape hatch. Without 12.6 the 12.2-on-R36 behaviour remains: the profile strips every `/usr/local/cuda-*/compat`
entry and keeps the 12.2 `lib64`. `R36_CUDA_COMPAT=native|12.6|12.9` in `userland.conf` chooses which libcuda the R36 boot uses (`native` = the R36.5.2 one in `nvidia/`).

## GPU clock cap (`xavier-userland-select` 1.1.0, report 24)

The stock board runs `nvpmodel` mode 7 `MODE_15W_DESKTOP` (GPU min 318.75 MHz, max 670 MHz; `jetson_clocks --show` reports the OPP step 675750000). The mainline kernel has no `nvpmodel`, and
the OOT nvgpu's `nvhost_podgov` governor exposes the whole OPP range (114.75 MHz .. 1377 MHz on the devfreq node `17000000.gpu`; MAXN is not approved), so the cap is applied by us:

| file | role |
|---|---|
| `/usr/bin/xavier-gpu-cap` | POSIX sh, `apply` (default) / `status`, `--dry-run`: writes `max_freq` then `min_freq` of `/sys/class/devfreq/17000000.gpu` from `/etc/xavier/gpu-cap.conf` and reads both back (non-zero exit if the kernel did not take the value); inert on kernels that do not match `*-gpu`, exits 0 when the node does not exist (GPU modules not loaded). Test hooks `XAVIER_ETC`, `XAVIER_UNAME_R`, `XAVIER_DEVFREQ` |
| `xavier-gpu-cap.service` | oneshot, `ConditionKernelVersion=*-gpu`, `After=xavier-gpu-load.service`; pulled in by the udev rule |
| `62-xavier-gpu-cap.rules` | `SUBSYSTEM=="devfreq", KERNEL=="17000000.gpu", ACTION=="add"` starts the service, so the cap is set the moment nvgpu registers its devfreq device (also after a manual `modprobe`), not by boot order |
| `/etc/xavier/gpu-cap.conf` (backup file) | `GPU_CAP=yes`, `GPU_MIN_HZ=318750000`, `GPU_MAX_HZ=675750000`, `GPU_DEVFREQ=17000000.gpu`; `GPU_CAP=no` disables it (not approved for MAXN) |

The EMC is already pinned to 1331 MHz on every `*xavier*` kernel by the E2 `xavier-emc-pin` overlay (`stage_mainline_e1.sh config`), so nothing is added for it. The CPU is not capped. Fixture test:
`test/test-gpu-cap.sh` (28 checks: apply/status/dry-run, inert paths, read-back failure, conf overrides, PKGBUILD sha256 pins).

## Build (the build host or any Linux host with docker; sources are fetched from NVIDIA and sha256-verified by makepkg)

```
export XB=$HOME/xavier-build/e3prep/xb                  # dl/ = SRCDEST, repo/ = output
cd xavier_os/scripts
for d in l4t-r36/l4t-r36 l4t-r36/cuda-compat-12-6 l4t-r36/cuda-compat-12-9 l4t-r36/xavier-userland-select; do
  XB=$XB CPUS=3 JOBS=2 MEM=6g NOREPO=1 SOURCE_DATE_EPOCH=1784246400 nice -n 19 ./build_packages.sh build "$d"
done
```

The PKGBUILDs have no makedepends (the build image's `bsdtar` is part of pacman) and extract only what they ship. `packages/l4t-r36/test/container-test.sh PKGDIR [R35DIR]` is the
install/coexistence test (qemu aarch64 container: full upgrade, R35 userland install, R36 install, selector scenarios with the real `ldconfig`, `pacman -Qk`, `namcap`, removal).

## Install (board, `stage_mainline_e3.sh pkgs`)

`stage_mainline_e3.sh pkgs --pkgdir DIR` (E4: `stage_mainline_e4.sh pkgs`, same five packages with `xavier-userland-select` 1.1.0) verifies the sha256 pins of the five installed packages (`l4t-r36-core`, `-cuda`, `-3d-core`, `-jetson-cuda-runtime`, `xavier-userland-select`),
installs them with one `pacman -U`, and reports what the selector would choose on the stock and on the gpu kernel; `--compat 12.6|12.9|both` adds the optional compat packages.
Remove with `unpkgs` (the selector's `pre_remove` takes the symlink out and refreshes the cache).

## Licence and what is not validated

The debs are NVIDIA proprietary (`LicenseRef-NVIDIA-L4T`, no redistribution): **no blob is ever committed**, built packages stay on the private the build host repo; `inputs.lock` carries URL + sha256 only
(`xavier_os/lock/`; rows proposed in report 21 section 9). NVIDIA's licence texts of each deb are installed under `/usr/share/licenses/<pkg>/`.
Everything here is validated off-board only (file layout, conflicts, loader resolution with the real `ldconfig`, reversibility). That the R36.5.2 UMD works on the OOT R36.5 KMD on this DTB,
and whether `/dev/nvhost-ctrl` or `nvidia.ko` is needed, can only be decided on the board (E3).
