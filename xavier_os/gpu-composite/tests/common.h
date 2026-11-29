/* Shared helpers for the gpu-composite probes (EGL/GLES/GBM/KMS). Ours, no NVIDIA code or headers:
 * everything is resolved through the public Khronos headers and libdrm/gbm at run time. */
#ifndef GPUC_COMMON_H
#define GPUC_COMMON_H

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>
#include <sys/mman.h>
#include <sys/stat.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>
#include <GLES2/gl2ext.h>
#include <gbm.h>
#include <xf86drm.h>
#include <xf86drmMode.h>
#include <drm_fourcc.h>

/* ---- output conventions: every verdict line starts with [PASS] [FAIL] [INFO] [SKIP] so run.sh can grep ---- */
#define PASS(...) do { printf("[PASS] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define FAIL(...) do { printf("[FAIL] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define INFO(...) do { printf("[INFO] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define SKIP(...) do { printf("[SKIP] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

static inline double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static inline double cpu_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_PROCESS_CPUTIME_ID, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

/* CmaFree in MiB from /proc/meminfo, -1 if unreadable. ADR 0013: display experiments stop below 256 MiB. */
static inline long cma_free_mib(void) {
    FILE* f = fopen("/proc/meminfo", "r");
    if (!f)
        return -1;
    char line[256];
    long kb = -1;
    while (fgets(line, sizeof line, f))
        if (sscanf(line, "CmaFree: %ld kB", &kb) == 1)
            break;
    fclose(f);
    return kb < 0 ? -1 : kb / 1024;
}

static long g_cma_min_mib = 256;

/* returns 1 when it is safe to allocate another `need_mib`, prints the verdict otherwise */
static inline int cma_guard(long need_mib, const char* what) {
    long free_mib = cma_free_mib();
    if (free_mib < 0)
        return 1; /* no CMA accounting on this kernel: nothing to guard */
    if (free_mib - need_mib < g_cma_min_mib) {
        FAIL("CMA guard: CmaFree %ld MiB - %ld MiB for %s would drop below %ld MiB, refusing", free_mib, need_mib, what, g_cma_min_mib);
        return 0;
    }
    return 1;
}

static inline const char* fourcc_str(uint32_t f) {
    static char buf[8][5];
    static int  idx;
    char*       b = buf[idx++ & 7];
    b[0] = f & 0xff; b[1] = (f >> 8) & 0xff; b[2] = (f >> 16) & 0xff; b[3] = (f >> 24) & 0xff; b[4] = 0;
    return b;
}

static inline const char* mod_str(uint64_t m) {
    static char buf[8][32];
    static int  idx;
    char*       b = buf[idx++ & 7];
    if (m == DRM_FORMAT_MOD_LINEAR)
        return "LINEAR";
    if (m == DRM_FORMAT_MOD_INVALID)
        return "INVALID";
    snprintf(b, 32, "0x%llx", (unsigned long long)m);
    return b;
}

/* NVIDIA block-linear layout: kind is bits 12..19, compression bits 23..25 (drm_fourcc.h) */
static inline int mod_is_nv_blocklinear(uint64_t m) { return (m >> 56) == DRM_FORMAT_MOD_VENDOR_NVIDIA && (m & 0xff0) == 0x10; }
static inline unsigned mod_nv_kind(uint64_t m) { return (m >> 12) & 0xff; }

