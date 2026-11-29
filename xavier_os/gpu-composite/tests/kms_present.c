/* G0.4 kms_present: GLES-rendered frames on the real HDMI output, three ways. Needs DRM master: run it with the desktop stopped.
 *
 *   kms_present --card /dev/dri/card1 [--render /dev/dri/renderD128] [--connector HDMI-A-1] [--mode 1920x1080@60]
 *               [--copy cpu|gpu|direct] [--seconds 10] [--layers 6] [--static] [--crc-file /sys/kernel/debug/dri/1/crc]
 *
 *   cpu     render into a render-only GBM bo, glReadPixels into one of two KMS dumb buffers, page-flip        (AQ_SCANOUT_COPY=cpu)
 *   gpu     render into the render-only bo, GPU-copy (glBlitFramebuffer) into the dumb buffer imported as a renderbuffer (AQ_SCANOUT_COPY=gpu)
 *   direct  render straight into two GBM bos allocated with SCANOUT and a plane-accepted modifier, AddFB2WithModifiers, flip it
 *           (the kind-0xfe path; needs kernel patch 0402 and a contiguous/IOMMU-mappable nvmap dma-buf)
 *
 * --static draws one fixed test pattern (red/green/blue/white corner squares + gradient) and, when --crc-file names the display controller CRC
 * debugfs file (root; the Tegra DC "crc" file), prints its checksum, so a cpu/gpu run and a direct run of the same pattern can be compared
 * without a camera: equal checksum = the controller scanned out the same pixels. [INFERENCE] The legacy-DC checksum may be meaningless on nvdisplay.
 * The original CRTC state is restored on exit and on SIGINT/SIGTERM. CmaFree >= 256 MiB is enforced before every allocation.
 */
#include "common.h"
#include <signal.h>

static int W, H, FRAMES_SEC = 10, LAYERS = 6, STATIC_MODE;
static volatile sig_atomic_t g_stop;
static void on_sig(int s) { (void)s; g_stop = 1; }

static const char* VS = "#version 300 es\nuniform vec4 rect;\nout vec2 uv;\nvoid main(){ vec2 p = vec2((gl_VertexID & 1) != 0, (gl_VertexID & 2) != 0); uv = p; gl_Position = vec4((rect.xy + p * rect.zw) * 2.0 - 1.0, 0.0, 1.0); }\n";
static const char* FS_LAYER =
    "#version 300 es\nprecision mediump float;\nuniform sampler2D t;\nuniform float phase;\nin vec2 uv;\nout vec4 o;\n"
    "void main(){ vec4 a = vec4(0.0); for (int i = -1; i <= 1; ++i) for (int j = -1; j <= 1; ++j) a += texture(t, uv + vec2(float(i), float(j)) * 0.004 + phase * 0.01);"
    " o = vec4(a.rgb / 9.0, 0.35); }\n";
static const char* FS_FLAT = "#version 300 es\nprecision mediump float;\nuniform vec4 color;\nin vec2 uv;\nout vec4 o;\nvoid main(){ o = color; }\n";
static const char* FS_GRAD = "#version 300 es\nprecision mediump float;\nin vec2 uv;\nout vec4 o;\nvoid main(){ o = vec4(uv.x, uv.y, 0.25, 1.0); }\n";

static GLuint g_layer, g_flat, g_grad, g_tex;

static void quad(GLuint prog, float x, float y, float w, float h) {
    glUseProgram(prog);
    glUniform4f(glGetUniformLocation(prog, "rect"), x, y, w, h);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
}

static void flat(float x, float y, float w, float h, float r, float g, float b) {
    glUseProgram(g_flat);
    glUniform4f(glGetUniformLocation(g_flat, "color"), r, g, b, 1.f);
    quad(g_flat, x, y, w, h);
}

