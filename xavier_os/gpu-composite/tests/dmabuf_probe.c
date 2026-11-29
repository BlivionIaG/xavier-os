/* G0.3 dmabuf_probe: which buffers can the GL stack render INTO, and which can KMS scan out?
 *
 *   dmabuf_probe [--render /dev/dri/renderD128] [--card /dev/dri/card1] [--size 640x360] [--kms-import]
 *
 * Producers: KMS dumb buffer (CPU-mappable, LINEAR), dma-heap buffer, GBM bos (default flags, no SCANOUT, GBM LINEAR flag, explicit LINEAR,
 * every renderable modifier), EGL-exported renderbuffer (EGL_MESA_image_dma_buf_export).
 * For each producer, each import variant (with / without the modifier attributes) and each consumer step:
 *   T1 eglCreateImage(LINUX_DMA_BUF)       T2 GL_TEXTURE_2D sample + pixel compare   T3 GL_TEXTURE_EXTERNAL_OES sample + compare
 *   T4 renderbuffer FBO complete + clear (CPU-verified through the mapping when there is one)
 *   T5 shader draw into the renderbuffer + corner/orientation check
 *   T6 (--kms-import) drmPrimeFDToHandle + AddFB2(+modifiers) on the card node, then RmFB: can the display driver take this buffer? (no modeset)
 * The answers decide the design: T4/T5 on the dumb LINEAR buffer = GPU render straight into scanout memory (aquamarine blit, GPU path);
 * T4 on GBM bos but T6 fail = scanout-copy needed; T6 ok on a kind-0xfe bo = direct scanout candidate (needs patch 0402 on the kernel).
 * Allocates a handful of small buffers one at a time; guarded by CmaFree >= 256 MiB.
 */
#include "common.h"
#include <linux/dma-buf.h>
#include <linux/dma-heap.h>
#include <sys/ioctl.h>

#define MAXV 40

struct src {
    char     name[64];
    int      fd;
    uint32_t pitch, offset;
    int      have_mod;
    uint64_t mod;
    uint32_t* cpu; /* CPU mapping of the whole buffer (pitch-strided) or NULL */
    int      cpu_via_dmabuf;
    void (*release)(struct src*);
    void* priv;
};

static int W = 640, H = 360;
static int g_kms_import;
static int g_card = -1;
static EGLDisplay g_dpy;

static uint32_t pattern(int x, int y) {
    uint32_t r = (uint32_t)(x * 255 / (W - 1)), g = (uint32_t)(y * 255 / (H - 1));
    return 0xff000000u | r << 16 | g << 8 | 0x40u;
}

static void cpu_sync(struct src* s, int start, int write) {
    if (!s->cpu_via_dmabuf)
        return;
    struct dma_buf_sync sy = {.flags = (start ? DMA_BUF_SYNC_START : DMA_BUF_SYNC_END) | DMA_BUF_SYNC_READ | (write ? DMA_BUF_SYNC_WRITE : 0)};
    ioctl(s->fd, DMA_BUF_IOCTL_SYNC, &sy);
}

static void fill(struct src* s) {
    if (!s->cpu)
        return;
    cpu_sync(s, 1, 1);
    for (int y = 0; y < H; ++y)
        for (int x = 0; x < W; ++x)
            s->cpu[y * (s->pitch / 4) + x] = pattern(x, y);
    cpu_sync(s, 0, 1);
}

/* ---- producers ---- */
static void rel_dumb(struct src* s) { dumb_destroy(s->priv); free(s->priv); }

static int make_dumb(struct src* s) {
    strcpy(s->name, "kms-dumb(card)");
    struct dumb* d = calloc(1, sizeof *d);
    if (g_card < 0 || dumb_create(d, g_card, W, H) < 0) {
        free(d);
        return -1;
    }
    s->priv = d;
    s->release = rel_dumb;
    s->fd = d->prime_fd;
    s->pitch = d->pitch;
    s->have_mod = 1;
    s->mod = DRM_FORMAT_MOD_LINEAR;
    s->cpu = d->map;
    return 0;
}

struct heap { void* map; size_t len; };
static void rel_heap(struct src* s) { struct heap* h = s->priv; munmap(h->map, h->len); close(s->fd); free(h); }

