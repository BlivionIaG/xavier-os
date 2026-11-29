# STATUS: M2 NVK over nvgpu (`nvkmd_nvgpu`), series 1 (WP0-WP2)

Date: 2026-11-11. Host: the build host (x86_64 Fedora 44, docker), all work under `~/xavier-build/nvknvgpu/`
(`nice -n 19`, docker `--cpus 4 --memory 8g` for builds, `--cpus 2` for tests). **No board access**: nothing
was run against `/dev/nvgpu/*`. Design: `DESIGN.md`. Board-side plan: `test/BOARD-TEST-PLAN.md`.

## What exists

| Item | Location | State |
|---|---|---|
| Design, mapping, work packages, risks, licensing | `DESIGN.md` | written |
| Patch series (4 patches, unsubmitted, MIT, no Signed-off-by) | `patches/0001..0004-*.patch` | applies cleanly with `git am` to Mesa `main` @ `99c1fd04581c987459fd3b785b13d4d05d433915` **and** to tag `mesa-26.3.0`; compiles (aarch64 cross) |
| Build recipe (Docker builder, host tools, meson cross file, scripts) | `build/` | used for every number below |
| ABI header check vs the measured CUDA ioctl trace | `test/abi-check.c` | passes (x86 native + aarch64 qemu) |
| Mock kernel (LD_PRELOAD), smoke test, Vulkan enumeration client, runner | `test/mock/nvgpu-mock.c`, `test/nvgpu-smoke.c`, `test/vk-enum.c`, `test/run-mock-tests.sh` | pass against the mock; **mock is a test double, not hardware** |
| Board test plan, ICD json, expectations | `test/BOARD-TEST-PLAN.md` | written, not run |

Implemented in the backend: pdev (open/characteristics/TPC masks/`nv_device_info`/enumeration hook), dev
(nvmap, unified-VA AS, VA window reservation, nvmap-dialect probe, GPU timestamp), mem (nvmap alloc/GET_FD,
mmap, zeroed, cached/coherent map flags, cache sync), va (MAP_BUFFER_EX/UNMAP_BUFFER bookkeeping).
Explicit `VK_ERROR_INITIALIZATION_FAILED` + `MESA: error: nvkmd_nvgpu: not implemented: ...` (no silent stubs):
`create_ctx` (all of command submission), sparse VA, replay/fixed VA, tiled alloc, dma-buf import,
bind-over-existing-mapping, partial unbind.

## Versions

