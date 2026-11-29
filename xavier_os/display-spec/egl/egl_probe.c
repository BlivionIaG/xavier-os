// DisplaySpec: does NVIDIA's R36.5.2 EGL/GLES stack initialise on GV11B (Xavier) with the OOT nvgpu/tegra-drm?
// Step 1: EGL_EXT_platform_device (no display needed). Step 2 (arg "gbm"): GBM device on the render node + EGLImage from a GBM bo.
// Build: gcc -O1 dsp_egl.c -o dsp_egl -lEGL -lGLESv2 -lgbm -ldrm -I/usr/include/libdrm
#define EGL_EGLEXT_PROTOTYPES
#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <gbm.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void pe(const char *what) { printf("  EGL error after %s: 0x%x\n", what, eglGetError()); }

static int test_context(EGLDisplay dpy, EGLenum api_unused, EGLNativeWindowType win, void *gbm_dev, int use_gbm_surface)
{
	(void)api_unused; (void)win; (void)gbm_dev; (void)use_gbm_surface;
	EGLint maj = 0, min = 0;
	if (!eglInitialize(dpy, &maj, &min)) { pe("eglInitialize"); return 1; }
	printf("  eglInitialize OK: EGL %d.%d vendor=%s version=%s\n", maj, min, eglQueryString(dpy, EGL_VENDOR), eglQueryString(dpy, EGL_VERSION));
	printf("  client APIs: %s\n", eglQueryString(dpy, EGL_CLIENT_APIS));
	const char *ext = eglQueryString(dpy, EGL_EXTENSIONS);
	printf("  has EGL_EXT_image_dma_buf_import: %d, _modifiers: %d, EGL_KHR_surfaceless_context: %d, EGL_KHR_fence_sync: %d, EGL_ANDROID_native_fence_sync: %d, EGL_EXT_device_drm_render_node: %d\n",
	       !!strstr(ext, "EGL_EXT_image_dma_buf_import "), !!strstr(ext, "EGL_EXT_image_dma_buf_import_modifiers"),
	       !!strstr(ext, "EGL_KHR_surfaceless_context"), !!strstr(ext, "EGL_KHR_fence_sync"), !!strstr(ext, "EGL_ANDROID_native_fence_sync"),
	       !!strstr(ext, "EGL_EXT_device_drm_render_node"));
	EGLint cfg_attr[] = { EGL_SURFACE_TYPE, EGL_PBUFFER_BIT, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_RED_SIZE, 8, EGL_GREEN_SIZE, 8, EGL_BLUE_SIZE, 8, EGL_ALPHA_SIZE, 8, EGL_NONE };
	EGLConfig cfg; EGLint n = 0;
	if (!eglChooseConfig(dpy, cfg_attr, &cfg, 1, &n) || !n) { pe("eglChooseConfig"); return 2; }
	eglBindAPI(EGL_OPENGL_ES_API);
	EGLint ctx_attr[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
	EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ctx_attr);
	if (ctx == EGL_NO_CONTEXT) { pe("eglCreateContext"); return 3; }
	EGLint pb[] = { EGL_WIDTH, 64, EGL_HEIGHT, 64, EGL_NONE };
	EGLSurface s = eglCreatePbufferSurface(dpy, cfg, pb);
	if (s == EGL_NO_SURFACE) { pe("eglCreatePbufferSurface"); return 4; }
	if (!eglMakeCurrent(dpy, s, s, ctx)) { pe("eglMakeCurrent"); return 5; }
	printf("  GL_VENDOR=%s\n  GL_RENDERER=%s\n  GL_VERSION=%s\n", glGetString(GL_VENDOR), glGetString(GL_RENDERER), glGetString(GL_VERSION));
	// trivial render: clear to a colour and read it back
	glClearColor(0.25f, 0.5f, 0.75f, 1.0f); glClear(GL_COLOR_BUFFER_BIT);
	unsigned char px[4] = {0}; glReadPixels(10, 10, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, px);
	printf("  glClear+glReadPixels -> %u,%u,%u,%u (want ~64,128,191,255); glGetError=0x%x\n", px[0], px[1], px[2], px[3], glGetError());
	return 0;
}

