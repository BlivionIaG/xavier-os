/*
 * Copyright © 2026 The xavier project contributors
 * SPDX-License-Identifier: MIT
 *
 * N2 board test: the exact ioctl sequence nvkmd_nvgpu performs for
 * pdev/dev/mem/va, as a standalone program (no Mesa, no Vulkan), so that a
 * kernel-level problem can be told apart from a driver problem.
 *
 *   cc -O2 -Wall -I<mesa>/src/nouveau/vulkan/nvkmd/nvgpu -o nvgpu-smoke nvgpu-smoke.c
 *   ./nvgpu-smoke            # on the Jetson, as a user in group 'video'
 *
 * What it checks, in order (each step prints PASS/FAIL with errno):
 *   1  open ctrl, GET_CHARACTERISTICS (prints chip, flags, classes, TPC count)
 *   2  ALLOC_AS (unified VA, userspace managed) + ALLOC_SPACE reservation
 *   3  nvmap CREATE/ALLOC/GET_FD, nvmap dialect probe (16/20/32 B)
 *   4  cached and write-combined buffers: mmap(dmabuf), CPU pattern, GPU
 *      MAP_BUFFER_EX at a fixed VA, partial mapping, remap after UNMAP,
 *      overlapping map rejected, UNMAP
 *   5  GET_GPU_TIME monotonic
 *   6  teardown, and the same N times (leak/fd check: -n)
 * It does NOT submit GPU work (that is WP3/WP4); "GPU-visible" is only
 * established by the kernel accepting the mappings.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <unistd.h>

#include "nvkmd_nvgpu_abi.h"

static int failures;
#define CHECK(cond, ...) do { \
   if (cond) { printf("PASS  "); } else { printf("FAIL  "); failures++; } \
   printf(__VA_ARGS__); printf("\n"); } while (0)

static int xioctl(int fd, unsigned long req, void *arg)
{
   int r;
   do { r = ioctl(fd, req, arg); } while (r == -1 && (errno == EINTR || errno == EAGAIN));
   return r == -1 ? -errno : r;
}

static int popcount(uint32_t v) { return __builtin_popcount(v); }

struct buf { uint32_t handle; int fd; uint64_t size; void *cpu; };

static int nvmap_alloc_any(int nvmap, uint32_t handle, uint32_t flags, int *variant)
{
   int err = -ENOTTY;
   static const int order[] = { 20, 16, 32 };
   for (unsigned i = 0; i < 3; i++) {
      uint32_t a[8] = { handle, NVMAP_HEAP_IOVMM, flags, 4096, (uint32_t)-1, 0, 0, 0 };
      unsigned long req = order[i] == 16 ? NVMAP_IOC_ALLOC_R35 :
                          order[i] == 20 ? NVMAP_IOC_ALLOC_R36 : NVMAP_IOC_ALLOC_R39;
      err = xioctl(nvmap, req, a);
      if (err == 0) { *variant = order[i]; return 0; }
      if (err != -ENOTTY) return err;
   }
   return err;
}

static int buf_new(int nvmap, struct buf *b, uint64_t size, uint32_t nvmap_flags, int *variant)
{
   struct nvmap_create_handle c = { .size_or_fd = (uint32_t)size };
   int err = xioctl(nvmap, NVMAP_IOC_CREATE, &c);
   if (err) return err;
   b->handle = c.handle; b->size = size;
   err = nvmap_alloc_any(nvmap, b->handle, nvmap_flags | NVMAP_HANDLE_ZEROED_PAGES, variant);
   if (err) return err;
   struct nvmap_create_handle g = { .handle = b->handle };
   err = xioctl(nvmap, NVMAP_IOC_GET_FD, &g);
   if (err) return err;
   b->fd = (int)g.size_or_fd;
   return 0;
}

static void buf_free(int nvmap, struct buf *b)
{
   if (b->cpu) munmap(b->cpu, b->size);
   if (b->fd > 0) close(b->fd);
   if (b->handle) ioctl(nvmap, NVMAP_IOC_FREE, (unsigned long)b->handle);
   memset(b, 0, sizeof(*b));
}

static int gpu_map(int as, uint32_t flags, struct buf *b, uint64_t va, uint64_t buf_off, uint64_t size)
{
   struct nvgpu_as_map_buffer_ex_args m = {
      .flags = flags, .compr_kind = NVGPU_KIND_INVALID, .incompr_kind = 0,
      .dmabuf_fd = b->fd, .page_size = 4096, .buffer_offset = buf_off,
      .mapping_size = size, .offset = va,
   };
   return xioctl(as, NVGPU_AS_IOCTL_MAP_BUFFER_EX, &m);
}

static int gpu_unmap(int as, uint64_t va)
{
   struct nvgpu_as_unmap_buffer_args u = { .offset = va };
   return xioctl(as, NVGPU_AS_IOCTL_UNMAP_BUFFER, &u);
}

static int one_round(const char *ctrl_path, int verbose)
{
   int err;
   int ctrl = open(ctrl_path, O_RDWR | O_CLOEXEC);
   CHECK(ctrl >= 0, "open(%s): %s", ctrl_path, ctrl < 0 ? strerror(errno) : "ok");
   if (ctrl < 0) return 1;

   struct nvgpu_gpu_characteristics c;
   memset(&c, 0, sizeof(c));
   struct nvgpu_gpu_get_characteristics g = { .buf_size = sizeof(c), .buf_addr = (uintptr_t)&c };
   err = xioctl(ctrl, NVGPU_GPU_IOCTL_GET_CHARACTERISTICS, &g);
   CHECK(err == 0, "GET_CHARACTERISTICS (kernel struct %u B, ours %zu B)", (unsigned)g.buf_size, sizeof(c));
   if (err) return 1;
   uint32_t chip = c.arch + c.impl;
   if (verbose) {
      printf("      chip 0x%x (%.8s) gpc_mask 0x%x tpc/gpc %u flags 0x%" PRIx64 "\n",
             chip, (const char *)c.chipname, c.gpc_mask, c.num_tpc_per_gpc, c.flags);
      printf("      classes: 3d %04x compute %04x copy %04x 2d %04x i2m %04x gpfifo %04x; va bits %u\n",
             c.threed_class, c.compute_class, c.dma_copy_class, c.twod_class,
             c.inline_to_memory_class, c.gpfifo_class, c.gpu_va_bit_count);
      printf("      R35-dialect map flags (bit 23): %s\n",
             (c.flags & NVGPU_GPU_FLAGS_SUPPORT_MAP_DIRECT_KIND_CTRL) ? "yes" : "no");
   }
   CHECK(chip == 0x15b, "chip is GV11B (0x15b), got 0x%x", chip);
   printf("INFO  USERSPACE_MANAGED_AS=%d (not requested by nvkmd_nvgpu)\n",
          !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_USERSPACE_MANAGED_AS));
   CHECK(c.flags & NVGPU_GPU_FLAGS_SUPPORT_PARTIAL_MAPPINGS, "PARTIAL_MAPPINGS");
   CHECK(c.flags & NVGPU_GPU_FLAGS_SUPPORT_TSG, "TSG");
   printf("INFO  USERMODE_SUBMIT=%d REMAP=%d SPARSE=%d IO_COHERENCE=%d USER_SYNCPOINT=%d SYNC_FENCE_FDS=%d\n",
          !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_USERMODE_SUBMIT), !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_REMAP),
          !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_SPARSE_ALLOCS), !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_IO_COHERENCE),
          !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_USER_SYNCPOINT), !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_SYNC_FENCE_FDS));
   const int r35 = !!(c.flags & NVGPU_GPU_FLAGS_SUPPORT_MAP_DIRECT_KIND_CTRL);

   uint32_t masks[32] = { 0 };
   struct nvgpu_gpu_get_tpc_masks_args tm = { .mask_buf_size = sizeof(masks), .mask_buf_addr = (uintptr_t)masks };
   err = xioctl(ctrl, NVGPU_GPU_IOCTL_GET_TPC_MASKS, &tm);
   unsigned tpcs = 0;
   for (unsigned i = 0; i < tm.mask_buf_size / 4 && i < 32; i++) tpcs += popcount(masks[i]);
   CHECK(err == 0 && tpcs > 0, "GET_TPC_MASKS: %u TPCs in %u GPC masks", tpcs, tm.mask_buf_size / 4);

   int nvmap = open(NVMAP_DEV_PATH, O_RDWR | O_SYNC | O_CLOEXEC);
   CHECK(nvmap >= 0, "open(" NVMAP_DEV_PATH "): %s", nvmap < 0 ? strerror(errno) : "ok");
   if (nvmap < 0) return 1;

   struct nvgpu_gpu_alloc_as_args as = {
      .flags = NVGPU_GPU_ALLOC_AS_FLAGS_UNIFIED_VA,
      .va_range_start = 0x4000000ull, .va_range_end = 0x2000000000ull,
   };
   err = xioctl(ctrl, NVGPU_GPU_IOCTL_ALLOC_AS, &as);
   CHECK(err == 0, "ALLOC_AS unified VA [0x4000000, 0x2000000000): %s", err ? strerror(-err) : "ok");
   if (err) return 1;

   const uint64_t base = 0x100000000ull;
   uint64_t window = 64ull << 30;
   for (;; window /= 2) {
      struct nvgpu_as_alloc_space_args sp = {
         .pages = window / 4096, .page_size = 4096,
         .flags = NVGPU_AS_ALLOC_SPACE_FLAGS_FIXED_OFFSET, .offset_or_align = base,
      };
      err = xioctl(as.as_fd, NVGPU_AS_IOCTL_ALLOC_SPACE, &sp);
      if (err == 0 || window <= (1ull << 30)) break;
   }
   CHECK(err == 0, "ALLOC_SPACE FIXED_OFFSET %" PRIu64 " GiB at 0x%" PRIx64 ": %s",
         window >> 30, base, err ? strerror(-err) : "ok");
   if (err) return 1;

   /* flags per dialect */
   uint32_t rw = NVGPU_AS_MAP_FLAGS_FIXED_OFFSET | (NVGPU_AS_MAP_ACCESS_READ_WRITE << NVGPU_AS_MAP_FLAGS_ACCESS_SHIFT);
   if (r35) rw |= NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL;
   const uint32_t cached_flags = rw | NVGPU_AS_MAP_FLAGS_CACHEABLE;
   const uint32_t coh_flags = rw | (r35 ? (NVGPU_AS_MAP_FLAGS_IO_COHERENT | NVGPU_AS_MAP_FLAGS_PLATFORM_ATOMIC)
                                        : NVGPU_AS_MAP_FLAGS_SYSTEM_COHERENT);

   int variant = 0;
   struct buf cached = { 0 }, wc = { 0 };
   err = buf_new(nvmap, &cached, 1 << 20, NVMAP_HANDLE_INNER_CACHEABLE, &variant);
   CHECK(err == 0, "nvmap cached buffer 1 MiB (ALLOC layout %d B): %s", variant, err ? strerror(-err) : "ok");
   err = buf_new(nvmap, &wc, 1 << 20, NVMAP_HANDLE_WRITE_COMBINE, &variant);
   CHECK(err == 0, "nvmap write-combined buffer 1 MiB: %s", err ? strerror(-err) : "ok");
   if (!cached.fd || !wc.fd) return 1;

   cached.cpu = mmap(NULL, cached.size, PROT_READ | PROT_WRITE, MAP_SHARED, cached.fd, 0);
   wc.cpu = mmap(NULL, wc.size, PROT_READ | PROT_WRITE, MAP_SHARED, wc.fd, 0);
   CHECK(cached.cpu != MAP_FAILED && wc.cpu != MAP_FAILED, "mmap(dmabuf) cached+wc: %s", strerror(errno));
   if (cached.cpu == MAP_FAILED || wc.cpu == MAP_FAILED) { cached.cpu = wc.cpu = NULL; return 1; }

   int zeroed = 1;
   for (uint64_t i = 0; i < cached.size / 8; i++) if (((uint64_t *)cached.cpu)[i]) { zeroed = 0; break; }
   for (uint64_t i = 0; i < wc.size / 8; i++) if (((uint64_t *)wc.cpu)[i]) { zeroed = 0; break; }
   CHECK(zeroed, "ZEROED_PAGES: both buffers read back as zero");

   for (uint64_t i = 0; i < cached.size / 8; i++) ((uint64_t *)cached.cpu)[i] = 0xc0ffee0000000000ull | i;
   for (uint64_t i = 0; i < wc.size / 8; i++) ((uint64_t *)wc.cpu)[i] = 0xfeed000000000000ull | i;
   int mismatch = 0;
   for (uint64_t i = 0; i < cached.size / 8; i++) if (((uint64_t *)cached.cpu)[i] != (0xc0ffee0000000000ull | i)) mismatch++;
   CHECK(mismatch == 0, "CPU write/read pattern");

   const uint64_t va0 = base + (1ull << 20);
   err = gpu_map(as.as_fd, cached_flags, &cached, va0, 0, cached.size);
   CHECK(err == 0, "MAP_BUFFER_EX cached full (flags 0x%x) at 0x%" PRIx64 ": %s", cached_flags, va0, err ? strerror(-err) : "ok");
   err = gpu_map(as.as_fd, coh_flags, &wc, va0 + (4 << 20), 0, wc.size);
   CHECK(err == 0, "MAP_BUFFER_EX coherent full (flags 0x%x): %s", coh_flags, err ? strerror(-err) : "ok");

   err = gpu_map(as.as_fd, cached_flags, &wc, va0 + 16384, 0, 8192);
   CHECK(err != 0, "overlapping map rejected: %s", err ? strerror(-err) : "accepted (BAD)");

   err = gpu_map(as.as_fd, cached_flags, &cached, va0 + (8 << 20), 64 << 10, 128 << 10);
   CHECK(err == 0, "partial mapping buffer_offset=64K size=128K: %s", err ? strerror(-err) : "ok");

   err = gpu_unmap(as.as_fd, va0);
   CHECK(err == 0, "UNMAP_BUFFER full mapping: %s", err ? strerror(-err) : "ok");
   err = gpu_map(as.as_fd, cached_flags, &cached, va0, 0, cached.size);
   CHECK(err == 0, "re-MAP of the unmapped range: %s", err ? strerror(-err) : "ok");

   err = gpu_unmap(as.as_fd, va0 + 4096);
   CHECK(err != 0, "UNMAP in the middle of a mapping rejected (=> partial unbind needs REMAP): %s",
         err ? strerror(-err) : "accepted");
   if (err == 0) gpu_map(as.as_fd, cached_flags, &cached, va0 + 4096, 4096, 4096), (void)0;

   /* Verify the kernel dialect rule: the other dialect's flag must be refused */
   uint32_t bad = r35 ? (cached_flags & ~NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL) : (cached_flags | NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL);
   err = gpu_map(as.as_fd, bad, &wc, va0 + (32 << 20), 0, 4096);
   printf("INFO  dialect cross-check (%s bit 8 %s): kernel says %s\n", r35 ? "R35 without" : "R36+ with",
          r35 ? "(expect refusal)" : "(expect refusal)", err ? strerror(-err) : "accepted");
   if (err == 0) gpu_unmap(as.as_fd, va0 + (32 << 20));

   struct nvgpu_gpu_get_gpu_time_args t0 = { 0 }, t1 = { 0 };
   int e0 = xioctl(ctrl, NVGPU_GPU_IOCTL_GET_GPU_TIME, &t0);
   usleep(1000);
   int e1 = xioctl(ctrl, NVGPU_GPU_IOCTL_GET_GPU_TIME, &t1);
   CHECK(!e0 && !e1 && t1.gpu_timestamp > t0.gpu_timestamp, "GET_GPU_TIME monotonic (%" PRIu64 " -> %" PRIu64 " ns)",
         t0.gpu_timestamp, t1.gpu_timestamp);

   /* teardown in the order nvkmd_nvgpu uses: unmap GPU, close dmabuf, free handle */
   for (uint64_t va = va0; va <= va0 + (8 << 20); va += (4 << 20)) (void)gpu_unmap(as.as_fd, va);
   (void)gpu_unmap(as.as_fd, va0 + 4096);
   (void)gpu_unmap(as.as_fd, va0 + (8 << 20));
   buf_free(nvmap, &cached);
   buf_free(nvmap, &wc);
   struct nvgpu_as_free_space_args fs = { .offset = base, .pages = window / 4096, .page_size = 4096 };
   err = xioctl(as.as_fd, NVGPU_AS_IOCTL_FREE_SPACE, &fs);
   CHECK(err == 0, "FREE_SPACE: %s", err ? strerror(-err) : "ok");
   close(as.as_fd); close(nvmap); close(ctrl);
   return 0;
}

int main(int argc, char **argv)
{
   const char *ctrl = getenv("NVK_NVGPU_CTRL");
   if (!ctrl) ctrl = NVGPU_DEV_CTRL_PATH;
   int rounds = 1;
   for (int i = 1; i < argc; i++)
      if (!strcmp(argv[i], "-n") && i + 1 < argc) rounds = atoi(argv[++i]);

   int open_fds_before = 0;
   for (int fd = 0; fd < 1024; fd++) if (fcntl(fd, F_GETFD) != -1) open_fds_before++;
   for (int r = 0; r < rounds; r++) one_round(ctrl, r == 0);
   int open_fds_after = 0;
   for (int fd = 0; fd < 1024; fd++) if (fcntl(fd, F_GETFD) != -1) open_fds_after++;
   CHECK(open_fds_before == open_fds_after, "no fd leaked over %d round(s): %d -> %d", rounds, open_fds_before, open_fds_after);

   printf("%s: %d failure(s)\n", failures ? "RESULT FAIL" : "RESULT PASS", failures);
   return failures ? 1 : 0;
}
