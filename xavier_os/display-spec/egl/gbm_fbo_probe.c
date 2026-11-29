// DisplaySpec: the wlroots/aquamarine render-target path on NVIDIA R36 EGL: gbm_bo -> dmabuf -> EGLImage -> GLES texture -> FBO.
// Forum 354817 (Orin/JP6) reports GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT here. This measures it on Xavier/L4.
// Build: gcc -O1 dsp_egl2.c -o dsp_egl2 -lEGL -lGLESv2 -lgbm -ldrm -I/usr/include/libdrm
#define EGL_EGLEXT_PROTOTYPES
#define GL_GLEXT_PROTOTYPES
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GLES2/gl2.h>
#include <GLES2/gl2ext.h>
#include <gbm.h>
#include <drm_fourcc.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static PFNEGLCREATEIMAGEKHRPROC ci;
static PFNEGLDESTROYIMAGEKHRPROC di;
static PFNGLEGLIMAGETARGETTEXTURE2DOESPROC img2tex;
static PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC img2rb;

static const char *fbstat(GLenum s)
{
	switch (s) {
	case GL_FRAMEBUFFER_COMPLETE: return "COMPLETE";
	case GL_FRAMEBUFFER_INCOMPLETE_ATTACHMENT: return "INCOMPLETE_ATTACHMENT";
	case GL_FRAMEBUFFER_INCOMPLETE_MISSING_ATTACHMENT: return "INCOMPLETE_MISSING_ATTACHMENT";
	case GL_FRAMEBUFFER_UNSUPPORTED: return "UNSUPPORTED";
	default: return "other";
	}
}

static void try_bo(EGLDisplay dpy, struct gbm_device *gd, int w, int h, uint32_t fmt, uint32_t usage, const uint64_t *mods, int nmods, const char *label)
{
	struct gbm_bo *bo = mods ? gbm_bo_create_with_modifiers2(gd, w, h, fmt, mods, nmods, usage) : gbm_bo_create(gd, w, h, fmt, usage);
	if (!bo) { printf("[%s] gbm_bo_create failed\n", label); return; }
	uint64_t mod = gbm_bo_get_modifier(bo);
	int fd = gbm_bo_get_fd(bo);
	EGLint attr[] = {
		EGL_WIDTH, w, EGL_HEIGHT, h, EGL_LINUX_DRM_FOURCC_EXT, (EGLint)fmt,
		EGL_DMA_BUF_PLANE0_FD_EXT, fd, EGL_DMA_BUF_PLANE0_OFFSET_EXT, 0, EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)gbm_bo_get_stride(bo),
		EGL_DMA_BUF_PLANE0_MODIFIER_LO_EXT, (EGLint)(mod & 0xffffffff), EGL_DMA_BUF_PLANE0_MODIFIER_HI_EXT, (EGLint)(mod >> 32), EGL_NONE };
	EGLImageKHR img = ci(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attr);
	printf("[%s] bo modifier=0x%llx stride=%u fd=%d -> eglCreateImageKHR(LINUX_DMA_BUF) = %p err=0x%x\n", label, (unsigned long long)mod, gbm_bo_get_stride(bo), fd, img, eglGetError());
	if (img) {
		GLuint tex, fb, rb;
		glGenTextures(1, &tex); glBindTexture(GL_TEXTURE_2D, tex);
		img2tex(GL_TEXTURE_2D, img);
		printf("    glEGLImageTargetTexture2DOES(TEXTURE_2D) glError=0x%x\n", glGetError());
		glGenFramebuffers(1, &fb); glBindFramebuffer(GL_FRAMEBUFFER, fb);
		glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
		GLenum st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
		printf("    FBO(texture attach) status=0x%x %s\n", st, fbstat(st));
		if (st == GL_FRAMEBUFFER_COMPLETE) {
			glViewport(0, 0, w, h); glClearColor(0.2f, 0.4f, 0.6f, 1.f); glClear(GL_COLOR_BUFFER_BIT); glFinish();
			printf("    rendered into the dmabuf-backed texture; glError=0x%x\n", glGetError());
		}
		glDeleteFramebuffers(1, &fb);
		glGenRenderbuffers(1, &rb); glBindRenderbuffer(GL_RENDERBUFFER, rb);
		img2rb(GL_RENDERBUFFER, img);
		glGenFramebuffers(1, &fb); glBindFramebuffer(GL_FRAMEBUFFER, fb);
		glFramebufferRenderbuffer(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_RENDERBUFFER, rb);
		st = glCheckFramebufferStatus(GL_FRAMEBUFFER);
		printf("    FBO(renderbuffer attach, EGLImageTargetRenderbufferStorage) status=0x%x %s glError=0x%x\n", st, fbstat(st), glGetError());
		di(dpy, img);
	}
	close(fd);
	gbm_bo_destroy(bo);
}

