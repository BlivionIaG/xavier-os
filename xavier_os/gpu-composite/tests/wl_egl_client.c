/* wl_egl_client: G3 / C0 test client. A plain Wayland client (xdg-shell toplevel + wl_egl_window) that renders with GLES through
 * EGL_PLATFORM_WAYLAND (whatever EGL external platform libglvnd resolves: NVIDIA's egl-wayland, egl-wayland2, or Mesa) and presents
 * through the compositor. Ours, no NVIDIA code or headers.
 *
 *   wl_egl_client [-n frames=600] [-w 640] [-h 360] [-i swapinterval=1] [-x] [-v]
 *     -x   exit after the first presented frame was seen by the compositor (frame callback) + readback check
 *     -v   print every 60th frame time
 *
 * Picture: three vertical bars, pure red / green / blue (so a `grim` screenshot proves the client's colours reach the compositor
 * output) and a white line moving over the bars (so a frozen buffer shows up as a static grim). glClear + scissor only: no shaders.
 * Verdict lines start with [PASS]/[FAIL]/[INFO] like the other probes. Exit status: 0 = frames presented, 1 = failure, 2 = setup.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <wayland-client.h>
#include <wayland-egl.h>

#include "xdg-shell-client-protocol.h"

#define PASS(...) do { printf("[PASS] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define FAIL(...) do { printf("[FAIL] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define INFO(...) do { printf("[INFO] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

static double now_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static struct {
    struct wl_display *dpy;
    struct wl_registry *reg;
    struct wl_compositor *comp;
    struct xdg_wm_base *wm;
    struct wl_surface *surf;
    struct xdg_surface *xsurf;
    struct xdg_toplevel *top;
    struct wl_egl_window *win;
    int w, h, configured, closed;
    int has_dmabuf, dmabuf_ver, has_syncobj, has_eglstream, has_wl_drm, has_presentation;
} S = {.w = 640, .h = 360};

static void reg_global(void *d, struct wl_registry *r, uint32_t name, const char *iface, uint32_t ver) {
    (void)d;
    if (!strcmp(iface, "wl_compositor")) S.comp = wl_registry_bind(r, name, &wl_compositor_interface, ver < 4 ? ver : 4);
    else if (!strcmp(iface, "xdg_wm_base")) S.wm = wl_registry_bind(r, name, &xdg_wm_base_interface, 1);
    else if (!strcmp(iface, "zwp_linux_dmabuf_v1")) { S.has_dmabuf = 1; S.dmabuf_ver = ver; }
    else if (!strcmp(iface, "wp_linux_drm_syncobj_manager_v1")) S.has_syncobj = 1;
    else if (!strcmp(iface, "wl_eglstream_controller") || !strcmp(iface, "wl_eglstream_display")) S.has_eglstream = 1;
    else if (!strcmp(iface, "wl_drm")) S.has_wl_drm = 1;
    else if (!strcmp(iface, "wp_presentation")) S.has_presentation = 1;
}
static void reg_remove(void *d, struct wl_registry *r, uint32_t n) { (void)d; (void)r; (void)n; }
static const struct wl_registry_listener reg_l = {reg_global, reg_remove};

static void wm_ping(void *d, struct xdg_wm_base *wm, uint32_t serial) { (void)d; xdg_wm_base_pong(wm, serial); }
static const struct xdg_wm_base_listener wm_l = {wm_ping};

static void xs_configure(void *d, struct xdg_surface *xs, uint32_t serial) {
    (void)d;
    xdg_surface_ack_configure(xs, serial);
    S.configured = 1;
}
static const struct xdg_surface_listener xs_l = {xs_configure};

static void top_configure(void *d, struct xdg_toplevel *t, int32_t w, int32_t h, struct wl_array *st) {
    (void)d; (void)t; (void)st;
    if (w > 0 && h > 0 && (w != S.w || h != S.h)) {
        S.w = w; S.h = h;
        if (S.win) wl_egl_window_resize(S.win, w, h, 0, 0);
    }
}
static void top_close(void *d, struct xdg_toplevel *t) { (void)d; (void)t; S.closed = 1; }
static const struct xdg_toplevel_listener top_l = {top_configure, top_close, NULL, NULL};

static int frame_cb_seen;
static void frame_done(void *d, struct wl_callback *cb, uint32_t t) { (void)d; (void)t; frame_cb_seen++; wl_callback_destroy(cb); }
static const struct wl_callback_listener frame_l = {frame_done};

static const char *ext_missing(const char *list, const char *want) {
    return (list && strstr(list, want)) ? "yes" : "NO";
}

int main(int argc, char **argv) {
    int frames = 600, swap_interval = 1, exit_early = 0, verbose = 0, opt;
    while ((opt = getopt(argc, argv, "n:w:h:i:xv")) != -1) {
        switch (opt) {
        case 'n': frames = atoi(optarg); break;
        case 'w': S.w = atoi(optarg); break;
        case 'h': S.h = atoi(optarg); break;
        case 'i': swap_interval = atoi(optarg); break;
        case 'x': exit_early = 1; break;
        case 'v': verbose = 1; break;
        default: return 2;
        }
    }
    signal(SIGPIPE, SIG_IGN);

    S.dpy = wl_display_connect(NULL);
    if (!S.dpy) { FAIL("wl_display_connect: no Wayland compositor (WAYLAND_DISPLAY=%s)", getenv("WAYLAND_DISPLAY") ?: "unset"); return 2; }
    S.reg = wl_display_get_registry(S.dpy);
    wl_registry_add_listener(S.reg, &reg_l, NULL);
    wl_display_roundtrip(S.dpy);
    if (!S.comp || !S.wm) { FAIL("missing wl_compositor/xdg_wm_base"); return 2; }
    INFO("compositor globals: linux-dmabuf=%s(v%d) drm_syncobj=%s wl_drm=%s eglstream=%s presentation=%s",
         S.has_dmabuf ? "yes" : "NO", S.dmabuf_ver, S.has_syncobj ? "yes" : "no", S.has_wl_drm ? "yes" : "no",
         S.has_eglstream ? "yes" : "no", S.has_presentation ? "yes" : "no");
    xdg_wm_base_add_listener(S.wm, &wm_l, NULL);

    S.surf = wl_compositor_create_surface(S.comp);
    S.xsurf = xdg_wm_base_get_xdg_surface(S.wm, S.surf);
    xdg_surface_add_listener(S.xsurf, &xs_l, NULL);
    S.top = xdg_surface_get_toplevel(S.xsurf);
    xdg_toplevel_add_listener(S.top, &top_l, NULL);
    xdg_toplevel_set_title(S.top, "xavier-gl-client");
    xdg_toplevel_set_app_id(S.top, "xavier-gl-client");
    wl_surface_commit(S.surf);
    while (!S.configured) if (wl_display_dispatch(S.dpy) < 0) { FAIL("dispatch before configure: %s", strerror(errno)); return 2; }

    /* ---- EGL on the Wayland platform ---- */
    PFNEGLGETPLATFORMDISPLAYEXTPROC getPlatformDisplay = (void *)eglGetProcAddress("eglGetPlatformDisplayEXT");
    const char *cext = eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS);
    INFO("EGL client extensions: platform_wayland=%s platform_base=%s", ext_missing(cext, "EGL_EXT_platform_wayland"),
         ext_missing(cext, "EGL_EXT_platform_base"));
    EGLDisplay edpy = EGL_NO_DISPLAY;
    if (getPlatformDisplay) edpy = getPlatformDisplay(EGL_PLATFORM_WAYLAND_EXT, S.dpy, NULL);
    if (edpy == EGL_NO_DISPLAY) { FAIL("eglGetPlatformDisplay(EGL_PLATFORM_WAYLAND_EXT) = EGL_NO_DISPLAY (no external platform accepted the wl_display)"); return 2; }
    EGLint maj, min;
    if (!eglInitialize(edpy, &maj, &min)) { FAIL("eglInitialize failed 0x%x", eglGetError()); return 2; }
    INFO("EGL %d.%d vendor=\"%s\" version=\"%s\"", maj, min, eglQueryString(edpy, EGL_VENDOR), eglQueryString(edpy, EGL_VERSION));
    const char *dext = eglQueryString(edpy, EGL_EXTENSIONS);
    INFO("EGL display extensions: native_fence_sync=%s image_dma_buf_import_modifiers=%s", ext_missing(dext, "EGL_ANDROID_native_fence_sync"),
         ext_missing(dext, "EGL_EXT_image_dma_buf_import_modifiers"));
    eglBindAPI(EGL_OPENGL_ES_API);

    const EGLint cfg_attr[] = {EGL_SURFACE_TYPE, EGL_WINDOW_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8,
                               EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE};
    EGLConfig cfg;
    EGLint ncfg = 0;
    if (!eglChooseConfig(edpy, cfg_attr, &cfg, 1, &ncfg) || ncfg < 1) { FAIL("eglChooseConfig: no RGBA8 window ES2 config (0x%x)", eglGetError()); return 2; }
    const EGLint ctx_attr[] = {EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE};
    EGLContext ctx = eglCreateContext(edpy, cfg, EGL_NO_CONTEXT, ctx_attr);
    if (ctx == EGL_NO_CONTEXT) { FAIL("eglCreateContext 0x%x", eglGetError()); return 2; }
    S.win = wl_egl_window_create(S.surf, S.w, S.h);
    PFNEGLCREATEPLATFORMWINDOWSURFACEEXTPROC createWin = (void *)eglGetProcAddress("eglCreatePlatformWindowSurfaceEXT");
    EGLSurface esurf = createWin ? createWin(edpy, cfg, S.win, NULL) : eglCreateWindowSurface(edpy, cfg, (EGLNativeWindowType)S.win, NULL);
    if (esurf == EGL_NO_SURFACE) { FAIL("create window surface 0x%x", eglGetError()); return 2; }
    if (!eglMakeCurrent(edpy, esurf, esurf, ctx)) { FAIL("eglMakeCurrent 0x%x", eglGetError()); return 2; }
    eglSwapInterval(edpy, swap_interval);
    INFO("GL_VENDOR=\"%s\" GL_RENDERER=\"%s\" GL_VERSION=\"%s\"", glGetString(GL_VENDOR), glGetString(GL_RENDERER), glGetString(GL_VERSION));
    const char *rend = (const char *)glGetString(GL_RENDERER);
    int on_gpu = rend && (strstr(rend, "NVIDIA") || strstr(rend, "Tegra") || strstr(rend, "nvgpu"));
    if (on_gpu) PASS("client renders on the GPU: %s", rend);
    else FAIL("client renders on the CPU/other: %s", rend ? rend : "(null)");

    /* ---- frame loop ---- */
    double t0 = now_ms(), tmax = 0, tsum = 0, tprev = t0;
    int presented = 0, bad_readback = 0;
    for (int f = 0; f < frames && !S.closed; f++) {
        int w = S.w, h = S.h;
        glViewport(0, 0, w, h);
        glEnable(GL_SCISSOR_TEST);
        glScissor(0, 0, w, h);
        glClearColor(0.f, 0.f, 0.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);
        const float bars[3][3] = {{1, 0, 0}, {0, 1, 0}, {0, 0, 1}};
        for (int b = 0; b < 3; b++) {
            glScissor(b * w / 3, 0, w / 3, h);
            glClearColor(bars[b][0], bars[b][1], bars[b][2], 1.f);
            glClear(GL_COLOR_BUFFER_BIT);
        }
        int lx = (f * 7) % (w - 4);
        glScissor(lx, 0, 4, h);
        glClearColor(1.f, 1.f, 1.f, 1.f);
        glClear(GL_COLOR_BUFFER_BIT);

        if (f == 0 || f == frames - 1) {
            uint8_t px[3][4];
            int ok = 1;
            for (int b = 0; b < 3; b++) {
                int x = b * w / 3 + w / 6;
                if (x >= lx && x < lx + 4) x += 8; /* the white line may cross the probe point */
                glReadPixels(x, h / 2, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px[b]);
                int want[3] = {b == 0 ? 255 : 0, b == 1 ? 255 : 0, b == 2 ? 255 : 0};
                if (px[b][0] != want[0] || px[b][1] != want[1] || px[b][2] != want[2]) ok = 0;
            }
            if (ok) PASS("frame %d GL readback: bars are pure R/G/B", f);
            else { FAIL("frame %d GL readback: %u,%u,%u / %u,%u,%u / %u,%u,%u", f, px[0][0], px[0][1], px[0][2], px[1][0], px[1][1], px[1][2], px[2][0], px[2][1], px[2][2]); bad_readback++; }
        }

        struct wl_callback *cb = wl_surface_frame(S.surf);
        wl_callback_add_listener(cb, &frame_l, NULL);
        double ts = now_ms();
        if (!eglSwapBuffers(edpy, esurf)) { FAIL("eglSwapBuffers failed 0x%x at frame %d", eglGetError(), f); return 1; }
        double dt = now_ms() - ts;
        tsum += dt;
        if (dt > tmax) tmax = dt;
        presented++;
        wl_display_dispatch_pending(S.dpy);
        /* keep the connection serviced even when eglSwapBuffers returns at once */
        struct pollfd pf = {.fd = wl_display_get_fd(S.dpy), .events = POLLIN};
        wl_display_flush(S.dpy);
        if (poll(&pf, 1, 0) > 0) wl_display_dispatch(S.dpy);
        if (verbose && f % 60 == 0) { double n = now_ms(); INFO("frame %d swap %.2f ms, frame interval %.2f ms, callbacks %d", f, dt, n - tprev, frame_cb_seen); tprev = n; }
        if (exit_early && frame_cb_seen > 0) break;
    }
    double total = now_ms() - t0;
    INFO("presented %d frames in %.0f ms = %.1f fps, eglSwapBuffers avg %.2f ms max %.2f ms, compositor frame callbacks %d",
         presented, total, presented * 1e3 / total, presented ? tsum / presented : 0., tmax, frame_cb_seen);
    if (frame_cb_seen > 0) PASS("the compositor completed %d frame callbacks (it consumed the client's buffers)", frame_cb_seen);
    else FAIL("no frame callback ever arrived: the compositor did not present the client's buffers");

    eglMakeCurrent(edpy, EGL_NO_SURFACE, EGL_NO_SURFACE, EGL_NO_CONTEXT);
    eglDestroySurface(edpy, esurf);
    wl_egl_window_destroy(S.win);
    eglDestroyContext(edpy, ctx);
    eglTerminate(edpy);
    return (on_gpu && presented > 0 && frame_cb_seen > 0 && !bad_readback) ? 0 : 1;
}
