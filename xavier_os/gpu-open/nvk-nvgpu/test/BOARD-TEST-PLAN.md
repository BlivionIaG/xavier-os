# Board-side test plan: NVK over nvgpu on the stock Xavier (R35.6.5)

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Target: Jetson AGX Xavier, stock L4T R35.6.5 kernel (5.10) with the nvgpu driver, Ubuntu 20.04/22.04
userland or Arch ARM userland on top of that kernel. Nothing in this plan has been run (the board was
offline for this work); the expected outputs are what the mock run produced (`STATUS.md`) plus what is
known from the CUDA probe (`docs/research/omarchy-port/13-board-probe-x1.md`).

## 0. Prerequisites

* Build artifacts from `STATUS.md` (`install-nvgpu` tarball: `usr/lib/libvulkan_nouveau.so`,
  `usr/share/vulkan/icd.d/nouveau_icd.armv8.json`) copied to the board, e.g. `/opt/nvk/`.
  The binary is built on Debian 13 userland and [MEASURED, `objdump -T`] needs symbols up to **GLIBC_2.39**:
  Ubuntu 20.04 (glibc 2.31) and 22.04 (glibc 2.35), the stock Xavier userlands, **cannot load it**; use one of:
  Arch ARM / Debian 13 / Ubuntu 24.04+ userland, a Debian 13 chroot on the board
  (`debootstrap trixie`, bind-mount `/dev/nvgpu` and `/dev/nvmap`; the nvgpu ioctls are kernel ABI and do not
  care about the userland), or rebuild the recipe on an older base (`build/Dockerfile` `FROM ubuntu:22.04`,
  needs a newer meson/rustc/cbindgen/LLVM than that release ships).
* Packages on the board/chroot: `libvulkan1` (loader), `vulkan-tools` (`vulkaninfo`), `libdrm2`, `libelf1`,
  `libwayland-client0`, `libx11-xcb1`, `libxcb*`, `libzstd1`, `zlib1g`, `libexpat1`.
* Device nodes present: `ls -l /dev/nvgpu/igpu0/{ctrl,power} /dev/nvmap` (`crw-rw---- root video`).
  The test user must be in group `video` (`id`), otherwise `open` returns `EACCES` and the driver prints
  `nvk/nvgpu: cannot open the nvgpu control node`.
* `nvpmodel -m 0; jetson_clocks` optional (stable timing), not needed for N1-N2.
* Keep `/dev/nvgpu/igpu0/power` free of other users? Not required. Do not run CUDA workloads at the same time for N3+.

## 1. ICD file and environment

```
cat > /opt/nvk/nouveau_icd.json <<'EOF'
{ "file_format_version": "1.0.0",
  "ICD": { "library_path": "/opt/nvk/usr/lib/libvulkan_nouveau.so", "api_version": "1.4.0" } }
EOF
export VK_ICD_FILENAMES=/opt/nvk/nouveau_icd.json     # (VK_DRIVER_FILES on newer loaders)
export NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1             # NVK treats every Tegra as non-conformant
export LD_LIBRARY_PATH=/opt/nvk/usr/lib:$LD_LIBRARY_PATH   # only if the ICD's deps are not system-wide
# optional diagnostics
export MESA_VK_ENABLE_DEBUG_LOGGING=1 NVK_DEBUG=vm,push_sync   # names as in the build; unknown flags are ignored
export NVK_NVGPU_CTRL=/dev/nvgpu/igpu0/ctrl                  # override the control node
```

Without `NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1` a release build skips the device silently
(`VK_ERROR_INCOMPATIBLE_DRIVER` internally, then zero devices); this is NVK's normal behaviour for Tegra.

## 2. Ladder

### N1: enumeration (works with the code delivered)

```
vulkaninfo --summary          # or: ./vk-enum (test/vk-enum.c, cc -o vk-enum vk-enum.c -lvulkan)
```

Expected (mock-verified structure, board values will differ in memory size):

```
GPU0:
  deviceName    = NVIDIA Tegra Xavier (NVK GV11B)
  deviceType    = PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU
  deviceID      = 0x15b          vendorID = 0x10de
  driverName    = NVK            conformanceVersion = 0.0.0.0
  heap 0: ~(RAM fraction) MiB DEVICE_LOCAL
  type 0: DEVICE_LOCAL HOST_VISIBLE HOST_CACHED
  type 1: DEVICE_LOCAL HOST_VISIBLE HOST_COHERENT
  queue family 0: flags GRAPHICS|COMPUTE|TRANSFER|SPARSE_BINDING (0xf)
```

`vulkaninfo` itself will additionally try `vkCreateDevice` and **fail** with
`VK_ERROR_INITIALIZATION_FAILED` plus, on stderr,
`MESA: error: nvkmd_nvgpu: not implemented: command submission (nvkmd ctx, engines 0x..) is not implemented yet ...`.
That is the expected N1 end state until WP3/WP4 (`vulkaninfo --summary` prints the summary without needing a device,
full `vulkaninfo` prints the error). Failure modes and meaning:

