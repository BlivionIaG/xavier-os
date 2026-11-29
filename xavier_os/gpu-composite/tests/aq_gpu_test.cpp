// G1 aq_gpu_test: the smallest possible "compositor" on top of libaquamarine. No Wayland, no Hyprland, no input: it takes the DRM backend,
// enables the first output, and every `frame` event renders a GLES animation into the output swapchain buffer (imported as a renderbuffer,
// exactly what Hyprland's CGLRenderbuffer does) and commits it. Whatever aquamarine does to get that buffer to the plane (direct scanout of a
// GBM buffer, or the AQ_SCANOUT_COPY blit into a dumb buffer) is what runs here, so this isolates aquamarine + NVIDIA EGL/GBM from Hyprland.
//
//   aq_gpu_test [--frames 600] [--explicit-fence]
//
// Environment (see README): AQ_DRM_DEVICES=/dev/dri/by-path/platform-13e00000.host1x-card, AQ_SCANOUT_COPY=off|auto|cpu|gpu, AQ_TRACE=1,
// the private NVIDIA EGL/GBM env from session/env.sh. Needs a seat and DRM master: stop SDDM, run through seatd-launch (see run-phase2.sh).
// Prints [PASS]/[FAIL]/[INFO]/[RESULT] lines like the C probes. Compile-only verified in phase 1 (never run on the board).
#include <aquamarine/backend/Backend.hpp>
#include <aquamarine/backend/DRM.hpp>
#include <aquamarine/output/Output.hpp>
#include <aquamarine/buffer/Buffer.hpp>
#include <aquamarine/allocator/Swapchain.hpp>

#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES3/gl32.h>
#include <GLES2/gl2ext.h>
#include <xf86drm.h>
#include <drm_fourcc.h>
#include <unistd.h>
#include <poll.h>
#include <signal.h>
#include <time.h>
#include <algorithm>
#include <chrono>
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <string>
#include <vector>

using namespace Hyprutils::Memory;
using namespace Hyprutils::Signal;
#define SP CSharedPointer

static volatile sig_atomic_t g_stop = 0;
static int                   g_frames = 600, g_done = 0, g_failed = 0;
static bool                  g_explicitFence = false;
static double                g_logBase = 0;

