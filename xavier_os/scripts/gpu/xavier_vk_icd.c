#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#ifndef XAVIER_VK_DIR
#define XAVIER_VK_DIR "/opt/xavier-vulkan/r36"
#endif

#define VK_SUCCESS 0
#define VK_INCOMPLETE 5
#define VK_ERROR_OUT_OF_HOST_MEMORY (-1)
#define VK_MAX_EXTENSION_NAME_SIZE 256U

typedef struct {
  char extensionName[VK_MAX_EXTENSION_NAME_SIZE];
  uint32_t specVersion;
} XavierVkExtensionProperties;

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void *g_icd_handle = NULL;
static int (*g_neg)(uint32_t *) = NULL;
static void *(*g_gipa)(void *, const char *) = NULL;
static void *(*g_gpdpa)(void *, const char *) = NULL;
static int (*g_real_enum_inst_ext)(const char *, uint32_t *, XavierVkExtensionProperties *) = NULL;

static int has_tegra_dc(void) {
  return access("/dev/tegra_dc_ctrl", F_OK) == 0;
}

static int is_tegra_dc_display_ext(const char *name) {
  static const char *const blocked[] = {
    "VK_KHR_display",
    "VK_KHR_get_display_properties2",
    "VK_EXT_direct_mode_display",
    "VK_EXT_acquire_drm_display",
    "VK_EXT_display_surface_counter",
    "VK_EXT_acquire_xlib_display",
  };
  if (!name) {
    return 0;
  }
  for (size_t i = 0; i < sizeof(blocked) / sizeof(blocked[0]); i++) {
    if (strcmp(name, blocked[i]) == 0) {
      return 1;
    }
  }
  return 0;
}

static int is_tegra_dc_display_proc(const char *name) {
  static const char *const blocked[] = {
    "vkGetPhysicalDeviceDisplayPropertiesKHR",
    "vkGetPhysicalDeviceDisplayPlanePropertiesKHR",
    "vkGetPhysicalDeviceDisplayProperties2KHR",
    "vkGetPhysicalDeviceDisplayPlaneProperties2KHR",
    "vkGetDisplayModePropertiesKHR",
    "vkGetDisplayModeProperties2KHR",
    "vkCreateDisplayModeKHR",
    "vkGetDisplayPlaneCapabilitiesKHR",
    "vkGetDisplayPlaneCapabilities2KHR",
    "vkGetDisplayPlaneSupportedDisplaysKHR",
    "vkCreateDisplayPlaneSurfaceKHR",
    "vkAcquireDrmDisplayEXT",
    "vkGetDrmDisplayEXT",
    "vkReleaseDisplayEXT",
    "vkGetPhysicalDeviceSurfaceCapabilities2EXT",
  };
  if (!name) {
    return 0;
  }
  for (size_t i = 0; i < sizeof(blocked) / sizeof(blocked[0]); i++) {
    if (strcmp(name, blocked[i]) == 0) {
      return 1;
    }
  }
  return 0;
}

static int filtered_enum_inst_ext(
    const char *pLayerName, uint32_t *pPropertyCount, XavierVkExtensionProperties *pProperties) {
  if (!g_real_enum_inst_ext || !pPropertyCount) {
    return -3;
  }
  uint32_t raw_count = 0;
  int r = g_real_enum_inst_ext(pLayerName, &raw_count, NULL);
  if (r != VK_SUCCESS) {
    return r;
  }
  if (raw_count == 0) {
    *pPropertyCount = 0;
    return VK_SUCCESS;
  }
  XavierVkExtensionProperties *all =
      (XavierVkExtensionProperties *)calloc(raw_count, sizeof(XavierVkExtensionProperties));
  if (!all) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }
  uint32_t fetched = raw_count;
  r = g_real_enum_inst_ext(pLayerName, &fetched, all);
  if (r != VK_SUCCESS && r != VK_INCOMPLETE) {
    free(all);
    return r;
  }
  uint32_t filtered_count = 0;
  for (uint32_t i = 0; i < fetched; i++) {
    if (!is_tegra_dc_display_ext(all[i].extensionName)) {
      filtered_count++;
    }
  }
  if (!pProperties) {
    *pPropertyCount = filtered_count;
    free(all);
    return VK_SUCCESS;
  }
  uint32_t cap = *pPropertyCount;
  uint32_t written = 0;
  for (uint32_t i = 0; i < fetched && written < cap; i++) {
    if (!is_tegra_dc_display_ext(all[i].extensionName)) {
      pProperties[written++] = all[i];
    }
  }
  *pPropertyCount = written;
  free(all);
  return (written < filtered_count) ? VK_INCOMPLETE : VK_SUCCESS;
}