* Mesa base: `main` `99c1fd04581c987459fd3b785b13d4d05d433915` ("util: keep the finish barrier alive until all
  workers return", 2026-11-11, VERSION 27.0.0-devel). `src/nouveau/vulkan/nvkmd/` is identical in `mesa-26.3.0`
  (`0a6fa60abb7` is the 26.3.0 commit the patches were applied on).
* Builder: `xavier-nvk-builder:trixie` (Debian 13): meson 1.7.0, rustc 1.85.1, bindgen 0.71.1, cbindgen 0.29.4
  (installed with `cargo install`, Mesa main needs >= 0.28), aarch64-linux-gnu-gcc 14.2.0, LLVM 19 (host tools only).
* Mesa options: `-Dvulkan-drivers=nouveau -Dllvm=disabled -Dplatforms=x11,wayland -Dbuildtype=release -Dnvk-nvgpu=true`
  (the baseline uses the same without `-Dnvk-nvgpu`).

## Commands (exactly what was run)

```
# builder image (once): docker build -t xavier-nvk-builder:trixie xavier_os/gpu-open/nvk-nvgpu/build/
cd ~/xavier-build/nvknvgpu/recipe
./run.sh host-tools                                        # native mesa_clc + vtn_bindgen2   (394 targets, ok)
MESA_DIR=mesa BUILD_TAG=baseline ./run.sh cross            # unmodified main                   (1427 targets, ok)
MESA_DIR=mesa-verify BUILD_TAG=verify ./run.sh cross -Dnvk-nvgpu=true   # main + patches/0001-0004 (1432 targets)
MESA_DIR=mesa-verify BUILD_TAG=verify ./run.sh target src/nouveau/vulkan/test_nvkmd_nvgpu
B=~/xavier-build/nvknvgpu INST=$B/work/install-verify TB=$B/work/build-verify/src/nouveau/vulkan sh test/run-mock-tests.sh
```

Patch verification (`git am` of the four patches onto a clean checkout of each base): both succeed.

## Artifacts and checksums (on the build host, `~/xavier-build/nvknvgpu/work/`)

| Artifact | sha256 | size |
|---|---|---|
| `install-baseline/usr/lib/libvulkan_nouveau.so` (unmodified Mesa main, aarch64) | `93b16a341a6485390984cd11a033c8f47783ec9864db700696077a16dbebff99` | 23577512 |
| `install-verify/usr/lib/libvulkan_nouveau.so` (**main + patches 1-4, `-Dnvk-nvgpu=true`**) | `4f3237c5f6f4419b77df03d2cf349b2c197ccb3a54e508ec79bd74e27cf63de0` | 23580600 |

Both: `ELF 64-bit LSB shared object, ARM aarch64, dynamically linked, with debug_info, not stripped`;
`NEEDED`: libdrm, libelf, libz, libzstd, libxcb*, libX11-xcb, libwayland-client, libexpat, libstdc++, libm,
libgcc_s, libc; requires **GLIBC_2.39** (`objdump -T`) so it cannot run on the stock Ubuntu 20.04/22.04 userland
(see `test/BOARD-TEST-PLAN.md`). ICD manifest from the same build:
`install-verify/usr/share/vulkan/icd.d/nouveau_icd.armv8.json`.
The baseline and patched builds contain NAK (Rust) and the SM 7.x compiler; `-Dnvk-nvgpu` off yields the
nouveau-only driver, unchanged.

## Verification results (all on the build host, aarch64 binaries under `qemu-aarch64-static`, against the mock)

1. `test/abi-check.c`: 24 measured request codes (R35.6.5 CUDA trace), 4 R36.5/R39 variants, 1 derived code and
   13 struct sizes (incl. 312-byte characteristics, 80/104-byte SETUP_BIND) hold as `_Static_assert`s: pass
   (x86-64 native and aarch64).
2. `test/nvgpu-smoke.c`, dialects r35 / r36 / r39, 3 rounds each: `RESULT PASS: 0 failure(s)`, 73 PASS lines
   per run, no fd leak, mock reports 0 live mappings/handles/reservations at exit.
3. `test_nvkmd_nvgpu` (the backend through the nvkmd API; built from the patched tree), dialects r35/r36/r39:
   `RESULT PASS`, 31 PASS lines each, 0 leaked GPU mappings/nvmap handles: pdev fields (SOC, 0x15b, sm 72, 2 MP/TPC,
   64 warps, classes C3C0/C397/C3B5), VA window `[0x100000000, 0x1100000000)`, timestamp, mapped alloc, zeroing,
   cache sync, partial bind, rebind, unbind, 96 stress allocations with alignment, explicit-failure paths.
4. Vulkan through the real loader (`vk-enum`, `VK_ICD_FILENAMES` to the patched ICD, mock `r35`/`r36`):
   `vkCreateInstance` ok, 1 physical device `NVIDIA Tegra Xavier (NVK GV11B)`, `INTEGRATED_GPU`, `deviceID 0x15b`,
   `driverName NVK`, heap DEVICE_LOCAL, types {HOST_CACHED, HOST_COHERENT}, one queue family `0xf`;
   `vkCreateDevice` -> `VK_ERROR_INITIALIZATION_FAILED` with
   `MESA: error: nvkmd_nvgpu: not implemented: command submission ...`. Negative cases: no nvgpu node, wrong chip
   (warning printed), without `NVK_I_WANT_A_BROKEN_VULKAN_DRIVER` -> no device; ALLOC_SPACE failing above 8 GiB ->
   the window halving loop settles at 8 GiB. The unmodified baseline ICD in the same container returns
   `VK_ERROR_INITIALIZATION_FAILED` from `vkEnumeratePhysicalDevices` (no `/dev/dri` in the container), i.e.
   the fall-through to DRM probing behaves as before.

What this does **not** prove: anything about real nvgpu/nvmap behaviour (flag validity, cache coherency, kernel
rejections), GPU execution, R36/R39 kernels (only modelled by the mock from the diffs). Kernel-side preconditions
were cross-read in R35 source (`os/linux/vm.c`, `ioctl_as.c`): MAP_BUFFER_EX requires bit 8 `DIRECT_KIND_CTRL`,
fixed mappings must lie inside an `ALLOC_SPACE` reservation, an RW map of a read-only dma-buf is refused.

## Blocked / not done

* Board validation (N1/N2) and everything beyond: board offline, owned by other agents.
* ctx/submission/sync (WP3/WP4), sparse/replay, dma-buf import/export, partial unbind/REMAP, copy queue, WSI: specified in
  `DESIGN.md`, deliberately failing explicitly.
* ABI header legal review (see DESIGN.md section 12). Patches carry no Signed-off-by; submission needs a human.
* Stock-userland compatibility of the prebuilt `.so` (GLIBC_2.39); needs a newer userland/chroot on the board.

## Next step

When the board is available: N1 + `nvgpu-smoke -n 20` (30 minutes), then start WP3 (channel + usermode GPFIFO)
with the first experiment being `ALLOC_OBJ_CTX` 3D-then-compute on one channel on R35 (DESIGN.md 6.1).
Cleanup on the build host: `~/xavier-build/nvknvgpu/{mesa,mesa-nvgpu,mesa-verify}` (1.2 GB each) and `work/build-*` can be
deleted once the artifacts are archived; `docker` image `xavier-nvk-builder:trixie` is kept.
