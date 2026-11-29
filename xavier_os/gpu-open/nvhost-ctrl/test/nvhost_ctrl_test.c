// SPDX-License-Identifier: GPL-2.0-only
/*
 * nvhost_ctrl_test: exercises /dev/nvhost-ctrl (host1x-nvhost, patches/oot/0200-nvhost-ctrl-*.patch).
 *
 * Board-side test, run as root or as a member of the node's group (video):
 *     nvhost_ctrl_test               every test, one PASS/FAIL/SKIP line each, exit status 1 on any FAIL
 *     nvhost_ctrl_test -v            also print the values read back
 *     nvhost_ctrl_test -m            only the request-code matrix: every NVHOST_IOCTL_CTRL_* code that the
 *                                    R36.5.2 libnvrm_host1x issues on this node, called with harmless
 *                                    arguments, with the errno the kernel returns (no syncpoint is moved)
 *     nvhost_ctrl_test -d <node>     other node than /dev/nvhost-ctrl
 *
 * The syncpoint under test is a client managed one allocated through the node itself
 * (NVHOST_IOCTL_CTRL_ALLOC_SYNCPT), so no syncpoint owned by nvgpu or anyone else is touched.
 *
 * The request codes and argument layouts are a private copy of the relevant part of the R36.5 uapi header
 * (nvidia-oot include/uapi/linux/nvhost_ioctl.h, GPL-2.0-only, Copyright NVIDIA CORPORATION) so the test
 * builds without kernel headers. Each code is checked at compile time against the value that
 * libnvrm_host1x.so of 36.5.2 loads into the ioctl request register (see docs/research/omarchy-port/23-nvhost-ctrl.md).
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <time.h>
#include <unistd.h>

typedef uint8_t u8;
typedef int32_t s32;
typedef uint32_t u32;
typedef uint64_t u64;

#define NVHOST_IOCTL_MAGIC 'H'
#define NVHOST_SUBMIT_VERSION_MAX_SUPPORTED 2
#define NVHOST_MODULE_VI 2
#define NVHOST_MODULE_GPU 10
#define NVHOST_CLOCK_MONOTONIC 1

struct get_param_args { u32 value; } __attribute__((packed));
struct syncpt_read_args { u32 id; u32 value; };
struct syncpt_incr_args { u32 id; } __attribute__((packed));
struct syncpt_wait_args { u32 id; u32 thresh; s32 timeout; } __attribute__((packed));
struct syncpt_waitex_args { u32 id; u32 thresh; s32 timeout; u32 value; };
struct syncpt_waitmex_args {
	u32 id; u32 thresh; s32 timeout; u32 value;
	u32 tv_sec; u32 tv_nsec; u32 clock_id; u32 reserved;
};
struct sync_fence_info { u32 id; u32 thresh; };
struct sync_fence_create_args { u32 num_pts; s32 fence_fd; u64 pts; u64 name; };
struct sync_fence_create32_args { u32 num_pts; u64 pts; u64 name; s32 fence_fd; };
struct sync_fence_name_args { u64 name; s32 fence_fd; };
struct characteristics {
	u64 flags;
	u32 num_mlocks, num_syncpts, syncpts_base, syncpts_limit, num_hw_pts, padding;
};
struct get_characteristics { u64 buf_size; u64 buf_addr; };
struct check_module_support_args { u32 module_id; u32 value; };
struct poll_fd_create_args { s32 fd; u32 padding; };
struct poll_fd_trigger_event_args { s32 fd; u32 id; u32 thresh; u32 padding; };
struct alloc_syncpt_args { u32 flags; s32 fd; u32 syncpt_id; u32 padding; };
struct sync_file_extract { s32 fd; u32 num_fences; u64 fences_ptr; };
struct syncpt_dmabuf_args {
	s32 syncpt_fd; s32 dmabuf_fd; u32 is_full_shim; u32 nb_syncpts; u32 syncpt_page_size; u32 padding;
};
struct module_mutex_args { u32 id; u32 lock; };

#define CTRL_SYNCPT_READ	_IOWR(NVHOST_IOCTL_MAGIC, 1, struct syncpt_read_args)
#define CTRL_SYNCPT_INCR	_IOW(NVHOST_IOCTL_MAGIC, 2, struct syncpt_incr_args)
#define CTRL_SYNCPT_WAIT	_IOW(NVHOST_IOCTL_MAGIC, 3, struct syncpt_wait_args)
#define CTRL_MODULE_MUTEX	_IOWR(NVHOST_IOCTL_MAGIC, 4, struct module_mutex_args)
#define CTRL_SYNCPT_WAITEX	_IOWR(NVHOST_IOCTL_MAGIC, 6, struct syncpt_waitex_args)
#define CTRL_GET_VERSION	_IOR(NVHOST_IOCTL_MAGIC, 7, struct get_param_args)
#define CTRL_SYNCPT_READ_MAX	_IOWR(NVHOST_IOCTL_MAGIC, 8, struct syncpt_read_args)
#define CTRL_SYNCPT_WAITMEX	_IOWR(NVHOST_IOCTL_MAGIC, 9, struct syncpt_waitmex_args)
#define CTRL32_SYNC_FENCE_CREATE _IOWR(NVHOST_IOCTL_MAGIC, 10, struct sync_fence_create32_args)
#define CTRL_SYNC_FENCE_CREATE	_IOWR(NVHOST_IOCTL_MAGIC, 11, struct sync_fence_create_args)
#define CTRL_SYNC_FENCE_SET_NAME _IOWR(NVHOST_IOCTL_MAGIC, 13, struct sync_fence_name_args)
#define CTRL_GET_CHARACTERISTICS _IOWR(NVHOST_IOCTL_MAGIC, 14, struct get_characteristics)
#define CTRL_CHECK_MODULE_SUPPORT _IOWR(NVHOST_IOCTL_MAGIC, 15, struct check_module_support_args)
#define CTRL_POLL_FD_CREATE	_IOR(NVHOST_IOCTL_MAGIC, 16, struct poll_fd_create_args)
#define CTRL_POLL_FD_TRIGGER	_IOW(NVHOST_IOCTL_MAGIC, 17, struct poll_fd_trigger_event_args)
#define CTRL_ALLOC_SYNCPT	_IOWR(NVHOST_IOCTL_MAGIC, 18, struct alloc_syncpt_args)
#define CTRL_SYNC_FILE_EXTRACT	_IOWR(NVHOST_IOCTL_MAGIC, 19, struct sync_file_extract)
#define CTRL_GET_SYNCPT_DMABUF_FD _IOWR(NVHOST_IOCTL_MAGIC, 20, struct syncpt_dmabuf_args)

/* the codes libnvrm_host1x.so (R36.5.2, aarch64) loads before `bl ioctl`, ctrl node only */
_Static_assert(CTRL_SYNCPT_READ == 0xc0084801u, "SYNCPT_READ");
_Static_assert(CTRL_SYNCPT_INCR == 0x40044802u, "SYNCPT_INCR");
_Static_assert(CTRL_SYNCPT_WAITMEX == 0xc0204809u, "SYNCPT_WAITMEX");
_Static_assert(CTRL32_SYNC_FENCE_CREATE == 0xc020480au, "32-bit SYNC_FENCE_CREATE");
_Static_assert(CTRL_SYNC_FENCE_CREATE == 0xc018480bu, "SYNC_FENCE_CREATE");
_Static_assert(CTRL_GET_CHARACTERISTICS == 0xc010480eu, "GET_CHARACTERISTICS");
_Static_assert(CTRL_CHECK_MODULE_SUPPORT == 0xc008480fu, "CHECK_MODULE_SUPPORT");
_Static_assert(CTRL_POLL_FD_CREATE == 0x80084810u, "POLL_FD_CREATE");
_Static_assert(CTRL_POLL_FD_TRIGGER == 0x40104811u, "POLL_FD_TRIGGER_EVENT");
_Static_assert(CTRL_ALLOC_SYNCPT == 0xc0104812u, "ALLOC_SYNCPT");
_Static_assert(CTRL_SYNC_FILE_EXTRACT == 0xc0104813u, "SYNC_FILE_EXTRACT");
_Static_assert(CTRL_GET_SYNCPT_DMABUF_FD == 0xc0184814u, "GET_SYNCPT_DMABUF_FD");
_Static_assert(sizeof(struct characteristics) == 32, "characteristics");