static double nowMs() {
    timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

static long cmaFreeMiB() {
    std::ifstream f("/proc/meminfo");
    std::string   line;
    while (std::getline(f, line)) {
        long kb = 0;
        if (sscanf(line.c_str(), "CmaFree: %ld kB", &kb) == 1)
            return kb / 1024;
    }
    return -1;
}

static void aqLog(Aquamarine::eBackendLogLevel level, std::string msg) {
    static const char* NAMES[] = {"TRACE", "DEBUG", "WARNING", "ERROR", "CRITICAL"};
    if (level >= Aquamarine::AQ_LOG_WARNING || getenv("AQ_TRACE"))
        std::cout << "[AQ " << NAMES[level] << "] " << msg << "\n";
}

// ---- GL side ----
static EGLDisplay                                dpy = EGL_NO_DISPLAY;
static EGLContext                                ctx = EGL_NO_CONTEXT;
static PFNEGLCREATEIMAGEKHRPROC                  pCreateImage;
static PFNEGLDESTROYIMAGEKHRPROC                 pDestroyImage;
static PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC pTargetRbo;
static PFNEGLCREATESYNCKHRPROC                   pCreateSync;
static PFNEGLDESTROYSYNCKHRPROC                  pDestroySync;
static PFNEGLDUPNATIVEFENCEFDANDROIDPROC         pDupFence;
static GLuint                                    prog, tex;

struct STarget {
    EGLImageKHR img = nullptr;
    GLuint      rbo = 0, fbo = 0;
};
static std::map<Aquamarine::IBuffer*, STarget> targets;

static bool deviceMatches(int fd, const char* name) {
    if (!name)
        return false;
    drmDevice* dev = nullptr;
    if (drmGetDevice(fd, &dev) < 0)
        return false;
    bool hit = false;
    for (int i = 0; i < DRM_NODE_MAX; ++i)
        if ((dev->available_nodes & (1 << i)) && !strcmp(dev->nodes[i], name))
            hit = true;
    drmFreeDevice(&dev);
    return hit;
}

static GLuint compile(GLenum type, const char* src) {
    GLuint s = glCreateShader(type);
    glShaderSource(s, 1, &src, nullptr);
    glCompileShader(s);
    GLint ok = 0;
    glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
    if (!ok) {
        char log[512];
        glGetShaderInfoLog(s, sizeof log, nullptr, log);
        std::cout << "[FAIL] shader: " << log << "\n";
        return 0;
    }
    return s;
}

static bool initGL(int drmFD) {
    auto pQueryDevices      = (PFNEGLQUERYDEVICESEXTPROC)eglGetProcAddress("eglQueryDevicesEXT");
    auto pQueryDeviceString = (PFNEGLQUERYDEVICESTRINGEXTPROC)eglGetProcAddress("eglQueryDeviceStringEXT");
    auto pGetPlatformDisplay = (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
    pCreateImage  = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
    pDestroyImage = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
    pTargetRbo    = (PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC)eglGetProcAddress("glEGLImageTargetRenderbufferStorageOES");
    pCreateSync   = (PFNEGLCREATESYNCKHRPROC)eglGetProcAddress("eglCreateSyncKHR");
    pDestroySync  = (PFNEGLDESTROYSYNCKHRPROC)eglGetProcAddress("eglDestroySyncKHR");
    pDupFence     = (PFNEGLDUPNATIVEFENCEFDANDROIDPROC)eglGetProcAddress("eglDupNativeFenceFDANDROID");
    if (!pQueryDevices || !pQueryDeviceString || !pGetPlatformDisplay || !pCreateImage || !pTargetRbo) {
        std::cout << "[FAIL] EGL device platform / dma-buf import entry points missing\n";
        return false;
    }

    EGLint n = 0;
    pQueryDevices(0, nullptr, &n);
    std::vector<EGLDeviceEXT> devs(n > 0 ? n : 1);
    pQueryDevices(n, devs.data(), &n);
    EGLDeviceEXT pick = EGL_NO_DEVICE_EXT;
    for (int i = 0; i < n; ++i) {
        const char* f = pQueryDeviceString(devs[i], EGL_DRM_DEVICE_FILE_EXT);
        const char* r = pQueryDeviceString(devs[i], 0x3377 /* EGL_DRM_RENDER_NODE_FILE_EXT */);
        if (deviceMatches(drmFD, f) || deviceMatches(drmFD, r)) {
            pick = devs[i];
            break;
        }
    }
    if (pick == EGL_NO_DEVICE_EXT) {
        std::cout << "[FAIL] no EGL device names a node of the DRM device (same condition as aquamarine's 'no matching devices found')\n";
        return false;
    }
    dpy = pGetPlatformDisplay(EGL_PLATFORM_DEVICE_EXT, pick, nullptr);
    EGLint maj, min;
    if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) {
        std::cout << "[FAIL] EGL display init failed\n";
        return false;
    }
    eglBindAPI(EGL_OPENGL_ES_API);
    const EGLint attrs[] = {EGL_CONTEXT_MAJOR_VERSION, 3, EGL_CONTEXT_MINOR_VERSION, 0, EGL_NONE};
    ctx                  = eglCreateContext(dpy, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, attrs);
    if (ctx == EGL_NO_CONTEXT || !eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) {
        std::cout << "[FAIL] GLES context\n";
        return false;
    }
    std::cout << "[INFO] GL_RENDERER=" << glGetString(GL_RENDERER) << " GL_VERSION=" << glGetString(GL_VERSION) << "\n";

    const char* vs = "#version 300 es\nout vec2 uv;\nvoid main(){ vec2 p = vec2((gl_VertexID & 1) != 0, (gl_VertexID & 2) != 0); uv = p; gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0); }\n";
    const char* fs = "#version 300 es\nprecision mediump float;\nuniform float t;\nin vec2 uv;\nout vec4 o;\n"
                     "void main(){ float bar = step(abs(uv.x - fract(t)), 0.01); o = vec4(uv.x * 0.8 + bar, uv.y * 0.6 + bar, 0.3 + 0.3 * sin(t * 6.28), 1.0); }\n";
    GLuint v = compile(GL_VERTEX_SHADER, vs), f = compile(GL_FRAGMENT_SHADER, fs);
    if (!v || !f)
        return false;
    prog = glCreateProgram();
    glAttachShader(prog, v);
    glAttachShader(prog, f);
    glLinkProgram(prog);
    return true;
}

static STarget* targetFor(SP<Aquamarine::IBuffer> buf) {
    if (auto it = targets.find(buf.get()); it != targets.end())
        return &it->second;

    const auto A = buf->dmabuf();
    if (!A.success) {
        std::cout << "[FAIL] swapchain buffer has no dmabuf\n";
        return nullptr;
    }
    std::vector<EGLint> at = {EGL_WIDTH, (EGLint)A.size.x, EGL_HEIGHT, (EGLint)A.size.y, EGL_LINUX_DRM_FOURCC_EXT, (EGLint)A.format, EGL_DMA_BUF_PLANE0_FD_EXT, A.fds[0],
                              EGL_DMA_BUF_PLANE0_OFFSET_EXT, (EGLint)A.offsets[0], EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)A.strides[0]};
    if (A.modifier != DRM_FORMAT_MOD_INVALID) {
        at.push_back(EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT);
        at.push_back((EGLint)(A.modifier & 0xffffffff));
        at.push_back(EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT);
        at.push_back((EGLint)(A.modifier >> 32));
    }
    at.push_back(EGL_NONE);

    STarget t;
    t.img = pCreateImage(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, nullptr, at.data());
    if (t.img == EGL_NO_IMAGE_KHR) {
        std::cout << "[FAIL] eglCreateImage on the swapchain buffer (modifier 0x" << std::hex << A.modifier << std::dec << ") failed: 0x" << std::hex << eglGetError() << std::dec << "\n";
        return nullptr;
    }
    glGenRenderbuffers(1, &t.rbo);
    glBindRenderbuffer(GL_RENDERBUFFER, t.rbo);
    pTargetRbo(GL_RENDERBUFFER, (GLeglImageOES)t.img);
    glGenFramebuffers(1, &t.fbo);
    glBindFramebuffer(GL_FRAMEBUFFER, t.fbo);
    glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, t.rbo);
    if (glCheckFramebufferStatus(GL_FRAMEBUFFER) != GL_FRAMEBUFFER_COMPLETE) {
        std::cout << "[FAIL] swapchain buffer FBO incomplete\n";
        return nullptr;
    }
    std::cout << "[PASS] swapchain buffer imported: " << A.size.x << "x" << A.size.y << " modifier 0x" << std::hex << A.modifier << std::dec << " FBO complete\n";
    return &(targets[buf.get()] = t);
}

