/* SPDX-License-Identifier: Apache-2.0 */
#define _GNU_SOURCE
#define NVML_NO_UNVERSIONED_FUNC_DEFS

#include <nvml.h>
#include <ctype.h>
#include <dirent.h>
#include <dlfcn.h>
#include <errno.h>
#include <limits.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#define XAVIER_DEV_HANDLE ((nvmlDevice_t)(uintptr_t)0x58415630ULL)
#define XAVIER_DEV_NAME "Xavier"
#define XAVIER_ARCH NVML_DEVICE_ARCH_VOLTA
#define XAVIER_CC_MAJOR 7
#define XAVIER_CC_MINOR 2
#define XAVIER_DRIVER_VER "540.5.0"
#define XAVIER_NVML_VER "12." XAVIER_DRIVER_VER
#define XAVIER_DEFAULT_CUDA_DRV 12060

/* Xavier 15W cap in milliwatts (telemetry estimate, no SW power cap enforcement) */
#define XAVIER_PWR_DEFAULT_MW 15000U
#define XAVIER_PWR_MIN_MW 10000U
#define XAVIER_PWR_MAX_MW 30000U

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned int g_init_count = 0;
static void *g_libcuda = NULL;
static char g_uuid[NVML_DEVICE_UUID_BUFFER_SIZE] = "GPU-00000000-0000-0000-0000-000000000000";

static int read_text_file(const char *path, char *buf, size_t sz) {
  FILE *f = fopen(path, "r");
  if (!f) return -1;
  size_t n = fread(buf, 1, sz - 1, f);
  int err = ferror(f);
  fclose(f);
  if (err) return -1;
  buf[n] = '\0';
  while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' ' || buf[n - 1] == '\t')) {
    buf[--n] = '\0';
  }
  return 0;
}

static int parse_u64_str(const char *s, unsigned long long *out, int allow_trailing) {
  if (!s) return -1;
  while (*s == ' ' || *s == '\t') s++;
  if (!isdigit((unsigned char)*s)) return -1;
  unsigned long long v = 0;
  while (isdigit((unsigned char)*s)) {
    unsigned int d = (unsigned int)(*s - '0');
    if (v > (ULLONG_MAX - d) / 10ULL) return -1;
    v = v * 10ULL + d;
    s++;
  }
  if (!allow_trailing && *s != '\0' && !isspace((unsigned char)*s)) return -1;
  *out = v;
  return 0;
}

static int parse_prefixed_u64(const char *line, const char *prefix, unsigned long long *out) {
  size_t plen = strlen(prefix);
  if (strncmp(line, prefix, plen) != 0) return -1;
  return parse_u64_str(line + plen, out, 1);
}

static int read_ull_file(const char *path, unsigned long long *out) {
  char buf[128];
  if (read_text_file(path, buf, sizeof(buf)) != 0 || buf[0] == '\0') return -1;
  return parse_u64_str(buf, out, 0);
}

static void init_uuid_locked(void) {
  char mid[128];
  if (read_text_file("/etc/machine-id", mid, sizeof(mid)) != 0 || strlen(mid) < 32) return;
  for (size_t i = 0; i < 32; ++i) {
    if (!isxdigit((unsigned char)mid[i])) return;
  }
  snprintf(g_uuid, sizeof(g_uuid),
           "GPU-%8.8s-%4.4s-%4.4s-%4.4s-%12.12s",
           mid, mid + 8, mid + 12, mid + 16, mid + 20);
}

static int validate_dev(nvmlDevice_t device) {
  if (!g_init_count) return NVML_ERROR_UNINITIALIZED;
  if (device != XAVIER_DEV_HANDLE) return NVML_ERROR_INVALID_ARGUMENT;
  return NVML_SUCCESS;
}

static nvmlReturn_t check_init(void) {
  pthread_mutex_lock(&g_lock);
  nvmlReturn_t rc = g_init_count ? NVML_SUCCESS : NVML_ERROR_UNINITIALIZED;
  pthread_mutex_unlock(&g_lock);
  return rc;
}

static nvmlReturn_t check_dev(nvmlDevice_t dev) {
  pthread_mutex_lock(&g_lock);
  nvmlReturn_t rc = (nvmlReturn_t)validate_dev(dev);
  pthread_mutex_unlock(&g_lock);
  return rc;
}

