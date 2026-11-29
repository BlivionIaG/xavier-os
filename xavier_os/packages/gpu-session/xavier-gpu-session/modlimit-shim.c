/*
 * libgpuc-modlimit.so: LD_PRELOAD shim for the Hyprland process of the GPU session (G3 contingency, report 33 §13/§14).
 *
 * Why: Hyprland 0.57.2 sorts the modifiers of an EGL format with a comparator that is true for every pair, which is undefined behaviour:
 * libstdc++'s unguarded insertion sort runs off the array when a format has more than 16 modifiers. NVIDIA's EGL lists 24 renderable
 * XR24/AR24 modifiers (+ LINEAR as external-only), the compositor SEGVs at start. The session therefore ran with HYPRLAND_EGL_NO_MODIFIERS=1,
 * which advertises {LINEAR, INVALID}; but NVIDIA cannot render into LINEAR (external-only), egl-wayland picks it nevertheless, and
 * Hyprland samples that LINEAR dma-buf as GL_TEXTURE_2D: a black client window (measured, report 33 §14).
 *
 * What: this shim wraps eglGetProcAddress("eglQueryDmaBufModifiersEXT") so that the driver's list is cut to at most GPUC_MODLIMIT
 * (default 15) entries per format and the compressed kind-0xdb modifiers are dropped first. The 12 plain kind-0xfe block-linear modifiers
 * (0x3000000000fe010..15 and 0x3000000004fe010..15, the scanout one among them) survive. Nothing else is touched. The real fix is the
 * Hyprland sort patch (patches/hyprland/0001-...); this shim only exists to test the GL-client ladder before that build is finished.
 *
 * Build: gcc -O2 -fPIC -shared -o libgpuc-modlimit.so modlimit-shim.c -ldl
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int32_t  eglint;
typedef unsigned eglbool;
typedef void    *egldisplay;
typedef eglbool (*qmod_fn)(egldisplay, eglint, eglint, uint64_t *, eglbool *, eglint *);
typedef void *(*gpa_fn)(const char *);

static qmod_fn real_qmod;

#define MAXMODS 256

static int mod_kind(uint64_t m) { return (int)((m >> 12) & 0xff); }

static eglbool qmod(egldisplay dpy, eglint format, eglint max, uint64_t *mods, eglbool *ext, eglint *num) {
  uint64_t all[MAXMODS];
  eglbool  allext[MAXMODS];
  eglint   n = 0, keep = 0, i, lim = 15;
  const char *e = getenv("GPUC_MODLIMIT");
  if (e && atoi(e) > 0) lim = atoi(e);

  if (!real_qmod) return 0;
  if (!real_qmod(dpy, format, MAXMODS, all, allext, &n)) return 0;

  /* compact: drop compressed kind-0xdb entries first */
  for (i = 0; i < n; i++) {
    if (mod_kind(all[i]) == 0xdb) continue;
    all[keep]    = all[i];
    allext[keep] = allext[i];
    keep++;
  }
  /* keep order, but never cut the list below the first lim entries (external-only ones count: Hyprland skips them itself) */
  if (keep > lim) keep = lim;

  if (!mods || max == 0) {
    if (num) *num = keep;
    return 1;
  }
  if (keep > max) keep = max;
  for (i = 0; i < keep; i++) {
    mods[i] = all[i];
    if (ext) ext[i] = allext[i];
  }
  if (num) *num = keep;
  return 1;
}

void *eglGetProcAddress(const char *name) {
  static gpa_fn real_gpa;
  void *p;
  if (!real_gpa) real_gpa = (gpa_fn)dlsym(RTLD_NEXT, "eglGetProcAddress");
  if (!real_gpa) return NULL;
  p = real_gpa(name);
  if (p && name && strcmp(name, "eglQueryDmaBufModifiersEXT") == 0) {
    real_qmod = (qmod_fn)p;
    return (void *)qmod;
  }
  return p;
}