static int make_heap(struct src* s) {
    static const char* const names[] = {"/dev/dma_heap/system", "/dev/dma_heap/linux,cma", "/dev/dma_heap/cma", NULL};
    int hfd = -1;
    for (int i = 0; names[i] && hfd < 0; ++i)
        hfd = open(names[i], O_RDWR | O_CLOEXEC);
    if (hfd < 0)
        return -1;
    snprintf(s->name, sizeof s->name, "dma-heap");
    struct dma_heap_allocation_data a = {.len = (uint64_t)W * H * 4, .fd_flags = O_RDWR | O_CLOEXEC};
    int r = ioctl(hfd, DMA_HEAP_IOCTL_ALLOC, &a);
    close(hfd);
    if (r < 0)
        return -1;
    struct heap* h = calloc(1, sizeof *h);
    h->len = a.len;
    h->map = mmap(NULL, h->len, PROT_READ | PROT_WRITE, MAP_SHARED, a.fd, 0);
    if (h->map == MAP_FAILED) {
        close(a.fd);
        free(h);
        return -1;
    }
    s->priv = h;
    s->release = rel_heap;
    s->fd = a.fd;
    s->pitch = W * 4;
    s->have_mod = 1;
    s->mod = DRM_FORMAT_MOD_LINEAR;
    s->cpu = h->map;
    s->cpu_via_dmabuf = 1;
    return 0;
}

struct gbmsrc { struct gbm_bo* bo; void* mapdata; };
static struct gbm_device* g_gbm;
static void rel_gbm(struct src* s) {
    struct gbmsrc* g = s->priv;
    if (g->mapdata)
        gbm_bo_unmap(g->bo, g->mapdata);
    gbm_bo_destroy(g->bo);
    close(s->fd);
    free(g);
}

static int make_gbm(struct src* s, const char* label, uint32_t flags, const uint64_t* mods, int nmods) {
    snprintf(s->name, sizeof s->name, "gbm:%s", label);
    struct gbm_bo* bo = nmods ? gbm_bo_create_with_modifiers2(g_gbm, W, H, GBM_FORMAT_XRGB8888, mods, nmods, flags) : gbm_bo_create(g_gbm, W, H, GBM_FORMAT_XRGB8888, flags);
    if (!bo)
        return -1;
    struct gbmsrc* g = calloc(1, sizeof *g);
    g->bo = bo;
    s->priv = g;
    s->release = rel_gbm;
    s->fd = gbm_bo_get_fd(bo);
    s->pitch = gbm_bo_get_stride(bo);
    s->offset = gbm_bo_get_offset(bo, 0);
    s->mod = gbm_bo_get_modifier(bo);
    s->have_mod = s->mod != DRM_FORMAT_MOD_INVALID;
    return s->fd < 0 ? -1 : 0;
}

static void rel_export(struct src* s) { close(s->fd); }

static int make_export(struct src* s, GLuint rb) {
    strcpy(s->name, "egl-export(renderbuffer)");
    if (!P.ExportDMABUFImageMESA || !P.ExportDMABUFImageQueryMESA)
        return -1;
    EGLImageKHR img = P.CreateImageKHR(g_dpy, eglGetCurrentContext(), EGL_GL_RENDERBUFFER_KHR, (EGLClientBuffer)(uintptr_t)rb, NULL);
    if (img == EGL_NO_IMAGE_KHR)
        return -1;
    int fourcc = 0, nplanes = 0;
    EGLuint64KHR mod = 0;
    if (!P.ExportDMABUFImageQueryMESA(g_dpy, img, &fourcc, &nplanes, &mod) || nplanes != 1)
        return -1;
    int fd = -1;
    EGLint stride = 0, off = 0;
    if (!P.ExportDMABUFImageMESA(g_dpy, img, &fd, &stride, &off))
        return -1;
    INFO("egl-export: fourcc %s planes %d modifier %s stride %d", fourcc_str(fourcc), nplanes, mod_str(mod), stride);
    s->fd = fd;
    s->pitch = stride;
    s->offset = off;
    s->mod = mod;
    s->have_mod = mod != DRM_FORMAT_MOD_INVALID;
    P.DestroyImageKHR(g_dpy, img); /* the exported fd keeps the memory alive; the renderbuffer owns it */
    s->release = rel_export;
    return fourcc == (int)DRM_FORMAT_XRGB8888 || fourcc == (int)DRM_FORMAT_ARGB8888 ? 0 : -1;
}

/* ---- consumers ---- */
static GLuint g_prog2d, g_progext, g_progfill, g_vbo;