/* GL origin is bottom-left: y=0 is memory row 0 for an EGLImage-backed target (probe T5 measured that on the board). Memory top-left = red. */
static void draw_pattern(void) {
    glViewport(0, 0, W, H);
    glDisable(GL_BLEND);
    quad(g_grad, 0, 0, 1, 1);
    flat(0.00f, 0.00f, 0.08f, 0.12f, 1, 0, 0);   /* memory top-left: red */
    flat(0.92f, 0.00f, 0.08f, 0.12f, 0, 1, 0);   /* top-right: green */
    flat(0.00f, 0.88f, 0.08f, 0.12f, 0, 0, 1);   /* bottom-left: blue */
    flat(0.92f, 0.88f, 0.08f, 0.12f, 1, 1, 1);   /* bottom-right: white */
}

static void draw_animated(int frame) {
    glViewport(0, 0, W, H);
    glClearColor(0.1f, 0.12f, 0.15f, 1.f);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glUseProgram(g_layer);
    glBindTexture(GL_TEXTURE_2D, g_tex);
    glUniform1i(glGetUniformLocation(g_layer, "t"), 0);
    glUniform1f(glGetUniformLocation(g_layer, "phase"), (frame % 64) / 64.f);
    for (int l = 0; l < LAYERS; ++l)
        quad(g_layer, 0.02f * l, 0.02f * l, 1.f - 0.04f * l, 1.f - 0.04f * l);
    glDisable(GL_BLEND);
    /* a bar that sweeps horizontally: tearing or a missed flip is visible as a break in it */
    float x = (frame % 120) / 120.f;
    flat(x, 0.3f, 0.02f, 0.4f, 1, 1, 0);
}

static volatile int g_flipped;
static struct timespec g_flip_ts;
static void flip_handler(int fd, unsigned seq, unsigned sec, unsigned usec, void* data) {
    (void)fd; (void)seq; (void)data;
    g_flip_ts.tv_sec = sec;
    g_flip_ts.tv_nsec = (long)usec * 1000;
    g_flipped = 1;
}

static int cmpd(const void* a, const void* b) { double x = *(const double*)a, y = *(const double*)b; return (x > y) - (x < y); }

static void report(const char* name, double* v, int n) {
    if (n < 2) return;
    qsort(v, n, sizeof *v, cmpd);
    double s = 0;
    for (int i = 0; i < n; ++i) s += v[i];
    printf("[RESULT] %-12s avg %7.2f ms  p50 %7.2f  p95 %7.2f  max %7.2f  (%d frames)\n", name, s / n, v[n / 2], v[(int)(n * 0.95)], v[n - 1], n);
}

struct buf {
    struct dumb d;
    struct gbm_bo* bo;
    int bofd;
    uint32_t fb;
    EGLImageKHR img;
    GLuint rb, fbo;
};

static void plane_modifiers(int fd, uint64_t* out, int* n) {
    *n = 0;
    drmSetClientCap(fd, DRM_CLIENT_CAP_UNIVERSAL_PLANES, 1);
    drmModePlaneRes* pr = drmModeGetPlaneResources(fd);
    if (!pr) return;
    for (uint32_t i = 0; i < pr->count_planes && !*n; ++i) {
        drmModeObjectProperties* props = drmModeObjectGetProperties(fd, pr->planes[i], DRM_MODE_OBJECT_PLANE);
        uint64_t type = 99, blob = 0;
        for (uint32_t j = 0; props && j < props->count_props; ++j) {
            drmModePropertyRes* p = drmModeGetProperty(fd, props->props[j]);
            if (!strcmp(p->name, "type")) type = props->prop_values[j];
            else if (!strcmp(p->name, "IN_FORMATS")) blob = props->prop_values[j];
            drmModeFreeProperty(p);
        }
        if (type == DRM_PLANE_TYPE_PRIMARY && blob) {
            drmModePropertyBlobRes* b = drmModeGetPropertyBlob(fd, blob);
            if (b) {
                struct drm_format_modifier_blob* h = b->data;
                struct drm_format_modifier* m = (void*)((char*)h + h->modifiers_offset);
                uint32_t* fm = (void*)((char*)h + h->formats_offset);
                for (uint32_t f = 0; f < h->count_formats; ++f) {
                    if (fm[f] != DRM_FORMAT_XRGB8888) continue;
                    for (uint32_t k = 0; k < h->count_modifiers && *n < 64; ++k)
                        if (f >= m[k].offset && f < m[k].offset + 64 && (m[k].formats & (1ull << (f - m[k].offset))))
                            out[(*n)++] = m[k].modifier;
                }
                drmModeFreePropertyBlob(b);
            }
        }
        drmModeFreeObjectProperties(props);
    }
    drmModeFreePlaneResources(pr);
}

