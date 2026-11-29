#!/usr/bin/env python3
# DisplaySpec: read-only DRM capability query of card1 (no master needed) + decode plane IN_FORMATS blobs from modetest -p text.
import fcntl, os, struct, sys, re, subprocess
fd = os.open("/dev/dri/card1", os.O_RDWR)
DRM_IOCTL_GET_CAP = 0xC010640C
caps = {1: "DUMB_BUFFER", 2: "VBLANK_HIGH_CRTC", 3: "DUMB_PREFERRED_DEPTH", 4: "DUMB_PREFER_SHADOW", 5: "PRIME", 6: "TIMESTAMP_MONOTONIC",
        7: "ASYNC_PAGE_FLIP", 8: "CURSOR_WIDTH", 9: "CURSOR_HEIGHT", 0x10: "ADDFB2_MODIFIERS", 0x11: "PAGE_FLIP_TARGET", 0x12: "CRTC_IN_VBLANK_EVENT",
        0x13: "SYNCOBJ", 0x14: "SYNCOBJ_TIMELINE", 0x15: "ATOMIC_ASYNC_PAGE_FLIP"}
for k, n in caps.items():
    b = bytearray(struct.pack("QQ", k, 0))
    try:
        fcntl.ioctl(fd, DRM_IOCTL_GET_CAP, b)
        print(f"DRM_CAP_{n} = {struct.unpack('QQ', b)[1]}")
    except OSError as e:
        print(f"DRM_CAP_{n} = error {e}")
out = subprocess.run(["modetest", "-M", "tegra", "-p"], capture_output=True, text=True).stdout
# find IN_FORMATS blob hex per plane
planes = re.split(r"\n(?=\d+\t\d+\t\d+\t)", out.split("Planes:")[1])
mods_by_plane = {}
for p in planes[1:]:
    pid = p.split("\t")[0]
    m = re.search(r"30 IN_FORMATS:.*?value:\n((?:\t+[0-9a-f]+\n)+)", p, re.S)
    if not m:
        continue
    blob = bytes.fromhex("".join(l.strip() for l in m.group(1).splitlines()))
    ver, flags, nf, off_f, nm, off_m = struct.unpack_from("<IIIIII", blob, 0)
    fmts = [struct.unpack_from("<I", blob, off_f + 4 * i)[0] for i in range(nf)]
    mods = []
    for i in range(nm):
        formats_mask, offset, _pad, mod = struct.unpack_from("<QIIQ", blob, off_m + 24 * i)
        mods.append((mod, formats_mask, offset))
    mods_by_plane[pid] = (fmts, mods)
for pid, (fmts, mods) in mods_by_plane.items():
    names = ["".join(chr((f >> (8 * i)) & 0xff) for i in range(4)) for f in fmts]
    print(f"plane {pid}: {len(fmts)} formats {' '.join(names)}")
    for mod, mask, off in mods:
        sel = [names[off + b] for b in range(64) if mask >> b & 1 and off + b < len(names)]
        vendor = mod >> 56
        print(f"   modifier 0x{mod:016x} vendor={vendor} -> {','.join(sel)[:80]}")
    break
print("planes with IN_FORMATS:", list(mods_by_plane))