static int verbose;
static int n_pass, n_fail, n_skip;

#define CHECK(cond, ...)						\
	do {								\
		if (!(cond)) {						\
			printf("FAIL  %s: ", __func__);			\
			printf(__VA_ARGS__);				\
			printf("  [%s:%d]\n", __FILE__, __LINE__);	\
			return 1;					\
		}							\
	} while (0)

#define VLOG(...)	do { if (verbose) { printf("      "); printf(__VA_ARGS__); printf("\n"); } } while (0)

static const char *node = "/dev/nvhost-ctrl";
static int ctrl = -1;		/* opened by t_open */
static int sp_fd = -1;		/* client managed syncpoint (t_alloc_syncpt) */
static u32 sp_id;

static int call(int fd, unsigned long req, void *arg)
{
	int r = ioctl(fd, req, arg);

	return r < 0 ? -errno : r;
}

static long now_ms(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec * 1000L + ts.tv_nsec / 1000000L;
}

static u32 sp_read(u32 id)
{
	struct syncpt_read_args a = { .id = id };

	return call(ctrl, CTRL_SYNCPT_READ, &a) ? ~0u : a.value;
}

static int sp_incr(u32 id)
{
	struct syncpt_incr_args a = { .id = id };

	return call(ctrl, CTRL_SYNCPT_INCR, &a);
}