// ---- aquamarine side ----
static SP<Aquamarine::IOutput>         output;
static CHyprSignalListener             lNewOutput, lFrame, lPresent;
static std::vector<double>             renderMs, commitMs, intervalMs;
static double                          lastFrameT = 0;
static int                             frameNo    = 0;

static bool renderAndCommit() {
    if (!output || !output->swapchain)
        return false;

    // aquamarine's own renderer makes its EGL context current while the backend starts and during commits: reclaim the thread
    if (!eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) {
        std::cout << "[FAIL] eglMakeCurrent in the frame handler failed: 0x" << std::hex << eglGetError() << std::dec << "\n";
        return false;
    }
    const double t0  = nowMs();
    int          age = 0;
    auto         buf = output->swapchain->next(&age);
    if (!buf) {
        std::cout << "[FAIL] swapchain->next() returned no buffer\n";
        return false;
    }
    auto* t = targetFor(buf);
    if (!t)
        return false;

    const auto SIZE = buf->size;
    glBindFramebuffer(GL_FRAMEBUFFER, t->fbo);
    glViewport(0, 0, (GLsizei)SIZE.x, (GLsizei)SIZE.y);
    glUseProgram(prog);
    glUniform1f(glGetUniformLocation(prog, "t"), (frameNo % 240) / 240.f);
    glDrawArrays(GL_TRIANGLE_STRIP, 0, 4);

    int fenceFD = -1;
    if (g_explicitFence && pCreateSync && pDupFence) {
        const EGLint a[] = {EGL_SYNC_NATIVE_FENCE_FD_ANDROID, EGL_NO_NATIVE_FENCE_FD_ANDROID, EGL_NONE};
        EGLSyncKHR   s   = pCreateSync(dpy, EGL_SYNC_NATIVE_FENCE_ANDROID, a);
        glFlush();
        if (s != EGL_NO_SYNC_KHR) {
            fenceFD = pDupFence(dpy, s);
            pDestroySync(dpy, s);
        }
        if (fenceFD < 0)
            glFinish();
    } else
        glFinish();

    const double t1 = nowMs();

    output->state->setBuffer(buf);
    output->state->addDamage(Hyprutils::Math::CRegion{0, 0, SIZE.x, SIZE.y});
    if (fenceFD >= 0)
        output->state->setExplicitInFence(fenceFD);

    const bool ok = output->commit();
    const double t2 = nowMs();
    if (fenceFD >= 0)
        close(fenceFD);

    if (!ok) {
        g_failed++;
        std::cout << "[FAIL] output->commit() returned false on frame " << frameNo << "\n";
        output->swapchain->rollback();
        return false;
    }
    renderMs.push_back(t1 - t0);
    commitMs.push_back(t2 - t1);
    frameNo++;
    return true;
}

