/*
 * cufile_gds_probe.cu - end-to-end GPUDirect Storage probe: O_DIRECT read from an NVMe ext4
 *                        file straight into GPU memory through cuFile, byte-compared.
 *
 * Why: proving that the kernel hands NVMe block requests to nvfs (nvidia-fs) is the only
 *      ground truth that GDS is native instead of a POSIX bounce-buffer fallback. The probe
 *      itself cannot tell the difference; read /proc/driver/nvidia-fs/stats around the run
 *      (nvfs built with CONFIG_NVFS_STATS=y), where nvfs_dma_map_sg_attrs / READ counters
 *      must move. See docs/research/omarchy-port/39-gds-port.md.
 *
 * Uses only the CUDA driver API (no cudart): CUDA 12.6's cuda_runtime.h does not compile
 *      against the board's glibc/gcc 16 headers (rsqrtf noexcept clash).
 *
 * Build (on the board; libcufile 1.11.1 from the cufile-repro stage; plain g++, NOT nvcc:
 *        CUDA 12.6's crt/math_functions.h does not compile against the board's glibc/gcc 16):
 *   CUD=/var/tmp/xavier-cuda126-stage/cufile-repro-20261120/root/usr/local/cuda-12.6/targets/aarch64-linux
 *   g++-12 -O2 -std=c++17 -o cufile_gds_probe cufile_gds_probe.cpp \
 *     -I$CUD/include -I/usr/local/cuda-12.6/targets/aarch64-linux/include \
 *     -L$CUD/lib -Xlinker -rpath -Xlinker $CUD/lib -lcufile \
 *     -L/usr/lib/aarch64-linux-gnu -lcuda
 *
 * Run (with the kprobe counter that proves the nvme -> nvfs path, see README.md):
 *   ./cufile_gds_probe /var/tmp/gds-test.bin
 *
 * Exit: 0 PASS (data identical), 2 usage/IO, 30 CUDA/cuFile API failure, 31 data mismatch.
 * Owner: GdsPort. Tested on 6.18.63-xavier4-gpu (L5).
 */
#include <cerrno>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cuda.h>
#include <cufile.h>

static uint64_t fnv1a(const uint8_t *p, size_t n)
{
	uint64_t h = 1469598103934665603ULL;
	for (size_t i = 0; i < n; i++) {
		h ^= p[i];
		h *= 1099511628211ULL;
	}
	return h;
}

#define CK(call)                                                              \
	do {                                                                  \
		CUresult r_ = (call);                                         \
		if (r_ != CUDA_SUCCESS) {                                      \
			const char *s_ = "?";                                  \
			cuGetErrorString(r_, &s_);                             \
			fprintf(stderr, "FAIL %s: %s (%d)\n", #call, s_,       \
				(int)r_);                                     \
			return 30;                                             \
		}                                                             \
	} while (0)

