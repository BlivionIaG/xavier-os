/* drm_caps: DRM capability + syncobj probe for the explicit-sync gate (G3 / C3, kernel patch 0410). Ours, no NVIDIA code.
 *   drm_caps [--card /dev/dri/by-path/platform-13e00000.host1x-card] [--render /dev/dri/renderD128]
 * For each node: DRM_CAP_{SYNCOBJ,SYNCOBJ_TIMELINE,PRIME,ADDFB2_MODIFIERS,CRTC_IN_VBLANK_EVENT}, then the timeline ioctls the Wayland stack
 * uses (create, timeline signal, timeline wait, point export to a sync_file, eventfd). Verdict lines [PASS]/[FAIL]/[INFO]/[SKIP]. */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/eventfd.h>
#include <xf86drm.h>

#define PASS(...) do { printf("[PASS] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define FAIL(...) do { printf("[FAIL] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define INFO(...) do { printf("[INFO] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define SKIP(...) do { printf("[SKIP] "); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)

static int probe(const char *path) {
    int fd = open(path, O_RDWR | O_CLOEXEC);
    if (fd < 0) { FAIL("%s: open: %s", path, strerror(errno)); return 1; }
    drmVersionPtr v = drmGetVersion(fd);
    INFO("%s: driver %s %d.%d.%d", path, v ? v->name : "?", v ? v->version_major : 0, v ? v->version_minor : 0, v ? v->version_patchlevel : 0);
    if (v) drmFreeVersion(v);
    static const struct { uint64_t cap; const char *name; } caps[] = {
        {DRM_CAP_SYNCOBJ, "SYNCOBJ"}, {DRM_CAP_SYNCOBJ_TIMELINE, "SYNCOBJ_TIMELINE"}, {DRM_CAP_PRIME, "PRIME"},
        {DRM_CAP_ADDFB2_MODIFIERS, "ADDFB2_MODIFIERS"}, {DRM_CAP_CRTC_IN_VBLANK_EVENT, "CRTC_IN_VBLANK_EVENT"},
    };
    uint64_t syncobj = 0, timeline = 0;
    for (unsigned i = 0; i < sizeof caps / sizeof *caps; i++) {
        uint64_t val = 0;
        int r = drmGetCap(fd, caps[i].cap, &val);
        INFO("%s: DRM_CAP_%s = %llu (ret %d)", path, caps[i].name, (unsigned long long)val, r);
        if (caps[i].cap == DRM_CAP_SYNCOBJ) syncobj = val;
        if (caps[i].cap == DRM_CAP_SYNCOBJ_TIMELINE) timeline = val;
    }
    int rc = 0;
    if (!timeline) { FAIL("%s: DRM_CAP_SYNCOBJ_TIMELINE = 0: Hyprland hides wp_linux_drm_syncobj_manager_v1 on this node", path); rc = 1; }
    else PASS("%s: DRM_CAP_SYNCOBJ_TIMELINE = 1", path);
    if (!syncobj) { SKIP("%s: no syncobj support, ioctl tests skipped", path); close(fd); return 1; }

    uint32_t h = 0;
    if (drmSyncobjCreate(fd, 0, &h)) { FAIL("%s: drmSyncobjCreate: %s", path, strerror(errno)); close(fd); return 1; }
    PASS("%s: syncobj created (handle %u)", path, h);
    if (drmSyncobjTimelineSignal(fd, &h, (uint64_t[]){7}, 1)) { FAIL("%s: timeline signal point 7: %s", path, strerror(errno)); rc = 1; }
    else {
        PASS("%s: timeline point 7 signalled", path);
        int64_t to = 0;
        uint32_t first;
        if (drmSyncobjTimelineWait(fd, &h, (uint64_t[]){7}, 1, to, DRM_SYNCOBJ_WAIT_FLAGS_WAIT_ALL, &first)) { FAIL("%s: timeline wait point 7: %s", path, strerror(errno)); rc = 1; }
        else PASS("%s: timeline wait point 7 returned at once", path);
        int sf = -1;
        uint32_t tmp = 0;
        if (drmSyncobjCreate(fd, 0, &tmp) == 0 && drmSyncobjTransfer(fd, tmp, 0, h, 7, 0) == 0 && drmSyncobjExportSyncFile(fd, tmp, &sf) == 0 && sf >= 0) {
            struct pollfd p = {.fd = sf, .events = POLLIN};
            PASS("%s: timeline point exported as a sync_file (fd %d, signalled=%s)", path, sf, poll(&p, 1, 0) > 0 ? "yes" : "no");
            close(sf);
        } else { FAIL("%s: syncobj transfer/export sync_file: %s", path, strerror(errno)); rc = 1; }
        if (tmp) drmSyncobjDestroy(fd, tmp);
        int efd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
        if (drmSyncobjEventfd(fd, h, 7, efd, 0) == 0) PASS("%s: DRM_IOCTL_SYNCOBJ_EVENTFD registered for point 7", path);
        else { FAIL("%s: syncobj eventfd: %s", path, strerror(errno)); rc = 1; }
        close(efd);
    }
    drmSyncobjDestroy(fd, h);
    close(fd);
    return rc;
}

int main(int argc, char **argv) {
    const char *card = "/dev/dri/by-path/platform-13e00000.host1x-card", *render = "/dev/dri/renderD128";
    for (int i = 1; i + 1 < argc; i += 2) {
        if (!strcmp(argv[i], "--card")) card = argv[i + 1];
        else if (!strcmp(argv[i], "--render")) render = argv[i + 1];
    }
    int rc = probe(card);
    rc |= probe(render);
    return rc;
}
