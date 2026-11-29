# M2: NVK over the nvgpu kernel UAPI (`nvkmd_nvgpu`)

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Status: design + first code series (WP0-WP2). Owner area: `xavier_os/gpu-open/nvk-nvgpu/`.
Everything here targets the Jetson AGX Xavier (Tegra194, GV11B, sm_72). Evidence tags:
**[MEASURED]** observed on the board (E0/X1 probes), **[SOURCE]** read from published source,
**[INFERENCE]** reasoned, not verified. The board is offline for this task: nothing in this
document was run against `/dev/nvgpu/igpu0/*`; see `STATUS.md` for what *was* verified (cross build,
ABI constants against the 41-ioctl CUDA trace, mock runs).

## 1. Why this route, and what it is not

NVK's kernel interface is the `nvkmd` layer (`src/nouveau/vulkan/nvkmd/`, ~7 ops tables). Its only
backend is `nvkmd_nouveau` (DRM_NOUVEAU `VM_BIND` + `EXEC`, ~1.3 kLOC). mesa-switch proved the layer
is portable to a non-DRM kernel: it adds `nvkmd_switch` (nvdrv / nvmap / GPU channel on the
Switch's GM20B) with about the same amount of code
(<https://github.com/danfromtico/mesa-switch>, MIT, Mesa 26.2.4 base, `src/nouveau/vulkan/nvkmd/switch/`).
`nvkmd_nvgpu` is the same exercise against NVIDIA's own nvgpu driver, which on the stock L4T 5.10 kernel
(R35.6.5) is the only thing that drives GV11B today.

It is the *fast* path to open Vulkan/compute on the Xavier (stock kernel, no firmware or kernel
porting, no nouveau GV11B bring-up). It does **not** replace the mainline `nouveau` GV11B track
(`docs/research/omarchy-port/09-mainline-track.md`, agent NouveauGv11b): once nouveau drives GV11B,
the stock `nvkmd_nouveau` backend works unchanged and `nvkmd_nvgpu` becomes a legacy-kernel
compatibility path. The two backends coexist in one Mesa build; enumeration prefers nvgpu only when
`/dev/nvgpu/igpu0/ctrl` exists (Section 9).

## 2. Layering

```
 vkCreateDevice ... NVK (unchanged: nvk_*.c, NAK, NIL, MME)
        |   struct nvkmd_{pdev,dev,mem,va,ctx}   (src/nouveau/vulkan/nvkmd/nvkmd.h)
        v
 nvkmd_nvgpu  (this work)                 ioctls on:
   pdev  ---------------------------->  /dev/nvgpu/igpu0/ctrl   'G'   characteristics, ALLOC_AS, OPEN_TSG/CHANNEL
   dev   ---------------------------->  anon AS fd  'A'          ALLOC_SPACE, MAP_BUFFER_EX, UNMAP_BUFFER, (REMAP)
   mem   ---------------------------->  /dev/nvmap   'N'          CREATE, ALLOC, GET_FD, (CACHE)   + mmap(dmabuf fd)
   ctx   ---------------------------->  anon TSG 'T' + channel 'H' fds, mmap(ctrl fd) doorbell page  [WP3, not in series 1]
```

Nothing in the Vulkan layer knows about nvgpu. The seams that had to be touched in NVK proper are
three, all small and all upstreamable independently:

1. `nvk_physical_device.c`: `nvk_create_drm_physical_device()` is split into a DRM wrapper and a
   `nvk_create_physical_device_from_nvkmd()` that takes an already-created `nvkmd_pdev` (needed because an
   nvgpu pdev has no `drmDevice`). The SoC code path inside already exists (heap flagged DEVICE_LOCAL, a
   cached and a coherent memory type, `vram_size_B == 0`) because `nvkmd_nouveau` already serves Tegra.
2. `nvk_instance.c`: `vk_instance::physical_devices.enumerate` hook (an existing runtime feature,
   used by other drivers) tries nvgpu first and returns `VK_ERROR_INCOMPATIBLE_DRIVER` so the common
   code falls back to the DRM path. Compiled only with `-Dnvk-nvgpu=true`.
3. `winsys/nouveau_device.c`: the chipset-derived `nv_device_info` fields (sm, warps/blocks per MP,
   shared-memory sizes) were static helpers; `nouveau_ws_device_info_init_arch()` exports them so the
   backend does not duplicate the tables.

## 3. nvgpu UAPI as used, and the R35 / R36.5 / R39.2.1 differences

Sources: R35.6.5 headers on the board and in `~/xavier-build/kernel/ks/kernel/nvgpu/include/uapi/linux`,
R36.5 (`nvgpu-r36.5-oe4t`) and R39.2.1 (`l4t/l4t-r39.2.1`) trees in `~/xavier-build/mainline/src/ref/`.
Machine-readable diffs: `xavier_os/kernel-mainline/results/uapi-diff-nvgpu.txt` and
`uapi-diff-nvmap-nvhost-r35-r39.txt`. All request codes below that the CUDA stack uses were measured in
`docs/research/omarchy-port/13-board-probe-x1.md` and are asserted at compile time in
`test/abi-check.c`.

| Item | R35.6.5 (stock Xavier) | R36.5 | R39.2.1 | How we cope |
|---|---|---|---|---|
| `NVGPU_GPU_IOCTL_OPEN_TSG` arg | 8 B (`c0084709`) | 24 B (`c0184709`) | 24 B | try 24 B, then 8 B on `ENOTTY` (WP3) |
| `NVGPU_IOCTL_CHANNEL_SETUP_BIND` arg | 80 B (`c0504880`) | 104 B (`c0684880`, +3 out VA fields) | 104 B | same probing; R36+ returns `gpfifo_gpu_va/userd_gpu_va/usermode_mmio_gpu_va` |
| `NVMAP_IOC_ALLOC` arg | 16 B (`40104e03`) | 20 B (`40144e03`, +`numa_nid`) | 32 B (`40204e03`, +`va`) | probed once per device (`nvkmd_nvgpu_nvmap_probe`, **implemented**) |
| `MAP_BUFFER_EX` flag bit 8 `DIRECT_KIND_CTRL` | mandatory | removed (`-EINVAL`) | removed | set iff characteristics flag bit 23 is reported (**implemented**) |
| `MAP_BUFFER_EX` flag bit 4 `IO_COHERENT` | present | removed | removed | R35 only |
| `MAP_BUFFER_EX` flag bit 9 | `PLATFORM_ATOMIC` | `SYSTEM_COHERENT` | `SYSTEM_COHERENT` | coherent maps use bit 4+9 on R35, bit 9 on R36+ |
| `/dev/nvhost-ctrl` (syncpoint wait, `WAITMEX`) | present | **absent** | absent | design never depends on it (Section 6) |
| `AS_IOCTL_GET_SYNC_RO_MAP` | v1 (`8010410c`) | v1 | + `_V2` | optional (WP8), v1 only |
| `GET_BUFFER_INFO`/`REGISTER_BUFFER` | present | present | present | not needed for correctness |
| `GPU_FLAGS`: PARTIAL_MAPPINGS(1) SPARSE(2) SYNC_FENCE_FDS(3) USERSPACE_MANAGED_AS(7) TSG(8) IO_COHERENCE(20) MAP_DIRECT_KIND_CTRL(23) SYNCPOINT_ADDRESS(26) USER_SYNCPOINT(28) USERMODE_SUBMIT(30) REMAP(35) | same bit numbers | 12 more ioctls/ flags added | 16 more | pdev creation checks the flags it needs (PARTIAL_MAPPINGS, TSG) and refuses the device with an explicit message otherwise |

Version detection is by *capability*, not by an `R35/R36` string: (a) characteristics flag bit 23
(R35 dialect of `MAP_BUFFER_EX`), (b) `ENOTTY` probing of the three argument-size-dependent request
codes. There is no version ioctl in nvgpu; the kernel's `NVGPU_GPU_IOCTL_*` `nr_last` fields in the
characteristics struct (`gpu_ioctl_nr_last`, `as_ioctl_nr_last`, ...) are available as a cross-check and
are recorded by the backend for diagnostics [INFERENCE: not yet used for gating].

Open question the legal-minded reader should look at: the NVIDIA uapi headers are GPL-2.0-only with no
syscall note (R35/R36) and `GPL-2.0-only` SPDX (R39). `nvkmd_nvgpu_abi.h` is therefore **not a copy**:
it is a hand-written description of numbers and layouts (own struct names where unavoidable collisions
would otherwise suggest copying are kept close to the documented names because they are the ABI),
validated byte for byte against the measured trace. See Section 11.

## 4. nvkmd call -> nvgpu ioctl mapping

`impl` column: **S1** = implemented in series 1 (compiles, mock-checked, not yet run on the board);
**WPn** = specified here, explicit `VK_ERROR_INITIALIZATION_FAILED` until implemented.

### pdev (`nvkmd_pdev_ops`, `struct nvkmd_pdev`)

| nvkmd | nvgpu | impl |
|---|---|---|
| `nvkmd_nvgpu_try_create_pdev` (new entry point, replaces `try_create_pdev_for_drm`'s DRM-device argument) | `open("/dev/nvgpu/igpu0/ctrl")` (fallback `/dev/nvhost-ctrl-gpu`, `NVK_NVGPU_CTRL` override); `GPU_IOCTL_GET_CHARACTERISTICS`; `GET_TPC_MASKS` | S1 |
| `dev_info` | `type = SOC`; `chipset = arch(0x150)+impl(0xB) = 0x15B`; `cls_*` straight from characteristics (`threed_class` C397, `compute_class` C3C0, `dma_copy_class` C3B5, `twod_class` 902D, `inline_to_memory_class` A140, `gpfifo_class` C36F); `gpc_count` = popcount(`gpc_mask`); `tpc_count` = sum popcounts of TPC masks; `sm = 72`, `mp_per_tpc = 2`, shared-mem tables via `nouveau_ws_device_info_init_arch`; `vram_size_B = 0`; `has_transfer_queue = false` until WP7 | S1 |
| `kmd_info` | `has_dma_buf=false` (WP8), `has_get_vram_used=false`, `has_alloc_tiled=false`, `has_map_fixed=true`, `has_overmap=true`, `has_compression=false` | S1 |
| `bind_align_B` | `max(OS page, 4096)` (GPU PTEs are 4 KiB, CPU maps are page granular) | S1 |
| `sync_types` | empty list in S1; WP4 installs the semaphore type + `vk_sync_timeline` emulation | S1/WP4 |
| `get_vram_used`, `get_drm_primary_fd` | 0 / -1 (unified memory, no DRM node) | S1 |
| `create_dev` | see dev | S1 |

### dev (`nvkmd_dev_ops`)

| nvkmd | nvgpu | impl |
|---|---|---|
| `create_dev` | private `open(ctrl)`, `open("/dev/nvmap", O_RDWR\|O_SYNC)`, `GPU_IOCTL_ALLOC_AS` (`UNIFIED_VA`, no big pages, `[0x4000000, 0x2000000000)` = what libcuda asks for), `AS_IOCTL_ALLOC_SPACE(FIXED_OFFSET, 4 KiB pages)` for the user VA window `[4 GiB, +64 GiB)` (halved on failure down to 1 GiB), nvmap `ALLOC` layout probe | S1 |
| `destroy` | `AS_IOCTL_FREE_SPACE`, close AS/nvmap/ctrl fds (closing the AS fd drops all mappings) | S1 |
| `get_gpu_timestamp` | `GPU_IOCTL_GET_GPU_TIME` (ns) | S1 |
| `get_drm_fd` | -1 | S1 |
| `alloc_mem` | see mem | S1 |
| `alloc_tiled_mem` | `has_alloc_tiled=false`; explicit error | S1 |
| `import_dma_buf` | `has_dma_buf=false`; explicit error. WP8: nvmap `GET_FD`-style import via `NVMAP_IOC_FROM_FD` | WP8 |
| `alloc_va` | see va | S1 (no sparse/replay) |
| `create_ctx` | see ctx | WP3 |

`va_start/va_end` of the dev are the user VA window, so NVK's own VA assumptions (e.g. 40-bit
addressing, descriptor VA tables) hold: all NVK VAs lie below `1 << 40`, which is also the GV11B VA width
(`gpu_va_bit_count`).

### mem (`nvkmd_mem_ops`)

| nvkmd | nvgpu / nvmap | impl |
|---|---|---|
| `alloc_mem` | `NVMAP_IOC_CREATE(size)` -> `NVMAP_IOC_ALLOC(heap IOVMM, flags, align 4096)` -> `NVMAP_IOC_GET_FD`; then `nvkmd_dev_alloc_va` + `nvkmd_va_bind_mem` (the same shape as `create_mem_or_close_bo` in the nouveau backend) | S1 |
| `free` | `nvkmd_va_free` (AS unmap), `close(dmabuf_fd)`, `NVMAP_IOC_FREE(handle)` | S1 |
| `map` / `unmap` / `overmap` | `mmap(dmabuf_fd)` / `munmap` / anonymous `MAP_FIXED` `PROT_NONE` over it (`MAP_FIXED` honoured since `has_map_fixed`) | S1 |
| `sync_to_gpu` / `sync_from_gpu` | on aarch64 `nvkmd_mem_sync_*` uses userspace `dc cvac/civac` (`util_has_cache_ops()`); fallback `NVMAP_IOC_CACHE(WB / WB_INV)` | S1 |
| `export_dma_buf` | `has_dma_buf=false` (the nvmap dmabuf fd already exists; WP8 wires it through plus sync-file/semaphore export) | WP8 |
| `log_handle` | nvmap handle | S1 |

### va (`nvkmd_va_ops`)

| nvkmd | nvgpu | impl |
|---|---|---|
| `alloc_va` | `util_vma_heap_alloc` in the pre-reserved window (no ioctl) | S1 |
| `alloc_va(SPARSE)` | WP6: `ALLOC_SPACE(SPARSE)` reservation + `AS_IOCTL_REMAP` (flag 35, valid only inside a sparse reservation; batch of map/unmap ops == `vkQueueBindSparse` semantics) | WP6 |
| `alloc_va(REPLAY / ALLOC_FIXED)` | WP6: second `util_vma_heap` carved from the window | WP6 |
| `bind_mem` | `AS_IOCTL_MAP_BUFFER_EX{FIXED_OFFSET, compr_kind=-1, incompr_kind=pte_kind, dmabuf_fd, page_size=4096, buffer_offset, mapping_size, offset}`, mapping remembered per VA | S1 |
| `unbind` | whole mappings: `AS_IOCTL_UNMAP_BUFFER(offset)`; partial/overlapping -> explicit error until WP5 (REMAP) | S1 |
| `free` | unmap every remembered mapping, then return the range to the heap (range leaked if an unmap fails) | S1 |

### ctx (`nvkmd_ctx_ops`), all WP3-WP5

| nvkmd | design |
|---|---|
| `create_ctx(COMPUTE\|3D\|2D\|M2MF)` | Section 6.1: TSG + one channel, `ALLOC_OBJ_CTX`, usermode submit |
| `create_ctx(COPY)` | second channel on the async-copy runlist (`GET_ENGINE_INFO` `ASYNC_COPY`) in the same TSG (WP7) |
| `create_ctx(BIND)` | no channel: CPU-side, `bind` = synchronous `MAP_BUFFER_EX`/`UNMAP_BUFFER`/`REMAP` (WP5) |
| `exec` | write `nvkmd_ctx_exec{addr,size_B,incomplete,no_prefetch}` as GPFIFO entries; `incomplete` entries must land in the same submit, which a usermode ring makes trivial |
| `wait` / `signal` | Section 6.2 (GPU semaphore acquire / release methods in the pushbuf; CPU wait for binds) |
| `flush` | publish GP_PUT in USERD, write `work_submit_token` to the doorbell |
| `sync` | `flush` + wait for a release semaphore appended to the ring |
| `destroy` | close channel/TSG fds (kernel preempts and tears down) |

## 5. Memory model

* **Handles**: every buffer is an nvmap handle (`NVMAP_IOC_CREATE/ALLOC`) plus the dma-buf fd from
  `NVMAP_IOC_GET_FD`, both kept for the buffer's lifetime exactly as libcuda does
  ([MEASURED] 13-board-probe-x1.md). One fd per buffer: a process limit (`ulimit -n`) of 1024 caps NVK
  at ~1000 live buffers [INFERENCE: NVK suballocates heavily; `NVK_DEBUG` knob and a pooled
  suballocator are WP9 items; CUDA itself holds 161 fds in the probe].
* **Zeroing**: always `NVMAP_HANDLE_ZEROED_PAGES`. nvmap takes pages from the kernel page allocator
  and Vulkan allocations can otherwise leak another process's old data (security posture,
  `docs/research/omarchy-port/12-security-posture.md`). Cost: a memset per allocation; revisit with a
  measurement in WP9.
* **GPU VA**: unified-VA AS, deliberately *not* flagged USERSPACE_MANAGED (as libcuda), so nvgpu can place its own mappings. One `ALLOC_SPACE(FIXED_OFFSET)` reservation
  (up to 64 GiB at 4 GiB) is created at device creation and sub-allocated with `util_vma_heap`; every
  bind is a `MAP_BUFFER_EX` with `FIXED_OFFSET` inside it. This is exactly libcuda's pattern
  ([MEASURED] va.log: 0x905/0xb11 flags, `compr_kind=-1`, `incompr_kind=0`, `page_size=4096`, every
  map inside an `ALLOC_SPACE` reservation). The rest of the AS stays with nvgpu for its own per-channel
  mappings (GPFIFO, USERD, graphics context buffers, syncpoint shim).
* **PTE kind**: `compr_kind=-1` (never compressed), `incompr_kind = nvkmd_va::pte_kind` (0 = pitch for
  linear). NVK's tiled images use the block-linear kinds NIL picks; whether GV11B's kind table accepts
  NIL's kind for *scanout/compressed* is a WP9 question. `has_compression=false`.
* **Cacheability / coherency** (the part that cannot be settled without the board, [INFERENCE]):

  | NVK memory | nvmap flags | CPU map | `MAP_BUFFER_EX` flags |
  |---|---|---|---|
  | non-coherent (HOST_CACHED type) | `INNER_CACHEABLE \| ZEROED` | cached; software flush/invalidate (`dc civac` from userspace, NVK calls `nvkmd_mem_sync_*`) | `FIXED \| RW \| CACHEABLE` (+bit 8 on R35) |
  | coherent (`NVKMD_MEM_COHERENT`, HOST_COHERENT type) | `WRITE_COMBINE \| ZEROED` | write-combined | `FIXED \| RW` + R35: `IO_COHERENT \| PLATFORM_ATOMIC` / R36+: `SYSTEM_COHERENT` (only if characteristics bit 20 `IO_COHERENCE` is set; else plain uncached GPU access) |
  | GPU-only (no CAN_MAP) | `INNER_CACHEABLE \| ZEROED` | none | as non-coherent |

  The libcuda flag words 0x905 (cacheable) and 0xb11 (IO coherent + platform atomic, uncached) are the
  evidence. `NVK_DEBUG=force_coherent` forces every allocation into the coherent row. Open items: whether
  `PLATFORM_ATOMIC` is needed for Vulkan atomics on host-visible memory, GPU L2 behaviour for
  CACHEABLE maps of cached CPU memory without a barrier, and whether write-combine + coherent flag is
  the best coherent combination (alternative: cached + IO_COHERENT, relying on the Xavier's
  SCF). Each is a one-line change in `compute_gpu_map_flags()` / `alloc_mem`, to be settled by the N2
  test (`test/nvgpu-smoke.c`, writes patterns through both paths).

## 6. Command submission and synchronisation

Nothing here is in series 1. It is specified fully enough to start WP3.

### 6.1 Channels

libcuda's channel bring-up on R35.6.5 ([MEASURED], va.3963 strace in the X1 probe) is the reference:

1. `OPEN_TSG` on ctrl -> TSG fd; `TSG SET_TIMESLICE`.
2. nvmap error-notifier buffer (4 KiB), `mmap`.
3. `OPEN_CHANNEL(runlist_id=-1 for GR | engine runlist for copy)` -> channel fd.
4. `AS BIND_CHANNEL(channel_fd)`, `TSG BIND_CHANNEL_EX(channel_fd, subcontext_id)`.
5. `CHANNEL WDT` (disable), GPFIFO nvmap buffer (8 KiB) and USERD nvmap buffer (4 KiB).
6. `SETUP_BIND(num_gpfifo_entries=0x400, flags=DETERMINISTIC|USERMODE_SUPPORT, userd_dmabuf_fd, gpfifo_dmabuf_fd)`
   - the kernel maps GPFIFO/USERD itself and returns `work_submit_token`.
7. `GET_USER_SYNCPOINT`, `ALLOC_OBJ_CTX(class)`, `SET_ERROR_NOTIFIER`.

Our graphics+compute channel does the same with these decisions:

* **One TSG, one channel for 3D+compute+2D+M2MF** (NVK's `nvk_queue` submits all of them on one
  context, as with nouveau; `nvkmd_ctx` engine flags only decide which classes NVK later binds with
  `SET_OBJECT`). `ALLOC_OBJ_CTX` is called for the 3D class (C397) first and the compute class (C3C0)
  second. [SOURCE] R36.5 `nvgpu_gr_setup_alloc_obj_ctx()`: the second call revalidates the class,
  reuses the TSG's GR ctx and returns success; `nvgpu_tsg_validate_class_veid_pbdma()` is the thing that can
  veto a graphics+compute mix. R35 behaviour is **unverified**: it is the first N3 experiment, with the fall back of two
  channels in one TSG (graphics channel + compute channel on different subcontexts), which needs
  `NVGPU_GPU_FLAGS_SUPPORT_TSG_SUBCONTEXTS` (bit 22).
* **Preemption**: libcuda set CILP on the first channel (`SET_PREEMPTION_MODE{gfx=0, compute=4}`). We
  default to the kernel default and expose `NVK_NVGPU_PREEMPT` for experiments; graphics preemption
  is the thing to test with a long shader.
* **Watchdog**: disable with `CHANNEL_WDT{DISABLE}` as libcuda does for compute; for 3D keep the
  kernel default to retain job-hang recovery (error-notifier polled in `exec` result).
* **Usermode submit**: `SETUP_BIND` with `USERMODE_SUPPORT` and `DETERMINISTIC`. The GPFIFO and USERD
  buffers are our own nvmap buffers, mapped to the CPU; `mmap(ctrl_fd, 64 KiB, pgoff 0)` gives the
  usermode (doorbell) page. To submit: write entries (`GP_ENTRY0/1`, class `clc36f.h`: GET[31:2],
  GET_HI[7:0], LENGTH[30:10], no SYNC), `dmb`, store `GP_PUT` at USERD word 35 (offset 0x8C), `dmb`, write
  `work_submit_token` at doorbell offset 0x90 ([SOURCE] `usermode_notify_channel_pending_r` =
  0x810090 in `hw_usermode_gv11b.h`, nvgpu r36.5 `gv11b_usermode_doorbell_token`). `GP_GET` is word 34.
  No ioctl on the hot path. The fallback (`NVGPU_IOCTL_CHANNEL_SUBMIT_GPFIFO`, nr 107, 24 B) is kept as a
  debugging alternative because it also gives kernel-managed fences (`FENCE_GET`) on R35.
* **Error handling**: the error notifier buffer is polled after waits; a channel that reports an error
  turns the ctx into `VK_ERROR_DEVICE_LOST` via `vk_queue_set_lost`.

### 6.2 Synchronisation

Requirements from the common Vulkan runtime: binary + timeline semaphores, fences, `vkQueueWaitIdle`,
CPU and GPU waits, wait-before-signal for timelines.

Choice: **GPU-visible memory semaphores, no kernel sync primitive**. Reasons: (a) `/dev/nvhost-ctrl`
and the syncpoint wait ioctl do not exist on R36/R39, so a design based on syncpoints would be R35-only;
(b) Volta host semaphores (`NVC36F_SEM_ADDR_LO/HI`, `SEM_PAYLOAD_LO/HI`, `SEM_EXECUTE` with ACQ_STRICT_GEQ /
RELEASE, 32-bit payload, optional release WFI) are standard class methods already used by NVK's nouveau
backend; (c) it composes with the usermode ring.

* Binary semaphore / fence: `vk_sync_type` whose payload lives in a 4 KiB-slot slab from a dedicated
  coherent nvmap buffer. `signal` appends `SEM_EXECUTE(RELEASE, value, WFI)` after the last exec,
  `wait` prepends `ACQ_STRICT_GEQ` at the start of the next submit. CPU wait = poll with
  exponential back-off (acceptable: nvgpu offers no notification for memory-semaphore values; a
  syncpoint-based path is WP8). Waiting on an unsignalled binary
  semaphore is resolved by `vk_queue`'s submit thread (`VK_QUEUE_SUBMIT_MODE_THREADED`) before the
  push is built, so the GPU never blocks on a missing signal.
* Timeline semaphores: the common `vk_sync_timeline` emulation layered on the binary type,
  exactly like mesa-switch. `VK_DEVICE_TIMELINE_MODE_EMULATED` requires `supported_sync_types` to
  contain exactly one binary type with `GPU_WAIT|CPU_WAIT|...` and the timeline type from
  `vk_sync_timeline_get_type()`.
* Wrap-around: 32-bit payload, compared with the *signed* difference form (`ACQ_CIRC_GEQ`) so 2^31
  submits per slot are fine.
* Later optimisation (WP8), only on kernels that have them: user syncpoints
  (`GET_USER_SYNCPOINT` + `GET_SYNC_RO_MAP`) for cross-process/cross-engine (display, NVENC) waits,
  `SYNC_FENCE_FDS` for sync_file export, which is what WSI needs when scanout is done by tegra-drm /
  nvdisplay rather than the GPU (Section 8).
* **Bind ctx**: purely CPU: a `BIND` context executes `MAP_BUFFER_EX`/`UNMAP`/`REMAP` synchronously
  inside `nvkmd_ctx_bind`; its `wait` blocks on the CPU wait of each `vk_sync_wait`, its `signal`
  signals on the CPU. Correct because all GPU accesses to bind targets are ordered by the Vulkan
  sparse-binding semaphores.

## 7. Physical-device integration notes

* Heaps/types are NVK's existing SoC code: one DEVICE_LOCAL heap sized from `sysconf` (fraction of
  RAM), two memory types (cached, coherent). `nvk_is_conformant()` returns false for non-DIS devices;
  consequently `NVK_I_WANT_A_BROKEN_VULKAN_DRIVER=1` is required (it prints a non-conformance warning), same as
  for nouveau on Tegra today.
