#!/bin/bash
# Runs as root inside xavier-omarchy-clean (ALARM aarch64 under qemu-user).
# The no-DRM fallback of omarchy-remote-vnc's path: Sway on wlroots' headless backend with the
# pixman renderer (no GPU, no DRM node) + wayvnc listening on a private unix socket,
# and a bare RFB client that reads the handshake and the first framebuffer update.
# This exercises wayvnc 0.10.2 and its unix-socket listener; it does NOT exercise Hyprland.
set -uo pipefail
echo "date: $(date -u +%FT%TZ)  arch: $(uname -m)"
pacman -Sy --noconfirm --needed sway wayvnc python 2>&1 | tail -2
pacman -Q sway wayvnc wlroots 2>&1
useradd -m tester; install -d -o tester -m700 /run/user/1000
cat >/tmp/client.py <<'PY'
import socket, struct, sys, time
path = sys.argv[1]
s = socket.socket(socket.AF_UNIX); s.settimeout(60); s.connect(path)
def rd(n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c: raise SystemExit("closed after %d of %d bytes" % (len(b), n))
        b += c
    return b
ver = rd(12); print("server version:", ver); s.sendall(b"RFB 003.008\n")
n = rd(1)[0]; types = list(rd(n)); print("security types:", types)
assert 1 in types, "no 'None' security type offered"
s.sendall(bytes([1])); res = struct.unpack(">I", rd(4))[0]; print("security result:", res); assert res == 0
s.sendall(b"\x01")                                  # ClientInit: shared
w, h = struct.unpack(">HH", rd(4)); pf = rd(16); nl = struct.unpack(">I", rd(4))[0]; name = rd(nl)
print("ServerInit: %dx%d, bpp %d, name %r" % (w, h, pf[0], name))
s.sendall(struct.pack(">BxHi", 2, 1, 0))             # SetEncodings: raw only
s.sendall(struct.pack(">BBHHHH", 3, 0, 0, 0, w, h))  # full FramebufferUpdateRequest
t0 = time.time(); typ = rd(1)[0]; rd(1); nrects = struct.unpack(">H", rd(2))[0]
x, y, rw, rh, enc = struct.unpack(">HHHHi", rd(12)); print("update: type %d, %d rect(s), first %dx%d at %d,%d encoding %d" % (typ, nrects, rw, rh, x, y, enc))
if enc == 0:
    data = rd(rw * rh * (pf[0] // 8)); print("raw pixels: %d bytes in %.1fs (under qemu-user; not a performance figure)" % (len(data), time.time() - t0))
PY
runuser -u tester -- env XDG_RUNTIME_DIR=/run/user/1000 WLR_BACKENDS=headless WLR_RENDERER=pixman WLR_LIBINPUT_NO_DEVICES=1 \
  bash -c 'sway -c /dev/null >/tmp/sway.log 2>&1 &'
for i in $(seq 1 60); do [[ -S /run/user/1000/wayland-1 ]] && break; sleep 1; done
ls /run/user/1000/
runuser -u tester -- env XDG_RUNTIME_DIR=/run/user/1000 swaymsg -s "$(ls /run/user/1000/sway-ipc.*.sock | head -1)" -t get_outputs 2>&1 | python3 -c 'import json,sys; [print("output", o["name"], o["current_mode"]) for o in json.load(sys.stdin)]'
runuser -u tester -- env XDG_RUNTIME_DIR=/run/user/1000 WAYLAND_DISPLAY=wayland-1 \
  bash -c 'wayvnc -o HEADLESS-1 -f 30 --render-cursor unix:/run/user/1000/omarchy-vnc.sock >/tmp/wayvnc.log 2>&1 &'
for i in $(seq 1 30); do [[ -S /run/user/1000/omarchy-vnc.sock ]] && break; sleep 1; done
stat -c '%A %U %n' /run/user/1000/omarchy-vnc.sock
python3 /tmp/client.py /run/user/1000/omarchy-vnc.sock; echo "client exit: $?"
echo "--- wayvnc log"; cat /tmp/wayvnc.log | head -20; echo "--- sway log"; head -15 /tmp/sway.log
