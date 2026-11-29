// cma_leak_repro.c - userspace reproducer for "every NEW scanout buffer burns CMA for good" on L4 (report 28 section 11), WITHOUT Hyprland.
// It separates a kernel leak from a userspace one: the program only uses dumb buffers, AddFB2 and (mode "scanout") SetCrtc.
//
//   cma_leak_repro gem     [-n N] [-s WxH]   create + destroy a dumb buffer N times (GEM alloc/free pairing; never scanned out)     needs no master
//   cma_leak_repro fb      [-n N] [-s WxH]   create + AddFB2 + RmFB + destroy N times (framebuffer refcounts; never scanned out)       needs no master
//   cma_leak_repro scanout [-n N] [-s WxH]   create a NEW buffer, SetCrtc() it on HDMI-A-1 (primary plane pin through plane.c
//                                            tegra_dc_pin() + host1x_bo_pin() cache), then RmFB + destroy the previous one; N rounds,
//                                            every round a buffer the DC has never seen. The display shows the test pattern.   NEEDS DRM MASTER
//                                            (stop sddm first; Main starts it again: `systemctl start sddm`)
//   options: -d /dev/dri/cardN (default card1)  -g MIB hard stop when CmaFree < MIB (default 128)  -m WxH (mode for scanout, default the
//            connector's preferred mode)  -k keep going after a leak is detected
// Every round prints CmaFree (MiB, /proc/meminfo) and the drift to the start. Exit 0 = drift <= 16 MiB over the whole run, 1 = leak, 3 = guard.
// Expected on the unpatched OOT tree: gem 0, fb 0, scanout = -(buffer size) PER ROUND (the cached DC mapping keeps the GEM object alive;
// patch 0405). With 0405 all three must show ~0. BURNS CMA on the broken kernel: the guard stops it; a reboot gives the CMA back.
// Build (on the board): gcc -O1 -Wall -I/usr/include/libdrm cma_leak_repro.c -o cma_leak_repro -ldrm
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/mman.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <drm_fourcc.h>

static long cma_free_mib(void)
{
	FILE *f = fopen("/proc/meminfo", "r");
	char l[128];
	long kb = -1;
	while (f && fgets(l, sizeof l, f))
		if (sscanf(l, "CmaFree: %ld kB", &kb) == 1)
			break;
	if (f)
		fclose(f);
	return kb < 0 ? -1 : kb / 1024;
}

struct buf { uint32_t handle, fb_id, pitch; uint64_t size; };

static int mk_buf(int fd, uint32_t w, uint32_t h, int addfb, struct buf *b)
{
	struct drm_mode_create_dumb c = { .width = w, .height = h, .bpp = 32 };
	memset(b, 0, sizeof *b);
	if (drmIoctl(fd, DRM_IOCTL_MODE_CREATE_DUMB, &c))
		return -errno;
	b->handle = c.handle; b->pitch = c.pitch; b->size = c.size;
	if (addfb) {
		uint32_t handles[4] = { b->handle }, pitches[4] = { b->pitch }, offsets[4] = { 0 };
		if (drmModeAddFB2(fd, w, h, DRM_FORMAT_XRGB8888, handles, pitches, offsets, &b->fb_id, 0)) {
			int e = -errno;
			struct drm_mode_destroy_dumb d = { .handle = b->handle };
			drmIoctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &d);
			return e;
		}
	}
	return 0;
}

static void paint(int fd, struct buf *b, uint32_t h, unsigned seed)
{
	struct drm_mode_map_dumb m = { .handle = b->handle };
	if (drmIoctl(fd, DRM_IOCTL_MODE_MAP_DUMB, &m))
		return;
	uint8_t *p = mmap(NULL, b->size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, m.offset);
	if (p == MAP_FAILED)
		return;
	for (uint32_t y = 0; y < h; y++)
		memset(p + (uint64_t)y * b->pitch, (int)(32 + (y * 200 / h) + seed * 40), b->pitch);   // a horizontal ramp, a different tone per round
	munmap(p, b->size);
}

static void rm_buf(int fd, struct buf *b)
{
	if (b->fb_id)
		drmModeRmFB(fd, b->fb_id);
	if (b->handle) {
		struct drm_mode_destroy_dumb d = { .handle = b->handle };
		drmIoctl(fd, DRM_IOCTL_MODE_DESTROY_DUMB, &d);
	}
	memset(b, 0, sizeof *b);
}