static int waitmex(u32 id, u32 thresh, s32 timeout, struct syncpt_waitmex_args *out)
{
	struct syncpt_waitmex_args a = { .id = id, .thresh = thresh, .timeout = timeout };
	int r = call(ctrl, CTRL_SYNCPT_WAITMEX, &a);

	if (out)
		*out = a;
	return r;
}

/* ----- tests ------------------------------------------------------------------------------- */

static int t_open(void)
{
	int fd2;

	ctrl = open(node, O_RDWR | O_CLOEXEC);
	CHECK(ctrl >= 0, "open(%s): %s", node, strerror(errno));
	fd2 = open(node, O_RDWR | O_CLOEXEC);
	CHECK(fd2 >= 0, "second open: %s", strerror(errno));
	close(fd2);
	return 0;
}

static int t_get_version(void)
{
	struct get_param_args a = { 0 };
	int r = call(ctrl, CTRL_GET_VERSION, &a);

	CHECK(r == 0, "GET_VERSION: %s", strerror(-r));
	CHECK(a.value == NVHOST_SUBMIT_VERSION_MAX_SUPPORTED, "version %u, want %d", a.value,
	      NVHOST_SUBMIT_VERSION_MAX_SUPPORTED);
	return 0;
}

static int t_characteristics(void)
{
	struct characteristics ch;
	struct get_characteristics a = { .buf_size = sizeof(ch), .buf_addr = (uintptr_t)&ch };
	u8 small[16];
	int r;

	memset(&ch, 0xa5, sizeof(ch));
	r = call(ctrl, CTRL_GET_CHARACTERISTICS, &a);
	CHECK(r == 0, "GET_CHARACTERISTICS: %s", strerror(-r));
	CHECK(a.buf_size == sizeof(ch), "required size %llu, want %zu", (unsigned long long)a.buf_size, sizeof(ch));
	CHECK(ch.num_syncpts > 0 && ch.num_hw_pts == ch.num_syncpts, "num_syncpts %u num_hw_pts %u",
	      ch.num_syncpts, ch.num_hw_pts);
	CHECK(ch.syncpts_base < ch.syncpts_limit && ch.syncpts_limit <= ch.num_syncpts,
	      "base %u limit %u", ch.syncpts_base, ch.syncpts_limit);
	VLOG("flags 0x%llx mlocks %u syncpts %u base %u limit %u hw %u", (unsigned long long)ch.flags,
	     ch.num_mlocks, ch.num_syncpts, ch.syncpts_base, ch.syncpts_limit, ch.num_hw_pts);

	/* short buffer: only that many bytes written, full size reported */
	memset(small, 0xa5, sizeof(small));
	a = (struct get_characteristics){ .buf_size = 8, .buf_addr = (uintptr_t)small };
	r = call(ctrl, CTRL_GET_CHARACTERISTICS, &a);
	CHECK(r == 0 && a.buf_size == sizeof(ch), "short buffer: r=%d size=%llu", r, (unsigned long long)a.buf_size);
	CHECK(memcmp(small, &ch, 8) == 0 && small[8] == 0xa5, "short buffer: wrong bytes written");

	/* size 0: nothing written (a NULL address is fine), size reported */
	a = (struct get_characteristics){ 0 };
	r = call(ctrl, CTRL_GET_CHARACTERISTICS, &a);
	CHECK(r == 0 && a.buf_size == sizeof(ch), "size 0: r=%d size=%llu", r, (unsigned long long)a.buf_size);
	return 0;
}

