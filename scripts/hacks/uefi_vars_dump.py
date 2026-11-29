#!/usr/bin/env python3
"""scripts/hacks/uefi_vars_dump.py

Purpose: list the live (state 0x3f) UEFI variables stored in a raw dump of the
Jetson `uefi_variables` partition, and optionally patch a variable's data in
place.

Why: on 2026-11-10 the AGX Xavier showed the NVIDIA logo and then nothing
because `RootfsStatusSlotA` was 0xFF (= "Unbootable"), so L4TLauncher forced a
recovery boot and ignored extlinux. There is no runtime SetVariable on Xavier
and efibootmgr cannot write it, so the variable was patched offline.
See docs/setup/flash-playbook.md section 6c and
docs/decisions/0003-uefi-rootfs-status-unbootable.md.

Usage (from a host, against a dump taken inside the flash initrd):
  # dump (in the initrd, e.g. via ssh root@fe80::1%usbif):  dd if=/dev/mmcblk0p39 bs=512 > p39.bin
  ./uefi_vars_dump.py p39.bin                       # list live variables
  ./uefi_vars_dump.py p39.bin --set RootfsStatusSlotA=00000000 -o p39.fixed.bin
  # then write back (BACK UP FIRST):  dd of=/dev/mmcblk0p39 bs=512 < p39.fixed.bin

Only same-length in-place data patches of the newest live record are supported.
Owner: xavier repo, scripts/hacks/
"""
import argparse
import struct
import sys

STORE_START = 0x64  # FV header (0x48) + authenticated variable store header (0x1c)
SIGNATURE = b"\xaa\x55"
STATE_LIVE = 0x3F
HDR = 0x3C  # AUTHENTICATED_VARIABLE_HEADER size; name follows


def records(buf):
    i = STORE_START
    while i + HDR < len(buf):
        if buf[i:i + 2] != SIGNATURE:
            i += 1
            continue
        state = buf[i + 2]
        attrs = struct.unpack_from("<I", buf, i + 4)[0]
        name_size, data_size = struct.unpack_from("<II", buf, i + 0x24)
        if name_size > 512 or data_size > 0x20000:
            i += 1
            continue
        name = buf[i + HDR:i + HDR + name_size].decode("utf-16le", "replace").rstrip("\0")
        data_off = i + HDR + name_size
        yield i, state, attrs, name, data_off, data_size
        i += (HDR + name_size + data_size + 3) & ~3


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("dump")
    ap.add_argument("--set", metavar="NAME=HEX", help="patch newest live variable data (same length)")
    ap.add_argument("-o", "--out", help="output file for --set")
    a = ap.parse_args()

    buf = bytearray(open(a.dump, "rb").read())
    live = {}
    for off, state, attrs, name, data_off, data_size in records(buf):
        if state == STATE_LIVE:
            live[name] = (off, attrs, data_off, data_size)  # later records supersede earlier ones

    if a.set:
        name, hexval = a.set.split("=", 1)
        val = bytes.fromhex(hexval)
        if name not in live:
            sys.exit(f"no live variable {name!r}")
        _, _, data_off, data_size = live[name]
        if len(val) != data_size:
            sys.exit(f"{name}: data is {data_size} bytes, got {len(val)}")
        buf[data_off:data_off + data_size] = val
        open(a.out or a.dump + ".fixed", "wb").write(buf)
        print(f"patched {name} at 0x{data_off:x} -> {hexval}")
        return

    for name, (off, attrs, data_off, data_size) in live.items():
        shown = bytes(buf[data_off:data_off + min(data_size, 24)]).hex()
        print(f"0x{off:05x} attr=0x{attrs:x} {name} [{data_size}] {shown}")


if __name__ == "__main__":
    main()
