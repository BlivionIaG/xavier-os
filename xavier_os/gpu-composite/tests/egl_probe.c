/* G0.1 egl_probe: does this EGL/GBM stack satisfy what aquamarine 0.16 and Hyprland 0.57 demand of it?
 *
 *   egl_probe [--render /dev/dri/renderD128] [--card /dev/dri/card1]
 *
 * Needs no DRM master and allocates only one 64x64 GBM bo. Every verdict is a [PASS]/[FAIL]/[INFO] line.
 * It reproduces, one by one, the report 28 blockers and the loadGLProc()/RASSERT list of the compositor:
 *   (2) EGL display creation on the card node vs the render node (device platform and GBM platform)
 *   (3) native fence export (EGL_ANDROID_native_fence_sync) that Hyprland's explicit sync uses
 *   (1) the dma-buf modifier tables (external-only flags) that decide which buffers the compositor may render into
 * Nothing here is NVIDIA-specific; it runs on Mesa too, which is how the container build is sanity-checked.
 */
#include "common.h"

static const char* const AQ_REQUIRED_PROCS[] = {
    /* aquamarine CDRMRenderer::loadEGLAPI(): abort() when missing */
    "eglGetPlatformDisplayEXT", "eglCreateImageKHR", "eglDestroyImageKHR", "eglQueryDmaBufFormatsEXT", "eglQueryDmaBufModifiersEXT",
    "glEGLImageTargetTexture2DOES", "glEGLImageTargetRenderbufferStorageOES", "eglDestroySyncKHR", "eglWaitSyncKHR", "eglCreateSyncKHR",
    "eglDupNativeFenceFDANDROID", "glReadnPixelsEXT", "eglQueryDevicesEXT", "eglQueryDeviceStringEXT",
    /* Hyprland CHyprOpenGLImpl::initEGL(): RASSERT when missing */
    "eglDebugMessageControlKHR", "eglClientWaitSyncKHR", NULL,
};

static const char* const EGL_DISPLAY_WANT[] = {
    "EGL_KHR_image_base", "EGL_EXT_image_dma_buf_import", "EGL_EXT_image_dma_buf_import_modifiers", "EGL_KHR_fence_sync", "EGL_KHR_wait_sync",
    "EGL_ANDROID_native_fence_sync", "EGL_KHR_surfaceless_context", "EGL_KHR_no_config_context", "EGL_KHR_gl_renderbuffer_image", "EGL_IMG_context_priority",
    "EGL_EXT_create_context_robustness", "EGL_KHR_display_reference", NULL,
};

static const char* const GL_WANT[] = {
    "GL_OES_EGL_image", "GL_OES_EGL_image_external", "GL_EXT_texture_format_BGRA8888", "GL_EXT_read_format_bgra", "GL_EXT_robustness", "GL_KHR_robustness", NULL,
};

static void check_list(const char* have, const char* const* want, const char* what) {
    for (int i = 0; want[i]; ++i) {
        if (has_word(have, want[i]))
            PASS("%s %s", what, want[i]);
        else
            FAIL("%s %s missing", what, want[i]);
    }
}