/* ---- EGL entry points (all resolved at run time, a missing one is a probe result, not a crash) ---- */
struct egl_procs {
    PFNEGLQUERYDEVICESEXTPROC           QueryDevicesEXT;
    PFNEGLQUERYDEVICESTRINGEXTPROC      QueryDeviceStringEXT;
    PFNEGLGETPLATFORMDISPLAYEXTPROC     GetPlatformDisplayEXT;
    PFNEGLCREATEIMAGEKHRPROC            CreateImageKHR;
    PFNEGLDESTROYIMAGEKHRPROC           DestroyImageKHR;
    PFNEGLQUERYDMABUFFORMATSEXTPROC     QueryDmaBufFormatsEXT;
    PFNEGLQUERYDMABUFMODIFIERSEXTPROC   QueryDmaBufModifiersEXT;
    PFNGLEGLIMAGETARGETTEXTURE2DOESPROC ImageTargetTexture2DOES;
    PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC ImageTargetRenderbufferStorageOES;
    PFNEGLCREATESYNCKHRPROC             CreateSyncKHR;
    PFNEGLDESTROYSYNCKHRPROC            DestroySyncKHR;
    PFNEGLCLIENTWAITSYNCKHRPROC         ClientWaitSyncKHR;
    PFNEGLWAITSYNCKHRPROC               WaitSyncKHR;
    PFNEGLDUPNATIVEFENCEFDANDROIDPROC   DupNativeFenceFDANDROID;
    PFNEGLEXPORTDMABUFIMAGEQUERYMESAPROC ExportDMABUFImageQueryMESA;
    PFNEGLEXPORTDMABUFIMAGEMESAPROC     ExportDMABUFImageMESA;
};

static struct egl_procs P;

static inline void egl_load_procs(void) {
#define L(field, name) P.field = (void*)eglGetProcAddress(name)
    L(QueryDevicesEXT, "eglQueryDevicesEXT");
    L(QueryDeviceStringEXT, "eglQueryDeviceStringEXT");
    L(GetPlatformDisplayEXT, "eglGetPlatformDisplayEXT");
    L(CreateImageKHR, "eglCreateImageKHR");
    L(DestroyImageKHR, "eglDestroyImageKHR");
    L(QueryDmaBufFormatsEXT, "eglQueryDmaBufFormatsEXT");
    L(QueryDmaBufModifiersEXT, "eglQueryDmaBufModifiersEXT");
    L(ImageTargetTexture2DOES, "glEGLImageTargetTexture2DOES");
    L(ImageTargetRenderbufferStorageOES, "glEGLImageTargetRenderbufferStorageOES");
    L(CreateSyncKHR, "eglCreateSyncKHR");
    L(DestroySyncKHR, "eglDestroySyncKHR");
    L(ClientWaitSyncKHR, "eglClientWaitSyncKHR");
    L(WaitSyncKHR, "eglWaitSyncKHR");
    L(DupNativeFenceFDANDROID, "eglDupNativeFenceFDANDROID");
    L(ExportDMABUFImageQueryMESA, "eglExportDMABUFImageQueryMESA");
    L(ExportDMABUFImageMESA, "eglExportDMABUFImageMESA");
#undef L
}

static inline int has_word(const char* list, const char* word) {
    if (!list)
        return 0;
    size_t n = strlen(word);
    for (const char* p = list; (p = strstr(p, word)); p += n)
        if ((p == list || p[-1] == ' ') && (p[n] == ' ' || p[n] == 0))
            return 1;
    return 0;
}

/* Does `devname` (an EGL_DRM_*_FILE_EXT value) name any node of the DRM device behind fd? Same rule as aquamarine. */
static inline int drm_device_has_node(int fd, const char* devname) {
    drmDevice* dev = NULL;
    if (!devname || drmGetDevice(fd, &dev) < 0)
        return 0;
    int hit = 0;
    for (int i = 0; i < DRM_NODE_MAX; ++i)
        if ((dev->available_nodes & (1 << i)) && !strcmp(dev->nodes[i], devname))
            hit = 1;
    drmFreeDevice(&dev);
    return hit;
}

