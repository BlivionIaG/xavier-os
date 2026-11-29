#!/usr/bin/env python3
"""Validate that the extracted private wheel supplies both CUDA libraries, then run integration tests."""
import hashlib
import os
from pathlib import Path
import runpy

import torch

root = Path(os.environ["PYTHONPATH"].split(os.pathsep)[0]).resolve()
expected = {str(root / "torch/lib" / name) for name in ("libtorch_cuda.so", "libcufile.so.0")}
actual = set()
with open("/proc/self/maps", encoding="utf-8") as maps:
    for line in maps:
        fields = line.split()
        if fields and fields[-1].startswith("/") and Path(fields[-1]).name in {"libtorch_cuda.so", "libcufile.so.0"}:
            actual.add(str(Path(fields[-1]).resolve()))
print(f"torch={torch.__file__}", flush=True)
print(f"mapped libraries={sorted(actual)}", flush=True)
if actual != expected or not Path(torch.__file__).resolve().is_relative_to(root):
    raise RuntimeError(f"expected wheel libraries {sorted(expected)}, got {sorted(actual)}")
suite = Path(__file__).with_name("integration_suite.py")
print(f"integration suite sha256={hashlib.sha256(suite.read_bytes()).hexdigest()}", flush=True)
runpy.run_path(str(suite), run_name="__main__")
