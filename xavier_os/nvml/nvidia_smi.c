/* SPDX-License-Identifier: Apache-2.0 */
#define _POSIX_C_SOURCE 200809L
#include <nvml.h>
#include <ctype.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void print_usage(void) {
  puts(
      "Usage: nvidia-smi [OPTIONS]\n"
      "  -h, --help                 Show this help message\n"
      "  -L, --list-gpus            List each NVIDIA GPU and UUID\n"
      "  -q, --query                Detailed GPU telemetry report\n"
      "  --query-gpu=FIELDS         Comma-separated GPU fields\n"
      "  --format=FLAGS             csv[,noheader][,nounits]\n"
      "  --version                  Show tool and NVML version");
}

static void fmt_cuda_ver(int v, char *buf, size_t sz) {
  snprintf(buf, sz, "%d.%d", v / 1000, (v % 1000) / 10);
}

static const char *pstate_str(nvmlPstates_t p) {
  return (p == NVML_PSTATE_8) ? "P8" : "P0";
}

static void print_field(const char *f, int nounits, nvmlDevice_t dev, const char *drv, int cuda_ver) {
  char buf[256] = "N/A";
  nvmlMemory_t mem;
  nvmlUtilization_t util;
  unsigned int val = 0, lim = 0;
  nvmlPstates_t pst = NVML_PSTATE_0;

  if (strcmp(f, "index") == 0) {
    printf("0");
  } else if (strcmp(f, "name") == 0) {
    nvmlDeviceGetName(dev, buf, sizeof(buf));
    printf("%s", buf);
  } else if (strcmp(f, "uuid") == 0) {
    nvmlDeviceGetUUID(dev, buf, sizeof(buf));
    printf("%s", buf);
  } else if (strcmp(f, "serial") == 0) {
    nvmlDeviceGetSerial(dev, buf, sizeof(buf));
    printf("%s", buf);
  } else if (strcmp(f, "pci.bus_id") == 0) {
    nvmlPciInfo_t pci;
    if (nvmlDeviceGetPciInfo_v3(dev, &pci) == NVML_SUCCESS) snprintf(buf, sizeof(buf), "%s", pci.busId);
    printf("%s", buf);
  } else if (strcmp(f, "driver_version") == 0) {
    printf("%s", drv);
  } else if (strcmp(f, "cuda_version") == 0) {
    fmt_cuda_ver(cuda_ver, buf, sizeof(buf));
    printf("%s", buf);
  } else if (strcmp(f, "pstate") == 0) {
    nvmlDeviceGetPowerState(dev, &pst);
    printf("%s", pstate_str(pst));
  } else if (strcmp(f, "temperature.gpu") == 0) {
    if (nvmlDeviceGetTemperature(dev, NVML_TEMPERATURE_GPU, &val) == NVML_SUCCESS) {
      printf("%u", val);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "fan.speed") == 0) {
    if (nvmlDeviceGetFanSpeed(dev, &val) == NVML_SUCCESS) {
      printf(nounits ? "%u" : "%u %%", val);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "utilization.gpu") == 0) {
    if (nvmlDeviceGetUtilizationRates(dev, &util) == NVML_SUCCESS) {
      printf(nounits ? "%u" : "%u %%", util.gpu);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "utilization.memory") == 0) {
    if (nvmlDeviceGetUtilizationRates(dev, &util) == NVML_SUCCESS) {
      printf(nounits ? "%u" : "%u %%", util.memory);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "power.draw") == 0) {
    if (nvmlDeviceGetPowerUsage(dev, &val) == NVML_SUCCESS) {
      printf(nounits ? "%.2f" : "%.2f W", (double)val / 1000.0);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "power.limit") == 0) {
    if (nvmlDeviceGetPowerManagementLimit(dev, &lim) == NVML_SUCCESS) {
      printf(nounits ? "%.2f" : "%.2f W", (double)lim / 1000.0);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "memory.total") == 0) {
    nvmlDeviceGetMemoryInfo(dev, &mem);
    printf(nounits ? "%llu" : "%llu MiB", mem.total / 1048576ULL);
  } else if (strcmp(f, "memory.used") == 0) {
    nvmlDeviceGetMemoryInfo(dev, &mem);
    printf(nounits ? "%llu" : "%llu MiB", mem.used / 1048576ULL);
  } else if (strcmp(f, "memory.free") == 0) {
    nvmlDeviceGetMemoryInfo(dev, &mem);
    printf(nounits ? "%llu" : "%llu MiB", mem.free / 1048576ULL);
  } else if (strcmp(f, "clocks.gr") == 0 || strcmp(f, "clocks.current.graphics") == 0) {
    if (nvmlDeviceGetClockInfo(dev, NVML_CLOCK_GRAPHICS, &val) == NVML_SUCCESS) {
      printf(nounits ? "%u" : "%u MHz", val);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "clocks.mem") == 0 || strcmp(f, "clocks.current.memory") == 0) {
    if (nvmlDeviceGetClockInfo(dev, NVML_CLOCK_MEM, &val) == NVML_SUCCESS) {
      printf(nounits ? "%u" : "%u MHz", val);
    } else {
      printf("[N/A]");
    }
  } else if (strcmp(f, "compute_cap") == 0) {
    int maj = 0, min = 0;
    nvmlDeviceGetCudaComputeCapability(dev, &maj, &min);
    printf("%d.%d", maj, min);
  } else {
    printf("[Unknown: %s]", f);
  }
}

