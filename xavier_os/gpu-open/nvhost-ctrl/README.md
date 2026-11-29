# nvhost-ctrl: `/dev/nvhost-ctrl` for the R36.5.2 userland on the mainline OOT stack

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

The R36.5.2 NVIDIA user-mode driver (`libnvrm_host1x` under `libnvrm_sync`/`libnvrm_gpu`/`libcuda`) opens `/dev/nvhost-ctrl` and
fails with CUDA error 801 when it is missing. Nothing in the OOT tree (`nvidia-oot`, `nvgpu`, `host1x*`) serves that node. This
directory holds the design, the reference source and the board-side test of the node that fixes it. The report with the evidence
is `docs/research/omarchy-port/23-nvhost-ctrl.md`.

| path | what |
|---|---|
| `src/nvhost_ctrl.c` | the implementation (reference copy; the patch adds exactly this file) |
| `../../kernel-mainline/patches/oot/0200-nvhost-ctrl-legacy-syncpt-node.patch` | the OOT patch (series line `nvidia-oot 0200-...`): `nvhost_ctrl.c`, its private header, `host1x-nvhost/Makefile`, `nvhost.c` init/exit |
| `test/nvhost_ctrl_test.c`, `test/build_test.sh` | static aarch64 board-side test (PASS/FAIL per ioctl family, `-m` request-code matrix); `build_test.sh` builds it in the `xavier-mainline-build` container |

## What it is

A misc device `nvhost-ctrl` (dynamic minor, 0660; udev's `KERNEL=="nvhost*"` rule makes it `root:video`) **inside the existing
`host1x-nvhost` module**, so the node exists as soon as `host1x-nvhost` is loaded (nvgpu and nvidia depend on it; `xavier-gpu-load`
loads it as its own step before nvmap and nvgpu). No new module, no loader change. It serves the `NVHOST_IOCTL_CTRL_*` ABI (magic `'H'`,
`nvidia-oot/include/uapi/linux/nvhost_ioctl.h`) on top of the upstream-style API of the OOT host1x
(`host1x_syncpt_*`, `host1x_fence_*`, `drivers/gpu/host1x/include/linux/host1x-next.h`), i.e. on the same syncpoints and the same shim
mapping nvgpu uses. The node is only a *client* of host1x: it owns no hardware and keeps no global state besides the misc device.

## ABI served (the request codes libnvrm_host1x 36.5.2 loads before `ioctl`, plus the old siblings of the same family)

| request | code | behaviour |
|---|---|---|
| `SYNCPT_READ` / `SYNCPT_READ_MAX` | `0xc0084801` / `0xc0084808` | value (`host1x_syncpt_read` / `read_max`) of any syncpoint `< nb_pts`; else `-EINVAL` |
| `SYNCPT_INCR` | `0x40044802` | CPU increment, **only** of syncpoints allocated through `ALLOC_SYNCPT`; else `-EINVAL` |
| `SYNCPT_WAIT` / `WAITEX` / `WAITMEX` | `0x400c4803` / `0xc0104806` / `0xc0204809` | `host1x_syncpt_wait_ts`; timeout in ms, `-1` = forever; `-EAGAIN` on timeout (same as the legacy driver); WAITMEX returns the fence time stamp as `tv_sec/tv_nsec`, `clock_id = 1` (CLOCK_MONOTONIC) |
| `GET_VERSION` | `0x80044807` | `2` (`NVHOST_SUBMIT_VERSION_MAX_SUPPORTED`) |
| `GET_CHARACTERISTICS` | `0xc010480e` | 32-byte `struct nvhost_characteristics`: flags 0, `num_mlocks` 32, `num_syncpts` = `nb_pts` (1024 on this host1x), base 0, limit `nb_pts`, `num_hw_pts` = `nb_pts`; copies `min(buf_size, 32)`, returns 32 in `buf_size` |
| `CHECK_MODULE_SUPPORT` | `0xc008480f` | `value = (module_id == NVHOST_MODULE_GPU)` |
| `POLL_FD_CREATE` / `POLL_FD_TRIGGER_EVENT` | `0x80084810` / `0x40104811` | anon inode `nvhost-event-poll-fd`, `EPOLLIN\|EPOLLPRI` once the armed syncpoint value is reached (ported from `host1x-fence/dev.c`) |
| `SYNC_FENCE_CREATE` (64-bit and `NVHOST32` layouts) | `0xc018480b` / `0xc020480a` | `sync_file` fd over one host1x fence or a `dma_fence_array` of them |
| `SYNC_FILE_EXTRACT` | `0xc0104813` | `(id, thresh)` pairs of a sync_file made by this node (or any host1x fence array) |
| `ALLOC_SYNCPT` | `0xc0104812` | `host1x_syncpt_alloc(CLIENT_MANAGED)`; returns `{fd, syncpt_id}`; closing the fd frees the syncpoint |
| `MODULE_MUTEX`, `MODULE_REGRDWR` (both layouts), `SYNC_FENCE_SET_NAME`, `GET_SYNCPT_DMABUF_FD` | | `-EOPNOTSUPP` |
| anything else (wrong magic, unknown number, wrong argument size) | | `-ENOTTY` |

Deviations from the legacy driver (`drivers/video/tegra/host/host1x/host1x.c` of the R35 kernel, which the R35 userland was written
against): `SYNCPT_INCR` is limited to allocated syncpoints (the legacy driver incremented any); every fd it creates is `O_CLOEXEC`;
`GET_CHARACTERISTICS.flags` is 0 (the legacy driver sets `SUPPORT_PREFENCES` always and `GFILTER`/`RESOURCE_PER_CHANNEL_INSTANCE`
conditionally, `host1x.c:1099-1105`; libnvrm_host1x keeps the buffer in a global and exposes the three flag bits through internal getters,
but the only `NvRmHost1x*` symbols that libnvrm_sync/libnvrm_gpu/libnvrm_mem import are `Open`, `Close`, `GetDefaultOpenAttrs`, `WaiterAllocate`,
`WaiterFree` and `SyncpointWait`, so the flags cannot reach CUDA [MEASURED on the dynamic symbol tables]); there is no per-module register access
(`REGRDWR`) and no module mutex. Registration failure is
non-fatal (`pr_warn`), the exported helpers of `host1x-nvhost` keep working.

## Not done here and why

* The syncpoint **semantics under real GPU work** (nvgpu incrementing syncpoints through the shim while a client waits on this node) can
  only be observed on the board. The test tool covers everything that can be driven from user space (CPU increments); the first CUDA
  run is the integration test.
* Route A (make `libnvrm_host1x` pick its DRM backend instead, which needs a tegra DRM render node and the whole display stack bound) is
  documented in the report and deliberately not taken: it is the E3b display bring-up, not the least invasive change.

## Build and test

```
# kernel module: it is part of the OOT build once the patch is in series (build.sh oot / ootpackage, see kernel-mainline/README.md)
# test tool (the build host, static aarch64):
xavier_os/gpu-open/nvhost-ctrl/test/build_test.sh out        # -> out/nvhost_ctrl_test + sha256
# on the board, after xavier-gpu-load:
nvhost_ctrl_test -v        # all families; exit status 1 on any FAIL
nvhost_ctrl_test -m        # request-code matrix of the libnvrm_host1x codes with their errno
```
