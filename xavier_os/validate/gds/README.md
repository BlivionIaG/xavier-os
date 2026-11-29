# GPUDirect Storage (GDS) on the Xavier — replayable check

Status: **M1–M4 pass (2026-11-23)** on `arch-mainline-L5` = `6.18.63-xavier4k-gpu` (64 KiB host pages).
Implementation and history: `docs/research/omarchy-port/39-gds-port.md` §10, decision `docs/decisions/0022-xcufile-opensource-gds.md`.

## What this is

A first-party, MIT userspace library (`xavier_os/gds/xcufile/`) that gives CUDA consumers the synchronous cuFile API
subset over **nvidia-fs** (nvfs), because NVIDIA's `libcufile` refuses Xavier (`Model Not Supported`) and silently
falls back to a POSIX bounce buffer.

Three pieces:

1. `nvidia-p2p` (OOT, in the mainline gpu build) — pins the user buffer, exports the peer-to-peer page table.
   Our patches: `0407` (null-free callback), `0408` (report the host page size), `0409` (**one DMA mapping per
   physically contiguous run, one published address per page** — without it every page after the first fails).
2. `nvidia-fs` 2.31.5 (out of tree, GDS 1.20 tree) with `patches/gds/0001..0003` — registers the nvme DMA ops
   (`xavier-0003-nvme-nvfs-dma-ops.patch` in the kernel) and maps GPU pages.
3. `libxcufile.so` — `cuFileDriverOpen/Close`, `cuFileHandleRegister/Deregister`, `cuFileBufRegister/Deregister`,
   `cuFileRead/Write`. 4 KiB alignment enforced; an IO starting inside a 64 KiB GPU page is split once (nvfs rule).

## Pass rule

A correct copy proves nothing (a bounce buffer looks the same). PASS requires all three:

1. every byte matches the reference (the tools compare in memory),
2. the nvfs DMA hooks fired — kprobe `nvfs_blk_rq_dma_map_iter_start` and `nvfs_is_gpu_page` counters > 0,
3. no NVMe/I-O errors in dmesg for the duration of the run.

## Run (on the board)

```sh
xavier_os/validate/gds/run_gds_check.sh                 # 64 MiB file in /var/tmp, all checks
xavier_os/validate/gds/run_gds_check.sh /mnt/data/f   # own test file (ext4, O_DIRECT capable)
```

It loads the modules, builds the library and tools, arms the kprobes, runs read (1 MiB at buffer offset 4096, 4 MiB),
write (4 MiB, verified both by `pread` and by `cuFileRead`), 100 register/read/deregister cycles and a 128 MiB
throughput run at 4 MiB chunks, then checks the kprobe counters and dmesg. Exit 0 PASS, 2 setup, 3 POSIX fallback,
4 a failed check.

## Measured (L5, `MODE_15W_DESKTOP`)

| check | result |
|---|---|
| read 64 KiB / 256 KiB / 1 MiB / 4 MiB | 0 bytes differ, clean dmesg |
| write 64 KiB / 4 MiB | 0 bytes differ via `pread` and via `cuFileRead` |
| teardown, 700 × register/read/deregister | 0 bad, Slab/CmaFree flat, no errors |
| throughput, 512 MiB at 4 MiB / 16 MiB chunks | 1.64 / 1.67–1.73 GiB/s (`dd iflag=direct` on the same boot: 1.8 GB/s) |

## Limits

- Host-pinned and managed buffers only; `cudaMalloc` device VA registration does not address the same pages yet.
- Synchronous only; fences/async, batch IO, RDMA and multi-GPU are not implemented.
- 1 MiB IO chunks cost ~22 % (one syscall + mapping per IO); use ≥4 MiB.
- The 64 KiB kernel is a test label (`arch-mainline-L5`); DEFAULT stays `arch-mainline-L4`.

## Files

| file | what |
|---|---|
| `run_gds_check.sh` | the one-command gate above |
| `../../gds/xcufile/` | library, `tools/xcufile_apitest`, `tools/xcufile_writetest`, `tools/xgds_smoke` (the M1 experiment) |
| `xcufile_zerocopy_probe.c` | the copy-free POSIX baseline (pinned host memory + `O_DIRECT` + GPU alias); the 1.51 GiB/s reference |
| `cufile_gds_probe.cpp` | **legacy**: the libcufile attempt; kept as evidence that libcufile refuses Xavier (§6 of the report) |