static void print_header_field(const char *f, int nounits) {
  if (nounits || strcmp(f, "index") == 0 || strcmp(f, "name") == 0 || strcmp(f, "uuid") == 0 ||
      strcmp(f, "serial") == 0 || strcmp(f, "pci.bus_id") == 0 || strcmp(f, "driver_version") == 0 ||
      strcmp(f, "cuda_version") == 0 || strcmp(f, "pstate") == 0 || strcmp(f, "temperature.gpu") == 0 ||
      strcmp(f, "compute_cap") == 0) {
    printf("%s", f);
  } else if (strcmp(f, "fan.speed") == 0 || strncmp(f, "utilization.", 12) == 0) {
    printf("%s [%%]", f);
  } else if (strncmp(f, "power.", 6) == 0) {
    printf("%s [W]", f);
  } else if (strncmp(f, "memory.", 7) == 0) {
    printf("%s [MiB]", f);
  } else if (strncmp(f, "clocks.", 7) == 0) {
    printf("%s [MHz]", f);
  } else {
    printf("%s", f);
  }
}

static unsigned int print_process_group(nvmlDevice_t dev,
                                        nvmlReturn_t (*query_fn)(nvmlDevice_t, unsigned int *, nvmlProcessInfo_t *),
                                        const char *type_lbl) {
  unsigned int pcnt = 0;
  nvmlReturn_t rc = query_fn(dev, &pcnt, NULL);
  if ((rc != NVML_SUCCESS && rc != NVML_ERROR_INSUFFICIENT_SIZE) || pcnt == 0) return 0U;
  nvmlProcessInfo_t *procs = calloc(pcnt + 4U, sizeof(*procs));
  if (!procs) return 0U;
  unsigned int cap = pcnt + 4U;
  unsigned int printed = 0U;
  if (query_fn(dev, &cap, procs) == NVML_SUCCESS && cap > 0) {
    for (unsigned int i = 0; i < cap; ++i) {
      char pname[256] = "unknown";
      if (nvmlSystemGetProcessName(procs[i].pid, pname, sizeof(pname)) != NVML_SUCCESS) {
        snprintf(pname, sizeof(pname), "pid-%u", procs[i].pid);
      }
      if (strlen(pname) > 44) strcpy(pname + 41, "...");
      printf("|    0  %8u    %-3s   %-44s   %6lluMiB |\n",
             procs[i].pid, type_lbl, pname, procs[i].usedGpuMemory / 1048576ULL);
      printed++;
    }
  }
  free(procs);
  return printed;
}