static void formats_table(EGLDisplay dpy) {
    if (!P.QueryDmaBufFormatsEXT || !P.QueryDmaBufModifiersEXT) {
        FAIL("eglQueryDmaBuf{Formats,Modifiers}EXT not available");
        return;
    }
    EGLint nf = 0;
    P.QueryDmaBufFormatsEXT(dpy, 0, NULL, &nf);
    EGLint* fmts = calloc(nf ? nf : 1, sizeof *fmts);
    P.QueryDmaBufFormatsEXT(dpy, nf, fmts, &nf);
    INFO("EGL dma-buf formats: %d", nf);
    const uint32_t interest[] = {DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888, DRM_FORMAT_XBGR8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_XRGB2101010, DRM_FORMAT_ARGB2101010};
    for (unsigned k = 0; k < sizeof interest / sizeof *interest; ++k) {
        int present = 0;
        for (int i = 0; i < nf; ++i)
            present |= (uint32_t)fmts[i] == interest[k];
        if (!present) {
            INFO("format %s: not advertised", fourcc_str(interest[k]));
            continue;
        }
        EGLint nm = 0;
        P.QueryDmaBufModifiersEXT(dpy, interest[k], 0, NULL, NULL, &nm);
        EGLuint64KHR* mods = calloc(nm ? nm : 1, sizeof *mods);
        EGLBoolean*   ext  = calloc(nm ? nm : 1, sizeof *ext);
        P.QueryDmaBufModifiersEXT(dpy, interest[k], nm, mods, ext, &nm);
        int renderable = 0, external = 0, linear = 0, linear_ext = 0, kind_fe = 0;
        for (int i = 0; i < nm; ++i) {
            if (ext[i])
                external++;
            else
                renderable++;
            if (mods[i] == DRM_FORMAT_MOD_LINEAR) {
                linear = 1;
                linear_ext = ext[i];
            }
            if (mod_is_nv_blocklinear(mods[i]) && mod_nv_kind(mods[i]) == 0xfe && !ext[i])
                kind_fe++;
        }
        INFO("format %s: %d modifiers, %d renderable, %d external-only, LINEAR %s%s, NVIDIA kind-0xfe renderable %d", fourcc_str(interest[k]), nm, renderable, external,
             linear ? "present" : "absent", linear ? (linear_ext ? " (external-only)" : " (renderable)") : "", kind_fe);
        if (interest[k] == DRM_FORMAT_XRGB8888)
            for (int i = 0; i < nm; ++i)
                INFO("  XR24 %-20s %s", mod_str(mods[i]), ext[i] ? "external-only" : "render+sample");
        free(mods);
        free(ext);
    }
    free(fmts);
}

static void native_fence(EGLDisplay dpy) {
    if (!P.CreateSyncKHR || !P.DupNativeFenceFDANDROID) {
        FAIL("native fence entry points missing");
        return;
    }
    glClearColor(0.f, 0.f, 0.f, 1.f);
    glClear(GL_COLOR_BUFFER_BIT);
    const EGLint attrs[] = {EGL_SYNC_NATIVE_FENCE_FD_ANDROID, EGL_NO_NATIVE_FENCE_FD_ANDROID, EGL_NONE};
    EGLSyncKHR   s       = P.CreateSyncKHR(dpy, EGL_SYNC_NATIVE_FENCE_ANDROID, attrs);
    if (s == EGL_NO_SYNC_KHR) {
        FAIL("eglCreateSyncKHR(EGL_SYNC_NATIVE_FENCE_ANDROID) failed: egl error 0x%x (Hyprland falls back to glFinish)", eglGetError());
        return;
    }
    glFlush(); /* the fd only materialises after the flush */
    int fd = P.DupNativeFenceFDANDROID(dpy, s);
    if (fd < 0) {
        FAIL("eglDupNativeFenceFDANDROID returned %d (EGL_NO_NATIVE_FENCE_FD_ANDROID): the sync exists but exports no fd", fd);
        P.DestroySyncKHR(dpy, s);
        return;
    }
    struct pollfd p = {.fd = fd, .events = POLLIN};
    int           r = poll(&p, 1, 1000);
    if (r == 1)
        PASS("native fence fd %d exported and signalled (poll POLLIN)", fd);
    else
        FAIL("native fence fd %d did not signal within 1s (poll=%d)", fd, r);

    /* import it again, the way aquamarine's waitOnSync() does for the compositor's render fence */
    const EGLint iattrs[] = {EGL_SYNC_NATIVE_FENCE_FD_ANDROID, dup(fd), EGL_NONE};
    EGLSyncKHR   s2       = P.CreateSyncKHR(dpy, EGL_SYNC_NATIVE_FENCE_ANDROID, iattrs);
    if (s2 == EGL_NO_SYNC_KHR)
        FAIL("importing a native fence fd into a new EGLSync failed: egl error 0x%x (aquamarine would not wait on the render fence)", eglGetError());
    else {
        EGLint w = P.WaitSyncKHR ? P.WaitSyncKHR(dpy, s2, 0) : 0;
        if (w)
            PASS("eglWaitSyncKHR on an imported native fence ok");
        else
            FAIL("eglWaitSyncKHR on an imported native fence failed: egl error 0x%x", eglGetError());
        P.DestroySyncKHR(dpy, s2);
    }
    P.DestroySyncKHR(dpy, s);
    close(fd);
}

