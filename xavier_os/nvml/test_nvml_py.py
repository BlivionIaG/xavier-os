#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Verify libnvidia-ml.so.1 via ctypes on Jetson AGX Xavier."""
import ctypes
import subprocess
import sys

class Memory(ctypes.Structure):
    _fields_ = [("total", ctypes.c_uint64), ("free", ctypes.c_uint64), ("used", ctypes.c_uint64)]

class Util(ctypes.Structure):
    _fields_ = [("gpu", ctypes.c_uint), ("memory", ctypes.c_uint)]

class ProcInfo(ctypes.Structure):
    _fields_ = [
        ("pid", ctypes.c_uint),
        ("usedGpuMemory", ctypes.c_uint64),
        ("gpuInstanceId", ctypes.c_uint),
        ("computeInstanceId", ctypes.c_uint),
    ]

lib = ctypes.CDLL("libnvidia-ml.so.1")
assert lib.nvmlInit_v2() == 0
cnt = ctypes.c_uint()
assert lib.nvmlDeviceGetCount_v2(ctypes.byref(cnt)) == 0 and cnt.value == 1
dev = ctypes.c_void_p()
assert lib.nvmlDeviceGetHandleByIndex_v2(0, ctypes.byref(dev)) == 0

name = ctypes.create_string_buffer(64)
assert lib.nvmlDeviceGetName(dev, name, 64) == 0
mem = Memory()
assert lib.nvmlDeviceGetMemoryInfo(dev, ctypes.byref(mem)) == 0
pwr = ctypes.c_uint()
assert lib.nvmlDeviceGetPowerUsage(dev, ctypes.byref(pwr)) == 0
temp = ctypes.c_uint()
assert lib.nvmlDeviceGetTemperature(dev, 0, ctypes.byref(temp)) == 0
util = Util()
assert lib.nvmlDeviceGetUtilizationRates(dev, ctypes.byref(util)) == 0

n = ctypes.c_uint(32)
procs = (ProcInfo * 32)()
rc = lib.nvmlDeviceGetComputeRunningProcesses_v3(dev, ctypes.byref(n), procs)
assert rc in (0, 7)

print(
    f"NVML_PY_PASS name={name.value.decode()} mem_mib={mem.total // 1048576} "
    f"pwr_mw={pwr.value} temp_c={temp.value} util={util.gpu}% procs={n.value}"
)
assert lib.nvmlShutdown() == 0