int main(int argc, char** argv) {
    const char *card = NULL, *render = "/dev/dri/renderD128", *conn_name = NULL, *copy = "cpu", *crc_file = NULL;
    int want_w = 0, want_h = 0, want_r = 0;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--card") && i + 1 < argc) card = argv[++i];
        else if (!strcmp(argv[i], "--render") && i + 1 < argc) render = argv[++i];
        else if (!strcmp(argv[i], "--connector") && i + 1 < argc) conn_name = argv[++i];
        else if (!strcmp(argv[i], "--mode") && i + 1 < argc) sscanf(argv[++i], "%dx%d@%d", &want_w, &want_h, &want_r);
        else if (!strcmp(argv[i], "--copy") && i + 1 < argc) copy = argv[++i];
        else if (!strcmp(argv[i], "--seconds") && i + 1 < argc) FRAMES_SEC = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--layers") && i + 1 < argc) LAYERS = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--static")) STATIC_MODE = 1;
        else if (!strcmp(argv[i], "--crc-file") && i + 1 < argc) crc_file = argv[++i];
    }
    const int cpu_mode = !strcmp(copy, "cpu"), gpu_mode = !strcmp(copy, "gpu"), direct = !strcmp(copy, "direct");
    if (!card || !(cpu_mode || gpu_mode || direct)) {
        fprintf(stderr, "usage: kms_present --card /dev/dri/cardN [--copy cpu|gpu|direct] ...\n");
        return 2;
    }
    signal(SIGINT, on_sig);
    signal(SIGTERM, on_sig);

    int cfd = open_node(card);
    if (cfd < 0) return 1;
    if (drmSetMaster(cfd) < 0) {
        FAIL("drmSetMaster failed (%s): stop SDDM/Hyprland first, this test needs the display to itself", strerror(errno));
        return 1;
    }

    drmModeRes* res = drmModeGetResources(cfd);
    drmModeConnector* conn = NULL;
    for (int i = 0; res && i < res->count_connectors; ++i) {
        drmModeConnector* c = drmModeGetConnector(cfd, res->connectors[i]);
        char nm[32];
        snprintf(nm, sizeof nm, "%s-%u", drmModeGetConnectorTypeName(c->connector_type), c->connector_type_id);
        if (c->connection == DRM_MODE_CONNECTED && (!conn_name || !strcmp(conn_name, nm))) { conn = c; INFO("connector %s id %u", nm, c->connector_id); break; }
        drmModeFreeConnector(c);
    }
    if (!conn || !conn->count_modes) { FAIL("no connected connector%s", conn_name ? " with that name" : ""); return 1; }
    drmModeModeInfo mode = conn->modes[0];
    for (int i = 0; i < conn->count_modes; ++i) {
        drmModeModeInfo* m = &conn->modes[i];
        if (want_w ? (m->hdisplay == want_w && m->vdisplay == want_h && (!want_r || (int)m->vrefresh == want_r)) : (m->type & DRM_MODE_TYPE_PREFERRED)) { mode = *m; break; }
    }
    W = mode.hdisplay; H = mode.vdisplay;
    INFO("mode %s %dx%d@%u clock %u kHz", mode.name, W, H, mode.vrefresh, mode.clock);

    uint32_t crtc_id = 0;
    drmModeEncoder* enc = conn->encoder_id ? drmModeGetEncoder(cfd, conn->encoder_id) : NULL;
    if (enc) crtc_id = enc->crtc_id;
    for (int i = 0; !crtc_id && res && i < res->count_crtcs && conn->count_encoders; ++i) {
        drmModeEncoder* e = drmModeGetEncoder(cfd, conn->encoders[0]);
        if (e && (e->possible_crtcs & (1u << i))) crtc_id = res->crtcs[i];
        drmModeFreeEncoder(e);
    }
    if (!crtc_id) { FAIL("no CRTC for the connector"); return 1; }
    drmModeCrtc* orig = drmModeGetCrtc(cfd, crtc_id);

    long mib = (long)W * H * 4 / 1048576 + 1;
    long need = (direct ? 2 : 3) * mib + 4;
    long cma0 = cma_free_mib();
    INFO("CmaFree %ld MiB, this run allocates about %ld MiB", cma0, need);
    if (!cma_guard(need, "scanout + render buffers")) return 1;

    egl_load_procs();
    int rfd = open_node(render);
    EGLDisplay dpy = egl_display_for_device(rfd, 1, NULL);
    EGLint maj, min;
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) { FAIL("no EGL display"); return 1; }
    EGLContext ctx = egl_make_context(dpy, 0);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) { FAIL("no GLES context"); return 1; }
    INFO("GL_RENDERER=%s", glGetString(GL_RENDERER));
    const char* glext = (const char*)glGetString(GL_EXTENSIONS);
    const GLenum rfmt = has_word(glext, "GL_EXT_read_format_bgra") ? GL_BGRA_EXT : GL_RGBA;
    g_layer = gl_program(VS, FS_LAYER);
    g_flat = gl_program(VS, FS_FLAT);
    g_grad = gl_program(VS, FS_GRAD);
    if (!g_layer || !g_flat || !g_grad) return 1;
    {
        uint32_t* t = malloc(512 * 512 * 4);
        for (int i = 0; i < 512 * 512; ++i) t[i] = 0xff000000u | (uint32_t)(i * 2654435761u >> 8);
        glGenTextures(1, &g_tex);
        glBindTexture(GL_TEXTURE_2D, g_tex);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 512, 512, 0, GL_RGBA, GL_UNSIGNED_BYTE, t);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_REPEAT);
        free(t);
    }

    struct gbm_device* gbm = gbm_create_device(rfd);
    if (!gbm) { FAIL("gbm_create_device(render node) failed"); return 1; }

    /* renderable, non-external, non-compressed XR24 modifiers from EGL; for direct also intersected with the plane */
    uint64_t rmods[64], pmods[64], useMods[64];
    int nr = 0, np = 0, nu = 0;
    {
        EGLint n = 0;
        P.QueryDmaBufModifiersEXT(dpy, DRM_FORMAT_XRGB8888, 0, NULL, NULL, &n);
        EGLuint64KHR* mm = calloc(n ? n : 1, sizeof *mm);
        EGLBoolean* ee = calloc(n ? n : 1, sizeof *ee);
        P.QueryDmaBufModifiersEXT(dpy, DRM_FORMAT_XRGB8888, n, mm, ee, &n);
        for (int i = 0; i < n && nr < 64; ++i)
            if (!ee[i] && mm[i] != DRM_FORMAT_MOD_INVALID && !(mod_is_nv_blocklinear(mm[i]) && ((mm[i] >> 23) & 7))) rmods[nr++] = mm[i];
        free(mm); free(ee);
    }
    plane_modifiers(cfd, pmods, &np);
    INFO("EGL renderable XR24 modifiers: %d; primary plane XR24 modifiers: %d", nr, np);
    for (int i = 0; i < np; ++i) INFO("  plane accepts %s", mod_str(pmods[i]));
    if (direct) {
        for (int i = 0; i < nr; ++i)
            for (int j = 0; j < np; ++j)
                if (rmods[i] == pmods[j]) useMods[nu++] = rmods[i];
        INFO("direct scanout modifier intersection: %d", nu);
        if (!nu) INFO("empty: the buffer is allocated modifier-less and its real modifier is queried (aquamarine bug #1, patch 0002)");
    } else {
        memcpy(useMods, rmods, nr * sizeof *rmods);
        nu = nr;
    }

    struct buf bufs[2];
    memset(bufs, 0, sizeof bufs);
    struct buf target; /* render-only target for cpu/gpu */
    memset(&target, 0, sizeof target);
    uint32_t gbmflags = GBM_BO_USE_RENDERING | (direct ? GBM_BO_USE_SCANOUT : 0);

    for (int i = 0; i < (direct ? 2 : 1); ++i) {
        struct buf* b = direct ? &bufs[i] : &target;
        b->bo = nu ? gbm_bo_create_with_modifiers2(gbm, W, H, GBM_FORMAT_XRGB8888, useMods, nu, gbmflags) : gbm_bo_create(gbm, W, H, GBM_FORMAT_XRGB8888, gbmflags);
        if (!b->bo) { FAIL("gbm bo allocation failed (%s mode)", copy); return 1; }
        b->bofd = gbm_bo_get_fd(b->bo);
        uint64_t m = gbm_bo_get_modifier(b->bo);
        INFO("%s bo %d: modifier %s stride %u", direct ? "scanout" : "render-only", i, mod_str(m), gbm_bo_get_stride(b->bo));
        b->img = egl_import_dmabuf(dpy, b->bofd, W, H, DRM_FORMAT_XRGB8888, gbm_bo_get_stride(b->bo), 0, m != DRM_FORMAT_MOD_INVALID, m);
        if (b->img == EGL_NO_IMAGE_KHR) { FAIL("eglCreateImage on the gbm bo failed (0x%x)", eglGetError()); return 1; }
        glGenRenderbuffers(1, &b->rb);
        glBindRenderbuffer(GL_RENDERBUFFER, b->rb);
        P.ImageTargetRenderbufferStorageOES(GL_RENDERBUFFER, (GLeglImageOES)b->img);
        glGenFramebuffers(1, &b->fbo);
        glBindFramebuffer(GL_FRAMEBUFFER, b->fbo);
        glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, b->rb);
        if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { FAIL("FBO on the gbm bo incomplete"); return 1; }
        if (direct) {
            uint32_t h = 0;
            if (drmPrimeFDToHandle(cfd, b->bofd, &h)) { FAIL("drmPrimeFDToHandle on tegra-drm refused the GL-allocated bo: %s", strerror(errno)); return 1; }
            uint32_t hs[4] = {h}, ps[4] = {gbm_bo_get_stride(b->bo)}, os[4] = {0};
            uint64_t ms[4] = {m};
            if (m != DRM_FORMAT_MOD_INVALID ? drmModeAddFB2WithModifiers(cfd, W, H, DRM_FORMAT_XRGB8888, hs, ps, os, ms, &b->fb, DRM_MODE_FB_MODIFIERS)
                                            : drmModeAddFB2(cfd, W, H, DRM_FORMAT_XRGB8888, hs, ps, os, &b->fb, 0)) {
                FAIL("AddFB2 of the GL-allocated bo (modifier %s) failed: %s", mod_str(m), strerror(errno));
                return 1;
            }
            PASS("direct: bo %d accepted as a framebuffer (fb %u, modifier %s)", i, b->fb, mod_str(m));
        }
    }
    if (!direct) {
        for (int i = 0; i < 2; ++i) {
            if (!cma_guard(mib, "dumb scanout buffer")) return 1;
            if (dumb_create(&bufs[i].d, cfd, W, H) < 0) { FAIL("dumb buffer %d", i); return 1; }
            uint32_t hs[4] = {bufs[i].d.handle}, ps[4] = {bufs[i].d.pitch}, os[4] = {0};
            if (drmModeAddFB2(cfd, W, H, DRM_FORMAT_XRGB8888, hs, ps, os, &bufs[i].fb, 0)) { FAIL("AddFB2 dumb: %s", strerror(errno)); return 1; }
            if (gpu_mode) {
                bufs[i].img = egl_import_dmabuf(dpy, bufs[i].d.prime_fd, W, H, DRM_FORMAT_XRGB8888, bufs[i].d.pitch, 0, 1, DRM_FORMAT_MOD_LINEAR);
                if (bufs[i].img == EGL_NO_IMAGE_KHR) { FAIL("gpu copy: EGL refuses the dumb LINEAR dma-buf (0x%x): use --copy cpu", eglGetError()); return 1; }
                glGenRenderbuffers(1, &bufs[i].rb);
                glBindRenderbuffer(GL_RENDERBUFFER, bufs[i].rb);
                P.ImageTargetRenderbufferStorageOES(GL_RENDERBUFFER, (GLeglImageOES)bufs[i].img);
                glGenFramebuffers(1, &bufs[i].fbo);
                glBindFramebuffer(GL_FRAMEBUFFER, bufs[i].fbo);
                glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, bufs[i].rb);
                if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { FAIL("gpu copy: dumb renderbuffer FBO incomplete: use --copy cpu"); return 1; }
            }
        }
    }

    /* first frame + modeset */
    int cur = 0;
    glBindFramebuffer(GL_FRAMEBUFFER, direct ? bufs[0].fbo : target.fbo);
    if (STATIC_MODE) draw_pattern(); else draw_animated(0);
    glFinish();
    if (!direct) {
        if (cpu_mode) {
            glPixelStorei(GL_PACK_ROW_LENGTH, bufs[0].d.pitch / 4);
            glReadPixels(0, 0, W, H, rfmt, GL_UNSIGNED_BYTE, bufs[0].d.map);
            glPixelStorei(GL_PACK_ROW_LENGTH, 0);
        } else {
            glBindFramebuffer(GL_READ_FRAMEBUFFER, target.fbo);
            glBindFramebuffer(GL_DRAW_FRAMEBUFFER, bufs[0].fbo);
            glBlitFramebuffer(0, 0, W, H, 0, 0, W, H, GL_COLOR_BUFFER_BIT, GL_NEAREST);
            glFinish();
        }
        if (STATIC_MODE) {
            uint32_t* p = bufs[0].d.map;
            uint32_t pit = bufs[0].d.pitch / 4;
            uint32_t tl = p[4 * pit + 4] & 0xffffff, tr = p[4 * pit + W - 5] & 0xffffff, bl = p[(H - 5) * pit + 4] & 0xffffff, br = p[(H - 5) * pit + W - 5] & 0xffffff;
            if (tl == 0xff0000 && tr == 0x00ff00 && bl == 0x0000ff && br == 0xffffff)
                PASS("scanout buffer memory orientation correct (TL red, TR green, BL blue, BR white)");
            else
                FAIL("scanout buffer memory corners TL %06x TR %06x BL %06x BR %06x (expected ff0000 00ff00 0000ff ffffff): flipped or wrong channel order", tl, tr, bl, br);
        }
    }
    if (drmModeSetCrtc(cfd, crtc_id, bufs[0].fb, 0, 0, &conn->connector_id, 1, &mode)) {
        FAIL("drmModeSetCrtc (modeset) failed: %s", strerror(errno));
        goto restore;
    }
    PASS("modeset with the first %s frame accepted", copy);

    {
        double* tr = calloc(100000, sizeof(double)), *tc = calloc(100000, sizeof(double)), *tw = calloc(100000, sizeof(double)), *ti = calloc(100000, sizeof(double));
        int n = 0, missed = 0;
        double period = 1000.0 / (mode.vrefresh ? mode.vrefresh : 60), last_flip = 0, t_start = now_ms(), cpu_start = cpu_ms();
        drmEventContext ev = {.version = 2, .page_flip_handler = flip_handler};
        while (!g_stop && now_ms() - t_start < FRAMES_SEC * 1000.0 && n < 100000) {
            if (!cma_guard(0, "frame loop")) break;
            int next = (cur + 1) % 2;
            double t0 = now_ms();
            glBindFramebuffer(GL_FRAMEBUFFER, direct ? bufs[next].fbo : target.fbo);
            if (STATIC_MODE) draw_pattern(); else draw_animated(n + 1);
            glFinish();
            double t1 = now_ms();
            if (!direct) {
                if (cpu_mode) {
                    glPixelStorei(GL_PACK_ROW_LENGTH, bufs[next].d.pitch / 4);
                    glReadPixels(0, 0, W, H, rfmt, GL_UNSIGNED_BYTE, bufs[next].d.map);
                    glPixelStorei(GL_PACK_ROW_LENGTH, 0);
                } else {
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, target.fbo);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, bufs[next].fbo);
                    glBlitFramebuffer(0, 0, W, H, 0, 0, W, H, GL_COLOR_BUFFER_BIT, GL_NEAREST);
                    glFinish();
                }
            }
            double t2 = now_ms();
            g_flipped = 0;
            if (drmModePageFlip(cfd, crtc_id, bufs[next].fb, DRM_MODE_PAGE_FLIP_EVENT, NULL)) { FAIL("page flip failed: %s", strerror(errno)); break; }
            struct pollfd pf = {.fd = cfd, .events = POLLIN};
            while (!g_flipped && !g_stop) {
                if (poll(&pf, 1, 500) <= 0) { FAIL("no flip event within 500 ms"); g_stop = 1; break; }
                drmHandleEvent(cfd, &ev);
            }
            double t3 = now_ms();
            double flip_ms = g_flip_ts.tv_sec * 1e3 + g_flip_ts.tv_nsec / 1e6;
            if (last_flip > 0) {
                ti[n] = flip_ms - last_flip;
                if (ti[n] > period * 1.5) missed++;
            }
            last_flip = flip_ms;
            tr[n] = t1 - t0; tc[n] = t2 - t1; tw[n] = t3 - t2; n++;
            cur = next;
        }
        double wall = now_ms() - t_start, cpu = cpu_ms() - cpu_start;
        INFO("%d frames in %.1f s = %.1f fps (display %u Hz), missed vblanks %d, process CPU %.0f%% of one core", n, wall / 1000, n / (wall / 1000), mode.vrefresh, missed, 100 * cpu / wall);
        report("render", tr, n);
        report("copy", tc, n);
        report("flip-wait", tw, n);
        report("flip-interval", ti + 1, n > 2 ? n - 1 : 0);
        if (missed * 20 > n) FAIL("more than 5%% of the flips missed their vblank"); else PASS("flip cadence holds (%d missed of %d)", missed, n);

        if (STATIC_MODE && crc_file) {
            FILE* f = fopen(crc_file, "r");
            if (!f) INFO("crc file %s: %s", crc_file, strerror(errno));
            else {
                char line[256] = "";
                if (fgets(line, sizeof line, f)) { line[strcspn(line, "\n")] = 0; printf("[RESULT] crc %s = %s (mode %s)\n", crc_file, line, copy); }
                fclose(f);
            }
        }
    }

restore:
    if (orig && orig->buffer_id && orig->mode_valid)
        drmModeSetCrtc(cfd, crtc_id, orig->buffer_id, orig->x, orig->y, &conn->connector_id, 1, &orig->mode);
    else
        drmModeSetCrtc(cfd, crtc_id, 0, 0, 0, NULL, 0, NULL);
    INFO("original CRTC state restored (fb %u)", orig ? orig->buffer_id : 0);
    for (int i = 0; i < 2; ++i) {
        if (bufs[i].fb) drmModeRmFB(cfd, bufs[i].fb);
        if (bufs[i].d.handle) dumb_destroy(&bufs[i].d);
    }
    drmDropMaster(cfd);
    long cma1 = cma_free_mib();
    INFO("CmaFree at end %ld MiB (delta %ld MiB)", cma1, cma1 - cma0);
    return 0;
}