static const char* VS = "#version 300 es\nout vec2 uv;\nvoid main(){ vec2 p = vec2((gl_VertexID & 1) != 0, (gl_VertexID & 2) != 0); uv = p; gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0); }\n";
static const char* FS2D = "#version 300 es\nprecision mediump float;\nuniform sampler2D t;\nin vec2 uv;\nout vec4 o;\nvoid main(){ o = vec4(texture(t, uv).rgb, 1.0); }\n";
static const char* FSEXT = "#version 300 es\n#extension GL_OES_EGL_image_external_essl3 : require\nprecision mediump float;\nuniform samplerExternalOES t;\nin vec2 uv;\nout vec4 o;\nvoid main(){ o = vec4(texture(t, uv).rgb, 1.0); }\n";
static const char* FSFILL = "#version 300 es\nprecision mediump float;\nin vec2 uv;\nout vec4 o;\nvoid main(){ o = vec4(uv.x, uv.y, 0.25, 1.0); }\n";

static int near(int a, int b) { return abs(a - b) <= 3; }

/* sample the imported image into a scratch RGBA8 renderbuffer, then compare the corners with the pattern */
static int sample_check(GLenum target, EGLImageKHR img, const char** why) {
    GLuint scratch, fbo, tex;
    glGenRenderbuffers(1, &scratch);
    glBindRenderbuffer(GL_RENDERBUFFER, scratch);
    glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, W, H);
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, scratch);
    glGenTextures(1, &tex);
    glBindTexture(target, tex);
    while (glGetError() != GL_NO_ERROR) {}
    P.ImageTargetTexture2DOES(target, (GLeglImageOES)img);
    int ok = 0;
    if (glGetError() != GL_NO_ERROR) {
        *why = "glEGLImageTargetTexture2DOES raised a GL error";
    } else {
        glTexParameteri(target, GL_TEXTURE_MIN_FILTER, GL_NEAREST);
        glTexParameteri(target, GL_TEXTURE_MAG_FILTER, GL_NEAREST);
        glTexParameteri(target, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(target, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        GLuint prog = target == GL_TEXTURE_2D ? g_prog2d : g_progext;
        glViewport(0, 0, W, H);
        glUseProgram(prog);
        glUniform1i(glGetUniformLocation(prog, "t"), 0);
        glActiveTexture(GL_TEXTURE0);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        uint8_t px[4][4];
        const int xs[4] = {2, W - 3, 2, W - 3}, ys[4] = {2, 2, H - 3, H - 3};
        for (int i = 0; i < 4; ++i)
            glReadPixels(xs[i], ys[i], 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px[i]);
        if (glGetError() != GL_NO_ERROR) {
            *why = "draw/readback raised a GL error";
        } else {
            int normal = 1, flipped = 1;
            for (int i = 0; i < 4; ++i) {
                uint32_t e = pattern(xs[i], ys[i]), ef = pattern(xs[i], H - 1 - ys[i]);
                normal  &= near(px[i][0], (e >> 16) & 255) && near(px[i][1], (e >> 8) & 255) && near(px[i][2], e & 255);
                flipped &= near(px[i][0], (ef >> 16) & 255) && near(px[i][1], (ef >> 8) & 255) && near(px[i][2], ef & 255);
            }
            if (normal) {
                ok = 1;
                *why = "pixels match, orientation NORMAL (memory row 0 = GL row 0)";
            } else if (flipped) {
                ok = 1;
                *why = "pixels match, orientation FLIPPED (memory row 0 = GL top row)";
            } else {
                char* m = malloc(160);
                snprintf(m, 160, "sampled garbage: first corner %02x%02x%02x, expected %06x (wrong layout or stale data)", px[0][0], px[0][1], px[0][2], pattern(2, 2) & 0xffffff);
                *why = m;
            }
        }
    }
    glBindTexture(target, 0);
    glDeleteTextures(1, &tex);
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &fbo);
    glDeleteRenderbuffers(1, &scratch);
    return ok;
}