int main(int argc, char **argv)
{
	PFNEGLQUERYDEVICESEXTPROC qd = (PFNEGLQUERYDEVICESEXTPROC)eglGetProcAddress("eglQueryDevicesEXT");
	PFNEGLQUERYDEVICESTRINGEXTPROC qs = (PFNEGLQUERYDEVICESTRINGEXTPROC)eglGetProcAddress("eglQueryDeviceStringEXT");
	PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
	printf("client extensions: %s\n", eglQueryString(EGL_NO_DISPLAY, EGL_EXTENSIONS));
	if (!qd || !gpd) { printf("no eglQueryDevicesEXT / eglGetPlatformDisplayEXT\n"); return 10; }
	EGLDeviceEXT devs[8]; EGLint nd = 0;
	if (!qd(8, devs, &nd)) { pe("eglQueryDevicesEXT"); return 11; }
	printf("EGL devices: %d\n", nd);
	int rc = 0;
	for (int i = 0; i < nd; i++) {
		printf("device %d: extensions=%s\n", i, qs ? qs(devs[i], EGL_EXTENSIONS) : "?");
		if (qs) { const char *rn = qs(devs[i], EGL_DRM_RENDER_NODE_FILE_EXT); const char *cn = qs(devs[i], EGL_DRM_DEVICE_FILE_EXT); printf("  drm render node=%s drm device=%s\n", rn ? rn : "(null)", cn ? cn : "(null)"); }
		EGLDisplay dpy = gpd(EGL_PLATFORM_DEVICE_EXT, devs[i], NULL);
		if (dpy == EGL_NO_DISPLAY) { pe("eglGetPlatformDisplayEXT(device)"); rc = 12; continue; }
		rc |= test_context(dpy, 0, 0, NULL, 0);
	}
	if (argc > 1 && !strcmp(argv[1], "gbm")) {
		const char *node = argc > 2 ? argv[2] : "/dev/dri/renderD128";
		int fd = open(node, O_RDWR | O_CLOEXEC);
		if (fd < 0) { perror("open node"); return 20; }
		struct gbm_device *gd = gbm_create_device(fd);
		printf("GBM: backend=%s device=%p\n", gd ? gbm_device_get_backend_name(gd) : "(null)", (void *)gd);
		if (!gd) return 21;
		uint32_t usage = GBM_BO_USE_RENDERING | GBM_BO_USE_SCANOUT;
		printf("GBM: XRGB8888 scanout+rendering supported: %d\n", gbm_device_is_format_supported(gd, GBM_FORMAT_XRGB8888, usage));
		struct gbm_bo *bo = gbm_bo_create(gd, 1920, 1080, GBM_FORMAT_XRGB8888, usage);
		printf("GBM: gbm_bo_create 1920x1080 XRGB8888 scanout|rendering -> %p\n", (void *)bo);
		if (bo) { printf("  stride=%u modifier=0x%llx fd=%d\n", gbm_bo_get_stride(bo), (unsigned long long)gbm_bo_get_modifier(bo), gbm_bo_get_fd(bo)); }
		PFNEGLGETPLATFORMDISPLAYEXTPROC g2 = gpd;
		EGLDisplay dpy = g2(EGL_PLATFORM_GBM_KHR, gd, NULL);
		if (dpy == EGL_NO_DISPLAY) { pe("eglGetPlatformDisplayEXT(GBM_KHR)"); return 22; }
		rc |= test_context(dpy, 0, 0, gd, 0);
		if (bo && eglGetProcAddress("eglCreateImageKHR")) {
			PFNEGLCREATEIMAGEKHRPROC ci = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
			EGLImageKHR img = ci(dpy, EGL_NO_CONTEXT, EGL_NATIVE_PIXMAP_KHR, bo, NULL);
			printf("GBM: eglCreateImageKHR(EGL_NATIVE_PIXMAP_KHR, gbm_bo) -> %p (err 0x%x)\n", img, eglGetError());
		}
	}
	return rc;
}