static int t_check_module_support(void)
{
	struct check_module_support_args a = { .module_id = NVHOST_MODULE_GPU };
	int r = call(ctrl, CTRL_CHECK_MODULE_SUPPORT, &a);

	CHECK(r == 0 && a.value == 1, "GPU: r=%d value=%u", r, a.value);
	a = (struct check_module_support_args){ .module_id = NVHOST_MODULE_VI };
	r = call(ctrl, CTRL_CHECK_MODULE_SUPPORT, &a);
	CHECK(r == 0 && a.value == 0, "VI: r=%d value=%u", r, a.value);
	return 0;
}

static int t_alloc_syncpt(void)
{
	struct alloc_syncpt_args a = { .flags = 0 };
	int r = call(ctrl, CTRL_ALLOC_SYNCPT, &a);

	CHECK(r == 0, "ALLOC_SYNCPT: %s", strerror(-r));
	CHECK(a.fd >= 0, "fd %d", a.fd);
	sp_fd = a.fd;
	sp_id = a.syncpt_id;
	VLOG("syncpoint %u, fd %d, value %u", sp_id, sp_fd, sp_read(sp_id));

	a = (struct alloc_syncpt_args){ .flags = 1 };
	r = call(ctrl, CTRL_ALLOC_SYNCPT, &a);
	CHECK(r == -EINVAL, "flags=1: r=%d, want -EINVAL", r);
	return 0;
}

static int t_read(void)
{
	struct syncpt_read_args a = { .id = sp_id };
	u32 v0;
	int r;

	r = call(ctrl, CTRL_SYNCPT_READ, &a);
	CHECK(r == 0, "SYNCPT_READ: %s", strerror(-r));
	v0 = a.value;
	a = (struct syncpt_read_args){ .id = sp_id };
	r = call(ctrl, CTRL_SYNCPT_READ_MAX, &a);
	CHECK(r == 0, "SYNCPT_READ_MAX: %s", strerror(-r));
	VLOG("read %u, read_max %u", v0, a.value);

	a = (struct syncpt_read_args){ .id = 0xffff };
	r = call(ctrl, CTRL_SYNCPT_READ, &a);
	CHECK(r == -EINVAL, "read id 0xffff: r=%d, want -EINVAL", r);
	a = (struct syncpt_read_args){ .id = 0xffffffffu };
	r = call(ctrl, CTRL_SYNCPT_READ_MAX, &a);
	CHECK(r == -EINVAL, "read_max id ~0: r=%d, want -EINVAL", r);
	return 0;
}

static int t_incr(void)
{
	u32 v0 = sp_read(sp_id), v;
	int i, r;

	for (i = 0; i < 3; i++) {
		r = sp_incr(sp_id);
		CHECK(r == 0, "SYNCPT_INCR #%d: %s", i, strerror(-r));
	}
	v = sp_read(sp_id);
	CHECK(v == v0 + 3, "after 3 increments: %u, want %u", v, v0 + 3);
	CHECK(sp_incr(0xffff) == -EINVAL, "incr of an invalid id was not rejected");
	return 0;
}

static int t_wait_reached(void)
{
	struct syncpt_waitmex_args o;
	struct syncpt_waitex_args ex;
	struct syncpt_wait_args w;
	struct timespec mono;
	u32 v = sp_read(sp_id);
	long dt;
	int r;

	r = waitmex(sp_id, v, 0, &o);
	CHECK(r == 0, "WAITMEX already reached: %s", strerror(-r));
	CHECK(o.value == v, "value %u, want %u", o.value, v);
	CHECK(o.clock_id == NVHOST_CLOCK_MONOTONIC, "clock_id %u, want %d", o.clock_id, NVHOST_CLOCK_MONOTONIC);
	clock_gettime(CLOCK_MONOTONIC, &mono);
	dt = (long)mono.tv_sec - (long)o.tv_sec;
	CHECK(dt >= 0 && dt < 5, "timestamp %u.%09u not near CLOCK_MONOTONIC %ld", o.tv_sec, o.tv_nsec, (long)mono.tv_sec);

	ex = (struct syncpt_waitex_args){ .id = sp_id, .thresh = v, .timeout = 0 };
	r = call(ctrl, CTRL_SYNCPT_WAITEX, &ex);
	CHECK(r == 0 && ex.value == v, "WAITEX: r=%d value=%u", r, ex.value);
	w = (struct syncpt_wait_args){ .id = sp_id, .thresh = v, .timeout = 0 };
	r = call(ctrl, CTRL_SYNCPT_WAIT, &w);
	CHECK(r == 0, "WAIT: %s", strerror(-r));
	CHECK(waitmex(0xffff, 0, 0, NULL) == -EINVAL, "wait on an invalid id was not rejected");
	return 0;
}