* `vkGetPhysicalDeviceProperties`: `deviceType = VK_PHYSICAL_DEVICE_TYPE_INTEGRATED_GPU`,
  `deviceName = "NVIDIA Tegra Xavier (GV11B)"`, `deviceID = 0x15b`, `driverName = "NVK"`.
* Features that reach `nvkmd` and have to be gated while the backend is incomplete (WP6/WP8):
  sparse binding/residency, buffer-device-address capture/replay, external memory fd/dma-buf,
  timeline semaphores, video. With the `NULL`-terminated empty `sync_types` of series 1 the
  common runtime reports no timeline mode; `vkCreateDevice` fails at queue creation with the
  explicit `nvkmd_nvgpu: command submission ... not implemented` message.
* `VK_NVX_binary_import` / cubins (Mesa 26.2+): independent of the kernel layer; works once ctx exists
  and gives a path to run SASS produced by NVIDIA's `nvcc` for sm_72 [SOURCE: Mesa 26.2 release notes];
  relevant to the CUDA-driver-API work package (M3), not here.

## 8. Display, WSI

NVK's WSI on Tegra needs a buffer that the display controller can scan out. On the stock kernel
scanout is `tegra-drm`/`nvdisplay` (separate DRM node) and shares memory with the GPU through nvmap /
dma-buf. The path is: NVK renders into a linear (pitch) buffer allocated with nvmap, exports its dma-buf
fd (`has_dma_buf=true` once WP8 lands), the Wayland compositor imports it into its DRM device. Without
`dma-buf` export nothing but headless works; WP8 therefore gates the Omarchy (Wayland) milestone.
Interaction with the mainline-kernel M1 display work is documented in `docs/projects/omarchy-xavier.md`.

