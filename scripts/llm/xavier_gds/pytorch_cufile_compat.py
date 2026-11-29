#!/usr/bin/env python3
"""Exercise PyTorch GdsFile with compatibility requested; never claim native GDS."""
import gc
import os
import sys

import torch
import torch.cuda.gds as gds


def main():
    if len(sys.argv) != 2:
        raise SystemExit("usage: pytorch_cufile_compat.py NEW_FILE")
    if not gds.is_available():
        raise SystemExit("PyTorch was built without cuFile support")
    path = sys.argv[1]
    # 4 MiB, aligned size; distinct byte values make short or incorrect I/O visible.
    source = (torch.arange(4 * 1024 * 1024, device="cuda", dtype=torch.int32) % 251).to(torch.uint8)
    target = torch.empty_like(source)
    torch.cuda.synchronize()
    created = False
    try:
        f = gds.GdsFile(path, os.O_CREAT | os.O_EXCL | os.O_RDWR)
        created = True
        try:
            f.save_storage(source.untyped_storage())
            f.load_storage(target.untyped_storage())
            torch.cuda.synchronize()
            if not torch.equal(source, target):
                raise RuntimeError("GdsFile output differs from the input")
        finally:
            del f
            gc.collect()
        with open(path, "rb") as disk:
            if disk.read() != source.cpu().numpy().tobytes():
                raise RuntimeError("independent CPU read differs from GPU input")
    finally:
        if created:
            os.unlink(path)
    print("PASS: PyTorch GdsFile I/O with compatibility requested; NOT native GPUDirect Storage")


if __name__ == "__main__":
    main()