nvmlReturn_t nvmlInitWithFlags(unsigned int flags) {
  (void)flags;
  pthread_mutex_lock(&g_lock);
  if (g_init_count == 0) init_uuid_locked();
  g_init_count++;
  pthread_mutex_unlock(&g_lock);
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlInit_v2(void) { return nvmlInitWithFlags(0); }
nvmlReturn_t nvmlInit(void) { return nvmlInitWithFlags(0); }

nvmlReturn_t nvmlShutdown(void) {
  pthread_mutex_lock(&g_lock);
  if (g_init_count == 0) {
    pthread_mutex_unlock(&g_lock);
    return NVML_ERROR_UNINITIALIZED;
  }
  if (--g_init_count == 0 && g_libcuda != NULL) {
    dlclose(g_libcuda);
    g_libcuda = NULL;
  }
  pthread_mutex_unlock(&g_lock);
  return NVML_SUCCESS;
}

const char *nvmlErrorString(nvmlReturn_t result) {
  switch (result) {
    case NVML_SUCCESS: return "Success";
    case NVML_ERROR_UNINITIALIZED: return "Uninitialized";
    case NVML_ERROR_INVALID_ARGUMENT: return "Invalid Argument";
    case NVML_ERROR_NOT_SUPPORTED: return "Not Supported";
    case NVML_ERROR_NO_PERMISSION: return "Insufficient Permissions";
    case NVML_ERROR_ALREADY_INITIALIZED: return "Already Initialized";
    case NVML_ERROR_NOT_FOUND: return "Not Found";
    case NVML_ERROR_INSUFFICIENT_SIZE: return "Insufficient Size";
    case NVML_ERROR_INSUFFICIENT_POWER: return "Insufficient Power";
    case NVML_ERROR_DRIVER_NOT_LOADED: return "Driver Not Loaded";
    case NVML_ERROR_TIMEOUT: return "Timeout";
    case NVML_ERROR_IRQ_ISSUE: return "Interrupt Issue";
    case NVML_ERROR_LIBRARY_NOT_FOUND: return "Library Not Found";
    case NVML_ERROR_FUNCTION_NOT_FOUND: return "Function Not Found";
    case NVML_ERROR_CORRUPTED_INFOROM: return "Corrupted infoROM";
    case NVML_ERROR_GPU_IS_LOST: return "GPU is lost";
    case NVML_ERROR_RESET_REQUIRED: return "GPU requires a reset";
    case NVML_ERROR_OPERATING_SYSTEM: return "Operating system call blocked";
    case NVML_ERROR_LIB_RM_VERSION_MISMATCH: return "RM version mismatch";
    case NVML_ERROR_IN_USE: return "GPU in use";
    case NVML_ERROR_MEMORY: return "Memory Error";
    case NVML_ERROR_NO_DATA: return "No Data";
    case NVML_ERROR_UNKNOWN: return "Unknown Error";
    default: return "Unknown Error";
  }
}

static nvmlReturn_t copy_str(char *dst, unsigned int len, const char *src) {
  if (!dst || len == 0) return NVML_ERROR_INVALID_ARGUMENT;
  size_t slen = strlen(src);
  if (slen + 1 > (size_t)len) return NVML_ERROR_INSUFFICIENT_SIZE;
  memcpy(dst, src, slen + 1);
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlSystemGetDriverVersion(char *version, unsigned int length) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  return copy_str(version, length, XAVIER_DRIVER_VER);
}

nvmlReturn_t nvmlSystemGetNVMLVersion(char *version, unsigned int length) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  return copy_str(version, length, XAVIER_NVML_VER);
}

nvmlReturn_t nvmlSystemGetProcessName(unsigned int pid, char *name, unsigned int length) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  if (!name || length == 0) return NVML_ERROR_INVALID_ARGUMENT;

  char path[128], buf[512];
  snprintf(path, sizeof(path), "/proc/%u/cmdline", pid);
  FILE *f = fopen(path, "r");
  if (f) {
    size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f);
    if (n > 0) {
      for (size_t i = 0; i < n; ++i) {
        if (buf[i] == '\0') buf[i] = ' ';
      }
      while (n > 0 && buf[n - 1] == ' ') n--;
      buf[n] = '\0';
      if (buf[0] != '\0') return copy_str(name, length, buf);
    }
  }
  snprintf(path, sizeof(path), "/proc/%u/comm", pid);
  if (read_text_file(path, buf, sizeof(buf)) == 0 && buf[0] != '\0') {
    return copy_str(name, length, buf);
  }
  return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlSystemGetCudaDriverVersion_v2(int *cudaDriverVersion) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  if (!cudaDriverVersion) return NVML_ERROR_INVALID_ARGUMENT;

  int ver = XAVIER_DEFAULT_CUDA_DRV;
  int found = 0;
  pthread_mutex_lock(&g_lock);
  void *nvdrv_loaded = dlopen("libnvdriver_cuda.so", RTLD_LAZY | RTLD_NOLOAD);
  if (nvdrv_loaded) {
    typedef int (*cu_drv_ver_fn)(int *);
    cu_drv_ver_fn fn = (cu_drv_ver_fn)dlsym(nvdrv_loaded, "cuDriverGetVersion");
    int probed = 0;
    if (fn && fn(&probed) == 0 && probed > 0) {
      ver = probed;
      found = 1;
    }
    dlclose(nvdrv_loaded);
  }
  if (!found) {
    if (!g_libcuda) {
      if (access("/dev/nvidia-rs-rmapi-gpu0", F_OK) == 0 &&
          access("/dev/nvgpu/igpu0/ctrl", F_OK) != 0) {
        g_libcuda = dlopen("/opt/nvdriver-gv11b/cuda-shim/libnvdriver_cuda.so", RTLD_LAZY | RTLD_LOCAL);
        if (!g_libcuda) g_libcuda = dlopen("libnvdriver_cuda.so", RTLD_LAZY | RTLD_LOCAL);
      }
      if (!g_libcuda) g_libcuda = dlopen("libcuda.so.1", RTLD_LAZY | RTLD_LOCAL);
      if (!g_libcuda) g_libcuda = dlopen("/usr/lib/aarch64-linux-gnu/nvidia/libcuda.so.1", RTLD_LAZY | RTLD_LOCAL);
    }
    if (g_libcuda) {
      typedef int (*cu_drv_ver_fn)(int *);
      cu_drv_ver_fn fn = (cu_drv_ver_fn)dlsym(g_libcuda, "cuDriverGetVersion");
      int probed = 0;
      if (fn && fn(&probed) == 0 && probed > 0) ver = probed;
    }
  }
  pthread_mutex_unlock(&g_lock);
  *cudaDriverVersion = ver;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlSystemGetCudaDriverVersion(int *cudaDriverVersion) {
  return nvmlSystemGetCudaDriverVersion_v2(cudaDriverVersion);
}