## 9. Enumeration and build gating

* meson option `-Dnvk-nvgpu=true|false` (default **false**): without it the series is a no-op; the
  nouveau path and its behaviour are unchanged (verified by building the baseline, STATUS.md).
* Runtime: `physical_devices.enumerate` hook. `/dev/nvgpu/igpu0/ctrl` missing -> `VK_ERROR_INCOMPATIBLE_DRIVER`
  -> normal DRM probing. Present but unusable (permission): warning on stderr via `mesa_logw`, device
  skipped. Present, other chip than GV11B: warning, device skipped. Override path: `NVK_NVGPU_CTRL`.
* Both backends in one `libvulkan_nouveau.so`: a Jetson running mainline nouveau + this driver has no
  nvgpu node and therefore uses `nvkmd_nouveau`.

## 10. Work packages, effort, test ladder

Effort in person-days (pd), one engineer who already reads NVK/nvgpu; board-bound items include board
availability. "Series 1" is the code delivered here.

| WP | Content | Output | Effort | State |
|---|---|---|---|---|
| WP0 | MIT ABI header, request-code assertions, probe/smoke tools | `nvkmd_nvgpu_abi.h`, `test/abi-check.c`, `test/nvgpu-smoke.c` | 3 | done (smoke untested on board) |
| WP1 | pdev, enumeration hook, meson option, NVK pdev split | series patches 1-4 | 4 | done, cross-compiled |
| WP2 | dev, nvmap mem, AS VA window, MAP/UNMAP | series patch 4 | 8 + 3 board validation | done, validated on mock only |
| WP3 | TSG + channel + AS bind + SETUP_BIND + usermode GPFIFO + error notifier + ALLOC_OBJ_CTX | `nvkmd_nvgpu_ctx.c` (exec, flush) | 15 | specified (Section 6.1) |
| WP4 | semaphore slab, `vk_sync_type`, timeline emulation, wait/signal/sync, CPU wait | `nvkmd_nvgpu_sync.c` | 12 | specified (6.2) |
| WP5 | bind ctx, partial unbind/rebind via `AS_IOCTL_REMAP` (sparse-only), overlap handling | `nvkmd_nvgpu_va.c` | 6 | specified |
| WP6 | sparse VA (`ALLOC_SPACE(SPARSE)`+REMAP), replay/capture VA pool, feature gating | | 8 | specified |
| WP7 | copy channel in the same TSG, `has_transfer_queue` | | 6 | specified |
| WP8 | dma-buf export/import (`NVMAP_IOC_FROM_FD`), sync_fd / user syncpoints, WSI hand-off to tegra-drm | | 12 | specified |
| WP9 | bring-up: N3-N5, CTS, coherency tuning, fd/suballocation limits, perf, Volta CILP/preemption, kind/compression | | 25-40 | open |
| WP10 | R36.5/R39 dialect validation on the mainline-kernel-with-nvgpu boards; CI build | | 8 | open |
| WP11 | upstream: split series, #14105 discussion, MR iterations, legal review of the ABI header | | 10-15 | open |