static void gbm_section(const char* label, int fd) {
    struct gbm_device* gbm = gbm_create_device(fd);
    if (!gbm) {
        FAIL("%s: gbm_create_device failed", label);
        return;
    }
    PASS("%s: gbm_create_device ok, backend '%s'", label, gbm_device_get_backend_name(gbm));
    const uint32_t flagsets[] = {GBM_BO_USE_RENDERING, GBM_BO_USE_RENDERING | GBM_BO_USE_SCANOUT};
    for (int i = 0; i < 2; ++i) {
        struct gbm_bo* bo = gbm_bo_create(gbm, 64, 64, GBM_FORMAT_XRGB8888, flagsets[i]);
        if (!bo) {
            FAIL("%s: gbm_bo_create XR24 64x64 flags 0x%x failed", label, flagsets[i]);
            continue;
        }
        PASS("%s: gbm_bo_create XR24 64x64 flags 0x%x: modifier %s stride %u planes %d", label, flagsets[i], mod_str(gbm_bo_get_modifier(bo)), gbm_bo_get_stride(bo),
             gbm_bo_get_plane_count(bo));
        gbm_bo_destroy(bo);
    }
    uint64_t lin = DRM_FORMAT_MOD_LINEAR;
    struct gbm_bo* bo = gbm_bo_create_with_modifiers2(gbm, 64, 64, GBM_FORMAT_XRGB8888, &lin, 1, GBM_BO_USE_RENDERING);
    if (bo) {
        PASS("%s: gbm can allocate an explicit LINEAR XR24 bo (modifier %s)", label, mod_str(gbm_bo_get_modifier(bo)));
        gbm_bo_destroy(bo);
    } else
        INFO("%s: gbm cannot allocate an explicit LINEAR XR24 bo (NVIDIA: expected)", label);

    const char* cext = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    if (has_word(cext, "EGL_KHR_platform_gbm") && P.GetPlatformDisplayEXT) {
        EGLDisplay d = P.GetPlatformDisplayEXT(EGL_PLATFORM_GBM_KHR, gbm, NULL);
        if (d == EGL_NO_DISPLAY)
            FAIL("%s: eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR) = EGL_NO_DISPLAY (egl error 0x%x)", label, eglGetError());
        else {
            EGLint maj, min;
            if (eglInitialize(d, &maj, &min))
                PASS("%s: EGL GBM-platform display initialised, EGL %d.%d vendor '%s'", label, maj, min, eglQueryString(d, EGL_VENDOR));
            else
                FAIL("%s: eglInitialize on the GBM-platform display failed (0x%x)", label, eglGetError());
        }
    } else
        INFO("%s: EGL_KHR_platform_gbm not in the client extensions, skipping GBM-platform display", label);
    gbm_device_destroy(gbm);
}