nvmlReturn_t nvmlDeviceGetCount_v2(unsigned int *deviceCount) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  if (!deviceCount) return NVML_ERROR_INVALID_ARGUMENT;
  int present = (access("/dev/nvgpu/igpu0/ctrl", F_OK) == 0 ||
                 access("/dev/nvmap", F_OK) == 0 ||
                 access("/dev/nvidia-rs-rmapi-gpu0", F_OK) == 0 ||
                 access("/dev/nvidia-rs-rmapi-ctl", F_OK) == 0 ||
                 access("/sys/devices/platform/bus@0/17000000.gpu", F_OK) == 0);
  *deviceCount = present ? 1U : 0U;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetCount(unsigned int *deviceCount) { return nvmlDeviceGetCount_v2(deviceCount); }

nvmlReturn_t nvmlDeviceGetHandleByIndex_v2(unsigned int index, nvmlDevice_t *device) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  if (!device) return NVML_ERROR_INVALID_ARGUMENT;
  if (index != 0) return NVML_ERROR_INVALID_ARGUMENT;
  *device = XAVIER_DEV_HANDLE;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetHandleByIndex(unsigned int index, nvmlDevice_t *device) {
  return nvmlDeviceGetHandleByIndex_v2(index, device);
}

nvmlReturn_t nvmlDeviceGetHandleByUUID(const char *uuid, nvmlDevice_t *device) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  if (!uuid || !device) return NVML_ERROR_INVALID_ARGUMENT;
  if (strcmp(uuid, g_uuid) == 0 || strcmp(uuid, "GPU-0") == 0) {
    *device = XAVIER_DEV_HANDLE;
    return NVML_SUCCESS;
  }
  return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlDeviceGetHandleByPciBusId_v2(const char *pciBusId, nvmlDevice_t *device) {
  nvmlReturn_t rc = check_init();
  if (rc != NVML_SUCCESS) return rc;
  if (!pciBusId || !device) return NVML_ERROR_INVALID_ARGUMENT;
  if (strcasecmp(pciBusId, "0000:00:00.0") == 0 || strcasecmp(pciBusId, "00000000:00:00.0") == 0) {
    *device = XAVIER_DEV_HANDLE;
    return NVML_SUCCESS;
  }
  return NVML_ERROR_NOT_FOUND;
}

nvmlReturn_t nvmlDeviceGetHandleByPciBusId(const char *pciBusId, nvmlDevice_t *device) {
  return nvmlDeviceGetHandleByPciBusId_v2(pciBusId, device);
}

nvmlReturn_t nvmlDeviceGetIndex(nvmlDevice_t device, unsigned int *index) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!index) return NVML_ERROR_INVALID_ARGUMENT;
  *index = 0;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetMinorNumber(nvmlDevice_t device, unsigned int *minorNumber) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!minorNumber) return NVML_ERROR_INVALID_ARGUMENT;
  *minorNumber = 0;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetName(nvmlDevice_t device, char *name, unsigned int length) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  return copy_str(name, length, XAVIER_DEV_NAME);
}

nvmlReturn_t nvmlDeviceGetUUID(nvmlDevice_t device, char *uuid, unsigned int length) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  return copy_str(uuid, length, g_uuid);
}

nvmlReturn_t nvmlDeviceGetSerial(nvmlDevice_t device, char *serial, unsigned int length) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  char mid[128] = "xavier-t194";
  read_text_file("/proc/device-tree/serial-number", mid, sizeof(mid));
  return copy_str(serial, length, mid);
}

nvmlReturn_t nvmlDeviceGetBrand(nvmlDevice_t device, nvmlBrandType_t *type) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!type) return NVML_ERROR_INVALID_ARGUMENT;
  *type = NVML_BRAND_NVIDIA;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetArchitecture(nvmlDevice_t device, nvmlDeviceArchitecture_t *arch) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!arch) return NVML_ERROR_INVALID_ARGUMENT;
  *arch = XAVIER_ARCH;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetCudaComputeCapability(nvmlDevice_t device, int *major, int *minor) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!major || !minor) return NVML_ERROR_INVALID_ARGUMENT;
  *major = XAVIER_CC_MAJOR;
  *minor = XAVIER_CC_MINOR;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetPciInfo_v3(nvmlDevice_t device, nvmlPciInfo_t *pci) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!pci) return NVML_ERROR_INVALID_ARGUMENT;
  memset(pci, 0, sizeof(*pci));
  snprintf(pci->busIdLegacy, sizeof(pci->busIdLegacy), "0000:00:00.0");
  snprintf(pci->busId, sizeof(pci->busId), "00000000:00:00.0");
  pci->domain = 0;
  pci->bus = 0;
  pci->device = 0;
  pci->pciDeviceId = (0x1700U << 16) | 0x10deU;
  pci->pciSubSystemId = 0x10de2888U;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetPciInfo_v2(nvmlDevice_t device, nvmlPciInfo_t *pci) {
  return nvmlDeviceGetPciInfo_v3(device, pci);
}

nvmlReturn_t nvmlDeviceGetPciInfo(nvmlDevice_t device, nvmlPciInfo_t *pci) {
  return nvmlDeviceGetPciInfo_v3(device, pci);
}