static void preload_so(const char *path) {
  (void)dlopen(path, RTLD_NOW | RTLD_GLOBAL);
}

static int ensure_loaded(void) {
  pthread_mutex_lock(&g_lock);
  if (g_icd_handle) {
    pthread_mutex_unlock(&g_lock);
    return 0;
  }

  /* Temporarily expose isolated R36 NVIDIA EGL vendor JSON while libGLX_nvidia
   * bootstraps Vulkan via glGetVkProcAddrNV over GLVND EGL, then restore env so
   * Mesa/Wayland/Hyprland EGL isolation remains untouched. */
  const char *prev_env = getenv("__EGL_VENDOR_LIBRARY_DIRS");
  char *saved = prev_env ? strdup(prev_env) : NULL;
  setenv("__EGL_VENDOR_LIBRARY_DIRS", XAVIER_VK_DIR "/egl_vendor.d", 1);

  /* Load R36 GL/EGL/Vulkan support libs from XAVIER_VK_DIR without global ld.so changes. */
  preload_so(XAVIER_VK_DIR "/libnvidia-glsi.so.540.5.0");
  preload_so(XAVIER_VK_DIR "/libnvidia-eglcore.so.540.5.0");
  preload_so(XAVIER_VK_DIR "/libnvidia-glcore.so.540.5.0");
  preload_so(XAVIER_VK_DIR "/libnvidia-glvkspirv.so.540.5.0");
  preload_so(XAVIER_VK_DIR "/libEGL_nvidia.so.0");

  void *h = dlopen(XAVIER_VK_DIR "/libGLX_nvidia.so.0", RTLD_NOW | RTLD_LOCAL);
  if (h) {
    g_neg = (int (*)(uint32_t *))dlsym(h, "vk_icdNegotiateLoaderICDInterfaceVersion");
    g_gipa = (void *(*)(void *, const char *))dlsym(h, "vk_icdGetInstanceProcAddr");
    g_gpdpa = (void *(*)(void *, const char *))dlsym(h, "vk_icdGetPhysicalDeviceProcAddr");
    uint32_t v = 6;
    if (g_neg) {
      (void)g_neg(&v);
    }
    if (g_gipa) {
      g_real_enum_inst_ext =
          (int (*)(const char *, uint32_t *, XavierVkExtensionProperties *))
              g_gipa(NULL, "vkEnumerateInstanceExtensionProperties");
    }
    g_icd_handle = h;
  }

  if (saved) {
    setenv("__EGL_VENDOR_LIBRARY_DIRS", saved, 1);
    free(saved);
  } else {
    unsetenv("__EGL_VENDOR_LIBRARY_DIRS");
  }
  pthread_mutex_unlock(&g_lock);
  return g_icd_handle ? 0 : -1;
}

__attribute__((visibility("default"))) int vk_icdNegotiateLoaderICDInterfaceVersion(uint32_t *pSupportedVersion) {
  if (ensure_loaded() != 0 || !g_neg) {
    return -3;
  }
  return g_neg(pSupportedVersion);
}

__attribute__((visibility("default"))) void *vk_icdGetInstanceProcAddr(void *instance, const char *pName) {
  if (ensure_loaded() != 0 || !g_gipa) {
    return NULL;
  }
  if (!has_tegra_dc()) {
    if (pName && strcmp(pName, "vkEnumerateInstanceExtensionProperties") == 0 &&
        g_real_enum_inst_ext) {
      return (void *)filtered_enum_inst_ext;
    }
    if (is_tegra_dc_display_proc(pName)) {
      return NULL;
    }
  }
  return g_gipa(instance, pName);
}

__attribute__((visibility("default"))) void *vk_icdGetPhysicalDeviceProcAddr(void *instance, const char *pName) {
  if (ensure_loaded() != 0 || !g_gpdpa) {
    return NULL;
  }
  if (!has_tegra_dc() && is_tegra_dc_display_proc(pName)) {
    return NULL;
  }
  return g_gpdpa(instance, pName);
}