int main(int argc, char** argv) {
    const char* render = "/dev/dri/renderD128";
    const char* card   = NULL;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--render") && i + 1 < argc)
            render = argv[++i];
        else if (!strcmp(argv[i], "--card") && i + 1 < argc)
            card = argv[++i];
    }

    long cma0 = cma_free_mib();
    INFO("CmaFree at start: %ld MiB", cma0);

    egl_load_procs();
    const char* cext = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    INFO("EGL client extensions: %s", cext ? cext : "(none)");
    if (!cext) {
        FAIL("no EGL client extension string: libEGL did not load a vendor");
        return 1;
    }
    static const char* const CLIENT_WANT[] = {"EGL_EXT_platform_device", "EGL_EXT_device_enumeration", "EGL_EXT_device_query", "EGL_KHR_platform_gbm", "EGL_KHR_debug", NULL};
    for (const char* const* ep = CLIENT_WANT; *ep; ++ep) {
        const char* e = *ep;
        if (has_word(cext, e))
            PASS("client extension %s", e);
        else
            FAIL("client extension %s missing", e);
    }

    /* every EGL device with its DRM nodes: the match key aquamarine uses */
    EGLint nd = 0;
    if (P.QueryDevicesEXT && P.QueryDevicesEXT(0, NULL, &nd)) {
        EGLDeviceEXT* devs = calloc(nd ? nd : 1, sizeof *devs);
        P.QueryDevicesEXT(nd, devs, &nd);
        for (int i = 0; i < nd; ++i) {
            const char* dext = P.QueryDeviceStringEXT(devs[i], EGL_EXTENSIONS);
            const char* f    = P.QueryDeviceStringEXT(devs[i], EGL_DRM_DEVICE_FILE_EXT);
            const char* r    = P.QueryDeviceStringEXT(devs[i], 0x3377);
            INFO("EGL device %d: drm-file=%s render-node=%s exts=%s", i, f ? f : "(none)", r ? r : "(none)", dext ? dext : "(none)");
        }
        free(devs);
    } else
        FAIL("eglQueryDevicesEXT unusable");

    int rfd = open_node(render);
    if (rfd < 0)
        return 1;

    EGLDeviceEXT dev = EGL_NO_DEVICE_EXT;
    EGLDisplay   dpy = egl_display_for_device(rfd, 1, &dev);
    if (dpy == EGL_NO_DISPLAY) {
        FAIL("device-platform display on %s: EGL_NO_DISPLAY (egl error 0x%x)", render, eglGetError());
    } else {
        EGLint maj = 0, min = 0;
        if (!eglInitialize(dpy, &maj, &min)) {
            FAIL("eglInitialize on %s failed (0x%x)", render, eglGetError());
        } else {
            PASS("device-platform display on %s: EGL %d.%d vendor '%s' version '%s'", render, maj, min, eglQueryString(dpy, EGL_VENDOR), eglQueryString(dpy, EGL_VERSION));
            const char* dpext = eglQueryString(dpy, EGL_EXTENSIONS);
            INFO("EGL display extensions: %s", dpext);
            check_list(dpext, EGL_DISPLAY_WANT, "display extension");

            for (int i = 0; AQ_REQUIRED_PROCS[i]; ++i) {
                if (eglGetProcAddress(AQ_REQUIRED_PROCS[i]))
                    PASS("eglGetProcAddress(%s)", AQ_REQUIRED_PROCS[i]);
                else
                    FAIL("eglGetProcAddress(%s) = NULL (aquamarine/Hyprland abort here)", AQ_REQUIRED_PROCS[i]);
            }
            INFO("optional: eglExportDMABUFImage{Query,}MESA %s", P.ExportDMABUFImageMESA ? "present" : "absent");

            EGLContext ctx = egl_make_context(dpy, 1);
            if (ctx == EGL_NO_CONTEXT) {
                FAIL("no GLES 3.x context");
            } else if (!eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) {
                FAIL("eglMakeCurrent surfaceless failed (0x%x)", eglGetError());
            } else {
                PASS("GLES context current, surfaceless");
                INFO("GL_VENDOR=%s GL_RENDERER=%s GL_VERSION=%s", glGetString(GL_VENDOR), glGetString(GL_RENDERER), glGetString(GL_VERSION));
                const char* glext = (const char*)glGetString(GL_EXTENSIONS);
                INFO("GL extensions: %s", glext ? glext : "(none)");
                check_list(glext, GL_WANT, "GL extension");
                GLint maj3 = 0, min3 = 0;
                glGetIntegerv(GL_MAJOR_VERSION, &maj3);
                glGetIntegerv(GL_MINOR_VERSION, &min3);
                INFO("GL context version %d.%d", maj3, min3);
                formats_table(dpy);
                native_fence(dpy);
                eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
                eglDestroyContext(dpy, ctx);
            }
        }
    }

    /* blocker (2): GBM and the GBM-platform display on the render node vs the card node */
    gbm_section("renderD", rfd);
    if (card) {
        int cfd = open_node(card);
        if (cfd >= 0) {
            gbm_section("card", cfd);
            EGLDisplay cd = egl_display_for_device(cfd, 1, NULL);
            INFO("device-platform display chosen from the card node fd: %s", cd == EGL_NO_DISPLAY ? "EGL_NO_DISPLAY" : "ok");
            close(cfd);
        }
    } else
        SKIP("card-node GBM/EGL comparison: pass --card /dev/dri/cardN (blocker 2)");

    close(rfd);
    long cma1 = cma_free_mib();
    INFO("CmaFree at end: %ld MiB (delta %ld MiB)", cma1, cma1 - cma0);
    return 0;
}
