/*
 * Copyright © 2026 The xavier project contributors
 * SPDX-License-Identifier: MIT
 *
 * LD_PRELOAD emulation of just enough of /dev/nvgpu/igpu0/ctrl, the address
 * space fd and /dev/nvmap to run nvkmd_nvgpu (and test/nvgpu-smoke.c) on a
 * machine without a Jetson (e.g. aarch64 binaries under qemu-user).
 *
 * THIS IS A TEST DOUBLE, NOT A MEASUREMENT.  The GV11B characteristics it
 * returns are plausible values assembled from public documentation and the
 * measured field offsets; the point is to exercise nvkmd_nvgpu's logic
 * (request sizes, flag dialects, VA bookkeeping, leak checks), not to show
 * what the hardware does.  The ioctl request-code and argument-layout
 * validation strictly follows nvkmd_nvgpu_abi.h, which in turn is checked
 * against the measured CUDA trace (test/abi-check.c).
 *
 * Environment:
 *   NVGPU_MOCK_DIALECT=r35|r36|r39   (default r35) selects which ioctl
 *       layouts / MAP_BUFFER_EX flag set the "kernel" accepts
 *   NVGPU_MOCK_REPORT=1              print a summary (and leak report) at exit
 *   NVGPU_MOCK_VERBOSE=1             trace every emulated ioctl
 *   NVGPU_MOCK_DEVICES=none          pretend /dev/nvgpu does not exist
 *   NVGPU_MOCK_CHIP=<hex>            override impl so arch+impl != 0x15b (negative test)
 *   NVGPU_MOCK_FAIL_ALLOC_SPACE_GB=N make ALLOC_SPACE fail above N GiB (tests the halving loop)
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "nvkmd_nvgpu_abi.h"

#define MAX_FD 4096
enum kind { K_NONE, K_CTRL, K_AS, K_NVMAP, K_BUF };

struct mapping { uint64_t va, size; int fd; uint64_t buf_off; };
struct resv { uint64_t start, size; };
struct handle { int memfd; uint64_t size; int allocd; int live; };

static struct {
   pthread_mutex_t lock;
   enum kind kind[MAX_FD];
   int dialect;                     /* 35, 36, 39 */
   int verbose, report;
   /* AS state (one AS per process is enough for the tests) */
   struct resv resv[16]; int nresv;
   struct mapping maps[8192]; int nmaps;
   /* nvmap */
   struct handle handles[8192]; int nhandles;
   unsigned long n_ioctl, n_enotty, n_einval, n_map, n_unmap, n_alloc, n_free;
   int inited;
} S = { .lock = PTHREAD_MUTEX_INITIALIZER };

static int (*real_open)(const char *, int, ...);
static int (*real_ioctl)(int, unsigned long, ...);
static int (*real_close)(int);

static void report(void);

static void init(void)
{
   if (S.inited) return;
   S.inited = 1;
   real_open = dlsym(RTLD_NEXT, "open");
   real_ioctl = dlsym(RTLD_NEXT, "ioctl");
   real_close = dlsym(RTLD_NEXT, "close");
   const char *d = getenv("NVGPU_MOCK_DIALECT");
   S.dialect = d && !strcmp(d, "r36") ? 36 : d && !strcmp(d, "r39") ? 39 : 35;
   S.verbose = getenv("NVGPU_MOCK_VERBOSE") != NULL;
   S.report = getenv("NVGPU_MOCK_REPORT") != NULL;
   if (S.report) atexit(report);
}

#define V(...) do { if (S.verbose) fprintf(stderr, "[mock] " __VA_ARGS__); } while (0)

static int fake_fd(enum kind k)
{
   int fd = real_open("/dev/null", O_RDWR | O_CLOEXEC);
   if (fd >= 0 && fd < MAX_FD) S.kind[fd] = k;
   return fd;
}

static int is_dev(const char *p, const char *want) { return p && !strcmp(p, want); }