static int read_meminfo_bytes(unsigned long long *total_b, unsigned long long *avail_b, unsigned long long *free_b) {
  FILE *f = fopen("/proc/meminfo", "r");
  if (!f) return -1;
  char line[256];
  unsigned long long t = 0, a = 0, fr = 0;
  int has_t = 0, has_a = 0, has_f = 0;
  while (fgets(line, sizeof(line), f)) {
    unsigned long long v = 0;
    if (parse_prefixed_u64(line, "MemTotal:", &v) == 0) { t = v * 1024ULL; has_t = 1; }
    else if (parse_prefixed_u64(line, "MemAvailable:", &v) == 0) { a = v * 1024ULL; has_a = 1; }
    else if (parse_prefixed_u64(line, "MemFree:", &v) == 0) { fr = v * 1024ULL; has_f = 1; }
    if (has_t && has_a && has_f) break;
  }
  fclose(f);
  if (!has_t) return -1;
  if (!has_a) a = fr;
  if (a > t) a = t;
  *total_b = t;
  *avail_b = a;
  *free_b = fr;
  return 0;
}

nvmlReturn_t nvmlDeviceGetMemoryInfo(nvmlDevice_t device, nvmlMemory_t *memory) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!memory) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned long long total_b = 0, avail_b = 0, free_b = 0;
  if (read_meminfo_bytes(&total_b, &avail_b, &free_b) != 0) return NVML_ERROR_UNKNOWN;
  memory->total = total_b;
  memory->free = avail_b;
  memory->used = total_b - avail_b;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetMemoryInfo_v2(nvmlDevice_t device, nvmlMemory_v2_t *memory) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!memory) return NVML_ERROR_INVALID_ARGUMENT;
  if (memory->version != nvmlMemory_v2) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned long long total_b = 0, avail_b = 0, free_b = 0;
  if (read_meminfo_bytes(&total_b, &avail_b, &free_b) != 0) return NVML_ERROR_UNKNOWN;
  memory->total = total_b;
  memory->reserved = 0;
  memory->free = avail_b;
  memory->used = total_b - avail_b;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetPowerUsage(nvmlDevice_t device, unsigned int *power) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!power) return NVML_ERROR_INVALID_ARGUMENT;

  DIR *d = opendir("/sys/class/hwmon");
  if (!d) return NVML_ERROR_NOT_SUPPORTED;
  struct dirent *de;
  while ((de = readdir(d)) != NULL) {
    if (de->d_name[0] == '.') continue;
    char p[512], name[64];
    snprintf(p, sizeof(p), "/sys/class/hwmon/%s/name", de->d_name);
    if (read_text_file(p, name, sizeof(name)) != 0 || strcmp(name, "ina3221") != 0) continue;
    for (int ch = 1; ch <= 3; ++ch) {
      char lbl[64];
      snprintf(p, sizeof(p), "/sys/class/hwmon/%s/in%d_label", de->d_name, ch);
      if (read_text_file(p, lbl, sizeof(lbl)) != 0) continue;
      if (strcmp(lbl, "GPU") == 0) {
        unsigned long long mv = 0, ma = 0;
        snprintf(p, sizeof(p), "/sys/class/hwmon/%s/in%d_input", de->d_name, ch);
        int ok1 = read_ull_file(p, &mv);
        snprintf(p, sizeof(p), "/sys/class/hwmon/%s/curr%d_input", de->d_name, ch);
        int ok2 = read_ull_file(p, &ma);
        if (ok1 == 0 && ok2 == 0) {
          *power = (unsigned int)((mv * ma) / 1000ULL);
          closedir(d);
          return NVML_SUCCESS;
        }
      }
    }
  }
  closedir(d);
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetPowerManagementLimit(nvmlDevice_t device, unsigned int *limit) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!limit) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned long long hz = 0;
  if (read_ull_file("/sys/class/devfreq/17000000.gpu/max_freq", &hz) == 0 && hz > 700000000ULL) {
    *limit = XAVIER_PWR_MAX_MW;
  } else {
    *limit = XAVIER_PWR_DEFAULT_MW;
  }
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetEnforcedPowerLimit(nvmlDevice_t device, unsigned int *limit) {
  return nvmlDeviceGetPowerManagementLimit(device, limit);
}

nvmlReturn_t nvmlDeviceGetPowerManagementDefaultLimit(nvmlDevice_t device, unsigned int *defaultLimit) {
  return nvmlDeviceGetPowerManagementLimit(device, defaultLimit);
}

nvmlReturn_t nvmlDeviceGetPowerManagementLimitConstraints(nvmlDevice_t device, unsigned int *minLimit, unsigned int *maxLimit) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!minLimit || !maxLimit) return NVML_ERROR_INVALID_ARGUMENT;
  *minLimit = XAVIER_PWR_MIN_MW;
  *maxLimit = XAVIER_PWR_MAX_MW;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetPowerState(nvmlDevice_t device, nvmlPstates_t *pState) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!pState) return NVML_ERROR_INVALID_ARGUMENT;
  char st[64] = "";
  if (read_text_file("/sys/devices/platform/bus@0/17000000.gpu/power/runtime_status", st, sizeof(st)) == 0 &&
      strcmp(st, "suspended") == 0) {
    *pState = NVML_PSTATE_8;
  } else {
    *pState = NVML_PSTATE_0;
  }
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetPerformanceState(nvmlDevice_t device, nvmlPstates_t *pState) {
  return nvmlDeviceGetPowerState(device, pState);
}