/* Display on the EGL device that owns `node_fd` (aquamarine/Hyprland path A). NULL name = first device. */
static inline EGLDisplay egl_display_for_device(int node_fd, int verbose, EGLDeviceEXT* out_dev) {
    EGLint n = 0;
    if (!P.QueryDevicesEXT || !P.QueryDevicesEXT(0, NULL, &n) || n <= 0) {
        if (verbose)
            FAIL("eglQueryDevicesEXT: no devices");
        return EGL_NO_DISPLAY;
    }
    EGLDeviceEXT* devs = calloc(n, sizeof *devs);
    P.QueryDevicesEXT(n, devs, &n);
    EGLDeviceEXT pick = EGL_NO_DEVICE_EXT;
    for (int i = 0; i < n; ++i) {
        const char* f = P.QueryDeviceStringEXT(devs[i], EGL_DRM_DEVICE_FILE_EXT);
        const char* r = P.QueryDeviceStringEXT(devs[i], 0x3377 /* EGL_DRM_RENDER_NODE_FILE_EXT */);
        if (node_fd < 0 || drm_device_has_node(node_fd, f) || drm_device_has_node(node_fd, r)) {
            pick = devs[i];
            break;
        }
    }
    free(devs);
    if (pick == EGL_NO_DEVICE_EXT) {
        if (verbose)
            FAIL("no EGL device names a node of this DRM device (aquamarine 'no matching devices found')");
        return EGL_NO_DISPLAY;
    }
    if (out_dev)
        *out_dev = pick;
    const EGLint attrs[] = {EGL_TRACK_REFERENCES_KHR, EGL_TRUE, EGL_NONE};
    const char*  cext    = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    return P.GetPlatformDisplayEXT(EGL_PLATFORM_DEVICE_EXT, pick, has_word(cext, "EGL_KHR_display_reference") ? attrs : NULL);
}

/* GLES 3.2 surfaceless context with the attributes aquamarine requests, falling back step by step. */
static inline EGLContext egl_make_context(EGLDisplay dpy, int verbose) {
    const char* dext = eglQueryString(dpy, EGL_EXTENSIONS);
    eglBindAPI(EGL_OPENGL_ES_API);
    EGLint attrs[16];
    for (int tier = 0; tier < 3; ++tier) {
        int i = 0;
        attrs[i++] = EGL_CONTEXT_MAJOR_VERSION;
        attrs[i++] = 3;
        attrs[i++] = EGL_CONTEXT_MINOR_VERSION;
        attrs[i++] = tier == 2 ? 0 : 2;
        if (tier == 0 && has_word(dext, "EGL_IMG_context_priority")) {
            attrs[i++] = EGL_CONTEXT_PRIORITY_LEVEL_IMG;
            attrs[i++] = EGL_CONTEXT_PRIORITY_HIGH_IMG;
        }
        if (tier == 0 && has_word(dext, "EGL_EXT_create_context_robustness")) {
            attrs[i++] = EGL_CONTEXT_OPENGL_RESET_NOTIFICATION_STRATEGY_EXT;
            attrs[i++] = EGL_LOSE_CONTEXT_ON_RESET_EXT;
        }
        attrs[i++] = EGL_NONE;
        EGLContext ctx = eglCreateContext(dpy, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, attrs);
        if (ctx != EGL_NO_CONTEXT) {
            if (verbose)
                INFO("GLES context created (tier %d: %s)", tier, tier == 0 ? "3.2+priority+robustness" : tier == 1 ? "3.2 plain" : "3.0 plain");
            return ctx;
        }
        if (verbose)
            INFO("GLES context tier %d failed: egl error 0x%x", tier, eglGetError());
    }
    return EGL_NO_CONTEXT;
}

static inline int gl_err(const char* where) {
    GLenum e = glGetError();
    if (e == GL_NO_ERROR)
        return 0;
    INFO("GL error 0x%x at %s", e, where);
    return 1;
}

/* ---- a KMS dumb buffer with a CPU mapping and a dma-buf fd ---- */
struct dumb {
    int      card_fd;
    uint32_t handle, pitch;
    uint64_t size;
    void*    map;
    int      prime_fd;
    int      w, h;
};