static bool ckf(CUfileError_t e, const char *what)
{
	if (e.err) {
		fprintf(stderr, "FAIL %s: err %d (cuFile error)\n", what,
			(int)e.err);
		return false;
	}
	return true;
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		fprintf(stderr, "usage: %s FILE\n", argv[0]);
		return 2;
	}
	const char *path = argv[1];

	struct stat st;
	if (stat(path, &st)) {
		perror("stat");
		return 2;
	}
	size_t io = (size_t)st.st_size < (8u << 20) ? (size_t)st.st_size : (8u << 20);
	io &= ~(size_t)4095;
	if (io < 65536) {
		fprintf(stderr, "file too small (%zu usable bytes)\n", io);
		return 2;
	}

	/* reference contents through the normal page-cache path */
	uint8_t *ref = (uint8_t *)malloc(io);
	if (!ref)
		return 2;
	int fd = open(path, O_RDONLY);
	if (fd < 0) {
		perror("open");
		return 2;
	}
	for (size_t got = 0; got < io;) {
		ssize_t r = read(fd, ref + got, io - got);
		if (r <= 0) {
			perror("read");
			return 2;
		}
		got += (size_t)r;
	}
	close(fd);
	uint64_t href = fnv1a(ref, io);
	printf("file %s: io %zu bytes, host fnv1a %016llx\n", path, io,
	       (unsigned long long)href);

	CUdevice dev;
	CUcontext ctx;
	CK(cuInit(0));
	CK(cuDeviceGet(&dev, 0));
	CK(cuCtxCreate(&ctx, 0, dev));

	int ver = 0;
	if (ckf(cuFileGetVersion(&ver), "cuFileGetVersion"))
		printf("libcufile version %d\n", ver);
	if (!ckf(cuFileDriverOpen(), "cuFileDriverOpen"))
		return 30;

	CUfileDrvProps_t props;
	memset(&props, 0, sizeof props);
	if (ckf(cuFileDriverGetProperties(&props), "cuFileDriverGetProperties"))
		printf("nvfs %u.%u max_direct_io_size %zu dstatusflags 0x%x "
		       "max_device_pinned_mem %u\n",
		       props.nvfs.major_version, props.nvfs.minor_version,
		       props.nvfs.max_direct_io_size, props.nvfs.dstatusflags,
		       props.max_device_pinned_mem_size);

	CUdeviceptr dp = 0;
	CK(cuMemAlloc(&dp, io));

	int fdd = open(path, O_RDONLY | O_DIRECT);
	if (fdd < 0) {
		perror("open O_DIRECT");
		return 2;
	}
	CUfileDescr_t descr;
	memset(&descr, 0, sizeof descr);
	descr.handle.fd = fdd;
	descr.type = CU_FILE_HANDLE_TYPE_OPAQUE_FD;
	CUfileHandle_t fh;
	if (!ckf(cuFileHandleRegister(&fh, &descr), "cuFileHandleRegister"))
		return 30;
	if (!ckf(cuFileBufRegister((void *)(uintptr_t)dp, io, 0),
		 "cuFileBufRegister"))
		return 30;

	/* known pattern first: a read that copies nothing must not be mistaken for data */
	CK(cuMemsetD8(dp, 0xAA, io));

	ssize_t n = cuFileRead(fh, (void *)(uintptr_t)dp, io, 0, 0);
	if (n < 0) {
		fprintf(stderr, "FAIL cuFileRead(%zu): %s\n", io,
			strerror(errno));
		return 30;
	}
	printf("cuFileRead full: %zd bytes\n", n);

	uint8_t *back = (uint8_t *)malloc(io);
	if (!back)
		return 2;
	CK(cuMemcpyDtoH(back, dp, io));
	uint64_t hdev = fnv1a(back, io);
	printf("gpu buffer fnv1a %016llx\n", (unsigned long long)hdev);
	size_t diff = 0, first = 0, untouched = 0;
	bool have_first = false;
	for (size_t i = 0; i < io; i++) {
		if (back[i] == 0xAA)
			untouched++;
		if (back[i] != ref[i]) {
			diff++;
			if (!have_first) {
				first = i;
				have_first = true;
			}
		}
	}
	printf("compare: %zu of %zu bytes differ", diff, io);
	if (have_first)
		printf(", first at %zu", first);
	printf(", %zu bytes still 0xAA\n", untouched);

	/*
	 * Second assertion, kept separate on purpose: 4 KiB from file offset 4096 must land at buffer
	 * offset 0. Running it into dp before the compare above (as the first version of this probe did)
	 * overwrites the first page with different file bytes and makes a correct read look wrong.
	 */
	const size_t off = 4096, len = 4096;
	CK(cuMemsetD8(dp, 0xAA, len));
	ssize_t n2 = cuFileRead(fh, (void *)(uintptr_t)dp, len, (off_t)off, 0);
	if (n2 < 0) {
		fprintf(stderr, "FAIL cuFileRead(offset %zu): %s\n", off,
			strerror(errno));
		return 30;
	}
	CK(cuMemcpyDtoH(back, dp, len));
	size_t off_diff = 0;
	for (size_t i = 0; i < len; i++)
		if (back[i] != ref[off + i])
			off_diff++;
	printf("cuFileRead @%zu: %zd bytes, %zu of %zu differ from file[%zu..%zu]\n",
	       off, n2, off_diff, len, off, off + len);

	cuFileBufDeregister((void *)(uintptr_t)dp);
	cuFileHandleDeregister(fh);
	close(fdd);
	cuFileDriverClose();
	cuMemFree(dp);
	cuCtxDestroy(ctx);

	if (n != (ssize_t)io) {
		fprintf(stderr, "FAIL short read: %zd of %zu\n", n, io);
		return 31;
	}
	if (hdev != href || diff != 0) {
		fprintf(stderr, "FAIL data mismatch (full read)\n");
		return 31;
	}
	if (off_diff != 0 || n2 != (ssize_t)len) {
		fprintf(stderr, "FAIL data mismatch (offset read)\n");
		return 31;
	}
	printf("PASS cuFile O_DIRECT read into GPU memory, data identical (full and offset read)\n");
	return 0;
}