| Symptom | Cause |
|---|---|
| zero devices, no message | `NVK_I_WANT_A_BROKEN_VULKAN_DRIVER` unset, or loader did not pick the ICD (`VK_LOADER_DEBUG=driver`) |
| `cannot open the nvgpu control node: Permission denied` | user not in group `video` |
| `reports chip 0x... only GV11B ... is supported` | not an Xavier |
| `lacks required capability PARTIAL_MAPPINGS/TSG` | unexpected kernel; print `nvgpu-smoke` INFO lines |
| `ALLOC_AS failed`, `ALLOC_SPACE ... failed`, `nvmap: no known NVMAP_IOC_ALLOC layout` | kernel ABI differs from the model; run N2 with `strace -f -e trace=ioctl` and diff against `test/abi-check.c` |
| `/lib/...: version 'GLIBC_2.xx' not found` | userland too old (Section 0) |

### N2: memory and VA (`nvgpu-smoke`, then the backend through nvkmd)

```
cc -O2 -Wall -I<mesa>/src/nouveau/vulkan/nvkmd/nvgpu -o nvgpu-smoke test/nvgpu-smoke.c
./nvgpu-smoke -n 20            # 20 rounds + fd-leak check
dmesg | tail -50 | grep -i 'nvgpu\|nvmap'   # nothing new at error level
```

Expect `RESULT PASS: 0 failure(s)`. The INFO lines are the data we are after: chip, class numbers, flags
(`USERMODE_SUBMIT`, `REMAP`, `IO_COHERENCE`, `SPARSE`, `SYNC_FENCE_FDS`), TPC count, the nvmap ALLOC layout
(`16 B` expected on R35), whether the R35 dialect bit 23 is set (expected yes), and what the kernel says to
a wrong-dialect flag. Decisions that depend on the answers: Section 5 of DESIGN.md (coherency flags),
the partial-unbind rejection (`UNMAP in the middle ... rejected`) which confirms REMAP is required for WP5.

Then the backend itself (needs `-Dnvk-nvgpu=true -Dbuild-tests` style target, or the prebuilt binary
`test_nvkmd_nvgpu` from the build tree; ldd needs the same libs as the ICD):

```
NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1 ./test_nvkmd_nvgpu     # expect RESULT PASS, 31 PASS lines
```

CPU/GPU visibility pattern test (needs WP3/WP4; specified here for when a channel exists): fill a
`CAN_MAP` buffer with a pattern on the CPU, `sync_to_gpu`, run a compute shader that adds 1 to each word,
`sync_from_gpu`, verify; repeat for cached and coherent heaps and with `NVK_DEBUG=force_coherent`.

### N3: first compute dispatch (after WP3 + WP4)

Minimal program (`vk-compute-min`, to be written with WP3): `vkCreateDevice`, a 1 MiB host-visible buffer,
a trivial SPIR-V compute shader (compiled with `glslangValidator`, runs through NAK sm_72), `vkCmdDispatch`,
fence wait, verify contents; loop 1000x; run with `NVK_DEBUG=push_sync`. Pass: all values correct, no
`dmesg` nvgpu channel errors (`gk20a_fifo_*` / `gv11b_*` mmu faults), no hang after 1000 iterations.
Fail triage: MMU fault -> VA/kind/map flags; hang -> preemption, semaphore ACQ/REL encoding, GP_PUT doorbell order.

### N4: conformance subset

`deqp-vk` (aarch64 build from the same Mesa tree is not provided here) with
`--deqp-caselist-file` for `dEQP-VK.api.smoke.*`, `dEQP-VK.compute.*`, `dEQP-VK.memory.*`,
`dEQP-VK.synchronization.basic.*`; the baseline is recorded on the first run, regressions are tracked
against it. Exit criterion for the ladder: compute and memory groups pass at the same rate as NVK on a
desktop Volta part [target, not measured].

### N5: llama.cpp

`cmake -B build -DGGML_VULKAN=ON && cmake --build build -j4`; `GGML_VK_VISIBLE_DEVICES=0 llama-bench -m <small .gguf> -ngl 99`.
Pass: output tokens identical to CPU for a fixed seed prompt; record tokens/s for prompt processing and
generation. Needs N4 core passing and `VK_KHR_shader_*` extensions llama.cpp checks (`vulkaninfo`
extension list).

## 3. What to record per run

`uname -r`, `cat /etc/nv_tegra_release`, `dmesg | grep -i nvgpu | tail`, `vulkaninfo --summary`, `nvgpu-smoke`
output, git commit of the Mesa tree + sha256 of `libvulkan_nouveau.so`, environment variables used. Put results
into `docs/research/omarchy-port/` as the X-series report convention does (see 13-board-probe-x1.md).