nvmlReturn_t nvmlDeviceGetTemperature(nvmlDevice_t device, nvmlTemperatureSensors_t sensorType, unsigned int *temp) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!temp) return NVML_ERROR_INVALID_ARGUMENT;
  if (sensorType != NVML_TEMPERATURE_GPU) return NVML_ERROR_NOT_SUPPORTED;

  DIR *d = opendir("/sys/class/thermal");
  if (!d) return NVML_ERROR_NOT_SUPPORTED;
  struct dirent *de;
  while ((de = readdir(d)) != NULL) {
    if (strncmp(de->d_name, "thermal_zone", 12) != 0) continue;
    char p[512], kind[64];
    snprintf(p, sizeof(p), "/sys/class/thermal/%s/type", de->d_name);
    if (read_text_file(p, kind, sizeof(kind)) != 0) continue;
    if (strcmp(kind, "GPU-therm") == 0) {
      unsigned long long mc = 0;
      snprintf(p, sizeof(p), "/sys/class/thermal/%s/temp", de->d_name);
      if (read_ull_file(p, &mc) == 0) {
        *temp = (unsigned int)(mc / 1000ULL);
        closedir(d);
        return NVML_SUCCESS;
      }
    }
  }
  closedir(d);
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetTemperatureThreshold(nvmlDevice_t device, nvmlTemperatureThresholds_t thresholdType, unsigned int *temp) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!temp) return NVML_ERROR_INVALID_ARGUMENT;
  switch (thresholdType) {
    case NVML_TEMPERATURE_THRESHOLD_SHUTDOWN: *temp = 104U; return NVML_SUCCESS;
    case NVML_TEMPERATURE_THRESHOLD_SLOWDOWN: *temp = 95U; return NVML_SUCCESS;
    case NVML_TEMPERATURE_THRESHOLD_GPU_MAX: *temp = 90U; return NVML_SUCCESS;
    default: return NVML_ERROR_NOT_SUPPORTED;
  }
}

static int read_emc_mhz(unsigned int *mhz) {
  unsigned long long hz = 0;
  if (read_ull_file("/sys/kernel/debug/clk/emc/clk_rate", &hz) == 0 && hz > 0) {
    *mhz = (unsigned int)(hz / 1000000ULL);
    return 0;
  }
  FILE *f = fopen("/etc/xavier/emc-pin.conf", "r");
  if (!f) f = fopen("/etc/xavier/emc.conf", "r");
  if (f) {
    char line[128];
    while (fgets(line, sizeof(line), f)) {
      unsigned long long v = 0;
      if (parse_prefixed_u64(line, "EMC_PIN_MHZ=", &v) == 0 && v > 0) {
        fclose(f);
        *mhz = (unsigned int)v;
        return 0;
      }
    }
    fclose(f);
  }
  return -1;
}

nvmlReturn_t nvmlDeviceGetClockInfo(nvmlDevice_t device, nvmlClockType_t type, unsigned int *clock) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!clock) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned long long hz = 0;
  if (type == NVML_CLOCK_GRAPHICS || type == NVML_CLOCK_SM) {
    if (read_ull_file("/sys/class/devfreq/17000000.gpu/cur_freq", &hz) == 0) {
      *clock = (unsigned int)(hz / 1000000ULL);
      return NVML_SUCCESS;
    }
    if (read_ull_file("/sys/kernel/debug/clk/gpcclk/clk_rate", &hz) == 0 && hz > 0) {
      *clock = (unsigned int)(hz / 1000000ULL);
      return NVML_SUCCESS;
    }
    return NVML_ERROR_NOT_SUPPORTED;
  }
  if (type == NVML_CLOCK_MEM) {
    if (read_emc_mhz(clock) == 0) return NVML_SUCCESS;
    return NVML_ERROR_NOT_SUPPORTED;
  }
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetMaxClockInfo(nvmlDevice_t device, nvmlClockType_t type, unsigned int *clock) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!clock) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned long long hz = 0;
  if (type == NVML_CLOCK_GRAPHICS || type == NVML_CLOCK_SM) {
    if (read_ull_file("/sys/class/devfreq/17000000.gpu/max_freq", &hz) == 0) {
      *clock = (unsigned int)(hz / 1000000ULL);
      return NVML_SUCCESS;
    }
    return NVML_ERROR_NOT_SUPPORTED;
  }
  if (type == NVML_CLOCK_MEM) {
    if (read_emc_mhz(clock) == 0) return NVML_SUCCESS;
    return NVML_ERROR_NOT_SUPPORTED;
  }
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetApplicationsClock(nvmlDevice_t device, nvmlClockType_t clockType, unsigned int *clockMHz) {
  return nvmlDeviceGetMaxClockInfo(device, clockType, clockMHz);
}

nvmlReturn_t nvmlDeviceGetClock(nvmlDevice_t device, nvmlClockType_t clockType, nvmlClockId_t clockId, unsigned int *clockMHz) {
  if (clockId == NVML_CLOCK_ID_CURRENT) return nvmlDeviceGetClockInfo(device, clockType, clockMHz);
  if (clockId == NVML_CLOCK_ID_APP_CLOCK_TARGET || clockId == NVML_CLOCK_ID_APP_CLOCK_DEFAULT ||
      clockId == NVML_CLOCK_ID_CUSTOMER_BOOST_MAX) {
    return nvmlDeviceGetMaxClockInfo(device, clockType, clockMHz);
  }
  nvmlReturn_t rc = check_dev(device);
  return rc == NVML_SUCCESS ? NVML_ERROR_INVALID_ARGUMENT : rc;
}

