// SPDX-License-Identifier: GPL-2.0-only
/*
 * /dev/nvhost-ctrl: the legacy nvhost control node, served over host1x syncpoints.
 *
 * NVIDIA's user-mode driver (libnvrm_host1x, loaded by libnvrm_sync -> libcuda) picks one of two
 * back ends when it first needs host1x: if /dev/dri contains a render node whose DRM driver is
 * "tegra" it uses DRM_TEGRA_* ioctls plus /dev/host1x-fence, otherwise it opens /dev/nvhost-ctrl
 * and speaks the NVHOST_IOCTL_CTRL_* ABI of the R35 (L4T 35.x, 5.10) nvhost driver. The OE4T
 * OOT tree for R36.5 only ships the first one, so on a Xavier without tegra-drm the open fails
 * (ENOENT) and CUDA reports error 801.
 *
 * This file adds the second one on top of the mainline-style host1x of the OOT tree: it
 * implements the ioctl subset that libnvrm_host1x issues on that node (see
 * docs/research/omarchy-port/23-nvhost-ctrl.md) with the host1x_syncpt_* / host1x_fence_* API.
 * Channel (submit/pin/clock) ioctls belong to engine nodes (/dev/nvhost-<engine>), not to this
 * node, and are not part of it.
 *
 * Behaviour follows the R35 driver (drivers/video/tegra/host/host1x/host1x.c, nvhost_ctrlctl):
 * same request codes and argument layouts (uapi/linux/nvhost_ioctl.h), same errno for a timed out
 * wait (-EAGAIN), same notion of a "valid" syncpoint (id below the hardware count).
 */

#include <nvidia/conftest.h>

#include <linux/anon_inodes.h>
#include <linux/dma-fence.h>
#include <linux/dma-fence-array.h>
#include <linux/file.h>
#include <linux/fs.h>
#include <linux/host1x-next.h>
#include <linux/kernel.h>
#include <linux/ktime.h>
#include <linux/list.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>
#include <linux/poll.h>
#include <linux/sched.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/sync_file.h>
#include <linux/uaccess.h>
#include <linux/wait.h>
#include <uapi/linux/nvhost_ioctl.h>

#include "nvhost_ctrl.h"

/* Largest argument of a request handled here (struct nvhost_ctrl_syncpt_waitmex_args). */
#define NVHOST_CTRL_MAX_ARG_SIZE	sizeof(struct nvhost_ctrl_syncpt_waitmex_args)

/* Upper bound for the syncpoints in one sync_file (the hardware has 1024 on T194). */
#define NVHOST_CTRL_MAX_FENCE_PTS	1024

/* Name length of a sync_file (struct sync_file::user_name). */
#define NVHOST_CTRL_FENCE_NAME_LEN	32

/* clock_id reported by NVHOST_IOCTL_CTRL_SYNCPT_WAITMEX (enum nvhost_clock_id::NVHOST_CLOCK_MONOTONIC). */
#define NVHOST_CTRL_CLOCK_MONOTONIC	1

/* Module mutexes of the T194 host1x (NV_HOST1X_NB_MLOCKS); reported only, the mutex ioctls are not implemented. */
#define NVHOST_CTRL_T194_NB_MLOCKS	32

static const struct of_device_id nvhost_ctrl_host1x_match[] = {
	{ .compatible = "nvidia,tegra194-host1x", },
	{ .compatible = "nvidia,tegra234-host1x", },
	{ }
};

/* One per open file: pins the host1x platform device, so the struct host1x behind it stays valid. */
struct nvhost_ctrl_file {
	struct platform_device *host1x_pdev;
	struct host1x *host;
};

/* ----- syncpoint helpers ------------------------------------------------------------------- */

/*
 * Syncpoint "valid" as in the R35 driver: id below the hardware syncpoint count. host1x does not
 * export that count, but it hands out NULL from _noref() exactly for ids >= nb_pts, so the count is
 * the first id that fails (binary search, ids below nb_pts always succeed).
 */
