# ADR 0021 — Page size as a kernel variant; GDS only on 64 KiB, gated by measured parity

- Status: **Accepted 2026-11-23** — the 64 KiB L5 run was measured (tier-1 103/4/14/1 with every failure explained,
  CUDA extended 23 pass / 0 fail, memory facts recorded, report 39 §7) and the GDS feature is **blocked upstream**:
  libcufile 1.11.1 rejects the Xavier model (`Model Not Supported`, `nvdirect :0`) and always falls back to POSIX
  (report 39 §8). Decision 3 therefore resolves to *no promotion*: `arch-mainline-L4` (4 KiB) stays DEFAULT, the 64 KiB
  kernel stays an experimental L5 entry, and the page size remains a variant rather than a system-wide choice.
- Date: 2026-11-23
- Owners: GdsPort
- Research: `docs/research/omarchy-port/39-gds-port.md` (sections 6, 6.4, 6.6)
- Supersedes nothing; complements ADR 0017 (distribution model) and the L4/L5 label policy (ADR 0013).

## Context

GDS (GPUDirect Storage, `cufile` O_DIRECT straight into GPU memory) needs NVIDIA's `nvidia-p2p`
module and our `nvfs` (nvidia-fs) overlay in front of the block layer. On the 4 KiB mainline
kernel L4 (`6.18.63-xavier3-gpu`) the first attempt crashed the kernel: `nvfs_map_sg` asked
`nvfs_p2p_get_pages` for 4 KiB pages, while NVIDIA's implementation handles only 64 KiB GPU
pages on Tegra; the rejection path then called a NULL `free_callback` in `nv_p2p_put_pages`
(dmesg in `docs/research/omarchy-port/39-evidence/gds-l5-crash-dmesg-20261123.log`).

The root cause is structural, not a bug in our patch: on Tegra the GPU memory is system DRAM and a
64 KiB P2P page must be one physically contiguous OS page. With 4 KiB host pages that holds only by
allocator luck, so a "working" 4 KiB GDS would corrupt data silently rather than fail loudly. Our
NVMe request path (`nvfs_dma_map_sg_attrs`) hands NVMe a page-length descriptor whose length is the
GPU page size; only a 64 KiB host page satisfies both the P2P ABI and nvfs's own addressing
(`prev_phys + PAGE_SIZE == curr_phys`).

## Decision

1. **The host page size is a kernel build variant**, not a system-wide choice baked into the base
   config. `fragments/00-boot.config` no longer pins `CONFIG_ARM64_4K_PAGES=y`; the new
   `fragments/variant-gds64k.config` selects 64 KiB (`VARIANT=gds64k`, KREL `6.18.63-xavier4k-gpu`).
   Verified inert for the existing 4 KiB build: re-resolving `VARIANT=gds` yields the identical
   resolved config.
2. **GDS ships only on the 64 KiB kernel.** We do not patch nvfs to fake 64 KiB GPU pages out of
   4 KiB host pages; that trade (silent corruption) is rejected.
3. **The 64 KiB kernel replaces the 4 KiB one only if measurable parity holds** on the same board
   state: tier-1 validation, CUDA extended suite, Hyprland session + idle CPU, CMA/Slab/PageTables
   against the recorded 4 KiB baseline, and no new dmesg noise. Otherwise GDS stays an **opt-in
   64 KiB profile** (`arch-mainline-L5` while under test) and `arch-mainline-L4` remains DEFAULT.
4. `0407-nv-p2p-guard-a-null-free-callback.patch` stays in the OOT series regardless: without it
   any failing pin of an unrelated GDS open Oopses the kernel.
5. `arch-mainline-L4` gains **no** page-size-dependent behaviour: the L4 image, modules and label are
   untouched by this change; the L5 block is the only thing rewritten, and removing it is the rollback.

## Consequences

- Two kernel builds exist (`gds` 4 KiB, `gds64k` 64 KiB) sharing every other fragment and patch;
  OOT modules and `nvfs` must be rebuilt per build (the module-signing key is the same).
- Reboot/boot cost: the 64 KiB entry is another L5 test label until the parity decision; the retry
  counter rules of ADR 0013 apply unchanged (guard every reboot with `retry_counter_read.sh` = 3).
- Userspace is unaffected by the host page size, but any later prebuilt-kernel distribution
  (ADR 0017) must carry the same page size the userland binaries were tested with; this ADR makes the
  page size visible in the build name (`-xavier4k`), not hidden in a config.
- Acceptance evidence (probe + kprobe, parity numbers, dmesg) lands in report 39; this ADR moves to
  Accepted only then, with the measured table inlined.