static void render_into(struct src* s, EGLImageKHR img, const char* tag) {
    GLuint rb, fbo;
    glGenRenderbuffers(1, &rb);
    glBindRenderbuffer(GL_RENDERBUFFER, rb);
    while (glGetError() != GL_NO_ERROR) {}
    P.ImageTargetRenderbufferStorageOES(GL_RENDERBUFFER, (GLeglImageOES)img);
    if (glGetError() != GL_NO_ERROR) {
        FAIL("%s T4 glEGLImageTargetRenderbufferStorageOES raised a GL error", tag);
        glDeleteRenderbuffers(1, &rb);
        return;
    }
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
    GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
    if (st != GL_FRAMEBUFFER_COMPLETE) {
        FAIL("%s T4 renderbuffer FBO status 0x%x (not complete)", tag, st);
    } else {
        glClearColor(1.f, 0.f, 1.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);
        glFinish();
        if (s->cpu) {
            cpu_sync(s, 1, 0);
            uint32_t v = s->cpu[0], c = s->cpu[(H / 2) * (s->pitch / 4) + W / 2];
            cpu_sync(s, 0, 0);
            if ((v & 0xffffff) == 0xff00ff && (c & 0xffffff) == 0xff00ff)
                PASS("%s T4 FBO complete, clear landed in the buffer (CPU read 0x%08x)", tag, v);
            else
                FAIL("%s T4 FBO complete but the clear did NOT land (CPU read 0x%08x / 0x%08x)", tag, v, c);
        } else {
            uint8_t px[4];
            glReadPixels(1, 1, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
            PASS("%s T4 FBO complete, GL readback %02x%02x%02x (no CPU mapping to prove the memory)", tag, px[0], px[1], px[2]);
        }

        /* T5: gradient with a known orientation, then compare four corners through the mapping */
        glViewport(0, 0, W, H);
        glUseProgram(g_progfill);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
        glFinish();
        if (s->cpu) {
            cpu_sync(s, 1, 0);
            const int xs[4] = {2, W - 3, 2, W - 3}, ys[4] = {2, 2, H - 3, H - 3};
            int normal = 1, flipped = 1;
            for (int i = 0; i < 4; ++i) {
                uint32_t p  = s->cpu[ys[i] * (s->pitch / 4) + xs[i]];
                int      g  = (p >> 8) & 255, r = (p >> 16) & 255;
                int      eg = ys[i] * 255 / (H - 1), egf = (H - 1 - ys[i]) * 255 / (H - 1), er = xs[i] * 255 / (W - 1);
                normal  &= near(g, eg) && near(r, er);
                flipped &= near(g, egf) && near(r, er);
            }
            if (normal)
                PASS("%s T5 shader draw landed, orientation NORMAL (GL row 0 = memory row 0)", tag);
            else if (flipped)
                PASS("%s T5 shader draw landed, orientation FLIPPED (GL row 0 = memory last row)", tag);
            else
                FAIL("%s T5 shader draw did not land as a gradient (layout mismatch between GPU and linear CPU view?)", tag);
            cpu_sync(s, 0, 0);
        } else
            SKIP("%s T5 no CPU mapping, gradient not verified", tag);
    }
    glBindFramebuffer(GL_FRAMEBUFFER, 0);
    glDeleteFramebuffers(1, &fbo);
    glDeleteRenderbuffers(1, &rb);
}

static void kms_import(struct src* s, const char* tag) {
    if (g_card < 0)
        return;
    uint32_t handle = 0;
    if (drmPrimeFDToHandle(g_card, s->fd, &handle)) {
        FAIL("%s T6 drmPrimeFDToHandle on the KMS node: %s (display driver cannot import this dma-buf)", tag, strerror(errno));
        return;
    }
    uint32_t hs[4] = {handle}, ps[4] = {s->pitch}, os[4] = {s->offset};
    uint64_t ms[4] = {s->have_mod ? s->mod : 0};
    uint32_t fb = 0;
    int      r  = s->have_mod ? drmModeAddFB2WithModifiers(g_card, W, H, DRM_FORMAT_XRGB8888, hs, ps, os, ms, &fb, DRM_MODE_FB_MODIFIERS) : drmModeAddFB2(g_card, W, H, DRM_FORMAT_XRGB8888, hs, ps, os, &fb, 0);
    if (r)
        FAIL("%s T6 AddFB2%s modifier %s: %s", tag, s->have_mod ? "WithModifiers" : "", s->have_mod ? mod_str(s->mod) : "(none)", strerror(errno));
    else {
        PASS("%s T6 AddFB2%s modifier %s accepted (fb %u, no modeset)", tag, s->have_mod ? "WithModifiers" : "", s->have_mod ? mod_str(s->mod) : "(none)", fb);
        drmModeRmFB(g_card, fb);
    }
    drmCloseBufferHandle(g_card, handle);
}

static void run_source(struct src* s) {
    char tag[160];
    fill(s);
    for (int variant = 0; variant < 2; ++variant) {
        if (variant == 1 && !s->have_mod)
            continue;
        snprintf(tag, sizeof tag, "%s/%s", s->name, variant ? (s->mod == DRM_FORMAT_MOD_LINEAR ? "explicit-LINEAR" : mod_str(s->mod)) : "no-modifier-attr");
        EGLImageKHR img = egl_import_dmabuf(g_dpy, s->fd, W, H, DRM_FORMAT_XRGB8888, s->pitch, s->offset, variant, s->mod);
        if (img == EGL_NO_IMAGE_KHR) {
            FAIL("%s T1 eglCreateImage(LINUX_DMA_BUF) failed: egl error 0x%x", tag, eglGetError());
            continue;
        }
        PASS("%s T1 eglCreateImage ok", tag);
        const char* why = "";
        if (s->cpu) {
            if (sample_check(GL_TEXTURE_2D, img, &why))
                PASS("%s T2 GL_TEXTURE_2D sample: %s", tag, why);
            else
                FAIL("%s T2 GL_TEXTURE_2D sample: %s", tag, why);
            if (sample_check(GL_TEXTURE_EXTERNAL_OES, img, &why))
                PASS("%s T3 GL_TEXTURE_EXTERNAL_OES sample: %s", tag, why);
            else
                FAIL("%s T3 GL_TEXTURE_EXTERNAL_OES sample: %s", tag, why);
        } else
            SKIP("%s T2/T3 no CPU-written pattern for this producer, sampling not verified", tag);
        render_into(s, img, tag);
        P.DestroyImageKHR(g_dpy, img);
        if (variant == 0 && g_kms_import)
            kms_import(s, tag);
    }
}

static void print_plane_modifiers(void) {
    if (g_card < 0)
        return;
    drmSetClientCap(g_card, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);
    drmModePlaneRes* pr = drmModeGetPlaneResources(g_card);
    if (!pr)
        return;
    for (uint32_t i = 0; i < pr->count_planes; ++i) {
        drmModeObjectProperties* props = drmModeObjectGetProperties(g_card, pr->planes[i], DRM_MODE_OBJECT_PLANE);
        uint64_t type = 99, blob_id = 0;
        for (uint32_t j = 0; props && j < props->count_props; ++j) {
            drmModePropertyRes* p = drmModeGetProperty(g_card, props->props[j]);
            if (!strcmp(p->name, "type"))
                type = props->prop_values[j];
            else if (!strcmp(p->name, "IN_FORMATS"))
                blob_id = props->prop_values[j];
            drmModeFreeProperty(p);
        }
        if (type == DRM_PLANE_TYPE_PRIMARY && blob_id) {
            drmModePropertyBlobRes* b = drmModeGetPropertyBlob(g_card, blob_id);
            if (b) {
                struct drm_format_modifier_blob* h = b->data;
                struct drm_format_modifier* m = (void*)((char*)h + h->modifiers_offset);
                uint32_t* fm = (void*)((char*)h + h->formats_offset);
                for (uint32_t f = 0; f < h->count_formats; ++f) {
                    if (fm[f] != DRM_FORMAT_XRGB8888)
                        continue;
                    for (uint32_t k = 0; k < h->count_modifiers; ++k)
                        if (f >= m[k].offset && f < m[k].offset + 64 && (m[k].formats & (1ull << (f - m[k].offset))))
                            INFO("primary plane %u accepts XR24 modifier %s", pr->planes[i], mod_str(m[k].modifier));
                }
                drmModeFreePropertyBlob(b);
            }
            break;
        }
        drmModeFreeObjectProperties(props);
    }
    drmModeFreePlaneResources(pr);
}

int main(int argc, char** argv) {
    const char *render = "/dev/dri/renderD128", *card = NULL;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--render") && i + 1 < argc)
            render = argv[++i];
        else if (!strcmp(argv[i], "--card") && i + 1 < argc)
            card = argv[++i];
        else if (!strcmp(argv[i], "--size") && i + 1 < argc)
            sscanf(argv[++i], "%dx%d", &W, &H);
        else if (!strcmp(argv[i], "--kms-import"))
            g_kms_import = 1;
    }
    if (W < 16 || H < 16 || W > 1920 || H > 1080) {
        FAIL("size must be 16x16..1920x1080 (CMA discipline)");
        return 1;
    }
    long cma0 = cma_free_mib();
    INFO("CmaFree at start: %ld MiB, test buffers %dx%d XR24 (%.2f MiB each)", cma0, W, H, W * H * 4 / 1048576.0);

    egl_load_procs();
    int rfd = open_node(render);
    if (rfd < 0)
        return 1;
    if (card)
        g_card = open_node(card);
    if (g_kms_import && g_card < 0)
        SKIP("--kms-import needs --card");

    EGLDisplay dpy = egl_display_for_device(rfd, 1, NULL);
    g_dpy = dpy;
    EGLint maj, min;
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) {
        FAIL("no EGL display on %s", render);
        return 1;
    }
    EGLContext ctx = egl_make_context(dpy, 0);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) {
        FAIL("no GLES context");
        return 1;
    }
    INFO("GL_RENDERER=%s GL_VERSION=%s", glGetString(GL_RENDERER), glGetString(GL_VERSION));
    if (!P.ImageTargetTexture2DOES || !P.ImageTargetRenderbufferStorageOES || !P.CreateImageKHR) {
        FAIL("EGLImage entry points missing");
        return 1;
    }

    g_prog2d = gl_program(VS, FS2D);
    g_progext = gl_program(VS, FSEXT);
    g_progfill = gl_program(VS, FSFILL);
    if (!g_prog2d || !g_progfill)
        return 1;
    if (!g_progext)
        INFO("external-image shader did not build: T3 will report failures");

    g_gbm = gbm_create_device(rfd);
    print_plane_modifiers();

    struct src s;
    long need = (long)W * H * 4 / 1048576 + 1;