static u32 nvhost_ctrl_nb_syncpts(struct host1x *host)
{
	u32 lo = 0, hi = 1U << 16;

	while (lo < hi) {
		u32 mid = lo + (hi - lo) / 2;

		if (host1x_syncpt_get_by_id_noref(host, mid))
			lo = mid + 1;
		else
			hi = mid;
	}

	return lo;
}

static long nvhost_ctrl_timeout_jiffies(s32 timeout_ms)
{
	/* NVHOST_NO_TIMEOUT (-1): wait until the threshold is reached or a signal arrives. */
	if (timeout_ms < 0)
		return MAX_SCHEDULE_TIMEOUT;

	return msecs_to_jiffies(timeout_ms);
}

static int nvhost_ctrl_syncpt_read(struct nvhost_ctrl_file *ctx,
				   struct nvhost_ctrl_syncpt_read_args *args)
{
	struct host1x_syncpt *sp = host1x_syncpt_get_by_id_noref(ctx->host, args->id);

	if (!sp)
		return -EINVAL;

	args->value = host1x_syncpt_read(sp);

	return 0;
}

static int nvhost_ctrl_syncpt_read_max(struct nvhost_ctrl_file *ctx,
				       struct nvhost_ctrl_syncpt_read_args *args)
{
	struct host1x_syncpt *sp = host1x_syncpt_get_by_id_noref(ctx->host, args->id);

	if (!sp)
		return -EINVAL;

	args->value = host1x_syncpt_read_max(sp);

	return 0;
}

static int nvhost_ctrl_syncpt_incr(struct nvhost_ctrl_file *ctx,
				   struct nvhost_ctrl_syncpt_incr_args *args)
{
	struct host1x_syncpt *sp;
	int err;

	/*
	 * Only syncpoints somebody allocated (reference > 0): the CPU must not move the value of a
	 * syncpoint no owner knows about. (The R35 driver accepts any valid id.)
	 */
	sp = host1x_syncpt_get_by_id(ctx->host, args->id);
	if (!sp)
		return -EINVAL;

	err = host1x_syncpt_incr(sp);
	host1x_syncpt_put(sp);

	return err;
}

/* WAIT, WAITEX and WAITMEX: -EAGAIN on timeout, -ERESTARTSYS when interrupted, 0 when reached. */
static int nvhost_ctrl_syncpt_wait(struct nvhost_ctrl_file *ctx, u32 id, u32 thresh, s32 timeout_ms,
				   u32 *value, ktime_t *ts)
{
	struct host1x_syncpt *sp = host1x_syncpt_get_by_id_noref(ctx->host, id);
	u32 val = 0;
	int err;

	if (!sp)
		return -EINVAL;

	err = host1x_syncpt_wait_ts(sp, thresh, nvhost_ctrl_timeout_jiffies(timeout_ms), &val, ts);
	if (value)
		*value = val;

	return err;
}

static int nvhost_ctrl_syncpt_waitmex(struct nvhost_ctrl_file *ctx,
				      struct nvhost_ctrl_syncpt_waitmex_args *args)
{
	struct timespec64 tv;
	ktime_t ts = 0;
	int err;

	err = nvhost_ctrl_syncpt_wait(ctx, args->id, args->thresh, args->timeout, &args->value, &ts);
	if (err)
		return err;

	tv = ktime_to_timespec64(ts);
	args->tv_sec = lower_32_bits(tv.tv_sec);
	args->tv_nsec = tv.tv_nsec;
	args->clock_id = NVHOST_CTRL_CLOCK_MONOTONIC;

	return 0;
}

/* ----- characteristics --------------------------------------------------------------------- */

static int nvhost_ctrl_get_characteristics(struct nvhost_ctrl_file *ctx,
					   struct nvhost_ctrl_get_characteristics *args)
{
	u32 nb_pts = nvhost_ctrl_nb_syncpts(ctx->host);
	struct nvhost_characteristics ch = {
		/* no gather filter, no per-channel resources, no pre-fences: only /dev/nvhost-ctrl exists */
		.flags = 0,
		.num_mlocks = NVHOST_CTRL_T194_NB_MLOCKS,
		.num_syncpts = nb_pts,
		.syncpts_base = 0,
		.syncpts_limit = nb_pts,
		.num_hw_pts = nb_pts,
	};