static void print_summary(nvmlDevice_t dev, const char *drv, const char *nvmlv, int cuda_ver) {
  char cu_s[32], name[64] = "", bus[64] = "00000000:00:00.0";
  nvmlMemory_t mem;
  nvmlUtilization_t util;
  nvmlPciInfo_t pci;
  unsigned int fan = 0, temp = 0, pwr = 0, lim = 0, clk_gr = 0, clk_mem = 0;
  nvmlPstates_t pst = NVML_PSTATE_0;

  fmt_cuda_ver(cuda_ver, cu_s, sizeof(cu_s));
  nvmlDeviceGetName(dev, name, sizeof(name));
  if (nvmlDeviceGetPciInfo_v3(dev, &pci) == NVML_SUCCESS) snprintf(bus, sizeof(bus), "%s", pci.busId);
  nvmlDeviceGetMemoryInfo(dev, &mem);
  nvmlDeviceGetUtilizationRates(dev, &util);
  nvmlDeviceGetFanSpeed(dev, &fan);
  nvmlDeviceGetTemperature(dev, NVML_TEMPERATURE_GPU, &temp);
  nvmlDeviceGetPowerUsage(dev, &pwr);
  nvmlDeviceGetPowerManagementLimit(dev, &lim);
  nvmlDeviceGetPowerState(dev, &pst);
  nvmlDeviceGetClockInfo(dev, NVML_CLOCK_GRAPHICS, &clk_gr);
  nvmlDeviceGetClockInfo(dev, NVML_CLOCK_MEM, &clk_mem);

  printf("+-----------------------------------------------------------------------------------------+\n");
  printf("| NVIDIA-SMI %-12s Driver Version: %-10s CUDA Version: %-8s NVML (Xavier) |\n",
         nvmlv, drv, cu_s);
  printf("|-----------------------------------------+------------------------+----------------------+\n");
  printf("| GPU  Name                 Persistence-M | Bus-Id          Disp.A | Volatile Uncorr. ECC |\n");
  printf("| Fan  Temp   Perf          Pwr:Usage/Cap |           Memory-Usage | GPU-Util  Compute M. |\n");
  printf("|=========================================+========================+======================|\n");
  printf("|   0  %-20s Off           | %-16s   On  |                  N/A |\n", name, bus);
  printf("| %2u%%   %2uC    %-2s           %4.1fW / %2.0fW   |  %5lluMiB / %5lluMiB |     %3u%%      Default |\n",
         fan, temp, pstate_str(pst), (double)pwr / 1000.0, (double)lim / 1000.0,
         mem.used / 1048576ULL, mem.total / 1048576ULL, util.gpu);
  printf("+-----------------------------------------+------------------------+----------------------+\n");
  printf("| Clocks: Graphics %-4u MHz  Memory %-4u MHz                                               |\n",
         clk_gr, clk_mem);
  printf("+-----------------------------------------------------------------------------------------+\n");
  printf("| Processes:                                                                              |\n");
  printf("|  GPU       PID   Type   Process name                                         GPU Memory |\n");
  printf("|=========================================================================================|\n");

  unsigned int shown = 0U;
  shown += print_process_group(dev, nvmlDeviceGetGraphicsRunningProcesses_v3, "G");
  shown += print_process_group(dev, nvmlDeviceGetComputeRunningProcesses_v3, "C");
  if (shown == 0U) {
    printf("|  No running processes found                                                             |\n");
  }
  printf("+-----------------------------------------------------------------------------------------+\n");
}