int main(int argc, char **argv)
{
	const char *dev = "/dev/dri/card1", *mode = argc > 1 ? argv[1] : "";
	int n = 4, keep = 0;
	long guard = 128;
	unsigned w = 3840, h = 2160, mw = 0, mh = 0;
	int opt;
	optind = 2;
	while ((opt = getopt(argc, argv, "n:s:d:g:m:k")) != -1) {
		switch (opt) {
		case 'n': n = atoi(optarg); break;
		case 's': sscanf(optarg, "%ux%u", &w, &h); break;
		case 'd': dev = optarg; break;
		case 'g': guard = atol(optarg); break;
		case 'm': sscanf(optarg, "%ux%u", &mw, &mh); break;
		case 'k': keep = 1; break;
		default: return 2;
		}
	}
	if (strcmp(mode, "gem") && strcmp(mode, "fb") && strcmp(mode, "scanout")) {
		fprintf(stderr, "usage: %s gem|fb|scanout [-n N] [-s WxH] [-d card] [-g guardMiB] [-m WxH] [-k]\n", argv[0]);
		return 2;
	}
	int fd = open(dev, O_RDWR | O_CLOEXEC);
	if (fd < 0) { perror(dev); return 2; }

	drmModeConnector *conn = NULL;
	drmModeModeInfo mi;
	uint32_t crtc_id = 0;
	int scan = !strcmp(mode, "scanout");
	if (scan) {
		drmModeRes *res = drmModeGetResources(fd);
		for (int i = 0; res && i < res->count_connectors && !conn; i++) {
			drmModeConnector *c = drmModeGetConnector(fd, res->connectors[i]);
			if (c && c->connector_type == DRM_MODE_CONNECTOR_HDMIA && c->connection == DRM_MODE_CONNECTED && c->count_modes)
				conn = c;
			else if (c)
				drmModeFreeConnector(c);
		}
		if (!conn) { fprintf(stderr, "no connected HDMI-A connector\n"); return 2; }
		int sel = 0;
		for (int i = 0; i < conn->count_modes; i++)   // the preferred mode, or -m WxH at the lowest refresh
			if (mw ? (conn->modes[i].hdisplay == mw && conn->modes[i].vdisplay == mh && conn->modes[i].vrefresh <= 60)
			       : (conn->modes[i].type & DRM_MODE_TYPE_PREFERRED)) { sel = i; break; }
		mi = conn->modes[sel];
		w = mi.hdisplay; h = mi.vdisplay;
		drmModeEncoder *enc = drmModeGetEncoder(fd, conn->encoders[0]);
		for (int i = 0; res && enc && i < res->count_crtcs; i++)
			if (enc->possible_crtcs & (1u << i)) { crtc_id = res->crtcs[i]; break; }
		if (!crtc_id) { fprintf(stderr, "no crtc\n"); return 2; }
		printf("scanout on %s: crtc %u mode %s %ux%u@%u (needs DRM master; a failure below with EACCES/EBUSY = something else holds it)\n", dev, crtc_id, mi.name, w, h, mi.vrefresh);
	}

	long start = cma_free_mib(), prev = start;
	printf("%s: %dx%d, %d rounds, CmaFree start %ld MiB, guard %ld MiB\n", mode, w, h, n, start, guard);
	struct buf cur = { 0 }, old = { 0 };
	int leaked = 0;
	for (int r = 1; r <= n; r++) {
		long need = (long)w * ((h + 15) / 16 * 16) * 4 / 1048576 + 2;
		if (cma_free_mib() < guard + need) {
			printf("STOP: CmaFree %ld MiB < guard %ld + buffer %ld MiB\n", cma_free_mib(), guard, need);
			if (scan && old.handle) rm_buf(fd, &old);
			return 3;
		}
		int e = mk_buf(fd, w, h, strcmp(mode, "gem") != 0, &cur);
		if (e) { printf("round %d: create failed: %s\n", r, strerror(-e)); return 1; }
		if (scan) {
			paint(fd, &cur, h, (unsigned)r);
			if (drmModeSetCrtc(fd, crtc_id, cur.fb_id, 0, 0, &conn->connector_id, 1, &mi)) {
				printf("round %d: drmModeSetCrtc: %s (stop sddm first; this needs DRM master)\n", r, strerror(errno));
				rm_buf(fd, &cur);
				return 2;
			}
			if (old.handle)
				rm_buf(fd, &old);      // the previous buffer is no longer scanned out: must be freed by now
			old = cur;
		} else {
			rm_buf(fd, &cur);
		}
		usleep(300000);                // let the deferred free (the atomic commit's cleanup) run
		long now = cma_free_mib();
		printf("round %2d: CmaFree %4ld MiB  (round %+ld MiB, total %+ld MiB)\n", r, now, now - prev, now - start);
		if (start - now > 16 && !keep) { leaked = 1; break; }
		prev = now;
	}
	if (scan && old.handle) {
		// leave the last buffer on screen until exit: closing the fd drops master; Main restarts sddm. Free it explicitly to see the final delta.
		rm_buf(fd, &old);
		usleep(300000);
	}
	long end = cma_free_mib();
	long drift = end - start;
	printf("RESULT %s: start %ld, end %ld MiB, drift %+ld MiB -> %s\n", mode, start, end, drift, (start - end > 16 || leaked) ? "LEAK" : "no leak");
	return (start - end > 16 || leaked) ? 1 : 0;
}