	if (args->nvhost_characteristics_buf_size) {
		size_t n = min_t(u64, args->nvhost_characteristics_buf_size, sizeof(ch));

		if (copy_to_user(u64_to_user_ptr(args->nvhost_characteristics_buf_addr), &ch, n))
			return -EFAULT;
	}

	args->nvhost_characteristics_buf_size = sizeof(ch);

	return 0;
}

static int nvhost_ctrl_check_module_support(struct nvhost_ctrl_check_module_support_args *args)
{
	/* the only engine behind a /dev/nvhost-<engine> node on this stack is the GPU (nvgpu) */
	args->value = args->module_id == NVHOST_MODULE_GPU;

	return 0;
}

/* ----- event poll fds (NVHOST_IOCTL_CTRL_POLL_FD_CREATE / _TRIGGER_EVENT) ------------------ */

struct nvhost_ctrl_pollfd_fence {
	struct list_head list;
	struct nvhost_ctrl_pollfd *pollfd;
	struct dma_fence *fence;
	struct dma_fence_cb callback;
	bool callback_set;
};

struct nvhost_ctrl_pollfd {
	struct mutex lock;
	wait_queue_head_t wq;
	struct list_head fences;
};

static void nvhost_ctrl_pollfd_callback(struct dma_fence *fence, struct dma_fence_cb *cb)
{
	struct nvhost_ctrl_pollfd_fence *pf =
		container_of(cb, struct nvhost_ctrl_pollfd_fence, callback);

	wake_up_all(&pf->pollfd->wq);
}

/*
 * Detach and free one entry. dma_fence_remove_callback() takes the fence lock, which the signaller
 * holds while it runs callbacks, so once it returns the callback is no longer running.
 */
static void nvhost_ctrl_pollfd_fence_free(struct nvhost_ctrl_pollfd_fence *pf)
{
	if (pf->callback_set && dma_fence_remove_callback(pf->fence, &pf->callback))
		host1x_fence_cancel(pf->fence);

	dma_fence_put(pf->fence);
	list_del(&pf->list);
	kfree(pf);
}

static int nvhost_ctrl_pollfd_release(struct inode *inode, struct file *file)
{
	struct nvhost_ctrl_pollfd *pollfd = file->private_data;
	struct nvhost_ctrl_pollfd_fence *pf, *tmp;

	mutex_lock(&pollfd->lock);
	list_for_each_entry_safe(pf, tmp, &pollfd->fences, list)
		nvhost_ctrl_pollfd_fence_free(pf);
	mutex_unlock(&pollfd->lock);

	kfree(pollfd);

	return 0;
}

static __poll_t nvhost_ctrl_pollfd_poll(struct file *file, poll_table *wait)
{
	struct nvhost_ctrl_pollfd *pollfd = file->private_data;
	struct nvhost_ctrl_pollfd_fence *pf, *tmp;
	__poll_t mask = 0;

	poll_wait(file, &pollfd->wq, wait);

	mutex_lock(&pollfd->lock);
	list_for_each_entry_safe(pf, tmp, &pollfd->fences, list) {
		if (dma_fence_is_signaled(pf->fence)) {
			mask = EPOLLPRI | EPOLLIN;
			nvhost_ctrl_pollfd_fence_free(pf);
		}
	}
	mutex_unlock(&pollfd->lock);

	return mask;
}

static const struct file_operations nvhost_ctrl_pollfd_fops = {
	.owner = THIS_MODULE,
	.release = nvhost_ctrl_pollfd_release,
	.poll = nvhost_ctrl_pollfd_poll,
};