static int t_wait_timeout(void)
{
	u32 v = sp_read(sp_id);
	long t0, dt;
	int r;

	r = waitmex(sp_id, v + 100, 0, NULL);
	CHECK(r == -EAGAIN, "poll (timeout 0) of an unreached value: r=%d, want -EAGAIN", r);
	t0 = now_ms();
	r = waitmex(sp_id, v + 100, 60, NULL);
	dt = now_ms() - t0;
	CHECK(r == -EAGAIN, "60 ms wait of an unreached value: r=%d, want -EAGAIN", r);
	CHECK(dt >= 50 && dt < 500, "waited %ld ms, want about 60", dt);
	return 0;
}

static void *incr_later(void *arg)
{
	struct timespec d = { 0, 100 * 1000 * 1000 };

	nanosleep(&d, NULL);
	sp_incr(*(u32 *)arg);
	return NULL;
}

static int t_wait_blocks_until_incr(void)
{
	struct syncpt_waitmex_args o;
	pthread_t th;
	u32 v = sp_read(sp_id);
	long t0, dt;
	int r;

	CHECK(pthread_create(&th, NULL, incr_later, &sp_id) == 0, "pthread_create");
	t0 = now_ms();
	r = waitmex(sp_id, v + 1, 2000, &o);
	dt = now_ms() - t0;
	pthread_join(th, NULL);
	CHECK(r == 0, "blocked WAITMEX: %s after %ld ms", strerror(-r), dt);
	CHECK(dt >= 50 && dt < 1500, "woke after %ld ms, want about 100", dt);
	CHECK(o.value == v + 1, "value %u, want %u", o.value, v + 1);
	VLOG("woke after %ld ms", dt);
	return 0;
}

static int t_poll_fd(void)
{
	struct poll_fd_create_args c = { 0 };
	struct poll_fd_trigger_event_args t;
	struct pollfd p;
	u32 v = sp_read(sp_id);
	int r;

	r = call(ctrl, CTRL_POLL_FD_CREATE, &c);
	CHECK(r == 0 && c.fd >= 0, "POLL_FD_CREATE: r=%d fd=%d", r, c.fd);
	p = (struct pollfd){ .fd = c.fd, .events = POLLIN | POLLPRI };
	CHECK(poll(&p, 1, 0) == 0, "idle poll fd reports an event");

	/* not reached yet: no event, then one after the increment */
	t = (struct poll_fd_trigger_event_args){ .fd = c.fd, .id = sp_id, .thresh = v + 1 };
	r = call(ctrl, CTRL_POLL_FD_TRIGGER, &t);
	CHECK(r == 0, "TRIGGER_EVENT: %s", strerror(-r));
	CHECK(poll(&p, 1, 100) == 0, "event before the threshold was reached");
	CHECK(sp_incr(sp_id) == 0, "incr");
	r = poll(&p, 1, 2000);
	CHECK(r == 1 && (p.revents & (POLLIN | POLLPRI)), "no event after the increment (poll=%d revents=0x%x)", r, p.revents);
	CHECK(poll(&p, 1, 0) == 0, "event not consumed by poll");

	/* threshold already reached: immediate event */
	t.thresh = sp_read(sp_id);
	r = call(ctrl, CTRL_POLL_FD_TRIGGER, &t);
	CHECK(r == 0, "TRIGGER_EVENT (reached): %s", strerror(-r));
	r = poll(&p, 1, 1000);
	CHECK(r == 1 && (p.revents & (POLLIN | POLLPRI)), "no immediate event (poll=%d)", r);

	/* a pending, never satisfied trigger must be torn down by close() without complaints */
	t.thresh = sp_read(sp_id) + 1000;
	CHECK(call(ctrl, CTRL_POLL_FD_TRIGGER, &t) == 0, "pending trigger");

	/* bad arguments */
	t = (struct poll_fd_trigger_event_args){ .fd = ctrl, .id = sp_id, .thresh = 0 };
	CHECK(call(ctrl, CTRL_POLL_FD_TRIGGER, &t) == -EINVAL, "trigger on a non poll fd was not rejected");
	t = (struct poll_fd_trigger_event_args){ .fd = c.fd, .id = 0xffff, .thresh = 0 };
	CHECK(call(ctrl, CTRL_POLL_FD_TRIGGER, &t) == -EINVAL, "trigger on an invalid id was not rejected");
	close(c.fd);
	return 0;
}