static int mock_open(const char *path)
{
   const char *none = getenv("NVGPU_MOCK_DEVICES");
   if (none && !strcmp(none, "none")) return -2;
   const char *ov = getenv("NVK_NVGPU_CTRL");
   if (is_dev(path, NVGPU_DEV_CTRL_PATH) || (ov && is_dev(path, ov) && ov[0]))
      return fake_fd(K_CTRL);
   if (is_dev(path, NVMAP_DEV_PATH)) return fake_fd(K_NVMAP);
   return -2;
}

int open(const char *path, int flags, ...)
{
   init();
   mode_t mode = 0;
   if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap); }
   if (path && !strncmp(path, "/dev/n", 6)) {
      pthread_mutex_lock(&S.lock);
      int fd = mock_open(path);
      pthread_mutex_unlock(&S.lock);
      if (fd >= 0) return fd;
      if (fd == -2 && (is_dev(path, NVGPU_DEV_CTRL_PATH) || is_dev(path, NVMAP_DEV_PATH))) { errno = ENOENT; return -1; }
   }
   return real_open(path, flags, mode);
}
int open64(const char *path, int flags, ...)
{
   mode_t mode = 0;
   if (flags & O_CREAT) { va_list ap; va_start(ap, flags); mode = va_arg(ap, mode_t); va_end(ap); }
   return open(path, flags, mode);
}
int __open_2(const char *path, int flags) { return open(path, flags, 0); }
int __open64_2(const char *path, int flags) { return open(path, flags, 0); }

int close(int fd)
{
   init();
   if (fd >= 0 && fd < MAX_FD && S.kind[fd] != K_NONE) {
      pthread_mutex_lock(&S.lock);
      S.kind[fd] = K_NONE;
      pthread_mutex_unlock(&S.lock);
   }
   return real_close(fd);
}

/* ---- ctrl ---- */
static void fill_chars(struct nvgpu_gpu_characteristics *c)
{
   memset(c, 0, sizeof(*c));
   const char *chip = getenv("NVGPU_MOCK_CHIP");
   c->arch = NVGPU_GPU_ARCH_GV110;
   c->impl = chip ? (uint32_t)strtoul(chip, NULL, 16) : NVGPU_GPU_IMPL_GV11B;
   c->num_gpc = 2; c->gpc_mask = 0x3; c->num_tpc_per_gpc = 2;
   c->big_page_size = 0x10000; c->gpu_va_bit_count = 40;
   c->twod_class = 0x902d; c->threed_class = 0xc397; c->compute_class = 0xc3c0;
   c->gpfifo_class = 0xc36f; c->inline_to_memory_class = 0xa140; c->dma_copy_class = 0xc3b5;
   c->flags = NVGPU_GPU_FLAGS_SUPPORT_PARTIAL_MAPPINGS | NVGPU_GPU_FLAGS_SUPPORT_SPARSE_ALLOCS |
              NVGPU_GPU_FLAGS_SUPPORT_SYNC_FENCE_FDS | NVGPU_GPU_FLAGS_SUPPORT_USERSPACE_MANAGED_AS |
              NVGPU_GPU_FLAGS_SUPPORT_TSG | NVGPU_GPU_FLAGS_SUPPORT_IO_COHERENCE |
              NVGPU_GPU_FLAGS_SUPPORT_SYNCPOINT_ADDRESS | NVGPU_GPU_FLAGS_SUPPORT_USER_SYNCPOINT |
              NVGPU_GPU_FLAGS_SUPPORT_USERMODE_SUBMIT | NVGPU_GPU_FLAGS_SUPPORT_REMAP;
   if (S.dialect == 35) c->flags |= NVGPU_GPU_FLAGS_SUPPORT_MAP_DIRECT_KIND_CTRL;
   memcpy(c->chipname, "gv11b", 5);
   c->max_gpc_count = 2;
}