static int nvhost_ctrl_poll_fd_create(struct nvhost_ctrl_poll_fd_create_args *args)
{
	struct nvhost_ctrl_pollfd *pollfd;
	struct file *file;
	int fd, err;

	pollfd = kzalloc(sizeof(*pollfd), GFP_KERNEL);
	if (!pollfd)
		return -ENOMEM;

	mutex_init(&pollfd->lock);
	init_waitqueue_head(&pollfd->wq);
	INIT_LIST_HEAD(&pollfd->fences);

	fd = get_unused_fd_flags(O_RDWR | O_CLOEXEC);
	if (fd < 0) {
		err = fd;
		goto free_pollfd;
	}

	file = anon_inode_getfile("nvhost-event-poll-fd", &nvhost_ctrl_pollfd_fops, pollfd, O_RDWR);
	if (IS_ERR(file)) {
		err = PTR_ERR(file);
		goto put_fd;
	}

	/* from here on the file owns pollfd (released by nvhost_ctrl_pollfd_release) */
	fd_install(fd, file);
	args->fd = fd;

	return 0;

put_fd:
	put_unused_fd(fd);
free_pollfd:
	kfree(pollfd);

	return err;
}

static int nvhost_ctrl_poll_fd_trigger_event(struct nvhost_ctrl_file *ctx,
					     struct nvhost_ctrl_poll_fd_trigger_event_args *args)
{
	struct nvhost_ctrl_pollfd_fence *pf;
	struct nvhost_ctrl_pollfd *pollfd;
	struct host1x_syncpt *sp;
	struct dma_fence *fence;
	struct file *file;
	int err;

	file = fget(args->fd);
	if (!file)
		return -EINVAL;

	if (file->f_op != &nvhost_ctrl_pollfd_fops) {
		err = -EINVAL;
		goto put_file;
	}

	sp = host1x_syncpt_get_by_id_noref(ctx->host, args->id);
	if (!sp) {
		err = -EINVAL;
		goto put_file;
	}

	pf = kzalloc(sizeof(*pf), GFP_KERNEL);
	if (!pf) {
		err = -ENOMEM;
		goto put_file;
	}

	/* no reaper timeout: the entry lives until the threshold is reached or the poll fd is closed */
	fence = host1x_fence_create(sp, args->thresh, false);
	if (IS_ERR(fence)) {
		err = PTR_ERR(fence);
		goto free_pf;
	}

	pollfd = file->private_data;
	pf->pollfd = pollfd;
	pf->fence = fence;

	mutex_lock(&pollfd->lock);
	list_add(&pf->list, &pollfd->fences);

	err = dma_fence_add_callback(fence, &pf->callback, nvhost_ctrl_pollfd_callback);
	if (err == 0) {
		pf->callback_set = true;
	} else if (err == -ENOENT) {
		/* already signalled: no callback, the next poll() reports it and frees the entry */
		wake_up_all(&pollfd->wq);
		err = 0;
	} else {
		list_del(&pf->list);
		mutex_unlock(&pollfd->lock);
		dma_fence_put(fence);
		goto free_pf;
	}
	mutex_unlock(&pollfd->lock);

	fput(file);

	return 0;

free_pf:
	kfree(pf);
put_file:
	fput(file);

	return err;
}

/* ----- sync_file fences (NVHOST_IOCTL_CTRL_SYNC_FENCE_CREATE / SYNC_FILE_EXTRACT) ---------- */