nvmlReturn_t nvmlDeviceGetCurrPcieLinkGeneration(nvmlDevice_t device, unsigned int *currLinkGen) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : (currLinkGen ? NVML_ERROR_NOT_SUPPORTED : NVML_ERROR_INVALID_ARGUMENT);
}
nvmlReturn_t nvmlDeviceGetCurrPcieLinkWidth(nvmlDevice_t device, unsigned int *currLinkWidth) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : (currLinkWidth ? NVML_ERROR_NOT_SUPPORTED : NVML_ERROR_INVALID_ARGUMENT);
}
nvmlReturn_t nvmlDeviceGetMaxPcieLinkGeneration(nvmlDevice_t device, unsigned int *maxLinkGen) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : (maxLinkGen ? NVML_ERROR_NOT_SUPPORTED : NVML_ERROR_INVALID_ARGUMENT);
}
nvmlReturn_t nvmlDeviceGetMaxPcieLinkWidth(nvmlDevice_t device, unsigned int *maxLinkWidth) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : (maxLinkWidth ? NVML_ERROR_NOT_SUPPORTED : NVML_ERROR_INVALID_ARGUMENT);
}
nvmlReturn_t nvmlDeviceGetPcieThroughput(nvmlDevice_t device, nvmlPcieUtilCounter_t counter, unsigned int *value) {
  (void)counter;
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : (value ? NVML_ERROR_NOT_SUPPORTED : NVML_ERROR_INVALID_ARGUMENT);
}

nvmlReturn_t nvmlDeviceGetUtilizationRates(nvmlDevice_t device, nvmlUtilization_t *utilization) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!utilization) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned long long load = 0;
  if (read_ull_file("/sys/devices/platform/bus@0/17000000.gpu/load", &load) != 0) {
    return NVML_ERROR_NOT_SUPPORTED;
  }
  unsigned int gpu_pct = (unsigned int)((load + 5ULL) / 10ULL);
  if (gpu_pct > 100U) gpu_pct = 100U;
  utilization->gpu = gpu_pct;
  utilization->memory = 0U;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetNumFans(nvmlDevice_t device, unsigned int *numFans) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!numFans) return NVML_ERROR_INVALID_ARGUMENT;
  *numFans = 1U;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetFanSpeed_v2(nvmlDevice_t device, unsigned int fan, unsigned int *speed) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!speed || fan != 0U) return NVML_ERROR_INVALID_ARGUMENT;
  DIR *d = opendir("/sys/class/hwmon");
  if (!d) return NVML_ERROR_NOT_SUPPORTED;
  struct dirent *de;
  while ((de = readdir(d)) != NULL) {
    if (de->d_name[0] == '.') continue;
    char p[512], name[64];
    snprintf(p, sizeof(p), "/sys/class/hwmon/%s/name", de->d_name);
    if (read_text_file(p, name, sizeof(name)) != 0 || strcmp(name, "pwmfan") != 0) continue;
    unsigned long long pwm = 0;
    snprintf(p, sizeof(p), "/sys/class/hwmon/%s/pwm1", de->d_name);
    if (read_ull_file(p, &pwm) == 0) {
      unsigned int pct = (unsigned int)((pwm * 100ULL + 127ULL) / 255ULL);
      if (pct > 100U) pct = 100U;
      *speed = pct;
      closedir(d);
      return NVML_SUCCESS;
    }
  }
  closedir(d);
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetFanSpeed(nvmlDevice_t device, unsigned int *speed) {
  return nvmlDeviceGetFanSpeed_v2(device, 0U, speed);
}

nvmlReturn_t nvmlDeviceGetPersistenceMode(nvmlDevice_t device, nvmlEnableState_t *mode) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!mode) return NVML_ERROR_INVALID_ARGUMENT;
  *mode = NVML_FEATURE_DISABLED;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetComputeMode(nvmlDevice_t device, nvmlComputeMode_t *mode) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!mode) return NVML_ERROR_INVALID_ARGUMENT;
  *mode = NVML_COMPUTEMODE_DEFAULT;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetDisplayMode(nvmlDevice_t device, nvmlEnableState_t *display) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!display) return NVML_ERROR_INVALID_ARGUMENT;
  *display = NVML_FEATURE_ENABLED;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetDisplayActive(nvmlDevice_t device, nvmlEnableState_t *isActive) {
  return nvmlDeviceGetDisplayMode(device, isActive);
}

nvmlReturn_t nvmlDeviceGetBAR1MemoryInfo(nvmlDevice_t device, nvmlBAR1Memory_t *bar1Memory) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!bar1Memory) return NVML_ERROR_INVALID_ARGUMENT;
  return NVML_ERROR_NOT_SUPPORTED;
}

static unsigned long long read_pid_rss_bytes(const char *pid_str) {
  char p[512];
  snprintf(p, sizeof(p), "/proc/%s/status", pid_str);
  FILE *f = fopen(p, "r");
  if (!f) return 0ULL;
  char line[256];
  unsigned long long kb = 0;
  while (fgets(line, sizeof(line), f)) {
    if (parse_prefixed_u64(line, "VmRSS:", &kb) == 0) break;
  }
  fclose(f);
  return kb * 1024ULL;
}

nvmlReturn_t nvmlDeviceGetEncoderUtilization(nvmlDevice_t device, unsigned int *utilization, unsigned int *samplingPeriodUs) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!utilization || !samplingPeriodUs) return NVML_ERROR_INVALID_ARGUMENT;
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetDecoderUtilization(nvmlDevice_t device, unsigned int *utilization, unsigned int *samplingPeriodUs) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!utilization || !samplingPeriodUs) return NVML_ERROR_INVALID_ARGUMENT;
  return NVML_ERROR_NOT_SUPPORTED;
}