int main(int argc, char **argv)
{
	const char *node = argc > 1 ? argv[1] : "/dev/dri/renderD128";
	int fd = open(node, O_RDWR | O_CLOEXEC);
	if (fd < 0) { perror("open"); return 1; }
	struct gbm_device *gd = gbm_create_device(fd);
	printf("gbm backend=%s\n", gd ? gbm_device_get_backend_name(gd) : "(null)");
	PFNEGLGETPLATFORMDISPLAYEXTPROC gpd = (PFNEGLGETPLATFORMDISPLAYEXTPROC)eglGetProcAddress("eglGetPlatformDisplayEXT");
	EGLDisplay dpy = gpd(EGL_PLATFORM_GBM_KHR, gd, NULL);
	EGLint maj, min;
	if (dpy == EGL_NO_DISPLAY || !eglInitialize(dpy, &maj, &min)) { printf("EGL GBM display failed 0x%x\n", eglGetError()); return 2; }
	printf("EGL %d.%d %s\n", maj, min, eglQueryString(dpy, EGL_VENDOR));
	ci = (PFNEGLCREATEIMAGEKHRPROC)eglGetProcAddress("eglCreateImageKHR");
	di = (PFNEGLDESTROYIMAGEKHRPROC)eglGetProcAddress("eglDestroyImageKHR");
	img2tex = (PFNGLEGLIMAGETARGETTEXTURE2DOESPROC)eglGetProcAddress("glEGLImageTargetTexture2DOES");
	img2rb = (PFNGLEGLIMAGETARGETRENDERBUFFERSTORAGEOESPROC)eglGetProcAddress("glEGLImageTargetRenderbufferStorageOES");
	EGLint cfg_attr[] = { EGL_SURFACE_TYPE, 0, EGL_RENDERABLE_TYPE, EGL_OPENGL_ES2_BIT, EGL_NONE };
	EGLConfig cfg; EGLint n;
	eglChooseConfig(dpy, cfg_attr, &cfg, 1, &n);
	eglBindAPI(EGL_OPENGL_ES_API);
	EGLint ca[] = { EGL_CONTEXT_CLIENT_VERSION, 2, EGL_NONE };
	EGLContext ctx = eglCreateContext(dpy, cfg, EGL_NO_CONTEXT, ca);
	if (!eglMakeCurrent(dpy, EGL_NO_SURFACE, EGL_NO_SURFACE, ctx)) { printf("makeCurrent surfaceless failed 0x%x\n", eglGetError()); return 3; }
	printf("GL_RENDERER=%s | %s\n", glGetString(GL_RENDERER), glGetString(GL_VERSION));

	PFNEGLQUERYDMABUFFORMATSEXTPROC qf = (PFNEGLQUERYDMABUFFORMATSEXTPROC)eglGetProcAddress("eglQueryDmaBufFormatsEXT");
	PFNEGLQUERYDMABUFMODIFIERSEXTPROC qm = (PFNEGLQUERYDMABUFMODIFIERSEXTPROC)eglGetProcAddress("eglQueryDmaBufModifiersEXT");
	if (qf && qm) {
		EGLint nf = 0, fm[64];
		qf(dpy, 64, fm, &nf);
		printf("EGL dmabuf formats (%d):", nf);
		for (int i = 0; i < nf; i++) printf(" %c%c%c%c", fm[i] & 0xff, (fm[i] >> 8) & 0xff, (fm[i] >> 16) & 0xff, (fm[i] >> 24) & 0xff);
		printf("\n");
		uint32_t want[] = { DRM_FORMAT_XRGB8888, DRM_FORMAT_ARGB8888, DRM_FORMAT_XBGR8888, DRM_FORMAT_ABGR8888, DRM_FORMAT_XRGB2101010, DRM_FORMAT_ARGB2101010, DRM_FORMAT_ABGR2101010, DRM_FORMAT_XBGR2101010, DRM_FORMAT_ABGR16161616F };
		for (unsigned i = 0; i < sizeof(want) / sizeof(*want); i++) {
			EGLuint64KHR mods[64]; EGLBoolean ext[64]; EGLint nm = 0;
			if (!qm(dpy, want[i], 64, mods, ext, &nm)) { printf("  %.4s: query failed\n", (char *)&want[i]); continue; }
			printf("  %.4s: %d modifiers:", (char *)&want[i], nm);
			for (int k = 0; k < nm; k++) printf(" 0x%llx%s", (unsigned long long)mods[k], ext[k] ? "(ext-only)" : "");
			printf("\n");
		}
	}
	uint32_t usage = GBM_BO_USE_RENDERING | GBM_BO_USE_SCANOUT;
	try_bo(dpy, gd, 1920, 1080, GBM_FORMAT_XRGB8888, usage, NULL, 0, "XRGB8888 default modifier, SCANOUT|RENDERING");
	uint64_t lin[] = { DRM_FORMAT_MOD_LINEAR };
	try_bo(dpy, gd, 1920, 1080, GBM_FORMAT_XRGB8888, usage, lin, 1, "XRGB8888 LINEAR, SCANOUT|RENDERING");
	try_bo(dpy, gd, 1920, 1080, GBM_FORMAT_XRGB8888, GBM_BO_USE_RENDERING, NULL, 0, "XRGB8888 default, RENDERING only");
	try_bo(dpy, gd, 1920, 1080, GBM_FORMAT_ARGB8888, usage, NULL, 0, "ARGB8888 default, SCANOUT|RENDERING");
	try_bo(dpy, gd, 3840, 2160, GBM_FORMAT_XRGB8888, usage, NULL, 0, "4K XRGB8888 default, SCANOUT|RENDERING");
	try_bo(dpy, gd, 1920, 1080, GBM_FORMAT_XRGB2101010, usage, NULL, 0, "XRGB2101010 default, SCANOUT|RENDERING");
	return 0;
}