Totals: **to the first compute dispatch (N3)**: WP3+WP4+validation of WP2 = ~30-35 pd on top of series 1;
**to llama.cpp-class Vulkan compute (N5)**: ~60-85 pd cumulative incl. WP9 first pass; **everything
above including WSI, sparse, R36/R39, upstreaming**: ~110-140 pd. The 25-100 pd brief covers the path to N5.

Test ladder (board-side detail in `test/BOARD-TEST-PLAN.md`):

| Rung | What | Pass criterion | Needs |
|---|---|---|---|
| N0 | host: ABI assertions, cross build, mock run (`test/mock/`) | `abi-check` and mock `nvgpu-smoke`/`vulkaninfo` pass | done here |
| N1 | `vulkaninfo --summary` on the board | `GPU0` = "NVIDIA Tegra Xavier (GV11B)", `INTEGRATED_GPU`, driver NVK, no crash; `vkCreateDevice` fails with the explicit "not implemented" message | S1 + board |
| N2 | `nvgpu-smoke`: alloc/map/free + CPU/GPU-visible pattern via AS map readback | all mappings succeed, `UNMAP`, no `dmesg` nvgpu errors | S1 + board |
| N3 | one compute dispatch (`vkcube`-less: `vulkaninfo` + a minimal compute `vkCmdDispatch` writing a buffer) | buffer contains the expected values; repeat 1000x | WP3+WP4 |
| N4 | `deqp-vk` subset (`dEQP-VK.api.*`, `compute.basic`, `memory`, `synchronization`) | no regressions vs a recorded baseline; failures triaged | WP5-WP9 |
| N5 | llama.cpp `-DGGML_VULKAN=ON` on a small GGUF (`llama-bench`) | correct tokens vs CPU, tokens/s recorded | N4 core |

