#!/usr/bin/env python3
# dumb_alloc.py - does tegra-drm give its CMA back? Creates and destroys 4K XRGB8888 dumb buffers (33.4 MB each, contiguous dma_alloc_wc()
# on L4) in a small loop and prints CmaFree before/after each round. Renders nothing, needs no DRM master, opens card1 (a render node refuses dumb
# buffers: EACCES). Exit 3 without touching anything when the pool is too small: the test itself must not be what exhausts CMA on a shared board.
#   dumb_alloc.py [/dev/dri/cardN] [--force]      guard: CmaFree >= 256 MiB (4 buffers = 134 MB must stay allocatable afterwards)
import fcntl, os, struct, sys
CREATE, DESTROY, PRIME, W, H, N = 0xC02064B2, 0xC00464B4, 0xC00C642D, 3840, 2160, 4

def cmafree_mib():
    for l in open("/proc/meminfo"):
        if l.startswith("CmaFree"):
            return int(l.split()[1]) // 1024

args = [a for a in sys.argv[1:] if not a.startswith("--")]
if cmafree_mib() < 256 and "--force" not in sys.argv:
    print(f"dumb_alloc: CmaFree {cmafree_mib()} MiB < 256 MiB: refusing (would exhaust the display pool); --force overrides")
    sys.exit(3)
fd = os.open(args[0] if args else "/dev/dri/card1", os.O_RDWR)

def create():
    buf = bytearray(struct.pack("IIIIIIQ", H, W, 32, 0, 0, 0, 0))   # struct drm_mode_create_dumb {u32 height,width,bpp,flags,handle,pitch; u64 size}
    fcntl.ioctl(fd, CREATE, buf)
    return struct.unpack_from("I", buf, 16)[0]

def export(h):
    buf = bytearray(struct.pack("IIi", h, os.O_CLOEXEC, -1))
    fcntl.ioctl(fd, PRIME, buf)
    return struct.unpack_from("i", buf, 8)[0]

def rnd(prime):
    hs, fds = [], []
    try:
        for _ in range(N):
            h = create(); hs.append(h)
            if prime:
                fds.append(export(h))
    except OSError as e:
        print(f"  create failed after {len(hs)} ({e})")
    for f in fds:
        os.close(f)
    for h in hs:
        fcntl.ioctl(fd, DESTROY, bytearray(struct.pack("I", h)))
    return len(hs)

start = cmafree_mib()
print("CmaFree MiB at start:", start)
for prime in (False, True):
    for r in range(3):
        ok = rnd(prime)
        print(f"prime={prime} round {r}: {ok}/{N} x 4K XR24; CmaFree MiB after free: {cmafree_mib()}")
end = cmafree_mib()
print("PASS: CmaFree returns to the start value (+-4 MiB)" if abs(end - start) <= 4 else f"FAIL: leaked {start - end} MiB across create/destroy")
sys.exit(0 if abs(end - start) <= 4 else 1)
