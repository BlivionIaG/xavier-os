/*
 * xcufile_zerocopy_probe.c - what GDS would actually buy on Xavier, measured without nvfs/cufile.
 *
 * Why: cuFile on Xavier is blocked by libcufile's platform table (docs/research/omarchy-port/39-gds-port.md
 *      section 8), and on Tegra the GPU memory IS system DRAM, so the dGPU reason for GDS (bypass host DRAM)
 *      does not exist. The remaining question is the copy count: the POSIX fallback reads into a bounce
 *      buffer and copies H2D (2 copies); a zero-copy path reads O_DIRECT straight into memory the GPU can
 *      read (0 copies). This probe measures exactly that on the same NVMe file.
 *
 * Build (on the board; driver API only, no cudart):
 *   gcc -O2 -o xcufile_zerocopy_probe xcufile_zerocopy_probe.c \
 *     -I/usr/local/cuda-12.6/targets/aarch64-linux/include -L/usr/lib/aarch64-linux-gnu -lcuda
 * Run: ./xcufile_zerocopy_probe FILE [MiB]
 *   FILE must exist and be at least MiB large (create with: head -c 805306368 /dev/urandom > f).
 *
 * Paths measured, all with the same aligned 4 MiB IO size and O_DIRECT where applicable:
 *   A  O_DIRECT pread -> cuMemAllocHost (pinned host memory, GPU-addressable via UVA)     0 copies
 *   B  O_DIRECT pread -> aligned malloc, then cuMemcpyHtoD into cuMemAlloc                 2 copies
 *   C  plain pread    -> aligned malloc (page cache warm after B's tail; reported as-is)   1 copy
 * Owner: GdsPort.
 */
#define _GNU_SOURCE
#include <cuda.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define IOCHUNK_MAX (64u << 20)
#define ALIGN 4096

static double now_s(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static void *aligned_alloc_page(size_t n)
{
	void *p = NULL;
	if (posix_memalign(&p, ALIGN, n))
		return NULL;
	return p;
}

static ssize_t pread_full(int fd, void *buf, size_t n, off_t off, int direct)
{
	size_t got = 0;
	while (got < n) {
		ssize_t r = pread(fd, (char *)buf + got, n - got, off + (off_t)got);
		if (r < 0) {
			if (errno == EINTR)
				continue;
			perror("pread");
			return -1;
		}
		if (r == 0)
			break;
		got += (size_t)r;
	}
	return (ssize_t)got;
}

static void report(const char *name, const char *path, double secs, size_t bytes)
{
	printf("%-46s %-4s %7.3f s  %6.2f GiB/s\n", name, path, secs,
	       (double)bytes / (1024.0 * 1024.0 * 1024.0) / secs);
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		fprintf(stderr, "usage: %s FILE [MiB] [chunkMiB]\n", argv[0]);
		return 2;
	}
	const char *path = argv[1];
	size_t mib = argc >= 3 ? (size_t)strtoul(argv[2], NULL, 10) : 512;
	size_t total = mib << 20;
	total &= ~(size_t)(ALIGN - 1);
	size_t chunk = (argc >= 4 ? (size_t)strtoul(argv[3], NULL, 10) : 4) << 20;
	if (chunk == 0 || chunk > IOCHUNK_MAX)
		chunk = 4u << 20;
	chunk &= ~(size_t)(ALIGN - 1);

	cuInit(0);
	CUdevice dev;
	cuDeviceGet(&dev, 0);
	CUcontext ctx;
	cuCtxCreate(&ctx, 0, dev);

	char name[64] = {0};
	cuDeviceGetName(name, sizeof name, dev);
	printf("device %s, %zu MiB per path, %zu MiB IO chunk\n", name, mib, chunk >> 20);

	/* A: pinned host memory, GPU-addressable */
	void *pin = NULL;
	CUresult r = cuMemAllocHost(&pin, chunk);
	if (r != CUDA_SUCCESS) {
		fprintf(stderr, "cuMemAllocHost failed %d\n", (int)r);
		return 2;
	}
	CUdeviceptr gpu_alias = 0;
	cuMemHostGetDevicePointer(&gpu_alias, pin, 0);

	int fd = open(path, O_RDONLY | O_DIRECT);
	if (fd < 0) {
		perror("open O_DIRECT");
		return 2;
	}
	double t0 = now_s();
	for (size_t off = 0; off < total; off += chunk) {
		if (pread_full(fd, pin, chunk, (off_t)off, 1) < 0)
			return 2;
	}
	double tA = now_s() - t0;
	report("A  O_DIRECT -> pinned host (GPU UVA)", "", tA, total);
	printf("     pinned buffer GPU alias 0x%llx (GPU can read it without a copy)\n",
	       (unsigned long long)gpu_alias);

	/* B: bounce buffer + H2D, what the cufile POSIX fallback does */
	void *bounce = aligned_alloc_page(chunk);
	CUdeviceptr devbuf = 0;
	cuMemAlloc(&devbuf, chunk);
	t0 = now_s();
	for (size_t off = 0; off < total; off += chunk) {
		if (pread_full(fd, bounce, chunk, (off_t)off, 1) < 0)
			return 2;
		cuMemcpyHtoD(devbuf, bounce, chunk);
	}
	double tB = now_s() - t0;
	report("B  O_DIRECT -> bounce -> H2D (POSIX fallback)", "", tB, total);
	close(fd);

	/* C: page-cache read into host memory, for reference only */
	fd = open(path, O_RDONLY);
	if (fd < 0) {
		perror("open");
		return 2;
	}
	t0 = now_s();
	for (size_t off = 0; off < total; off += chunk)
		if (pread_full(fd, bounce, chunk, (off_t)off, 0) < 0)
			return 2;
	double tC = now_s() - t0;
	report("C  page-cache pread -> host", "", tC, total);
	printf("A vs B: %.1f%% faster (%.2f vs %.2f GiB/s)\n", (tB / tA - 1.0) * 100.0,
	       (double)total / (1u << 30) / tA, (double)total / (1u << 30) / tB);

	close(fd);
	cuMemFree(devbuf);
	free(bounce);
	cuMemFreeHost(pin);
	cuCtxDestroy(ctx);
	return 0;
}