static int ctrl_ioctl(unsigned long req, void *arg)
{
   if (req == NVGPU_GPU_IOCTL_GET_CHARACTERISTICS) {
      struct nvgpu_gpu_get_characteristics *g = arg;
      struct nvgpu_gpu_characteristics full;
      fill_chars(&full);
      size_t n = g->buf_size < sizeof(full) ? g->buf_size : sizeof(full);
      memcpy((void *)(uintptr_t)g->buf_addr, &full, n);
      g->buf_size = sizeof(full);
      return 0;
   }
   if (req == NVGPU_GPU_IOCTL_GET_TPC_MASKS) {
      struct nvgpu_gpu_get_tpc_masks_args *a = arg;
      uint32_t m[2] = { 3, 3 };
      if (a->mask_buf_size >= sizeof(m)) memcpy((void *)(uintptr_t)a->mask_buf_addr, m, sizeof(m));
      a->mask_buf_size = sizeof(m);
      return 0;
   }
   if (req == NVGPU_GPU_IOCTL_ALLOC_AS) {
      struct nvgpu_gpu_alloc_as_args *a = arg;
      if (!(a->flags & NVGPU_GPU_ALLOC_AS_FLAGS_UNIFIED_VA) || a->va_range_split || a->big_page_size) {
         V("ALLOC_AS: unexpected args flags=%x split=%lx big=%u\n", a->flags, (unsigned long)a->va_range_split, a->big_page_size);
         return -EINVAL;
      }
      a->as_fd = fake_fd(K_AS);
      S.nresv = 0; S.nmaps = 0;
      V("ALLOC_AS [%lx,%lx) -> fd %d\n", (unsigned long)a->va_range_start, (unsigned long)a->va_range_end, a->as_fd);
      return a->as_fd < 0 ? -ENOMEM : 0;
   }
   if (req == NVGPU_GPU_IOCTL_GET_GPU_TIME) {
      struct nvgpu_gpu_get_gpu_time_args *a = arg;
      struct timespec ts; clock_gettime(CLOCK_MONOTONIC, &ts);
      a->gpu_timestamp = (uint64_t)ts.tv_sec * 1000000000ull + ts.tv_nsec;
      return 0;
   }
   return -ENOTTY;
}

/* ---- AS ---- */
static int in_resv(uint64_t va, uint64_t size)
{
   for (int i = 0; i < S.nresv; i++)
      if (va >= S.resv[i].start && va + size <= S.resv[i].start + S.resv[i].size) return 1;
   return 0;
}