int main(int argc, char **argv) {
  int opt_list = 0, opt_query_full = 0, opt_noheader = 0, opt_nounits = 0;
  const char *query_gpu = NULL;

  for (int i = 1; i < argc; ++i) {
    if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
      print_usage();
      return 0;
    } else if (strcmp(argv[i], "--version") == 0) {
      printf("Xavier Open-Source nvidia-smi (NVML backend 12.540.5.0)\n");
      return 0;
    } else if (strcmp(argv[i], "-L") == 0 || strcmp(argv[i], "--list-gpus") == 0) {
      opt_list = 1;
    } else if (strcmp(argv[i], "-q") == 0 || strcmp(argv[i], "--query") == 0) {
      opt_query_full = 1;
    } else if (strncmp(argv[i], "--query-gpu=", 12) == 0) {
      query_gpu = argv[i] + 12;
    } else if (strncmp(argv[i], "--format=", 9) == 0) {
      const char *fmt = argv[i] + 9;
      if (strstr(fmt, "noheader")) opt_noheader = 1;
      if (strstr(fmt, "nounits")) opt_nounits = 1;
    } else {
      fprintf(stderr, "nvidia-smi: unsupported option '%s'\n", argv[i]);
      return 2;
    }
  }

  nvmlReturn_t rc = nvmlInit_v2();
  if (rc != NVML_SUCCESS) {
    fprintf(stderr, "nvidia-smi: nvmlInit_v2 failed: %s\n", nvmlErrorString(rc));
    return 1;
  }

  unsigned int cnt = 0;
  nvmlDevice_t dev = NULL;
  if (nvmlDeviceGetCount_v2(&cnt) != NVML_SUCCESS || cnt == 0 ||
      nvmlDeviceGetHandleByIndex_v2(0, &dev) != NVML_SUCCESS) {
    fprintf(stderr, "No devices were found\n");
    nvmlShutdown();
    return 1;
  }

  char drv[64] = "", nvmlv[64] = "", name[64] = "", uuid[NVML_DEVICE_UUID_BUFFER_SIZE] = "";
  int cuda_ver = 0;
  nvmlSystemGetDriverVersion(drv, sizeof(drv));
  nvmlSystemGetNVMLVersion(nvmlv, sizeof(nvmlv));
  nvmlSystemGetCudaDriverVersion_v2(&cuda_ver);
  nvmlDeviceGetName(dev, name, sizeof(name));
  nvmlDeviceGetUUID(dev, uuid, sizeof(uuid));

  if (opt_list) {
    printf("GPU 0: %s (UUID: %s)\n", name, uuid);
  } else if (query_gpu != NULL) {
    char copy[512];
    snprintf(copy, sizeof(copy), "%s", query_gpu);
    char *fields[32];
    int nf = 0;
    char *save = NULL;
    for (char *tok = strtok_r(copy, ",", &save); tok && nf < 32; tok = strtok_r(NULL, ",", &save)) {
      while (*tok == ' ') tok++;
      size_t tl = strlen(tok);
      while (tl > 0 && isspace((unsigned char)tok[tl - 1])) tok[--tl] = '\0';
      fields[nf++] = tok;
    }
    if (!opt_noheader) {
      for (int i = 0; i < nf; ++i) {
        if (i) printf(", ");
        print_header_field(fields[i], opt_nounits);
      }
      putchar('\n');
    }
    for (int i = 0; i < nf; ++i) {
      if (i) printf(", ");
      print_field(fields[i], opt_nounits, dev, drv, cuda_ver);
    }
    putchar('\n');
  } else if (opt_query_full) {
    unsigned int pwr = 0, lim = 0, temp = 0, clk_gr = 0, clk_mem = 0, clk_max = 0, fan = 0;
    nvmlMemory_t mem;
    nvmlUtilization_t util;
    char cu_s[32];
    fmt_cuda_ver(cuda_ver, cu_s, sizeof(cu_s));
    nvmlDeviceGetPowerUsage(dev, &pwr);
    nvmlDeviceGetPowerManagementLimit(dev, &lim);
    nvmlDeviceGetTemperature(dev, NVML_TEMPERATURE_GPU, &temp);
    nvmlDeviceGetClockInfo(dev, NVML_CLOCK_GRAPHICS, &clk_gr);
    nvmlDeviceGetClockInfo(dev, NVML_CLOCK_MEM, &clk_mem);
    nvmlDeviceGetMaxClockInfo(dev, NVML_CLOCK_GRAPHICS, &clk_max);
    nvmlDeviceGetFanSpeed(dev, &fan);
    nvmlDeviceGetMemoryInfo(dev, &mem);
    nvmlDeviceGetUtilizationRates(dev, &util);
    printf("Driver Version                    : %s\n", drv);
    printf("NVML Version                      : %s\n", nvmlv);
    printf("CUDA Version                      : %s\n", cu_s);
    printf("GPU 00000000:00:00.0\n");
    printf("    Product Name                  : %s\n", name);
    printf("    GPU UUID                      : %s\n", uuid);
    printf("    Fan Speed                     : %u %%\n", fan);
    printf("    GPU Current Temp              : %u C\n", temp);
    printf("    Power Draw                    : %.2f W / %.2f W\n", (double)pwr / 1000.0, (double)lim / 1000.0);
    printf("    Memory Total                  : %llu MiB\n", mem.total / 1048576ULL);
    printf("    Memory Used                   : %llu MiB\n", mem.used / 1048576ULL);
    printf("    Memory Free                   : %llu MiB\n", mem.free / 1048576ULL);
    printf("    Utilization Gpu               : %u %%\n", util.gpu);
    printf("    Clocks Graphics / Max         : %u MHz / %u MHz\n", clk_gr, clk_max);
    printf("    Clocks Memory                 : %u MHz\n", clk_mem);
  } else {
    print_summary(dev, drv, nvmlv, cuda_ver);
  }

  nvmlShutdown();
  return 0;
}
