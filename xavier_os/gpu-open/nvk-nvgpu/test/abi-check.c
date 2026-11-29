/*
 * Copyright © 2026 The xavier project contributors
 * SPDX-License-Identifier: MIT
 *
 * Compile-time check of nvkmd_nvgpu_abi.h against ground truth:
 *   - the ioctl request codes observed from the R35.6.5 CUDA userland on a
 *     Jetson AGX Xavier (docs/research/omarchy-port/13-board-probe-x1.md,
 *     section 3 table, [MEASURED]);
 *   - the R36.5 / R39.2.1 request codes for the four ioctls whose size
 *     changed (same document, section 3 table, [SOURCE]);
 *   - the characteristics buffer size libcuda passes on R35 (0x138 = 312,
 *     first field of the GET_CHARACTERISTICS dump in probe-x1-traces.tar.gz).
 *
 * Build/run:  cc -I<mesa>/src/nouveau/vulkan/nvkmd/nvgpu -o abi-check abi-check.c && ./abi-check
 * A mismatch is a *compile* error; running the binary only prints the table.
 */
#include <stdio.h>
#include "nvkmd_nvgpu_abi.h"

#define CHECK(name, expect) \
   _Static_assert((unsigned long)(name) == (expect), "request code mismatch: " #name)
#define SIZE(type, expect) \
   _Static_assert(sizeof(type) == (expect), "sizeof mismatch: " #type)

/* --- measured on R35.6.5 (valid for R36.5/R39.2.1 unless noted) --- */
CHECK(NVMAP_IOC_CREATE,                     0xc0084e00ul);
CHECK(NVMAP_IOC_ALLOC_R35,                  0x40104e03ul);
CHECK(NVMAP_IOC_FREE,                       0x00004e04ul);
CHECK(NVMAP_IOC_GET_FD,                     0xc0084e0ful);
CHECK(NVGPU_GPU_IOCTL_GET_CHARACTERISTICS,  0xc0104705ul);
CHECK(NVGPU_GPU_IOCTL_ALLOC_AS,             0xc0404708ul);
CHECK(NVGPU_GPU_IOCTL_OPEN_TSG_R35,         0xc0084709ul);
CHECK(NVGPU_GPU_IOCTL_GET_TPC_MASKS,        0xc010470aul);
CHECK(NVGPU_GPU_IOCTL_OPEN_CHANNEL,         0xc004470bul);
CHECK(NVGPU_GPU_IOCTL_GET_ENGINE_INFO,      0xc010471aul);
CHECK(NVGPU_AS_IOCTL_BIND_CHANNEL,          0xc0044101ul);
CHECK(NVGPU_AS_IOCTL_FREE_SPACE,            0xc0204103ul);
CHECK(NVGPU_AS_IOCTL_UNMAP_BUFFER,          0xc0084105ul);
CHECK(NVGPU_AS_IOCTL_ALLOC_SPACE,           0xc0204106ul);
CHECK(NVGPU_AS_IOCTL_MAP_BUFFER_EX,         0xc0284107ul);
CHECK(NVGPU_AS_IOCTL_GET_VA_REGIONS,        0xc0104108ul);
CHECK(NVGPU_AS_IOCTL_GET_SYNC_RO_MAP,       0x8010410cul);
CHECK(NVGPU_TSG_IOCTL_BIND_CHANNEL_EX,      0xc018540bul);
CHECK(NVGPU_TSG_IOCTL_SET_TIMESLICE,        0x40085409ul);
CHECK(NVGPU_IOCTL_CHANNEL_ALLOC_OBJ_CTX,    0xc010486cul);
CHECK(NVGPU_IOCTL_CHANNEL_SET_ERROR_NOTIFIER, 0xc018486ful);
CHECK(NVGPU_IOCTL_CHANNEL_WDT,              0x40084877ul);
CHECK(NVGPU_IOCTL_CHANNEL_GET_USER_SYNCPOINT, 0x8010487eul);
CHECK(NVGPU_IOCTL_CHANNEL_SETUP_BIND_R35,   0xc0504880ul);

/* --- R36.5 / R39.2.1 variants (13-board-probe-x1.md section 3) --- */
CHECK(NVMAP_IOC_ALLOC_R36,                  0x40144e03ul);
CHECK(NVMAP_IOC_ALLOC_R39,                  0x40204e03ul); /* 16 -> 32 B, uapi-diff-nvmap-nvhost-r35-r39.txt */
CHECK(NVGPU_GPU_IOCTL_OPEN_TSG,             0xc0184709ul);
CHECK(NVGPU_IOCTL_CHANNEL_SETUP_BIND,       0xc0684880ul);

/* --- used by this series but not in the CUDA trace: derived from the header
 * (nr 25 / 16 B) and cross-checked by size only --- */
CHECK(NVGPU_GPU_IOCTL_GET_GPU_TIME,         0xc0104719ul);

SIZE(struct nvgpu_gpu_characteristics, 312);
SIZE(struct nvgpu_gpu_get_characteristics, 16);
SIZE(struct nvgpu_gpu_alloc_as_args, 64);
SIZE(struct nvgpu_gpu_open_tsg_args_r35, 8);
SIZE(struct nvgpu_gpu_open_tsg_args, 24);
SIZE(struct nvgpu_as_map_buffer_ex_args, 40);
SIZE(struct nvgpu_as_alloc_space_args, 32);
SIZE(struct nvgpu_channel_setup_bind_args_r35, 80);
SIZE(struct nvgpu_channel_setup_bind_args, 104);
SIZE(struct nvmap_alloc_handle_r35, 16);
SIZE(struct nvmap_alloc_handle_r36, 20);
SIZE(struct nvmap_alloc_handle_r39, 32);
SIZE(struct nvmap_cache_op, 24);

int main(void)
{
   printf("nvkmd_nvgpu_abi.h: request-code and size assertions held at compile time\n");
   return 0;
}
