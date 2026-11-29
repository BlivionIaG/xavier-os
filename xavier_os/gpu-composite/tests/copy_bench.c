/* G0.2 copy_bench: what does one composited frame cost on this GPU, and what does each way of getting it to scanout memory cost?
 *
 *   copy_bench [--render /dev/dri/renderD128] [--card /dev/dri/card1] [--size 1920x1080] [--frames 120] [--layers 6] [--damage-pct 5]
 *
 * No DRM master needed (dumb buffers are created on the card node and never scanned out). The compositor frame is emulated by N full-screen
 * alpha-blended, 9-tap-filtered layers (Hyprland blur/shadow class cost) into a render-only buffer that is allocated like aquamarine's
 * scanout-copy swapchain buffer (GBM bo with a renderable modifier, imported as a renderbuffer), falling back to a plain GL renderbuffer.
 *
 *   R   render (glFinish'd)                              what the GPU pays per frame
 *   C1  glReadPixels -> malloc'd memory                  lower bound for any CPU readback
 *   C2  glReadPixels -> mmap'd KMS dumb buffer           aquamarine AQ_SCANOUT_COPY=cpu (what the patched blit() does)
 *   C3  GPU draw into the dumb buffer imported as a renderbuffer, fence-waited   AQ_SCANOUT_COPY=gpu / auto
 *   C4  C2 limited to a damage band (--damage-pct of the rows)                   the stage-2 damage-limited copy
 * Output: per method avg / p50 / p95 / max ms, CPU ms per frame, MB/s. At 60 Hz the whole frame budget is 16.67 ms.
 */
#include "common.h"

static int W = 1920, H = 1080, FRAMES = 120, LAYERS = 6, DAMAGE_PCT = 5;

static int cmpd(const void* a, const void* b) { double x = *(const double*)a, y = *(const double*)b; return (x > y) - (x < y); }

struct stat_acc { double* v; int n; double cpu0, wall0; };

static void stat_begin(struct stat_acc* s) { s->v = calloc(FRAMES, sizeof(double)); s->n = 0; s->cpu0 = cpu_ms(); s->wall0 = now_ms(); }

static void stat_end(struct stat_acc* s, const char* name, double bytes_per_frame) {
    double cpu = cpu_ms() - s->cpu0, wall = now_ms() - s->wall0;
    qsort(s->v, s->n, sizeof(double), cmpd);
    double sum = 0;
    for (int i = 0; i < s->n; ++i)
        sum += s->v[i];
    double avg = sum / s->n;
    printf("[RESULT] %-4s %-44s avg %7.2f ms  p50 %7.2f  p95 %7.2f  max %7.2f  cpu %7.2f ms/frame  %7.1f MB/s  (%dx%d, %d frames)\n", name[0] ? name : "?", "", avg,
           s->v[s->n / 2], s->v[(int)(s->n * 0.95)], s->v[s->n - 1], cpu / s->n, bytes_per_frame > 0 ? bytes_per_frame / (avg / 1000.0) / 1048576.0 : 0.0, W, H, s->n);
    (void)wall;
    free(s->v);
}

static const char* VS = "#version 300 es\nuniform vec4 rect;\nout vec2 uv;\nvoid main(){ vec2 p = vec2((gl_VertexID & 1) != 0, (gl_VertexID & 2) != 0); uv = p; gl_Position = vec4((rect.xy + p * rect.zw) * 2.0 - 1.0, 0.0, 1.0); }\n";
static const char* FS_LAYER =
    "#version 300 es\nprecision mediump float;\nuniform sampler2D t;\nuniform float phase;\nin vec2 uv;\nout vec4 o;\n"
    "void main(){ vec4 a = vec4(0.0); for (int i = -1; i <= 1; ++i) for (int j = -1; j <= 1; ++j) a += texture(t, uv + vec2(float(i), float(j)) * 0.004 + phase * 0.01);"
    " o = vec4(a.rgb / 9.0, 0.35); }\n";
static const char* FS_COPY = "#version 300 es\nprecision mediump float;\nuniform sampler2D t;\nin vec2 uv;\nout vec4 o;\nvoid main(){ o = texture(t, uv); }\n";