static int t_sync_fence(void)
{
	struct sync_fence_create_args a;
	struct sync_fence_create32_args a32;
	struct sync_fence_info pts[2], got[4];
	struct sync_file_extract ex;
	struct pollfd p;
	const char *name = "nvhost-ctrl-test";
	u32 v = sp_read(sp_id);
	int r, f1, f2;

	/* one syncpoint */
	pts[0] = (struct sync_fence_info){ .id = sp_id, .thresh = v + 1 };
	a = (struct sync_fence_create_args){ .num_pts = 1, .pts = (uintptr_t)pts, .name = (uintptr_t)name };
	r = call(ctrl, CTRL_SYNC_FENCE_CREATE, &a);
	CHECK(r == 0 && a.fence_fd >= 0, "SYNC_FENCE_CREATE: r=%d fd=%d", r, a.fence_fd);
	f1 = a.fence_fd;
	p = (struct pollfd){ .fd = f1, .events = POLLIN };
	CHECK(poll(&p, 1, 0) == 0, "fence signalled before the increment");

	memset(got, 0, sizeof(got));
	ex = (struct sync_file_extract){ .fd = f1, .num_fences = 4, .fences_ptr = (uintptr_t)got };
	r = call(ctrl, CTRL_SYNC_FILE_EXTRACT, &ex);
	CHECK(r == 0 && ex.num_fences == 1, "SYNC_FILE_EXTRACT: r=%d num=%u", r, ex.num_fences);
	CHECK(got[0].id == sp_id && got[0].thresh == v + 1, "extracted (%u,%u), want (%u,%u)", got[0].id, got[0].thresh,
	      sp_id, v + 1);

	CHECK(sp_incr(sp_id) == 0, "incr");
	r = poll(&p, 1, 2000);
	CHECK(r == 1 && (p.revents & POLLIN), "fence not signalled after the increment (poll=%d)", r);
	close(f1);

	/* two syncpoint values, 32-bit argument layout: a fence array */
	v = sp_read(sp_id);
	pts[0] = (struct sync_fence_info){ .id = sp_id, .thresh = v + 1 };
	pts[1] = (struct sync_fence_info){ .id = sp_id, .thresh = v + 2 };
	a32 = (struct sync_fence_create32_args){ .num_pts = 2, .pts = (uintptr_t)pts, .name = 0 };
	r = call(ctrl, CTRL32_SYNC_FENCE_CREATE, &a32);
	CHECK(r == 0 && a32.fence_fd >= 0, "32-bit SYNC_FENCE_CREATE: r=%d fd=%d", r, a32.fence_fd);
	f2 = a32.fence_fd;
	memset(got, 0, sizeof(got));
	ex = (struct sync_file_extract){ .fd = f2, .num_fences = 1, .fences_ptr = (uintptr_t)got };
	r = call(ctrl, CTRL_SYNC_FILE_EXTRACT, &ex);	/* room for one, two exist: reports 2, writes 1 */
	CHECK(r == 0 && ex.num_fences == 2, "extract of an array: r=%d num=%u", r, ex.num_fences);
	CHECK(got[0].id == sp_id && got[1].id == 0, "extract wrote past num_fences");

	p = (struct pollfd){ .fd = f2, .events = POLLIN };
	CHECK(sp_incr(sp_id) == 0, "incr 1");
	CHECK(poll(&p, 1, 100) == 0, "array signalled after one of two values");
	CHECK(sp_incr(sp_id) == 0, "incr 2");
	r = poll(&p, 1, 2000);
	CHECK(r == 1 && (p.revents & POLLIN), "array not signalled after both increments (poll=%d)", r);
	close(f2);

	/* bad arguments */
	pts[0] = (struct sync_fence_info){ .id = 0xffff, .thresh = 0 };
	a = (struct sync_fence_create_args){ .num_pts = 1, .pts = (uintptr_t)pts };
	CHECK(call(ctrl, CTRL_SYNC_FENCE_CREATE, &a) == -EINVAL, "fence of an invalid id was not rejected");
	a = (struct sync_fence_create_args){ .num_pts = 0, .pts = (uintptr_t)pts };
	CHECK(call(ctrl, CTRL_SYNC_FENCE_CREATE, &a) == -EINVAL, "fence with 0 points was not rejected");
	a = (struct sync_fence_create_args){ .num_pts = 1, .pts = 0 };
	CHECK(call(ctrl, CTRL_SYNC_FENCE_CREATE, &a) == -EFAULT, "fence with a NULL array was not rejected");
	ex = (struct sync_file_extract){ .fd = ctrl, .num_fences = 0, .fences_ptr = 0 };
	CHECK(call(ctrl, CTRL_SYNC_FILE_EXTRACT, &ex) == -EINVAL, "extract from a non sync_file was not rejected");
	return 0;
}

