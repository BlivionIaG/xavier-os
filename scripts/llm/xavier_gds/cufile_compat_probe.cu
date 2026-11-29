// Validate cuFile compatibility-mode I/O, not native GPUDirect Storage.
// Creates only the named new file and checks both I/O directions against CPU data.
#include <cuda_runtime.h>
#include <cufile.h>
#include <fcntl.h>
#include <unistd.h>
#include <cstdio>
#include <cstring>
#include <vector>

int main(int argc, char **argv) {
    if (argc != 2) { std::fprintf(stderr, "usage: probe NEW_FILE\n"); return 2; }
    constexpr size_t n = 4u * 1024 * 1024;
    std::vector<unsigned char> expected(n), actual(n);
    for (size_t i = 0; i < n; ++i) expected[i] = static_cast<unsigned char>((i * 37u + (i >> 8)) & 255u);
    int fd = -1, result = 1;
    bool opened = false, registered = false;
    void *device = nullptr;
    CUfileHandle_t handle = nullptr;
    CUfileDescr_t desc{};
    CUfileError_t e{};
    cudaError_t c = cudaSetDevice(0);
    if (c != cudaSuccess) { std::fprintf(stderr, "cudaSetDevice: %s\n", cudaGetErrorString(c)); return 1; }
    e = cuFileDriverOpen();
    std::printf("cuFileDriverOpen: %d (%s)\n", int(e.err), cufileop_status_error(e.err));
    if (e.err != CU_FILE_SUCCESS) { std::puts("RESULT: COMPATIBILITY MODE UNAVAILABLE; no I/O performed"); return 10; }
    opened = true;
    fd = open(argv[1], O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0) { std::perror("open"); goto cleanup; }
    desc.type = CU_FILE_HANDLE_TYPE_OPAQUE_FD; desc.handle.fd = fd;
    e = cuFileHandleRegister(&handle, &desc);
    if (e.err != CU_FILE_SUCCESS) { std::fprintf(stderr, "cuFileHandleRegister: %d (%s)\n", int(e.err), cufileop_status_error(e.err)); goto cleanup; }
    registered = true;
    c = cudaMalloc(&device, n);
    if (c != cudaSuccess) { std::fprintf(stderr, "cudaMalloc: %s\n", cudaGetErrorString(c)); goto cleanup; }
    c = cudaMemcpy(device, expected.data(), n, cudaMemcpyHostToDevice);
    if (c != cudaSuccess) { std::fprintf(stderr, "cudaMemcpy to device: %s\n", cudaGetErrorString(c)); goto cleanup; }
    if (cuFileWrite(handle, device, n, 0, 0) != static_cast<ssize_t>(n)) { std::fprintf(stderr, "cuFileWrite failed or short\n"); goto cleanup; }
    if (pread(fd, actual.data(), n, 0) != static_cast<ssize_t>(n) || actual != expected) { std::fprintf(stderr, "POSIX write verification failed\n"); goto cleanup; }
    for (size_t i = 0; i < n; ++i) expected[i] ^= 0xa5;
    if (pwrite(fd, expected.data(), n, 0) != static_cast<ssize_t>(n)) { std::fprintf(stderr, "POSIX write failed or short\n"); goto cleanup; }
    if (cuFileRead(handle, device, n, 0, 0) != static_cast<ssize_t>(n)) { std::fprintf(stderr, "cuFileRead failed or short\n"); goto cleanup; }
    c = cudaMemcpy(actual.data(), device, n, cudaMemcpyDeviceToHost);
    if (c != cudaSuccess || actual != expected) { std::fprintf(stderr, "cuFileRead verification failed\n"); goto cleanup; }
    std::puts("RESULT: cuFile I/O verified with compatibility mode requested; actual I/O path unverified, NOT native GPUDirect Storage");
    result = 0;
cleanup:
    if (device) cudaFree(device);
    if (registered) cuFileHandleDeregister(handle);
    if (fd >= 0) { close(fd); if (unlink(argv[1])) { std::perror("unlink"); result = 1; } }
    if (opened) cuFileDriverClose();
    return result;
}