enum xavier_proc_kind {
  XAVIER_PROC_COMPUTE = 0,
  XAVIER_PROC_GRAPHICS = 1,
};

static nvmlReturn_t scan_gpu_processes(unsigned int *infoCount, void *infos, int abi_ver, enum xavier_proc_kind kind) {
  if (!infoCount) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned int cap = *infoCount;
  if (cap > 0 && !infos) return NVML_ERROR_INVALID_ARGUMENT;

  DIR *proc = opendir("/proc");
  if (!proc) return NVML_ERROR_UNKNOWN;

  unsigned int found = 0;
  struct dirent *pde;
  while ((pde = readdir(proc)) != NULL) {
    if (!isdigit((unsigned char)pde->d_name[0])) continue;
    int all_digits = 1;
    for (const char *c = pde->d_name; *c; ++c) {
      if (!isdigit((unsigned char)*c)) { all_digits = 0; break; }
    }
    if (!all_digits) continue;

    char fd_dir[512];
    snprintf(fd_dir, sizeof(fd_dir), "/proc/%s/fd", pde->d_name);
    DIR *fdd = opendir(fd_dir);
    if (!fdd) continue;

    int has_dri_card = 0;
    int has_compute = 0;
    int has_gfx = 0;
    int dfd = dirfd(fdd);
    struct dirent *fde;
    while ((fde = readdir(fdd)) != NULL) {
      if (fde->d_name[0] == '.') continue;
      char link_buf[256];
      ssize_t ln = readlinkat(dfd, fde->d_name, link_buf, sizeof(link_buf) - 1);
      if (ln <= 0) continue;
      link_buf[ln] = '\0';
      if (strncmp(link_buf, "/dev/dri/card", 13) == 0) {
        has_dri_card = 1;
      } else if (strncmp(link_buf, "/dev/nvgpu", 10) == 0 ||
                 strncmp(link_buf, "/dev/nvhost-gpu", 15) == 0 ||
                 strncmp(link_buf, "/dev/nvhost-as-gpu", 18) == 0 ||
                 strncmp(link_buf, "/dev/nvidia-rs-rmapi", 20) == 0 ||
                 strncmp(link_buf, "anon_inode:nvgpu-", 17) == 0) {
        has_compute = 1;
      } else if (strncmp(link_buf, "/dev/dri/renderD", 16) == 0 ||
                 strncmp(link_buf, "/dev/nvmap", 10) == 0) {
        has_gfx = 1;
      }
    }
    closedir(fdd);

    int matched = 0;
    if (kind == XAVIER_PROC_GRAPHICS) {
      matched = has_dri_card || (!has_compute && has_gfx);
    } else {
      matched = !has_dri_card && has_compute;
    }
    if (!matched) continue;

    if (found < cap) {
      unsigned long long pid_u64 = 0;
      if (parse_u64_str(pde->d_name, &pid_u64, 0) != 0) continue;
      unsigned int pid = (unsigned int)pid_u64;
      unsigned long long mem = read_pid_rss_bytes(pde->d_name);
      if (abi_ver == 1) {
        nvmlProcessInfo_v1_t *arr = (nvmlProcessInfo_v1_t *)infos;
        arr[found].pid = pid;
        arr[found].usedGpuMemory = mem;
      } else {
        nvmlProcessInfo_t *arr = (nvmlProcessInfo_t *)infos;
        arr[found].pid = pid;
        arr[found].usedGpuMemory = mem;
        arr[found].gpuInstanceId = 0xFFFFFFFFU;
        arr[found].computeInstanceId = 0xFFFFFFFFU;
      }
    }
    found++;
  }
  closedir(proc);

  *infoCount = found;
  return (found > cap) ? NVML_ERROR_INSUFFICIENT_SIZE : NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetComputeRunningProcesses(nvmlDevice_t device, unsigned int *infoCount, nvmlProcessInfo_v1_t *infos) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : scan_gpu_processes(infoCount, infos, 1, XAVIER_PROC_COMPUTE);
}
nvmlReturn_t nvmlDeviceGetComputeRunningProcesses_v2(nvmlDevice_t device, unsigned int *infoCount, nvmlProcessInfo_v2_t *infos) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : scan_gpu_processes(infoCount, infos, 2, XAVIER_PROC_COMPUTE);
}
nvmlReturn_t nvmlDeviceGetComputeRunningProcesses_v3(nvmlDevice_t device, unsigned int *infoCount, nvmlProcessInfo_t *infos) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : scan_gpu_processes(infoCount, infos, 3, XAVIER_PROC_COMPUTE);
}
nvmlReturn_t nvmlDeviceGetGraphicsRunningProcesses(nvmlDevice_t device, unsigned int *infoCount, nvmlProcessInfo_v1_t *infos) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : scan_gpu_processes(infoCount, infos, 1, XAVIER_PROC_GRAPHICS);
}
nvmlReturn_t nvmlDeviceGetGraphicsRunningProcesses_v2(nvmlDevice_t device, unsigned int *infoCount, nvmlProcessInfo_v2_t *infos) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : scan_gpu_processes(infoCount, infos, 2, XAVIER_PROC_GRAPHICS);
}
nvmlReturn_t nvmlDeviceGetGraphicsRunningProcesses_v3(nvmlDevice_t device, unsigned int *infoCount, nvmlProcessInfo_t *infos) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : scan_gpu_processes(infoCount, infos, 3, XAVIER_PROC_GRAPHICS);
}

