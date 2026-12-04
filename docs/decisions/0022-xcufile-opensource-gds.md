# ADR 0022 — Open-source cuFile-compatible GDS stack for Xavier (`xcufile`)

- Status: **Accepted** (user directive 2026-11-23: "lets make a full opensource port")
- Date: 2026-11-23
- Owners: GdsPort
- Research: `docs/research/omarchy-port/39-gds-port.md` §6-§9; plan `docs/projects/xcufile.md`
- Depends on: `xavier-0003-nvme-nvfs-dma-ops.patch` (NVMe ↔ nvfs v2 iterator ABI), `0407` (nv-p2p NULL
  `free_callback` guard), `0408` (nv-p2p reports the host page size), `VARIANT=gds64k` (64 KiB host pages),
  `nvidia-fs` 2.31.5 from source.

## Context

NVIDIA's `libcufile` refuses Xavier (`GPU index 0 Xavier: Model Not Supported`, `nvdirect :0`) and always falls
back to POSIX, so GPUDirect Storage cannot be used on this board as shipped (report 39 §8). Everything below the
library is open and builds against our kernels: the NVMe request path (`xavier-0003`), the Tegra `nv-p2p` (source,
fixed by `0407`/`0408`), and `nvidia-fs`/`nvfs` whose `NVFS_IOCTL_{MAP,READ,WRITE}` ABI we can call directly
(`nvfs-core.h`: `nvfs_ioctl_map_s`, `nvfs_ioctl_ioargs`, `nvfs_file_args`). Measured headroom: a copy-free
`O_DIRECT` path reaches 1.51 GiB/s at 64 MiB IO against a 1.9 GB/s single-queue device ceiling (report 39 §9), so
the value is bounded but real, and it is the only way to remove the two-copy fallback.

## Decision

Build `xcufile`, an open-source (Apache-2.0) userspace library that implements the cuFile API subset our consumers need on
top of nvfs directly, with no NVIDIA userspace binary:

- API (M2+): `cuFileDriverOpen/Close`, `cuFileDriverGetProperties`, `cuFileGetVersion`,
  `cuFileHandleRegister/Deregister`, `cuFileBufRegister/Deregister`, `cuFileRead/Write` (sync), and the
  `CUfileError_t`/`CUfileOpError` values. Async/batch, RDMA, dmabuf, and the v2 API are out of scope until a
  consumer needs them.
- Kernel requirements stay as they are: `nvidia-fs` + `nvidia-p2p` with `0407`/`0408` on a **64 KiB-page kernel**
  (`6.18.63-xavier4k-gpu`, `VARIANT=gds64k`). The 4 KiB kernel stays the DEFAULT and does not gain GDS.
- Every claim is gated by the kprobe `nvfs_dma_map_sg_attrs` (the request must reach nvfs) **and** a byte compare;
  a correct copy without kprobe hits is a failure, not a pass.

## Consequences

- The library is a client of an ABI we do not control: `nvidia-fs` updates can break it. The minimal wire ABI
  definitions live in `nvfs_abi.h` (clean-room interoperability header under Apache-2.0) with a runtime version check at
  `cuFileDriverOpen` (`/proc/driver/nvidia-fs/version` and the `nvfs` version reported by the map).
- Host-page buffers (`cuMemAllocHost`, `cuMemAllocManaged`) are the supported buffer kind on Tegra, because
  `nvidia_p2p_get_pages` pins user pages; `cudaMalloc` device buffers are attempted and reported, not assumed.
- Data-integrity risk is concentrated in the pin/map/IO dance; the test suite therefore compares every byte and
  records the kprobe count per run (`xavier_os/validate/gds/`).
- Distribution: the library is ours and Apache-2.0; the kernel modules remain NVIDIA-derived and stay private per
  ADR 0017, so users build/fetch them themselves.