static int nvhost_ctrl_sync_fence_create(struct nvhost_ctrl_file *ctx, u32 num_pts, u64 pts_ptr,
					 u64 name_ptr, s32 *fence_fd)
{
	struct nvhost_ctrl_sync_fence_info *pts;
	struct dma_fence **fences = NULL;
	struct dma_fence_array *array;
	struct dma_fence *fence;
	struct sync_file *sync;
	char name[NVHOST_CTRL_FENCE_NAME_LEN] = "";
	u32 i;
	int fd, err;

	if (!num_pts || num_pts > NVHOST_CTRL_MAX_FENCE_PTS)
		return -EINVAL;

	if (name_ptr) {
		long n = strncpy_from_user(name, u64_to_user_ptr(name_ptr), sizeof(name));

		if (n < 0)
			return -EFAULT;
		name[sizeof(name) - 1] = '\0';
	}

	pts = memdup_array_user(u64_to_user_ptr(pts_ptr), num_pts, sizeof(*pts));
	if (IS_ERR(pts))
		return PTR_ERR(pts);

	fences = kcalloc(num_pts, sizeof(*fences), GFP_KERNEL);
	if (!fences) {
		err = -ENOMEM;
		goto free_pts;
	}

	for (i = 0; i < num_pts; i++) {
		struct host1x_syncpt *sp = host1x_syncpt_get_by_id_noref(ctx->host, pts[i].id);

		if (!sp) {
			err = -EINVAL;
			goto put_fences;
		}

		fences[i] = host1x_fence_create(sp, pts[i].thresh, true);
		if (IS_ERR(fences[i])) {
			err = PTR_ERR(fences[i]);
			fences[i] = NULL;
			goto put_fences;
		}
	}

	if (num_pts == 1) {
		fence = fences[0];
		kfree(fences);
	} else {
		/* the array takes over the fence references and the fences[] allocation */
		array = dma_fence_array_create(num_pts, fences, dma_fence_context_alloc(1), 1, false);
		if (!array) {
			err = -ENOMEM;
			goto put_fences;
		}
		fence = &array->base;
	}
	fences = NULL;

	fd = get_unused_fd_flags(O_CLOEXEC);
	if (fd < 0) {
		err = fd;
		dma_fence_put(fence);
		goto free_pts;
	}

	sync = sync_file_create(fence);
	dma_fence_put(fence);
	if (!sync) {
		put_unused_fd(fd);
		err = -ENOMEM;
		goto free_pts;
	}

	strscpy(sync->user_name, name, sizeof(sync->user_name));
	fd_install(fd, sync->file);
	*fence_fd = fd;
	kfree(pts);

	return 0;

put_fences:
	for (i = 0; i < num_pts && fences; i++)
		if (fences[i])
			dma_fence_put(fences[i]);
	kfree(fences);
free_pts:
	kfree(pts);

	return err;
}

static int nvhost_ctrl_sync_fence_create64(struct nvhost_ctrl_file *ctx,
					   struct nvhost_ctrl_sync_fence_create_args *args)
{
	return nvhost_ctrl_sync_fence_create(ctx, args->num_pts, args->pts, args->name,
					     &args->fence_fd);
}

static int nvhost_ctrl_sync_fence_create32(struct nvhost_ctrl_file *ctx,
					   struct nvhost32_ctrl_sync_fence_create_args *args)
{
	return nvhost_ctrl_sync_fence_create(ctx, args->num_pts, args->pts, args->name,
					     &args->fence_fd);
}

/*
 * Counterpart of the above and of the fences nvgpu hands out (host1x fences in sync_files): the
 * (id, threshold) pairs behind a sync_file. As in /dev/host1x-fence, an already signalled fence of
 * another driver (a "stub") is skipped; num_fences returns the number of pairs.
 */
static int nvhost_ctrl_sync_file_extract(struct nvhost_ctrl_sync_file_extract *args)
{
	struct nvhost_ctrl_sync_fence_info __user *out = u64_to_user_ptr(args->fences_ptr);
	struct dma_fence *fence, **fences;
	struct dma_fence_array *array;
	u32 num_fences, i, j;
	int err = 0;

	fence = sync_file_get_fence(args->fd);
	if (!fence)
		return -EINVAL;

	array = to_dma_fence_array(fence);
	if (array) {
		fences = array->fences;
		num_fences = array->num_fences;
	} else {
		fences = &fence;
		num_fences = 1;
	}

	for (i = 0, j = 0; i < num_fences; i++) {
		struct nvhost_ctrl_sync_fence_info info;

		err = host1x_fence_extract(fences[i], &info.id, &info.thresh);
		if (err == -EINVAL && dma_fence_is_signaled(fences[i])) {
			err = 0;
			continue;
		} else if (err) {
			goto put_fence;
		}

		if (j < args->num_fences && copy_to_user(out + j, &info, sizeof(info))) {
			err = -EFAULT;
			goto put_fence;
		}
		j++;
	}

	args->num_fences = j;

put_fence:
	dma_fence_put(fence);

	return err;
}