static int as_ioctl(unsigned long req, void *arg)
{
   if (req == NVGPU_AS_IOCTL_ALLOC_SPACE) {
      struct nvgpu_as_alloc_space_args *a = arg;
      if (a->page_size != 4096 || !(a->flags & NVGPU_AS_ALLOC_SPACE_FLAGS_FIXED_OFFSET)) return -EINVAL;
      const char *lim = getenv("NVGPU_MOCK_FAIL_ALLOC_SPACE_GB");
      if (lim && a->pages * 4096ull > strtoull(lim, NULL, 0) * (1ull << 30)) return -ENOMEM;
      if (S.nresv >= 16) return -ENOMEM;
      S.resv[S.nresv++] = (struct resv){ a->offset_or_align, a->pages * 4096ull };
      V("ALLOC_SPACE @%lx pages=%lx\n", (unsigned long)a->offset_or_align, (unsigned long)a->pages);
      return 0;
   }
   if (req == NVGPU_AS_IOCTL_FREE_SPACE) {
      struct nvgpu_as_free_space_args *a = arg;
      for (int i = 0; i < S.nresv; i++)
         if (S.resv[i].start == a->offset) { S.resv[i] = S.resv[--S.nresv]; return 0; }
      return -EINVAL;
   }
   if (req == NVGPU_AS_IOCTL_MAP_BUFFER_EX) {
      struct nvgpu_as_map_buffer_ex_args *a = arg;
      uint32_t f = a->flags;
      const uint32_t access = (f >> NVGPU_AS_MAP_FLAGS_ACCESS_SHIFT) & 3;
      if (!(f & NVGPU_AS_MAP_FLAGS_FIXED_OFFSET)) { V("MAP: not FIXED\n"); return -EINVAL; }
      if (S.dialect == 35) {
         if (!(f & NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL)) { V("MAP: R35 needs DIRECT_KIND_CTRL (bit 8)\n"); return -EINVAL; }
      } else {
         if (f & (NVGPU_AS_MAP_FLAGS_DIRECT_KIND_CTRL | NVGPU_AS_MAP_FLAGS_IO_COHERENT)) { V("MAP: bits 4/8 invalid on R36+\n"); return -EINVAL; }
      }
      if (access != NVGPU_AS_MAP_ACCESS_READ_WRITE) return -EINVAL;
      if (a->page_size != 4096) return -EINVAL;
      if (a->compr_kind != NVGPU_KIND_INVALID && a->compr_kind < 0) return -EINVAL;
      if ((a->offset | a->buffer_offset | a->mapping_size) & 4095 || !a->mapping_size) return -EINVAL;
      if (a->dmabuf_fd >= MAX_FD || S.kind[a->dmabuf_fd] != K_BUF) { V("MAP: bad dmabuf fd %u\n", a->dmabuf_fd); return -EBADF; }
      struct stat st; if (fstat(a->dmabuf_fd, &st) || a->buffer_offset + a->mapping_size > (uint64_t)st.st_size) return -EINVAL;
      if (!in_resv(a->offset, a->mapping_size)) { V("MAP: outside any ALLOC_SPACE reservation\n"); return -EINVAL; }
      for (int i = 0; i < S.nmaps; i++)
         if (a->offset < S.maps[i].va + S.maps[i].size && S.maps[i].va < a->offset + a->mapping_size) { V("MAP: overlap\n"); return -EINVAL; }
      if (S.nmaps >= 8192) return -ENOMEM;
      S.maps[S.nmaps++] = (struct mapping){ a->offset, a->mapping_size, a->dmabuf_fd, a->buffer_offset };
      S.n_map++;
      V("MAP va=%lx size=%lx off=%lx flags=%x kind=%d\n", (unsigned long)a->offset, (unsigned long)a->mapping_size,
        (unsigned long)a->buffer_offset, f, a->incompr_kind);
      return 0;
   }
   if (req == NVGPU_AS_IOCTL_UNMAP_BUFFER) {
      struct nvgpu_as_unmap_buffer_args *a = arg;
      for (int i = 0; i < S.nmaps; i++)
         if (S.maps[i].va == a->offset) { S.maps[i] = S.maps[--S.nmaps]; S.n_unmap++; V("UNMAP %lx\n", (unsigned long)a->offset); return 0; }
      V("UNMAP %lx: no mapping starts here\n", (unsigned long)a->offset);
      return -EINVAL;
   }
   return -ENOTTY;
}

/* ---- nvmap ---- */
static int alloc_size_ok(unsigned long req)
{
   switch (S.dialect) {
   case 35: return req == NVMAP_IOC_ALLOC_R35;
   case 36: return req == NVMAP_IOC_ALLOC_R36;
   default: return req == NVMAP_IOC_ALLOC_R39;
   }
}

