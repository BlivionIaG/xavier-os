/* SPDX-License-Identifier: Apache-2.0 */
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <dirent.h>
#include <nvml.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static int count_open_fds(void) {
  DIR *d = opendir("/proc/self/fd");
  assert(d != NULL);
  int n = 0;
  struct dirent *de;
  while ((de = readdir(d)) != NULL) {
    if (de->d_name[0] != '.') n++;
  }
  closedir(d);
  return n;
}

static long read_cma_free_kb(void) {
  FILE *f = fopen("/proc/meminfo", "r");
  if (!f) return -1;
  char line[256];
  long kb = -1;
  while (fgets(line, sizeof(line), f)) {
    if (sscanf(line, "CmaFree: %ld kB", &kb) == 1) break;
  }
  fclose(f);
  return kb;
}

int main(void) {
  /* Pre-init call must return UNINITIALIZED */
  unsigned int cnt = 99;
  assert(nvmlDeviceGetCount(&cnt) == NVML_ERROR_UNINITIALIZED);
  assert(strcmp(nvmlErrorString(NVML_SUCCESS), "Success") == 0);

  long cma_before = read_cma_free_kb();
  assert(nvmlInit() == NVML_SUCCESS);

  char drv[64] = "", nvmlv[64] = "", name[64] = "", uuid[NVML_DEVICE_UUID_BUFFER_SIZE] = "";
  int cuda_ver = 0, maj = 0, min = 0;
  assert(nvmlSystemGetDriverVersion(drv, sizeof(drv)) == NVML_SUCCESS);
  assert(nvmlSystemGetNVMLVersion(nvmlv, sizeof(nvmlv)) == NVML_SUCCESS);
  char self_name[256] = "";
  assert(nvmlSystemGetProcessName((unsigned int)getpid(), self_name, sizeof(self_name)) == NVML_SUCCESS && self_name[0] != '\0');
  assert(nvmlSystemGetProcessName(9999999U, self_name, sizeof(self_name)) == NVML_ERROR_NOT_FOUND);
  assert(nvmlSystemGetCudaDriverVersion(&cuda_ver) == NVML_SUCCESS);
  assert(cuda_ver >= 12020);
  assert(nvmlDeviceGetCount(&cnt) == NVML_SUCCESS && cnt == 1);

  nvmlDevice_t dev = NULL, dev2 = NULL;
  assert(nvmlDeviceGetHandleByIndex(1, &dev) == NVML_ERROR_INVALID_ARGUMENT);
  assert(nvmlDeviceGetHandleByIndex(0, &dev) == NVML_SUCCESS && dev != NULL);
  assert(nvmlDeviceGetName(dev, name, 2) == NVML_ERROR_INSUFFICIENT_SIZE);
  assert(nvmlDeviceGetName(dev, name, sizeof(name)) == NVML_SUCCESS && strcmp(name, "Xavier") == 0);
  assert(nvmlDeviceGetUUID(dev, uuid, sizeof(uuid)) == NVML_SUCCESS && strncmp(uuid, "GPU-", 4) == 0);
  assert(nvmlDeviceGetHandleByUUID(uuid, &dev2) == NVML_SUCCESS && dev2 == dev);
  assert(nvmlDeviceGetHandleByUUID("GPU-bad", &dev2) == NVML_ERROR_NOT_FOUND);

  nvmlDeviceArchitecture_t arch = 0;
  assert(nvmlDeviceGetArchitecture(dev, &arch) == NVML_SUCCESS && arch == NVML_DEVICE_ARCH_VOLTA);
  assert(nvmlDeviceGetCudaComputeCapability(dev, &maj, &min) == NVML_SUCCESS && maj == 7 && min == 2);

  nvmlPciInfo_t pci;
  assert(nvmlDeviceGetPciInfo(dev, &pci) == NVML_SUCCESS);
  assert(nvmlDeviceGetHandleByPciBusId(pci.busId, &dev2) == NVML_SUCCESS && dev2 == dev);

  nvmlMemory_t mem;
  assert(nvmlDeviceGetMemoryInfo(dev, &mem) == NVML_SUCCESS);
  assert(mem.total > 0 && mem.total == mem.free + mem.used);
  nvmlMemory_v2_t mem2;
  memset(&mem2, 0, sizeof(mem2));
  mem2.version = nvmlMemory_v2;
  assert(nvmlDeviceGetMemoryInfo_v2(dev, &mem2) == NVML_SUCCESS && mem2.total == mem.total);

  unsigned int pwr = 0, limit = 0, temp = 0, clk = 0, maxclk = 0, fan = 0;
  assert(nvmlDeviceGetPowerUsage(dev, &pwr) == NVML_SUCCESS);
  assert(nvmlDeviceGetPowerManagementLimit(dev, &limit) == NVML_SUCCESS && limit == 15000);
  assert(nvmlDeviceGetTemperature(dev, NVML_TEMPERATURE_GPU, &temp) == NVML_SUCCESS && temp > 10 && temp < 100);
  assert(nvmlDeviceGetClockInfo(dev, NVML_CLOCK_GRAPHICS, &clk) == NVML_SUCCESS && clk >= 100);
  assert(nvmlDeviceGetMaxClockInfo(dev, NVML_CLOCK_GRAPHICS, &maxclk) == NVML_SUCCESS && maxclk >= clk);
  assert(nvmlDeviceGetFanSpeed(dev, &fan) == NVML_SUCCESS && fan <= 100);

  nvmlUtilization_t util;
  assert(nvmlDeviceGetUtilizationRates(dev, &util) == NVML_SUCCESS && util.gpu <= 100);

  unsigned int enc_u = 0, enc_sp = 0, dec_u = 0, dec_sp = 0;
  assert(nvmlDeviceGetEncoderUtilization(dev, NULL, &enc_sp) == NVML_ERROR_INVALID_ARGUMENT);
  assert(nvmlDeviceGetEncoderUtilization(dev, &enc_u, NULL) == NVML_ERROR_INVALID_ARGUMENT);
  assert(nvmlDeviceGetEncoderUtilization(dev, &enc_u, &enc_sp) == NVML_ERROR_NOT_SUPPORTED);
  assert(nvmlDeviceGetDecoderUtilization(dev, NULL, &dec_sp) == NVML_ERROR_INVALID_ARGUMENT);
  assert(nvmlDeviceGetDecoderUtilization(dev, &dec_u, NULL) == NVML_ERROR_INVALID_ARGUMENT);
  assert(nvmlDeviceGetDecoderUtilization(dev, &dec_u, &dec_sp) == NVML_ERROR_NOT_SUPPORTED);

  unsigned int pcnt = 0, gcnt = 0;
  nvmlReturn_t prc = nvmlDeviceGetComputeRunningProcesses_v3(dev, &pcnt, NULL);
  nvmlReturn_t grc = nvmlDeviceGetGraphicsRunningProcesses_v3(dev, &gcnt, NULL);
  assert(prc == NVML_SUCCESS || prc == NVML_ERROR_INSUFFICIENT_SIZE);
  assert(grc == NVML_SUCCESS || grc == NVML_ERROR_INSUFFICIENT_SIZE);
  nvmlProcessInfo_t *pinfo = calloc(pcnt + 4, sizeof(*pinfo));
  nvmlProcessInfo_t *ginfo = calloc(gcnt + 4, sizeof(*ginfo));
  unsigned int pcap = pcnt + 4, gcap = gcnt + 4;
  assert(nvmlDeviceGetComputeRunningProcesses_v3(dev, &pcap, pinfo) == NVML_SUCCESS);
  assert(nvmlDeviceGetGraphicsRunningProcesses_v3(dev, &gcap, ginfo) == NVML_SUCCESS);
  for (unsigned int i = 0; i < pcap; ++i) {
    for (unsigned int j = 0; j < gcap; ++j) {
      assert(pinfo[i].pid != ginfo[j].pid);
    }
  }
  free(pinfo);
  free(ginfo);

  unsigned int fcnt = 0;
  assert(nvmlDeviceGetSupportedGraphicsClocks(dev, 1331, &fcnt, NULL) == NVML_ERROR_INSUFFICIENT_SIZE && fcnt > 0);
  unsigned int *freqs = calloc(fcnt, sizeof(*freqs));
  assert(nvmlDeviceGetSupportedGraphicsClocks(dev, 1331, &fcnt, freqs) == NVML_SUCCESS);
  free(freqs);

  assert(nvmlShutdown() == NVML_SUCCESS);
  assert(nvmlShutdown() == NVML_ERROR_UNINITIALIZED);

  /* 1000-cycle leak check */
  int fd_before = count_open_fds();
  for (int i = 0; i < 1000; ++i) {
    assert(nvmlInit() == NVML_SUCCESS);
    assert(nvmlDeviceGetHandleByIndex(0, &dev) == NVML_SUCCESS);
    assert(nvmlDeviceGetMemoryInfo(dev, &mem) == NVML_SUCCESS);
    assert(nvmlDeviceGetPowerUsage(dev, &pwr) == NVML_SUCCESS);
    assert(nvmlDeviceGetTemperature(dev, NVML_TEMPERATURE_GPU, &temp) == NVML_SUCCESS);
    assert(nvmlDeviceGetUtilizationRates(dev, &util) == NVML_SUCCESS);
    unsigned int n = 8;
    nvmlProcessInfo_t buf[8];
    nvmlReturn_t r = nvmlDeviceGetComputeRunningProcesses(dev, &n, buf);
    assert(r == NVML_SUCCESS || r == NVML_ERROR_INSUFFICIENT_SIZE);
    assert(nvmlShutdown() == NVML_SUCCESS);
  }
  int fd_after = count_open_fds();
  long cma_after = read_cma_free_kb();
  printf("NVML_C_PASS drv=%s cuda=%d name=%s cc=%d.%d mem_mib=%llu pwr_mw=%u temp_c=%u clk=%u/%u fan=%u%% gpu=%u%% procs=%u fd_delta=%d cma_delta_kb=%ld\n",
         drv, cuda_ver, name, maj, min, mem.total / 1048576ULL, pwr, temp, clk, maxclk, fan, util.gpu, pcnt,
         fd_after - fd_before, cma_after - cma_before);
  assert(fd_after == fd_before);
  return 0;
}