## 11. Risks

1. **R35 behaviour of facilities only read in R36.5 source** (ALLOC_OBJ_CTX with two classes; `SETUP_BIND` + usermode on
   R35; `REMAP`). Mitigation: N1-N3 experiments are cheap and listed; fallbacks (kernel `SUBMIT_GPFIFO`,
   two channels, no REMAP) are specified.
2. **Coherency/cache choices** are guesses (Section 5). Mitigation: all in two functions, plus the N2 pattern test.
3. **fd count**: one dma-buf fd per allocation. Mitigation: suballocate in NVK (`nvk_mem_arena`), raise `RLIMIT_NOFILE`, WP9 pooling.
4. **Partial mappings**: the characteristics bit `PARTIAL_MAPPINGS` is mandatory (we refuse the device otherwise); `buffer_offset/mapping_size` is the only way NVK's sub-buffer binds work.
5. **Sparse** needs `REMAP` (flag 35), added after R35.6.5's header? [INFERENCE: flag exists in the R35 header set examined; availability on the board's running kernel is checked at pdev creation in WP6].
6. **Kernel ABI drift** (R36->R39 added/changed ioctls). Mitigation: capability probing, abi-check against the R39 table, WP10.
7. **GV11B hardware gaps in NVK/NAK** (NVK/NAK conformance was demonstrated on Titan V/GV100; GV11B shares the SM 7.x ISA but its feature set and memory subsystem differ [INFERENCE, not checked against hardware]). Mitigation: CTS in WP9; treat failures per-feature (`nv_device_info` gates).
8. **Legal / licensing** (below).
9. **Stock-kernel lifetime**: nvgpu is out-of-tree and R35 is EOL-ish; R36.5/R39.2.1 keep it for Xavier ([SOURCE] 13-board-probe-x1.md, 11-open-gpu-stack.md); so the backend stays useful until nouveau GV11B is mainline.