static int t_unsupported_and_invalid(void)
{
	struct module_mutex_args mm = { 0 };
	struct syncpt_dmabuf_args db = { 0 };
	struct sync_fence_name_args nm = { 0 };
	char buf[64] = { 0 };
	int r;

	CHECK(call(ctrl, CTRL_MODULE_MUTEX, &mm) == -EOPNOTSUPP, "MODULE_MUTEX");
	CHECK(call(ctrl, CTRL_GET_SYNCPT_DMABUF_FD, &db) == -EOPNOTSUPP, "GET_SYNCPT_DMABUF_FD");
	CHECK(call(ctrl, CTRL_SYNC_FENCE_SET_NAME, &nm) == -EOPNOTSUPP, "SYNC_FENCE_SET_NAME");
	r = call(ctrl, _IOWR(NVHOST_IOCTL_MAGIC, 0x30, struct syncpt_read_args), buf);
	CHECK(r == -ENOTTY, "unknown number: r=%d, want -ENOTTY", r);
	r = call(ctrl, _IOWR(NVHOST_IOCTL_MAGIC, 1, struct syncpt_waitmex_args), buf);	/* READ with the wrong size */
	CHECK(r == -ENOTTY, "wrong argument size: r=%d, want -ENOTTY", r);
	r = call(ctrl, _IOWR('G', 1, struct syncpt_read_args), buf);	/* nvgpu ctrl magic */
	CHECK(r == -ENOTTY, "wrong magic: r=%d, want -ENOTTY", r);
	r = call(ctrl, _IOWR(NVHOST_IOCTL_MAGIC, 1, char[4096]), buf);
	CHECK(r == -ENOTTY, "oversized argument: r=%d, want -ENOTTY", r);
	return 0;
}

static int t_free_syncpt(void)
{
	struct alloc_syncpt_args a = { 0 };
	int r;

	close(sp_fd);
	sp_fd = -1;
	/* the freed syncpoint is not incrementable any more (nobody owns it) unless somebody else got it meanwhile */
	r = sp_incr(sp_id);
	VLOG("incr of the freed syncpoint %u: %d", sp_id, r);
	r = call(ctrl, CTRL_ALLOC_SYNCPT, &a);
	CHECK(r == 0, "second ALLOC_SYNCPT: %s", strerror(-r));
	close(a.fd);
	return 0;
}

/* ----- request-code matrix ----------------------------------------------------------------- */

static void matrix_line(const char *name, unsigned long req, int r)
{
	if (r >= 0)
		printf("  %-28s 0x%08lx  ok (%d)\n", name, req, r);
	else
		printf("  %-28s 0x%08lx  errno %d (%s)\n", name, req, -r, strerror(-r));
}

#define M(NAME, ARG) matrix_line(#NAME, NAME, call(ctrl, NAME, ARG))