#define RUN(expr)                                                                                       \
    do {                                                                                                \
        memset(&s, 0, sizeof s);                                                                        \
        s.fd = -1;                                                                                      \
        if (!cma_guard(need, "test buffer"))                                                            \
            goto done;                                                                                  \
        if ((expr) == 0) {                                                                              \
            INFO("--- producer %s: fd %d pitch %u modifier %s", s.name, s.fd, s.pitch, s.have_mod ? mod_str(s.mod) : "(none)"); \
            run_source(&s);                                                                             \
            if (s.release)                                                                              \
                s.release(&s);                                                                          \
        } else                                                                                          \
            SKIP("producer %s unavailable", s.name[0] ? s.name : #expr);                                \
    } while (0)

    RUN(make_dumb(&s));
    RUN(make_heap(&s));
    if (g_gbm) {
        RUN(make_gbm(&s, "default(RENDERING|SCANOUT)", GBM_BO_USE_RENDERING | GBM_BO_USE_SCANOUT, NULL, 0));
        RUN(make_gbm(&s, "RENDERING-only", GBM_BO_USE_RENDERING, NULL, 0));
        RUN(make_gbm(&s, "GBM_BO_USE_LINEAR", GBM_BO_USE_RENDERING | GBM_BO_USE_LINEAR, NULL, 0));
        uint64_t lin = DRM_FORMAT_MOD_LINEAR;
        RUN(make_gbm(&s, "explicit-LINEAR", GBM_BO_USE_RENDERING, &lin, 1));
        /* every renderable (non-external) XR24 modifier EGL reports, one allocation each */
        EGLint nm = 0;
        if (P.QueryDmaBufModifiersEXT) {
            P.QueryDmaBufModifiersEXT(dpy, DRM_FORMAT_XRGB8888, 0, NULL, NULL, &nm);
            EGLuint64KHR* mods = calloc(nm ? nm : 1, sizeof *mods);
            EGLBoolean* ext = calloc(nm ? nm : 1, sizeof *ext);
            P.QueryDmaBufModifiersEXT(dpy, DRM_FORMAT_XRGB8888, nm, mods, ext, &nm);
            int shown = 0;
            for (int i = 0; i < nm && shown < 3; ++i) {
                if (ext[i] || mods[i] == DRM_FORMAT_MOD_INVALID)
                    continue;
                char label[48];
                snprintf(label, sizeof label, "explicit-%s", mod_str(mods[i]));
                uint64_t one = mods[i];
                RUN(make_gbm(&s, label, GBM_BO_USE_RENDERING | GBM_BO_USE_SCANOUT, &one, 1));
                ++shown;
            }
            free(mods);
            free(ext);
        }
    }
    /* an EGL-allocated renderbuffer exported as a dma-buf (the buffer the GL stack itself prefers) */
    {
        GLuint rb;
        glGenRenderbuffers(1, &rb);
        glBindRenderbuffer(GL_RENDERBUFFER, rb);
        glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, W, H);
        RUN(make_export(&s, rb));
        glDeleteRenderbuffers(1, &rb);
    }
done:
    if (g_gbm)
        gbm_device_destroy(g_gbm);
    long cma1 = cma_free_mib();
    INFO("CmaFree at end: %ld MiB (delta %ld MiB)", cma1, cma1 - cma0);
    return 0;
}