/* ----- client managed syncpoints (NVHOST_IOCTL_CTRL_ALLOC_SYNCPT) -------------------------- */

static int nvhost_ctrl_syncpt_fd_release(struct inode *inode, struct file *file)
{
	host1x_syncpt_put(file->private_data);

	return 0;
}

static const struct file_operations nvhost_ctrl_syncpt_fops = {
	.owner = THIS_MODULE,
	.release = nvhost_ctrl_syncpt_fd_release,
};

/* Allocate a client managed syncpoint; it is freed when the returned fd is closed. */
static int nvhost_ctrl_alloc_syncpt(struct nvhost_ctrl_file *ctx,
				    struct nvhost_ctrl_alloc_syncpt_args *args)
{
	struct host1x_syncpt *sp;
	struct file *file;
	int fd, err;

	if (args->flags)
		return -EINVAL;

	sp = host1x_syncpt_alloc(ctx->host, HOST1X_SYNCPT_CLIENT_MANAGED, current->comm);
	if (!sp)
		return -EBUSY;

	fd = get_unused_fd_flags(O_RDWR | O_CLOEXEC);
	if (fd < 0) {
		err = fd;
		goto put_sp;
	}

	file = anon_inode_getfile("nvhost-syncpt", &nvhost_ctrl_syncpt_fops, sp, O_RDWR);
	if (IS_ERR(file)) {
		err = PTR_ERR(file);
		goto put_fd;
	}

	fd_install(fd, file);
	args->fd = fd;
	args->syncpt_id = host1x_syncpt_id(sp);

	return 0;

put_fd:
	put_unused_fd(fd);
put_sp:
	host1x_syncpt_put(sp);

	return err;
}

/* ----- the node ---------------------------------------------------------------------------- */

static int nvhost_ctrl_open(struct inode *inode, struct file *file)
{
	struct nvhost_ctrl_file *ctx;
	struct device_node *np;

	np = of_find_matching_node(NULL, nvhost_ctrl_host1x_match);
	if (!np)
		return -ENODEV;

	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx) {
		of_node_put(np);
		return -ENOMEM;
	}

	ctx->host1x_pdev = of_find_device_by_node(np);	/* takes a device reference */
	of_node_put(np);
	if (!ctx->host1x_pdev) {
		kfree(ctx);
		return -EAGAIN;
	}

	/*
	 * host1x sets its drvdata early in probe, long before the syncpoint table exists: wait for
	 * the driver to be bound (the caller can retry on -EAGAIN).
	 */
	if (!device_is_bound(&ctx->host1x_pdev->dev)) {
		put_device(&ctx->host1x_pdev->dev);
		kfree(ctx);
		return -EAGAIN;
	}

	ctx->host = platform_get_drvdata(ctx->host1x_pdev);

	file->private_data = ctx;

	return 0;
}

static int nvhost_ctrl_release(struct inode *inode, struct file *file)
{
	struct nvhost_ctrl_file *ctx = file->private_data;

	put_device(&ctx->host1x_pdev->dev);
	kfree(ctx);

	return 0;
}