static int matrix(void)
{
	struct syncpt_read_args rd = { .id = 0 };
	struct syncpt_waitmex_args wm = { .id = 0, .thresh = 0, .timeout = 0 };
	struct characteristics ch;
	struct get_characteristics gc = { .buf_size = sizeof(ch), .buf_addr = (uintptr_t)&ch };
	struct check_module_support_args cm = { .module_id = NVHOST_MODULE_GPU };
	struct poll_fd_create_args pc = { 0 };
	struct poll_fd_trigger_event_args pt = { .fd = -1 };
	struct sync_fence_create_args fc = { 0 };
	struct sync_fence_create32_args fc32 = { 0 };
	struct sync_file_extract fe = { .fd = -1 };
	struct syncpt_dmabuf_args db = { .syncpt_fd = -1, .dmabuf_fd = -1 };

	printf("request-code matrix of %s (R36.5.2 libnvrm_host1x ctrl codes; SYNCPT_INCR and ALLOC_SYNCPT not called)\n", node);
	M(CTRL_SYNCPT_READ, &rd);
	M(CTRL_SYNCPT_WAITMEX, &wm);
	M(CTRL_GET_CHARACTERISTICS, &gc);
	M(CTRL_CHECK_MODULE_SUPPORT, &cm);
	M(CTRL_POLL_FD_CREATE, &pc);
	if (pc.fd > 0)
		close(pc.fd);
	M(CTRL_POLL_FD_TRIGGER, &pt);		/* fd -1: EINVAL expected */
	M(CTRL32_SYNC_FENCE_CREATE, &fc32);	/* 0 points: EINVAL expected */
	M(CTRL_SYNC_FENCE_CREATE, &fc);		/* 0 points: EINVAL expected */
	M(CTRL_SYNC_FILE_EXTRACT, &fe);		/* fd -1: EINVAL expected */
	M(CTRL_GET_SYNCPT_DMABUF_FD, &db);	/* EOPNOTSUPP expected */
	return 0;
}

/* ----- driver ------------------------------------------------------------------------------ */

struct test { const char *name; int (*fn)(void); int needs_sp; };

static const struct test tests[] = {
	{ "open",                  t_open,                  0 },
	{ "GET_VERSION",           t_get_version,           0 },
	{ "GET_CHARACTERISTICS",   t_characteristics,       0 },
	{ "CHECK_MODULE_SUPPORT",  t_check_module_support,  0 },
	{ "ALLOC_SYNCPT",          t_alloc_syncpt,          0 },
	{ "SYNCPT_READ/READ_MAX",  t_read,                  1 },
	{ "SYNCPT_INCR",           t_incr,                  1 },
	{ "WAIT/WAITEX/WAITMEX reached", t_wait_reached,    1 },
	{ "WAITMEX timeout",       t_wait_timeout,          1 },
	{ "WAITMEX wakes on incr", t_wait_blocks_until_incr, 1 },
	{ "POLL_FD_CREATE/TRIGGER", t_poll_fd,              1 },
	{ "SYNC_FENCE_CREATE/SYNC_FILE_EXTRACT", t_sync_fence, 1 },
	{ "unsupported and invalid requests", t_unsupported_and_invalid, 0 },
	{ "free syncpoint",        t_free_syncpt,           1 },
};

int main(int argc, char **argv)
{
	int only_matrix = 0, i, opt;

	while ((opt = getopt(argc, argv, "vmd:")) != -1) {
		switch (opt) {
		case 'v': verbose = 1; break;
		case 'm': only_matrix = 1; break;
		case 'd': node = optarg; break;
		default:
			fprintf(stderr, "usage: %s [-v] [-m] [-d node]\n", argv[0]);
			return 2;
		}
	}

	if (only_matrix) {
		ctrl = open(node, O_RDWR | O_CLOEXEC);
		if (ctrl < 0) {
			printf("FAIL  open(%s): %s\n", node, strerror(errno));
			return 1;
		}
		return matrix();
	}

	for (i = 0; i < (int)(sizeof(tests) / sizeof(tests[0])); i++) {
		const struct test *t = &tests[i];

		if ((t->needs_sp && sp_fd < 0) || (ctrl < 0 && i > 0)) {
			printf("SKIP  %s (needs the earlier tests)\n", t->name);
			n_skip++;
			continue;
		}
		if (t->fn() == 0) {
			printf("PASS  %s\n", t->name);
			n_pass++;
		} else {
			n_fail++;
		}
	}

	printf("RESULT %d pass, %d fail, %d skip (%s)\n", n_pass, n_fail, n_skip, node);
	return n_fail ? 1 : 0;
}
