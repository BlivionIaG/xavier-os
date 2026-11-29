#define _GNU_SOURCE
#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifndef XAVIER_VK_DIR
#define XAVIER_VK_DIR "/opt/xavier-vulkan/r36"
#endif

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static void *g_icd_handle = NULL;
static int (*g_neg)(uint32_t *) = NULL;
static void *(*g_gipa)(void *, const char *) = NULL;
static void *(*g_gpdpa)(void *, const char *) = NULL;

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
  return g_gipa(instance, pName);
}

__attribute__((visibility("default"))) void *vk_icdGetPhysicalDeviceProcAddr(void *instance, const char *pName) {
  if (ensure_loaded() != 0 || !g_gpdpa) {
    return NULL;
  }
  return g_gpdpa(instance, pName);
}