static long nvhost_ctrl_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct nvhost_ctrl_file *ctx = file->private_data;
	u8 buf[NVHOST_CTRL_MAX_ARG_SIZE] __aligned(sizeof(u64)) = { };
	size_t size = _IOC_SIZE(cmd);
	long err;

	if (_IOC_TYPE(cmd) != NVHOST_IOCTL_MAGIC || size > sizeof(buf))
		return -ENOTTY;

	if ((_IOC_DIR(cmd) & _IOC_WRITE) && copy_from_user(buf, (void __user *)arg, size))
		return -EFAULT;

	/* the full request code is matched, so the argument size is checked as well */
	switch (cmd) {
	case NVHOST_IOCTL_CTRL_SYNCPT_READ:
		err = nvhost_ctrl_syncpt_read(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_SYNCPT_READ_MAX:
		err = nvhost_ctrl_syncpt_read_max(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_SYNCPT_INCR:
		err = nvhost_ctrl_syncpt_incr(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_SYNCPT_WAIT: {
		struct nvhost_ctrl_syncpt_wait_args *a = (void *)buf;

		err = nvhost_ctrl_syncpt_wait(ctx, a->id, a->thresh, a->timeout, NULL, NULL);
		break;
	}
	case NVHOST_IOCTL_CTRL_SYNCPT_WAITEX: {
		struct nvhost_ctrl_syncpt_waitex_args *a = (void *)buf;

		err = nvhost_ctrl_syncpt_wait(ctx, a->id, a->thresh, a->timeout, &a->value, NULL);
		break;
	}
	case NVHOST_IOCTL_CTRL_SYNCPT_WAITMEX:
		err = nvhost_ctrl_syncpt_waitmex(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_GET_VERSION: {
		struct nvhost_get_param_args *a = (void *)buf;

		a->value = NVHOST_SUBMIT_VERSION_MAX_SUPPORTED;
		err = 0;
		break;
	}
	case NVHOST_IOCTL_CTRL_GET_CHARACTERISTICS:
		err = nvhost_ctrl_get_characteristics(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_CHECK_MODULE_SUPPORT:
		err = nvhost_ctrl_check_module_support((void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_POLL_FD_CREATE:
		err = nvhost_ctrl_poll_fd_create((void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_POLL_FD_TRIGGER_EVENT:
		err = nvhost_ctrl_poll_fd_trigger_event(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_SYNC_FENCE_CREATE:
		err = nvhost_ctrl_sync_fence_create64(ctx, (void *)buf);
		break;
	case NVHOST32_IOCTL_CTRL_SYNC_FENCE_CREATE:
		err = nvhost_ctrl_sync_fence_create32(ctx, (void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_SYNC_FILE_EXTRACT:
		err = nvhost_ctrl_sync_file_extract((void *)buf);
		break;
	case NVHOST_IOCTL_CTRL_ALLOC_SYNCPT:
		err = nvhost_ctrl_alloc_syncpt(ctx, (void *)buf);
		break;

	/* engine register access, module mutexes, fence names, syncpoint dma-bufs: not provided */
	case NVHOST_IOCTL_CTRL_MODULE_MUTEX:
	case NVHOST32_IOCTL_CTRL_MODULE_REGRDWR:
	case NVHOST_IOCTL_CTRL_MODULE_REGRDWR:
	case NVHOST_IOCTL_CTRL_SYNC_FENCE_SET_NAME:
	case NVHOST_IOCTL_CTRL_GET_SYNCPT_DMABUF_FD:
		return -EOPNOTSUPP;

	default:
		return -ENOTTY;
	}

	if (err)
		return err;

	if ((_IOC_DIR(cmd) & _IOC_READ) && copy_to_user((void __user *)arg, buf, size))
		return -EFAULT;

	return 0;
}

static const struct file_operations nvhost_ctrl_fops = {
	.owner = THIS_MODULE,
	.open = nvhost_ctrl_open,
	.release = nvhost_ctrl_release,
	.unlocked_ioctl = nvhost_ctrl_ioctl,
	.compat_ioctl = nvhost_ctrl_ioctl,
};

static struct miscdevice nvhost_ctrl_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "nvhost-ctrl",
	.fops = &nvhost_ctrl_fops,
	/* udev (l4t-init 99-tegra-devices.rules: nvhost*) gives it group video */
	.mode = 0660,
};

static bool nvhost_ctrl_registered;

void nvhost_ctrl_init(void)
{
	int err = misc_register(&nvhost_ctrl_misc);

	/* the node is an add-on: the helpers exported by host1x-nvhost keep working without it */
	if (err)
		pr_warn("host1x-nvhost: cannot register /dev/nvhost-ctrl: %d\n", err);
	else
		nvhost_ctrl_registered = true;
}

void nvhost_ctrl_exit(void)
{
	if (nvhost_ctrl_registered)
		misc_deregister(&nvhost_ctrl_misc);
}