static int nvmap_ioctl(unsigned long req, void *arg, unsigned long raw)
{
   if (req == NVMAP_IOC_CREATE) {
      struct nvmap_create_handle *a = arg;
      if (S.nhandles >= 8192 || !a->size_or_fd || (a->size_or_fd & 4095)) return -EINVAL;
      int memfd = memfd_create("nvmap-mock", MFD_CLOEXEC);
      if (memfd < 0 || ftruncate(memfd, a->size_or_fd)) return -ENOMEM;
      S.handles[S.nhandles] = (struct handle){ memfd, a->size_or_fd, 0, 1 };
      a->handle = 0x80000000u | (uint32_t)S.nhandles++;
      return 0;
   }
   if (_IOC_NR(req) == 3 && _IOC_TYPE(req) == NVMAP_IOC_MAGIC) {
      if (!alloc_size_ok(req)) return -ENOTTY;
      uint32_t h = *(uint32_t *)arg, heap = ((uint32_t *)arg)[1], flags = ((uint32_t *)arg)[2], align = ((uint32_t *)arg)[3];
      uint32_t idx = h & 0x7fffffff;
      if (!(h & 0x80000000u) || idx >= (uint32_t)S.nhandles || !S.handles[idx].live) return -EINVAL;
      if (!(heap & NVMAP_HEAP_IOVMM) || align < 4096 || (align & (align - 1))) return -EINVAL;
      if (flags & ~(0x3u | NVMAP_HANDLE_ZEROED_PAGES)) return -EINVAL;
      S.handles[idx].allocd = 1; S.n_alloc++;
      V("nvmap ALLOC h=%x flags=%x\n", h, flags);
      return 0;
   }
   if (req == NVMAP_IOC_GET_FD) {
      struct nvmap_create_handle *a = arg;
      uint32_t idx = a->handle & 0x7fffffff;
      if (!(a->handle & 0x80000000u) || idx >= (uint32_t)S.nhandles || !S.handles[idx].live || !S.handles[idx].allocd) return -EINVAL;
      int fd = fcntl(S.handles[idx].memfd, F_DUPFD_CLOEXEC, 3);
      if (fd < 0) return -EMFILE;
      if (fd < MAX_FD) S.kind[fd] = K_BUF;
      a->size_or_fd = fd;
      return 0;
   }
   if (req == NVMAP_IOC_FREE) {
      uint32_t idx = (uint32_t)raw & 0x7fffffff;
      if (!((uint32_t)raw & 0x80000000u) || idx >= (uint32_t)S.nhandles || !S.handles[idx].live) return -EINVAL;
      S.handles[idx].live = 0; real_close(S.handles[idx].memfd); S.n_free++;
      return 0;
   }
   if (req == NVMAP_IOC_CACHE) return 0;
   return -ENOTTY;
}

int ioctl(int fd, unsigned long req, ...)
{
   init();
   va_list ap; va_start(ap, req); void *arg = va_arg(ap, void *); va_end(ap);
   if (fd < 0 || fd >= MAX_FD || S.kind[fd] == K_NONE || S.kind[fd] == K_BUF)
      return real_ioctl(fd, req, arg);
   pthread_mutex_lock(&S.lock);
   int r;
   switch (S.kind[fd]) {
   case K_CTRL: r = ctrl_ioctl(req, arg); break;
   case K_AS: r = as_ioctl(req, arg); break;
   case K_NVMAP: r = nvmap_ioctl(req, arg, (unsigned long)arg); break;
   default: r = -ENOTTY;
   }
   S.n_ioctl++;
   if (r == -ENOTTY) S.n_enotty++;
   if (r == -EINVAL) S.n_einval++;
   pthread_mutex_unlock(&S.lock);
   V("ioctl fd=%d req=%08lx -> %d\n", fd, req, r);
   if (r < 0) { errno = -r; return -1; }
   return r;
}

static void report(void)
{
   int live = 0;
   for (int i = 0; i < S.nhandles; i++) live += S.handles[i].live;
   fprintf(stderr, "[mock] dialect=r%d ioctls=%lu (ENOTTY %lu, EINVAL %lu) maps=%lu unmaps=%lu nvmap alloc=%lu free=%lu\n",
           S.dialect, S.n_ioctl, S.n_enotty, S.n_einval, S.n_map, S.n_unmap, S.n_alloc, S.n_free);
   fprintf(stderr, "[mock] at exit: %d live GPU mappings, %d live nvmap handles, %d reservations\n", S.nmaps, live, S.nresv);
}
