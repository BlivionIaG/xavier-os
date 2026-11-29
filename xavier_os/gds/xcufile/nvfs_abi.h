/*
 * nvfs_abi.h - the slice of the nvidia-fs userspace ABI that xcufile uses.
 *
 * Copied from NVIDIA nvidia-fs 2.31.5 sources (src/nvfs-core.h, src/nvfs-core.c: NVFS_MAGIC 't', ioctl numbers 1-8,
 * struct layouts with __attribute__((packed, aligned(8)))). The kernel module this targets runs on our 64 KiB
 * kernel build (6.18.63-xavier4k-gpu); the ABI is NOT stable across nvidia-fs versions - cuFileDriverOpen checks the
 * version reported by /proc/driver/nvidia-fs/version before any map.
 *
 * License note: struct layouts are interface facts needed for interoperability; the code below is ours.
 * Owner: GdsPort.
 */
#ifndef XCUFILE_NVFS_ABI_H
#define XCUFILE_NVFS_ABI_H

#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/types.h>

#define NVFS_MAGIC 't'
#define NVFS_IOCTL_REMOVE _IOW(NVFS_MAGIC, 1, int)
#define NVFS_IOCTL_READ _IOW(NVFS_MAGIC, 2, int)
#define NVFS_IOCTL_MAP _IOW(NVFS_MAGIC, 3, int)
#define NVFS_IOCTL_WRITE _IOW(NVFS_MAGIC, 4, int)

#define NVFS_BLOCK_SIZE 4096u
#define NVFS_GPU_PAGE_SIZE (64ull << 10)
#define NVFS_GPU_PAGE_MASK (~(NVFS_GPU_PAGE_SIZE - 1))

/* pdevinfo packing: (domain << 32) | PCI_DEVID(bus, devfn); class bits live in the low 32 bits */
#define NVFS_PDEVINFO_NVME_BIT 17u
#define NVFS_PDEVINFO(dom, bus, dev, fn) \
	(((uint64_t)(dom) << 32) | ((uint64_t)(bus) << 8) | ((dev) << 3) | (fn))

struct nvfs_ioctl_map_s {
	int64_t size;          /* GPU buffer size */
	uint64_t pdevinfo;     /* domain/bus/device/function of the peer device */
	uint64_t cpuvaddr;     /* shadow buffer VA (must be inside an nvfs mmap) */
	uint64_t gpuvaddr;     /* GPU buffer VA (pinned through nvidia_p2p_get_pages) */
	uint64_t end_fence_addr;
	uint32_t sbuf_block;   /* number of 4 KiB blocks in the shadow mapping */
	uint16_t is_bounce_buffer;
	uint8_t padding[2];
} __attribute__((packed, aligned(8)));
typedef struct nvfs_ioctl_map_s nvfs_ioctl_map_t;

struct nvfs_file_args {
	ino_t inum;
	uint32_t generation;
	uint32_t majdev;
	uint32_t mindev;
	uint64_t devptroff;    /* offset inside the GPU buffer */
} __attribute__((packed, aligned(8)));
typedef struct nvfs_file_args nvfs_file_args_t;

struct nvfs_ioctl_ioargs {
	uint64_t cpuvaddr;
	loff_t offset;         /* file offset */
	uint64_t size;
	uint64_t end_fence_value;
	int64_t ioctl_return;
	nvfs_file_args_t file_args;
	int fd;
	uint8_t sync : 1;
	uint8_t hipri : 1;
	uint8_t allowreads : 1;
	uint8_t use_rkeys : 1;
	uint8_t optype : 3;    /* READ:0 | WRITE:1 */
	uint8_t reserved : 1;
	uint8_t padding[3];
} __attribute__((packed, aligned(8)));
typedef struct nvfs_ioctl_ioargs nvfs_ioctl_ioargs_t;

#endif
