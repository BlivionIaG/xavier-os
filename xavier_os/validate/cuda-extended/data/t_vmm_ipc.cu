// CUDX-27: share GPU memory and synchronize GPU work between CUDA processes.
// Tegra does not support legacy cudaIpc memory handles; VMM fd export is separate.
#include "cudx.h"
#include <cuda.h>
#include <sys/socket.h>
#include <sys/wait.h>
#include <unistd.h>
#include <cstdio>
#include <cstring>
#include <cstdint>

#define DRIVER(call) do { CUresult err = (call); if (err != CUDA_SUCCESS) { \
  const char* text = nullptr; cuGetErrorString(err, &text); \
  fprintf(stderr, "%s: %d (%s)\n", #call, (int)err, text ? text : "unknown"); return 1; \
} } while (0)

static int send_fd(int sock, int fd, CUipcEventHandle* event) {
  alignas(cmsghdr) char control[CMSG_SPACE(sizeof(int))] = {};
  iovec io = {event, sizeof(*event)}; msghdr msg = {};
  msg.msg_iov = &io; msg.msg_iovlen = 1; msg.msg_control = control; msg.msg_controllen = sizeof(control);
  cmsghdr* c = CMSG_FIRSTHDR(&msg); c->cmsg_level = SOL_SOCKET; c->cmsg_type = SCM_RIGHTS; c->cmsg_len = CMSG_LEN(sizeof(int));
  memcpy(CMSG_DATA(c), &fd, sizeof(fd));
  return sendmsg(sock, &msg, 0) == (ssize_t)sizeof(*event) ? 0 : 1;
}

static int recv_fd(int sock, CUipcEventHandle* event) {
  alignas(cmsghdr) char control[CMSG_SPACE(sizeof(int))] = {};
  iovec io = {event, sizeof(*event)}; msghdr msg = {};
  msg.msg_iov = &io; msg.msg_iovlen = 1; msg.msg_control = control; msg.msg_controllen = sizeof(control);
  if (recvmsg(sock, &msg, 0) != (ssize_t)sizeof(*event)) return -1;
  cmsghdr* c = CMSG_FIRSTHDR(&msg);
  if (!c || c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS || c->cmsg_len < CMSG_LEN(sizeof(int))) return -1;
  int fd; memcpy(&fd, CMSG_DATA(c), sizeof(fd)); return fd;
}

static int exercise(int sock, bool child) {
  CUdevice dev; CUcontext ctx;
  DRIVER(cuInit(0)); DRIVER(cuDeviceGet(&dev, 0));
  int vmm = 0, fd_support = 0;
  DRIVER(cuDeviceGetAttribute(&vmm, CU_DEVICE_ATTRIBUTE_VIRTUAL_ADDRESS_MANAGEMENT_SUPPORTED, dev));
  DRIVER(cuDeviceGetAttribute(&fd_support, CU_DEVICE_ATTRIBUTE_HANDLE_TYPE_POSIX_FILE_DESCRIPTOR_SUPPORTED, dev));
  if (!vmm || !fd_support) return 2;
#if CUDA_VERSION >= 13000
  DRIVER(cuCtxCreate(&ctx, nullptr, 0, dev));
#else
  DRIVER(cuCtxCreate(&ctx, 0, dev));
#endif
  CUmemAllocationProp prop = {};
  prop.type = CU_MEM_ALLOCATION_TYPE_PINNED; prop.location.type = CU_MEM_LOCATION_TYPE_DEVICE;
  prop.location.id = dev; prop.requestedHandleTypes = CU_MEM_HANDLE_TYPE_POSIX_FILE_DESCRIPTOR;
  size_t size = 0;
  DRIVER(cuMemGetAllocationGranularity(&size, &prop, CU_MEM_ALLOC_GRANULARITY_MINIMUM));
  CUmemGenericAllocationHandle allocation; int fd = -1; CUipcEventHandle event_handle = {};
  if (child) {
    fd = recv_fd(sock, &event_handle); if (fd < 0) return 1;
    DRIVER(cuMemImportFromShareableHandle(&allocation, (void*)(intptr_t)fd, CU_MEM_HANDLE_TYPE_POSIX_FILE_DESCRIPTOR));
    close(fd);
  } else {
    DRIVER(cuMemCreate(&allocation, size, &prop, 0));
    DRIVER(cuMemExportToShareableHandle(&fd, allocation, CU_MEM_HANDLE_TYPE_POSIX_FILE_DESCRIPTOR, 0));
  }
  CUdeviceptr ptr; DRIVER(cuMemAddressReserve(&ptr, size, 0, 0, 0)); DRIVER(cuMemMap(ptr, size, 0, allocation, 0));
  CUmemAccessDesc access = {}; access.location.type = CU_MEM_LOCATION_TYPE_DEVICE; access.location.id = dev; access.flags = CU_MEM_ACCESS_FLAGS_PROT_READWRITE;
  DRIVER(cuMemSetAccess(ptr, size, &access, 1));
  CUevent event;
  if (child) {
    DRIVER(cuIpcOpenEventHandle(&event, event_handle));
    DRIVER(cuEventSynchronize(event));
    unsigned out[4] = {}; DRIVER(cuMemcpyDtoH(out, ptr, sizeof(out)));
    for (unsigned i = 0; i < 4; ++i) if (out[i] != 31) { fprintf(stderr, "element %u: %u, expected 31\n", i, out[i]); return 1; }
  } else {
    DRIVER(cuEventCreate(&event, CU_EVENT_INTERPROCESS | CU_EVENT_DISABLE_TIMING));
    DRIVER(cuIpcGetEventHandle(&event_handle, event));
    DRIVER(cuMemsetD32(ptr, 0, 4));
    DRIVER(cuMemsetD32Async(ptr, 31, 4, nullptr));
    DRIVER(cuEventRecord(event, nullptr));
    if (send_fd(sock, fd, &event_handle)) return 1;
    close(fd);
    int status; if (wait(&status) < 0 || !WIFEXITED(status) || WEXITSTATUS(status)) return 1;
  }
  DRIVER(cuEventDestroy(event));
  DRIVER(cuMemUnmap(ptr, size)); DRIVER(cuMemAddressFree(ptr, size)); DRIVER(cuMemRelease(allocation)); DRIVER(cuCtxDestroy(ctx));
  return 0;
}

int main() {
  CUDX_START("vmm_ipc");
  // Fork before either process initializes CUDA: both create their own contexts.
  int sockets[2]; if (socketpair(AF_UNIX, SOCK_SEQPACKET, 0, sockets)) CUDX_FAIL("socketpair failed");
  pid_t child = fork(); if (child < 0) CUDX_FAIL("fork failed");
  if (!child) { close(sockets[0]); int rc = exercise(sockets[1], true); close(sockets[1]); return rc; }
  close(sockets[1]); int rc = exercise(sockets[0], false); close(sockets[0]);
  if (rc == 2) { int status; wait(&status); CUDX_SKIP("device does not support VMM and POSIX fd export"); }
  if (rc != 0) CUDX_FAIL("cross-process VMM sharing failed (see stderr)");
  cudx_result("PASS", "GPU allocation shared by POSIX fd and asynchronous GPU writes synchronized by an interprocess event");
  return 0;
}