nvmlReturn_t nvmlDeviceGetProcessUtilization(nvmlDevice_t device, nvmlProcessUtilizationSample_t *utilization, unsigned int *processSamplesCount, unsigned long long lastSeenTimeStamp) {
  (void)utilization;
  (void)lastSeenTimeStamp;
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!processSamplesCount) return NVML_ERROR_INVALID_ARGUMENT;
  *processSamplesCount = 0;
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetSupportedMemoryClocks(nvmlDevice_t device, unsigned int *count, unsigned int *clocksMHz) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!count) return NVML_ERROR_INVALID_ARGUMENT;
  unsigned int emc = 0;
  if (read_emc_mhz(&emc) != 0) { *count = 0; return NVML_ERROR_NOT_SUPPORTED; }
  unsigned int cap = *count;
  *count = 1U;
  if (cap < 1U) return NVML_ERROR_INSUFFICIENT_SIZE;
  if (!clocksMHz) return NVML_ERROR_INVALID_ARGUMENT;
  clocksMHz[0] = emc;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetSupportedGraphicsClocks(nvmlDevice_t device, unsigned int memoryClockMHz, unsigned int *count, unsigned int *clocksMHz) {
  (void)memoryClockMHz;
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!count) return NVML_ERROR_INVALID_ARGUMENT;
  char buf[2048];
  if (read_text_file("/sys/class/devfreq/17000000.gpu/available_frequencies", buf, sizeof(buf)) != 0) {
    return NVML_ERROR_NOT_SUPPORTED;
  }
  unsigned int freqs[128], n = 0;
  char *save = NULL;
  char *tok = strtok_r(buf, " \t\r\n", &save);
  while (tok && n < 128) {
    unsigned long long hz = 0;
    if (parse_u64_str(tok, &hz, 0) == 0 && hz > 0) freqs[n++] = (unsigned int)(hz / 1000000ULL);
    tok = strtok_r(NULL, " \t\r\n", &save);
  }
  unsigned int cap = *count;
  *count = n;
  if (cap < n) return NVML_ERROR_INSUFFICIENT_SIZE;
  if (n > 0 && !clocksMHz) return NVML_ERROR_INVALID_ARGUMENT;
  for (unsigned int i = 0; i < n; ++i) clocksMHz[i] = freqs[n - 1U - i];
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetTotalEnergyConsumption(nvmlDevice_t device, unsigned long long *energy) {
  nvmlReturn_t rc = check_dev(device);
  return rc != NVML_SUCCESS ? rc : (energy ? NVML_ERROR_NOT_SUPPORTED : NVML_ERROR_INVALID_ARGUMENT);
}

nvmlReturn_t nvmlDeviceGetTopologyCommonAncestor(nvmlDevice_t device1, nvmlDevice_t device2, nvmlGpuTopologyLevel_t *pathInfo) {
  nvmlReturn_t rc = check_dev(device1);
  if (rc != NVML_SUCCESS) return rc;
  rc = check_dev(device2);
  if (rc != NVML_SUCCESS) return rc;
  if (!pathInfo) return NVML_ERROR_INVALID_ARGUMENT;
  *pathInfo = NVML_TOPOLOGY_INTERNAL;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetP2PStatus(nvmlDevice_t device1, nvmlDevice_t device2, nvmlGpuP2PCapsIndex_t p2pIndex, nvmlGpuP2PStatus_t *p2pStatus) {
  (void)p2pIndex;
  nvmlReturn_t rc = check_dev(device1);
  if (rc != NVML_SUCCESS) return rc;
  rc = check_dev(device2);
  if (rc != NVML_SUCCESS) return rc;
  if (!p2pStatus) return NVML_ERROR_INVALID_ARGUMENT;
  *p2pStatus = NVML_P2P_STATUS_OK;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetMigMode(nvmlDevice_t device, unsigned int *currentMode, unsigned int *pendingMode) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!currentMode || !pendingMode) return NVML_ERROR_INVALID_ARGUMENT;
  *currentMode = NVML_DEVICE_MIG_DISABLE;
  *pendingMode = NVML_DEVICE_MIG_DISABLE;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetEccMode(nvmlDevice_t device, nvmlEnableState_t *current, nvmlEnableState_t *pending) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!current || !pending) return NVML_ERROR_INVALID_ARGUMENT;
  return NVML_ERROR_NOT_SUPPORTED;
}

nvmlReturn_t nvmlDeviceGetCurrentClocksThrottleReasons(nvmlDevice_t device, unsigned long long *clocksThrottleReasons) {
  nvmlReturn_t rc = check_dev(device);
  if (rc != NVML_SUCCESS) return rc;
  if (!clocksThrottleReasons) return NVML_ERROR_INVALID_ARGUMENT;
  *clocksThrottleReasons = 0ULL;
  return NVML_SUCCESS;
}

nvmlReturn_t nvmlDeviceGetCurrentClocksEventReasons(nvmlDevice_t device, unsigned long long *clocksEventReasons) {
  return nvmlDeviceGetCurrentClocksThrottleReasons(device, clocksEventReasons);
}

nvmlReturn_t nvmlDeviceGetSupportedClocksThrottleReasons(nvmlDevice_t device, unsigned long long *supportedClocksThrottleReasons) {
  return nvmlDeviceGetCurrentClocksThrottleReasons(device, supportedClocksThrottleReasons);
}