## 12. Upstream strategy and licensing

* Target: Mesa `main` via MR, split as the four commits in `patches/` (the first two are pure
  refactors with no behaviour change). The ABI header and the backend land behind `-Dnvk-nvgpu` (default
  off), which keeps the maintenance burden on NVK maintainers at zero for everybody else. Precedent
  and discussion: Faith Ekstrand's reaction to "NVK on Tegra / nvgpu" in mesa#14105, nouveau#452/#453
  (Tegra Vulkan status), MR 33959 (userspace cache flushing; `util/cache_ops.h` is in the tree we built
  against, our non-coherent path relies on it), and mesa-switch (a downstream fork carrying its own nvkmd backend).
  The honest expectation [INFERENCE]: upstream is more likely to accept this as an experimental,
  default-off backend if the maintainers do not have to touch it, and may prefer it out of tree; plan
  for both: the patch series applies to `mesa-26.3.0` and to `main` unchanged (STATUS.md).
* Code licence: MIT, SPDX headers, no copyright assignment beyond "The xavier project contributors" in
  this repo; to be replaced by the submitter's name on submission. No `Signed-off-by` lines are present:
  the series is **unsubmitted**; a human signs off the DCO when sending it.
* The ABI header: hand-written, MIT. The inputs were GPL-2.0-only uapi headers; what was used is
  only the *interface* (numbers, field order, sizes, which are facts validated against runtime traces).
  This is the same situation as every other userspace implementation of a kernel ABI (libdrm,
  mesa-switch's nvdrv header, libnvidia's equivalents) but **needs a legal review before upstream
  submission**; alternatives if rejected: include NVIDIA's header verbatim under its GPL-2.0-only
  (GPL 'syscall exception' absent in R35/R36 headers) which Mesa cannot take, or keep the backend
  out of tree.
* Firmware/blobs: not involved (nvgpu loads its own from `/lib/firmware/tegra19x`).
* Mesa branch recorded in `STATUS.md`.

## 13. References

* Mesa `main` @ `99c1fd04581c987459fd3b785b13d4d05d433915` (2026-11-11); `mesa-26.3.0` identical in `nvkmd/`.
* mesa-switch: <https://github.com/danfromtico/mesa-switch>
* NVIDIA nvgpu: <https://gitlab.com/nvidia/nv-tegra/tegra/kernel-src/linux-nvgpu> (`l4t/l4t-r39.2.1`); R36.5 `oe4t` fork; R35 in the L4T kernel source.
* Mesa issue #14105 (NVK on Tegra), nouveau #452/#453, MR !33959; `docs/research/omarchy-port/11-open-gpu-stack.md`, `13-board-probe-x1.md`, `xavier_os/kernel-mainline/results/uapi-diff-*.txt`.