static inline int dumb_create(struct dumb* d, int card_fd, int w, int h) {
    memset(d, 0, sizeof *d);
    d->card_fd  = card_fd;
    d->prime_fd = -1;
    d->w = w;
    d->h = h;
    int ret = drmModeCreateDumbBuffer(card_fd, w, h, 32, 0, &d->handle, &d->pitch, &d->size);
    if (ret < 0) {
        INFO("DRM_IOCTL_MODE_CREATE_DUMB %dx%d: %s", w, h, strerror(-ret));
        return -1;
    }
    uint64_t off = 0;
    if (drmModeMapDumbBuffer(card_fd, d->handle, &off) < 0) {
        INFO("MAP_DUMB: %s", strerror(errno));
        return -1;
    }
    d->map = mmap(NULL, d->size, PROT_READ | PROT_WRITE, MAP_SHARED, card_fd, off);
    if (d->map == MAP_FAILED) {
        d->map = NULL;
        INFO("mmap dumb: %s", strerror(errno));
        return -1;
    }
    if (drmPrimeHandleToFD(card_fd, d->handle, DRM_CLOEXEC | DRM_RDWR, &d->prime_fd) < 0) {
        INFO("PRIME export of the dumb handle: %s", strerror(errno));
        return -1;
    }
    return 0;
}

static inline void dumb_destroy(struct dumb* d) {
    if (d->map)
        munmap(d->map, d->size);
    if (d->prime_fd >= 0)
        close(d->prime_fd);
    if (d->handle)
        drmModeDestroyDumbBuffer(d->card_fd, d->handle);
    memset(d, 0, sizeof *d);
    d->prime_fd = -1;
}

/* dma-buf import into EGL: single plane, explicit modifier optional */
static inline EGLImageKHR egl_import_dmabuf(EGLDisplay dpy, int fd, int w, int h, uint32_t fourcc, uint32_t pitch, uint32_t offset, int have_mod, uint64_t mod) {
    EGLint a[24];
    int    i = 0;
    a[i++] = EGL_WIDTH;                     a[i++] = w;
    a[i++] = EGL_HEIGHT;                    a[i++] = h;
    a[i++] = EGL_LINUX_DRM_FOURCC_EXT;      a[i++] = (EGLint)fourcc;
    a[i++] = EGL_DMA_BUF_PLANE0_FD_EXT;     a[i++] = fd;
    a[i++] = EGL_DMA_BUF_PLANE0_OFFSET_EXT; a[i++] = (EGLint)offset;
    a[i++] = EGL_DMA_BUF_PLANE0_PITCH_EXT;  a[i++] = (EGLint)pitch;
    if (have_mod) {
        a[i++] = EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT; a[i++] = (EGLint)(mod & 0xffffffff);
        a[i++] = EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT; a[i++] = (EGLint)(mod >> 32);
    }
    a[i++] = EGL_NONE;
    return P.CreateImageKHR(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, a);
}

static inline GLuint gl_program(const char* vs, const char* fs) {
    GLuint v = glCreateShader(GL_VERTEX_SHADER), f = glCreateShader(GL_FRAGMENT_SHADER), p = glCreateProgram();
    const char* srcs[2] = {vs, fs};
    glShaderSource(v, 1, &srcs[0], NULL);
    glShaderSource(f, 1, &srcs[1], NULL);
    glCompileShader(v);
    glCompileShader(f);
    GLint ok = 0;
    char  log[1024];
    glGetShaderiv(v, GL_COMPILE_STATUS, &ok);
    if (!ok) { glGetShaderInfoLog(v, sizeof log, NULL, log); INFO("vertex shader: %s", log); return 0; }
    glGetShaderiv(f, GL_COMPILE_STATUS, &ok);
    if (!ok) { glGetShaderInfoLog(f, sizeof log, NULL, log); INFO("fragment shader: %s", log); return 0; }
    glAttachShader(p, v);
    glAttachShader(p, f);
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { glGetProgramInfoLog(p, sizeof log, NULL, log); INFO("program link: %s", log); return 0; }
    return p;
}

static inline int open_node(const char* path) {
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0)
        INFO("open %s: %s", path, strerror(errno));
    return fd;
}

#endif