static void report(const char* name, std::vector<double> v) {
    if (v.size() < 3)
        return;
    std::sort(v.begin(), v.end());
    double s = 0;
    for (double x : v)
        s += x;
    printf("[RESULT] %-10s avg %7.2f ms  p50 %7.2f  p95 %7.2f  max %7.2f  (%zu frames)\n", name, s / v.size(), v[v.size() / 2], v[(size_t)(v.size() * 0.95)], v.back(), v.size());
}

int main(int argc, char** argv) {
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--frames") && i + 1 < argc)
            g_frames = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--explicit-fence"))
            g_explicitFence = true;
    }
    signal(SIGINT, [](int) { g_stop = 1; });
    signal(SIGTERM, [](int) { g_stop = 1; });

    const long cma0 = cmaFreeMiB();
    std::cout << "[INFO] CmaFree at start: " << cma0 << " MiB (guard 256 MiB)\n";
    if (cma0 >= 0 && cma0 < 256) {
        std::cout << "[FAIL] CmaFree below 256 MiB, refusing to start a display experiment\n";
        return 1;
    }

    Aquamarine::SBackendOptions options;
    options.logFunction = aqLog;
    std::vector<Aquamarine::SBackendImplementationOptions> impls;
    Aquamarine::SBackendImplementationOptions              drm;
    drm.backendType        = Aquamarine::AQ_BACKEND_DRM;
    drm.backendRequestMode = Aquamarine::AQ_BACKEND_REQUEST_MANDATORY;
    impls.emplace_back(drm);

    auto backend = Aquamarine::CBackend::create(impls, options);
    if (!backend) {
        std::cout << "[FAIL] CBackend::create\n";
        return 1;
    }

    lNewOutput = backend->events.newOutput.listen([&](SP<Aquamarine::IOutput> o) {
        if (output)
            return;
        output = o;
        std::cout << "[INFO] output " << o->name << " (" << o->make << " " << o->model << "), " << o->modes.size() << " modes, supportsExplicit=" << o->supportsExplicit
                  << ", commitCapabilities=0x" << std::hex << o->commitCapabilities() << std::dec << ", driver enum " << (int)o->getBackend()->gpuDriver() << "\n";

        auto mode = o->preferredMode();
        if (!mode)
            mode = o->modes.at(0);
        std::cout << "[INFO] mode " << mode->pixelSize.x << "x" << mode->pixelSize.y << "@" << mode->refreshRate / 1000.0 << "\n";

        o->state->setEnabled(true);
        o->state->setMode(mode);
        o->state->setFormat(DRM_FORMAT_XRGB8888);

        auto opt          = o->swapchain->currentOptions();
        opt.size          = mode->pixelSize;
        opt.format        = DRM_FORMAT_XRGB8888;
        opt.scanout       = true;
        opt.length        = 3;
        opt.scanoutOutput = o;
        if (!o->swapchain->reconfigure(opt)) {
            std::cout << "[FAIL] output swapchain reconfigure failed\n";
            g_stop = 1;
            return;
        }

        if (!initGL(backend->drmRenderNodeFD() >= 0 ? backend->drmRenderNodeFD() : backend->drmFD())) {
            g_stop = 1;
            return;
        }

        lFrame = o->events.frame.listen([] {
            if (g_done || g_stop)
                return;
            const double now = nowMs();
            if (lastFrameT > 0)
                intervalMs.push_back(now - lastFrameT);
            lastFrameT = now;
            if (!renderAndCommit() && g_failed > 5) {
                g_stop = 1;
                return;
            }
            if (frameNo >= g_frames)
                g_done = 1;
        });
        lPresent = o->events.present.listen([](const Aquamarine::IOutput::SPresentEvent& e) { (void)e; });

        if (renderAndCommit())
            std::cout << "[PASS] first frame committed (modeset with a buffer)\n";
        else
            g_stop = 1;
    });

    if (!backend->start()) {
        std::cout << "[FAIL] backend->start() (seat/DRM master missing? run through seatd-launch with SDDM stopped)\n";
        return 1;
    }

    // plain poll loop over aquamarine's fds, like Hyprland's event loop
    const double tStart = nowMs();
    while (!g_stop && !g_done) {
        auto                      fds = backend->getPollFDs();
        std::vector<pollfd>       pfds;
        for (auto& f : fds)
            pfds.push_back({.fd = f->fd, .events = POLLIN, .revents = 0});
        if (poll(pfds.data(), pfds.size(), 250) > 0)
            for (size_t i = 0; i < pfds.size(); ++i)
                if (pfds[i].revents & POLLIN)
                    fds[i]->onSignal();
        if (frameNo % 60 == 0 && frameNo > 0) {
            const long c = cmaFreeMiB();
            if (c >= 0 && c < 256) {
                std::cout << "[FAIL] CmaFree fell to " << c << " MiB during the run, stopping (ADR 0013 guard)\n";
                g_stop = 1;
            }
        }
        if (nowMs() - tStart > 120000) {
            std::cout << "[FAIL] 120 s wall limit reached\n";
            g_stop = 1;
        }
    }

    const double wall = nowMs() - tStart;
    std::cout << "[INFO] " << frameNo << " frames in " << wall / 1000 << " s = " << frameNo / (wall / 1000) << " fps, commit failures " << g_failed << "\n";
    report("render", renderMs);
    report("commit", commitMs); // includes the AQ_SCANOUT_COPY blit when active
    report("interval", intervalMs);
    const long cma1 = cmaFreeMiB();
    std::cout << "[INFO] CmaFree at end: " << cma1 << " MiB (delta " << cma1 - cma0 << " MiB)\n";
    std::cout << (g_failed == 0 && frameNo >= g_frames ? "[PASS] " : "[FAIL] ") << "aq_gpu_test finished: " << frameNo << "/" << g_frames << " frames, " << g_failed << " commit failures\n";

    lFrame.reset();
    lPresent.reset();
    lNewOutput.reset();
    for (auto& [b, t] : targets) {
        glDeleteFramebuffers(1, &t.fbo);
        glDeleteRenderbuffers(1, &t.rbo);
        pDestroyImage(dpy, t.img);
    }
    targets.clear();
    output.reset();
    return g_failed == 0 ? 0 : 1;
}