static void render_frame(GLuint prog, GLuint tex, int frame) {
    glViewport(0, 0, W, H);
    glClearColor(0.1f, 0.12f, 0.15f, 1.f);
    glClear(GL_COLOR_BUFFER_BIT);
    glEnable(GL_BLEND);
    glBlendFunc(GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA);
    glUseProgram(prog);
    glBindTexture(GL_TEXTURE_2D, tex);
    glUniform1i(glGetUniformLocation(prog, "t"), 0);
    glUniform1f(glGetUniformLocation(prog, "phase"), (frame % 64) / 64.f);
    for (int l = 0; l < LAYERS; ++l) {
        float x = 0.02f * l + 0.001f * (frame % 100), y = 0.02f * l;
        glUniform4f(glGetUniformLocation(prog, "rect"), x, y, 1.f - 0.04f * l, 1.f - 0.04f * l);
        glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);
    }
    glDisable(GL_BLEND);
}

int main(int argc, char** argv) {
    const char *render = "/dev/dri/renderD128", *card = NULL;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--render") && i + 1 < argc) render = argv[++i];
        else if (!strcmp(argv[i], "--card") && i + 1 < argc) card = argv[++i];
        else if (!strcmp(argv[i], "--size") && i + 1 < argc) sscanf(argv[++i], "%dx%d", &W, &H);
        else if (!strcmp(argv[i], "--frames") && i + 1 < argc) FRAMES = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--layers") && i + 1 < argc) LAYERS = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--damage-pct") && i + 1 < argc) DAMAGE_PCT = atoi(argv[++i]);
    }
    if (W < 64 || H < 64 || W > 3840 || H > 2160 || FRAMES < 4 || FRAMES > 2000) { FAIL("bad --size/--frames"); return 1; }

    long cma0 = cma_free_mib();
    long need = (long)W * H * 4 / 1048576 + 2;
    INFO("CmaFree at start %ld MiB; one %dx%d XR24 buffer = %ld MiB", cma0, W, H, need - 2);
    egl_load_procs();
    int rfd = open_node(render);
    if (rfd < 0) return 1;
    int cfd = card ? open_node(card) : -1;

    EGLDisplay dpy = egl_display_for_device(rfd, 1, NULL);
    EGLint maj, min;
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) { FAIL("no EGL display"); return 1; }
    EGLContext ctx = egl_make_context(dpy, 0);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) { FAIL("no GLES context"); return 1; }
    INFO("GL_RENDERER=%s", glGetString(GL_RENDERER));
    const char* glext = (const char*)glGetString(GL_EXTENSIONS);
    const int has_bgra = has_word(glext, "GL_EXT_read_format_bgra");
    const GLenum rfmt = has_bgra ? GL_BGRA_EXT : GL_RGBA;
    INFO("readback format: %s", has_bgra ? "GL_BGRA_EXT (matches XRGB8888 memory order)" : "GL_RGBA (needs a CPU swizzle: slower than reported)");

    GLuint prog = gl_program(VS, FS_LAYER), pcopy = gl_program(VS, FS_COPY);
    if (!prog || !pcopy) return 1;

    /* a texture to filter: 512x512 noise-ish pattern */
    GLuint tex;
    {
        uint32_t* t = malloc(512 * 512 * 4);
        for (int i = 0; i < 512 * 512; ++i) t[i] = 0xff000000u | (uint32_t)(i * 2654435761u >> 8);
        glGenTextures(1, &tex);
        glBindTexture(GL_TEXTURE_2D, tex);
        glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, 512, 512, 0, GL_RGBA, GL_UNSIGNED_BYTE, t);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_S, GL_REPEAT);
        glTexParameteri(GL_TEXTURE_2D, GL_TEXTURE_WRAP_T, GL_REPEAT);
        free(t);
    }

    /* render target: GBM bo with a renderable, non-compressed modifier (what the patched aquamarine allocates), else a plain renderbuffer */
    GLuint fbo, rb;
    glGenFramebuffers(1, &fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glGenRenderbuffers(1, &rb);
    glBindRenderbuffer(GL_RENDERBUFFER, rb);
    int used_gbm = 0;
    struct gbm_device* gbm = gbm_create_device(rfd);
    if (gbm && cma_guard(need, "render target")) {
        uint64_t mods[64];
        int nm = 0;
        EGLint n = 0;
        if (P.QueryDmaBufModifiersEXT) {
            P.QueryDmaBufModifiersEXT(dpy, DRM_FORMAT_XRGB8888, 0, NULL, NULL, &n);
            EGLuint64KHR* mm = calloc(n ? n : 1, sizeof *mm);
            EGLBoolean* ee = calloc(n ? n : 1, sizeof *ee);
            P.QueryDmaBufModifiersEXT(dpy, DRM_FORMAT_XRGB8888, n, mm, ee, &n);
            for (int i = 0; i < n && nm < 64; ++i)
                if (!ee[i] && mm[i] != DRM_FORMAT_MOD_INVALID && !(mod_is_nv_blocklinear(mm[i]) && ((mm[i] >> 23) & 7)))
                    mods[nm++] = mm[i];
            free(mm);
            free(ee);
        }
        struct gbm_bo* bo = nm ? gbm_bo_create_with_modifiers2(gbm, W, H, GBM_FORMAT_XRGB8888, mods, nm, GBM_BO_USE_RENDERING) : gbm_bo_create(gbm, W, H, GBM_FORMAT_XRGB8888, GBM_BO_USE_RENDERING);
        if (bo) {
            int fd = gbm_bo_get_fd(bo);
            uint64_t m = gbm_bo_get_modifier(bo);
            EGLImageKHR img = egl_import_dmabuf(dpy, fd, W, H, DRM_FORMAT_XRGB8888, gbm_bo_get_stride(bo), 0, m != DRM_FORMAT_MOD_INVALID, m);
            if (img != EGL_NO_IMAGE_KHR) {
                P.ImageTargetRenderbufferStorageOES(GL_RENDERBUFFER, (GLeglImageOES)img);
                if (glGetError() == GL_NO_ERROR) {
                    used_gbm = 1;
                    INFO("render target: GBM bo, modifier %s, stride %u", mod_str(m), gbm_bo_get_stride(bo));
                }
            } else
                INFO("render target: GBM bo import failed (egl 0x%x)", eglGetError());
        } else
            INFO("render target: GBM bo allocation failed");
    }
    if (!used_gbm) {
        glRenderbufferStorage(GL_RENDERBUFFER, GL_RGBA8, W, H);
        INFO("render target: plain GL renderbuffer (GBM path unavailable)");
    }
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) { FAIL("render target FBO incomplete"); return 1; }

    struct stat_acc st;

    /* R: render only */
    stat_begin(&st);
    for (int f = 0; f < FRAMES; ++f) {
        double t0 = now_ms();
        render_frame(prog, tex, f);
        glFinish();
        st.v[st.n++] = now_ms() - t0;
    }
    stat_end(&st, "R", 0);
    gl_err("render");

    /* C1 */
    uint8_t* mem = malloc((size_t)W * H * 4);
    stat_begin(&st);
    for (int f = 0; f < FRAMES; ++f) {
        render_frame(prog, tex, f);
        glFinish();
        double t0 = now_ms();
        glReadPixels(0, 0, W, H, rfmt, GL_UNSIGNED_BYTE, mem);
        st.v[st.n++] = now_ms() - t0;
    }
    stat_end(&st, "C1", (double)W * H * 4);
    gl_err("C1");

    struct dumb d;
    memset(&d, 0, sizeof d);
    if (cfd < 0 || !cma_guard(need, "dumb buffer") || dumb_create(&d, cfd, W, H) < 0) {
        SKIP("C2/C3/C4 need --card and CMA headroom for one dumb buffer");
    } else {
        /* C2: full readback into the mapping (pitch may exceed W*4) */
        glPixelStorei(GL_PACK_ROW_LENGTH, d.pitch / 4);
        stat_begin(&st);
        for (int f = 0; f < FRAMES; ++f) {
            render_frame(prog, tex, f);
            glFinish();
            double t0 = now_ms();
            glReadPixels(0, 0, W, H, rfmt, GL_UNSIGNED_BYTE, d.map);
            st.v[st.n++] = now_ms() - t0;
        }
        stat_end(&st, "C2", (double)W * H * 4);
        gl_err("C2");

        /* C4: damage band */
        int rows = H * DAMAGE_PCT / 100;
        if (rows < 1) rows = 1;
        stat_begin(&st);
        for (int f = 0; f < FRAMES; ++f) {
            render_frame(prog, tex, f);
            glFinish();
            int y0 = (f * 7) % (H - rows);
            double t0 = now_ms();
            glPixelStorei(GL_PACK_SKIP_ROWS, y0);
            glReadPixels(0, y0, W, rows, rfmt, GL_UNSIGNED_BYTE, d.map);
            glPixelStorei(GL_PACK_SKIP_ROWS, 0);
            st.v[st.n++] = now_ms() - t0;
        }
        stat_end(&st, "C4", (double)W * rows * 4);
        gl_err("C4");
        glPixelStorei(GL_PACK_ROW_LENGTH, 0);

        /* C3: draw into the dumb buffer imported as a renderbuffer (explicit LINEAR, as in aquamarine's GPU blit) */
        EGLImageKHR img = egl_import_dmabuf(dpy, d.prime_fd, W, H, DRM_FORMAT_XRGB8888, d.pitch, 0, 1, DRM_FORMAT_MOD_LINEAR);
        if (img == EGL_NO_IMAGE_KHR) {
            SKIP("C3: EGL refuses the dumb LINEAR dma-buf (egl error 0x%x): AQ_SCANOUT_COPY=auto falls back to C2", eglGetError());
        } else {
            GLuint rb2, fbo2, srcTex;
            glGenRenderbuffers(1, &rb2);
            glBindRenderbuffer(GL_RENDERBUFFER, rb2);
            P.ImageTargetRenderbufferStorageOES(GL_RENDERBUFFER, (GLeglImageOES)img);
            glGenFramebuffers(1, &fbo2);
            glBindFramebuffer(GL_FRAMEBUFFER, fbo2);
            glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb2);
            GLenum fs = glCheckFramebufferStatus(GL_FRAMEBUFFER);
            if (fs != GL_FRAMEBUFFER_COMPLETE) {
                SKIP("C3: dumb LINEAR renderbuffer FBO status 0x%x: falls back to C2", fs);
            } else {
                /* source = the render target as a texture: import the same bo again would be needed; use the rb copy via glBlitFramebuffer instead */
                (void)srcTex;
                glBindFramebuffer(GL_FRAMEBUFFER, fbo);
                stat_begin(&st);
                for (int f = 0; f < FRAMES; ++f) {
                    glBindFramebuffer(GL_FRAMEBUFFER, fbo);
                    render_frame(prog, tex, f);
                    glFinish();
                    double t0 = now_ms();
                    glBindFramebuffer(GL_READ_FRAMEBUFFER, fbo);
                    glBindFramebuffer(GL_DRAW_FRAMEBUFFER, fbo2);
                    glBlitFramebuffer(0, 0, W, H, 0, 0, W, H, GL_COLOR_BUFFER_BIT, GL_NEAREST);
                    glFinish();
                    st.v[st.n++] = now_ms() - t0;
                }
                stat_end(&st, "C3", (double)W * H * 4);
                if (gl_err("C3"))
                    FAIL("C3 raised GL errors: the GPU path into dumb memory is not usable");
                else
                    PASS("C3 completed without GL errors (verify memory content with dmabuf_probe T4/T5 before trusting the timing)");
            }
            P.DestroyImageKHR(dpy, img);
        }
        dumb_destroy(&d);
    }
    long cma1 = cma_free_mib();
    INFO("CmaFree at end %ld MiB (delta %ld MiB)", cma1, cma1 - cma0);
    free(mem);
    return 0;
}
