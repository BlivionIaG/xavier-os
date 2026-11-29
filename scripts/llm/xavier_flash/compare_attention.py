#!/usr/bin/env python3
"""Same-process, same-input comparison: native Xavier attention C ABI vs forced PyTorch EFFICIENT_ATTENTION (sm_72).

STATUS: written without a board; never run. Nothing printed by this tool is evidence until it has been run on the Xavier.

Usage (full recipe, build and link instructions: compare_README.md):
    PYTHONPATH=TORCH_ROOT xavier-cuda-12.6-env python3 scripts/llm/xavier_flash/compare_attention.py \
        --torch-root TORCH_ROOT --lib /abs/path/libxavier_flash.so [--quick] [--check-only] [--json OUT.json]
Build the library first with compare_build_lib.sh. Exit status: 0 every gate passed; 1 a check failed, a path raised, or a
safety limit stopped the run; 2 an environment/argument gate failed (nothing was measured).

What is compared, with one set of FP16 tensors Q,K,V,dO in contiguous [B,H,S,D], on ONE CUDA stream (the current stream, a
dedicated non-default stream unless --stream default), inside one process that holds one CUDA runtime:
  xavier_c_abi             xavier_fa_forward / xavier_fa_backward from the shared library, called through ctypes with the
                           data pointers of the very same tensors and with the stream handle of torch.cuda.current_stream().
  torch_sdpa_efficient     torch.nn.functional.scaled_dot_product_attention under sdpa_kernel(EFFICIENT_ATTENTION) only (flash,
                           cuDNN and math disabled; the forced backend raises instead of falling back). Inputs require grad, so
                           the forward computes the logsumexp like the C ABI does; backward = torch.autograd.grad on that graph.
  torch_aten_efficient_op  (optional, --torch-paths sdpa,aten) the two aten ops SDPA dispatches to, called directly:
                           _scaled_dot_product_efficient_attention[_backward]. Separates dispatcher/autograd cost from the kernels.
Scope: noncausal (Sq may differ from Sk) and SQUARE causal. For square shapes top-left (PyTorch is_causal) and bottom-right (the
C ABI) causal masks are the same set, so no mask translation is involved. FP16 only, head dim multiple of 8 (the forced PyTorch
backend requires it), no dropout, no mask tensor, no GQA.

Correctness (hard gates; a failing case is not timed): every path's O, dQ, dK, dV against an independent float64 reference
(per-head autograd on the exact FP16 inputs, scale exactly representable in FP32 and used by every path), the xavier LSE against
the reference logsumexp, finite outputs, equal logical shapes, PyTorch forward SDPA == aten op bitwise, inputs unmodified after
all paths ran, forced backend actually selected, and (when the xavier PyTorch integration patch is compiled in) proof that it
stayed disabled and selected nothing. Tolerances are acceptance thresholds borrowed from pytorch/test_pytorch_integration.py, not
measured claims; per-tensor errors of every path are printed.

Timing (CUDA events on the shared stream; interleaved rounds, rotated order, per path and phase):
  gpu_batched_ms   events around N back-to-back calls / N: GPU stream time including launch gaps, allocator work and
                   extra kernels issued by the path (what a steady-state loop costs).
  gpu_per_call_ms  one event pair around each single call: GPU time between the two events; includes GPU idle time when the
                   host submits slower than the GPU drains, so small problems are host-bound here.
  host_submit_us   host wall time of one call without synchronising (Python + ctypes/dispatcher/autograd + submission, and
                   releasing the returned objects); NOT GPU time. Floors measured separately: empty Python call and the C ABI
                   with batch=0 (argument validation, no launch).
  device_ms        (--kernel-profile) sum of CUDA kernel/memset/memcpy durations per call from torch.profiler (CUPTI),
                   plus the kernel names that ran, which is the evidence for which backend executed; the run fails if the
                   xavier path launches a non-xavier kernel or a PyTorch path launches an xavier kernel / no fmha_cutlass kernel.
Overhead differences that remain by construction (documented, not hidden): the C ABI path reuses preallocated outputs while the
PyTorch paths allocate outputs through the caching allocator on every call; the xavier backward queries the device and its
shared-memory attribute on every call (host side) and launches two kernels (dK/dV and dQ); PyTorch backward through autograd runs on
the engine thread and may issue zero-fill/convert kernels. Ratios printed are xavier / torch for this run's measurements only.

Safety (mirrors build_and_test.sh): refuses to start unless the PyTorch build lock can be taken exclusively, a thermal zone reads
0 < T < 70 C and RAM use < 92%; stops when T >= 75 C, RAM >= 92%, sensors become unreadable or --deadline-sec passes. No clocks,
governors, modes or system files are changed; GPU devfreq values are only read and reported.
"""
from __future__ import annotations

import argparse
import ctypes
import dataclasses
import fcntl
import glob
import hashlib
import json
import math
import os
import pathlib
import re
import statistics
import struct
import sys
import time
import types
import zlib

try:
    import torch
    import torch.nn.functional as F
except ImportError as exc:  # environment gate, not a fallback
    print(f"environment gate failed: cannot import torch: {exc}", file=sys.stderr)
    sys.exit(2)

DEFAULT_LOCK = "/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock"
TEMP_START_LIMIT_MC = 70000
TEMP_ABORT_MC = 75000
RAM_LIMIT_PCT = 92
ABS_TOL_OUT = 8e-3  # fp16 output, N(0,1) inputs (pytorch/test_pytorch_integration.py)
ABS_TOL_LSE = 5e-3
REL_TOL_GRAD = 2.5e-2  # relative to max(1, max|ref grad|)
PATH_XAVIER = "xavier_c_abi"
PATH_SDPA = "torch_sdpa_efficient"
PATH_ATEN = "torch_aten_efficient_op"
GRAD_NAMES = ("dQ", "dK", "dV")


class GateError(RuntimeError):
    """The environment or arguments make a valid comparison impossible; nothing was measured (exit 2)."""


class SafetyAbort(RuntimeError):
    """A thermal, memory or deadline limit stopped the run (exit 1)."""


class XavierCallError(RuntimeError):
    """The C ABI returned a CUDA error (exit 1)."""


# ----------------------------------------------------------------------------------------------- safety / environment
def read_sensors():
    """(max thermal-zone temperature in milli-C or 0 if unreadable, RAM use percent or -1 if unreadable)."""
    temp_mc = 0
    for path in glob.glob("/sys/class/thermal/thermal_zone*/temp"):
        try:
            with open(path) as f:
                text = f.read().strip()
        except OSError:
            continue
        if text.isdigit():
            temp_mc = max(temp_mc, int(text))
    total = avail = None
    try:
        with open("/proc/meminfo") as f:
            for line in f:
                if line.startswith("MemTotal:"):
                    total = int(line.split()[1])
                elif line.startswith("MemAvailable:"):
                    avail = int(line.split()[1])
    except (OSError, ValueError, IndexError):
        pass
    ram_pct = int((total - avail) * 100 / total) if total and avail is not None else -1
    return temp_mc, ram_pct


class Safety:
    def __init__(self, deadline_s):
        self.t0 = time.monotonic()
        self.deadline_s = deadline_s
        self.max_temp_mc = 0
        self.max_ram_pct = 0

    def require_start(self):
        temp, ram = read_sensors()
        if not (0 < temp < TEMP_START_LIMIT_MC and 0 <= ram < RAM_LIMIT_PCT):
            raise GateError(f"unsafe or unreadable sensors at start: temperature={temp}mC RAM={ram}% "
                            f"(need 0 < T < {TEMP_START_LIMIT_MC}mC and RAM < {RAM_LIMIT_PCT}%)")

    def check(self):
        temp, ram = read_sensors()
        self.max_temp_mc = max(self.max_temp_mc, temp)
        self.max_ram_pct = max(self.max_ram_pct, ram)
        if temp <= 0 or temp >= TEMP_ABORT_MC or ram < 0 or ram >= RAM_LIMIT_PCT:
            raise SafetyAbort(f"safety abort: temperature={temp}mC RAM={ram}%")
        if time.monotonic() - self.t0 > self.deadline_s:
            raise SafetyAbort(f"safety abort: --deadline-sec {self.deadline_s} exceeded")


def gpu_devfreq():
    """Read-only snapshot of GPU devfreq nodes, or None when the platform exposes none (reported, never faked)."""
    found = {}
    for node in sorted(glob.glob("/sys/class/devfreq/*")):
        name = os.path.basename(node)
        if not re.search(r"gpu|gv11b|gv10b", name):
            continue
        entry = {}
        for key in ("cur_freq", "min_freq", "max_freq", "governor"):
            try:
                with open(os.path.join(node, key)) as f:
                    entry[key] = f.read().strip()
            except OSError:
                entry[key] = None
        found[name] = entry
    return found or None


def acquire_lock(path, wait):
    if not os.path.isfile(path) or os.path.islink(path):
        raise GateError(f"PyTorch build lock {path} is not a regular file; refusing GPU execution")
    fd = os.open(path, os.O_RDONLY)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | (0 if wait else fcntl.LOCK_NB))
    except BlockingIOError:
        os.close(fd)
        raise GateError("PyTorch build or archive active (build lock held); refusing GPU execution (--wait to wait)") from None
    return fd  # held until process exit


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


# ----------------------------------------------------------------------------------------------- shared library
def elf_summary(path):
    """(e_machine, DT_NEEDED list) of a 64-bit little-endian ELF, parsed from the section headers; no external tools."""
    with open(path, "rb") as f:
        data = f.read()
    if data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        raise GateError(f"{path} is not a 64-bit little-endian ELF shared object")
    machine = struct.unpack_from("<H", data, 18)[0]
    shoff = struct.unpack_from("<Q", data, 0x28)[0]
    shentsize, shnum = struct.unpack_from("<HH", data, 0x3A)
    needed = []
    for i in range(shnum):
        _, sh_type, _, _, sh_offset, sh_size, sh_link, _, _, _ = struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize)
        if sh_type != 6:  # SHT_DYNAMIC
            continue
        strtab_offset = struct.unpack_from("<Q", data, shoff + sh_link * shentsize + 24)[0]
        for j in range(sh_size // 16):
            tag, val = struct.unpack_from("<qQ", data, sh_offset + j * 16)
            if tag == 0:
                break
            if tag == 1:  # DT_NEEDED
                start = strtab_offset + val
                needed.append(data[start:data.index(b"\0", start)].decode())
    return machine, needed


def mapped_cudart():
    paths = set()
    with open("/proc/self/maps") as f:
        for line in f:
            parts = line.split(None, 5)
            if len(parts) == 6 and os.path.basename(parts[5].strip()).startswith("libcudart.so"):
                paths.add(os.path.realpath(parts[5].strip().split(" (deleted)")[0]))
    return sorted(paths)


class CudaRuntime:
    """Handle to the libcudart already loaded by torch (same dlopen identity), used for error strings and versions only."""

    def __init__(self, path):
        self.lib = ctypes.CDLL(path) if path else None
        if self.lib is not None:
            self.lib.cudaGetErrorString.restype = ctypes.c_char_p
            self.lib.cudaGetErrorString.argtypes = [ctypes.c_int]

    def error_string(self, code):
        if self.lib is None:
            return f"cudaError_t {code}"
        return f"{self.lib.cudaGetErrorString(code).decode()} ({code})"

    def versions(self):
        if self.lib is None:
            return None
        out = {}
        for key, fn in (("runtime", self.lib.cudaRuntimeGetVersion), ("driver", self.lib.cudaDriverGetVersion)):
            v = ctypes.c_int(0)
            rc = fn(ctypes.byref(v))
            if rc != 0:
                raise GateError(f"cuda{key.capitalize()}GetVersion failed: {self.error_string(rc)}")
            out[key] = v.value
        return out


class XavierLib:
    def __init__(self, path, cudart):
        self.path = path
        self.cudart = cudart
        self.cdll = ctypes.CDLL(path, mode=ctypes.RTLD_LOCAL)
        vp, i32, f32 = ctypes.c_void_p, ctypes.c_int, ctypes.c_float
        try:
            self.forward = self.cdll.xavier_fa_forward
            self.backward = self.cdll.xavier_fa_backward
        except AttributeError as exc:
            raise GateError(f"{path} does not export the xavier C ABI: {exc}") from None
        self.forward.argtypes = [vp] * 5 + [i32] * 5 + [f32, i32, vp]
        self.forward.restype = i32
        self.backward.argtypes = [vp] * 9 + [i32] * 5 + [f32, i32, vp]
        self.backward.restype = i32

    def check(self, what, rc):
        if rc != 0:
            raise XavierCallError(f"{what} returned {self.cudart.error_string(rc)}")


# ----------------------------------------------------------------------------------------------- cases and inputs
@dataclasses.dataclass(frozen=True)
class Case:
    B: int
    H: int
    Sq: int
    Sk: int
    D: int
    causal: bool

    @property
    def name(self):
        return f"{'causal' if self.causal else 'noncausal'}_B{self.B}_H{self.H}_Sq{self.Sq}_Sk{self.Sk}_D{self.D}"


DEFAULT_CASES = [
    Case(1, 8, 1024, 1024, 64, False), Case(1, 8, 2048, 2048, 64, False), Case(1, 8, 512, 2048, 64, False),
    Case(1, 8, 1024, 1024, 128, False),
    Case(1, 8, 1024, 1024, 64, True), Case(1, 8, 2048, 2048, 64, True), Case(1, 8, 1024, 1024, 128, True),
]
QUICK_CASES = [Case(1, 4, 256, 256, 64, False), Case(1, 4, 256, 256, 64, True)]
CASE_RE = re.compile(r"^(\d+),(\d+),(\d+),(\d+),(\d+),(noncausal|causal)$")


def parse_case(text):
    m = CASE_RE.match(text)
    if not m:
        raise argparse.ArgumentTypeError(f"bad --case {text!r}; expected B,H,Sq,Sk,D,noncausal|causal")
    b, h, sq, sk, d = (int(x) for x in m.groups()[:5])
    return Case(b, h, sq, sk, d, m.group(6) == "causal")


def validate_case(c):
    errs = []
    if min(c.B, c.H, c.Sq, c.Sk, c.D) < 1:
        errs.append("all dimensions must be >= 1")
    if c.B > 65535 or c.H > 65535:
        errs.append("B and H must be <= 65535 (PyTorch chunks larger batches, which this tool does not model)")
    if c.D % 8 != 0 or c.D > 256:
        errs.append("D must be a multiple of 8 and <= 256 (forced PyTorch fp16 backend needs 8-element alignment)")
    if max(c.Sq, c.Sk) > 2 ** 30:
        errs.append("sequence lengths must be <= 2^30")
    if c.causal and c.Sq != c.Sk:
        errs.append("causal cases must be square (top-left and bottom-right masks only coincide for Sq == Sk)")
    return errs


def working_set_bytes(c):
    """Rough upper estimate of simultaneous device memory for one case, including the float64 reference."""
    nq, nk = c.B * c.H * c.Sq * c.D, c.B * c.H * c.Sk * c.D
    lse = 4 * c.B * c.H * c.Sq
    lse_pad = 4 * c.B * c.H * ((c.Sq + 31) // 32) * 32
    inputs = 2 * (2 * nq + 2 * nk) * 2  # q, dO, k, v and their unmodified-input backups
    one_set = 2 * (2 * nq + 2 * nk)  # out/dq/dk/dv of one backend
    ref = 8 * (2 * nq + 2 * nk) + 8 * c.B * c.H * c.Sq
    ref_tmp = 6 * 8 * c.Sq * c.Sk + 16 * (2 * c.Sq * c.D + 2 * c.Sk * c.D)
    return inputs + (one_set + lse) + 2 * (one_set + lse_pad) + ref + ref_tmp


def scale_for(dim):
    """1/sqrt(D) rounded to float32; the same exact value goes to the C ABI (float), PyTorch (double) and the reference."""
    return struct.unpack("<f", struct.pack("<f", 1.0 / math.sqrt(dim)))[0]


def make_inputs(case, seed, device):
    g = torch.Generator().manual_seed((seed + zlib.crc32(case.name.encode())) % (2 ** 63))

    def rnd(*shape):
        return torch.randn(*shape, generator=g).to(torch.float16).to(device).contiguous()

    return (rnd(case.B, case.H, case.Sq, case.D), rnd(case.B, case.H, case.Sk, case.D),
            rnd(case.B, case.H, case.Sk, case.D), rnd(case.B, case.H, case.Sq, case.D))


def fp64_reference(q, k, v, dout, scale, causal, safety):
    """Independent oracle on the exact FP16 inputs: per-head float64 softmax attention with autograd."""
    B, H, Sq, D = q.shape
    Sk = k.shape[2]
    f64 = torch.float64
    out = torch.empty(B, H, Sq, D, dtype=f64, device=q.device)
    lse = torch.empty(B, H, Sq, dtype=f64, device=q.device)
    dq = torch.empty_like(out)
    dk = torch.empty(B, H, Sk, D, dtype=f64, device=q.device)
    dv = torch.empty_like(dk)
    keep = torch.ones(Sq, Sk, dtype=torch.bool, device=q.device).tril() if causal else None
    for b in range(B):
        for h in range(H):
            safety.check()
            qh = q[b, h].detach().to(f64).requires_grad_(True)
            kh = k[b, h].detach().to(f64).requires_grad_(True)
            vh = v[b, h].detach().to(f64).requires_grad_(True)
            s = (qh @ kh.transpose(0, 1)) * scale
            if keep is not None:
                s = s.masked_fill(~keep, float("-inf"))
            lse[b, h] = torch.logsumexp(s.detach(), dim=-1)
            o = torch.softmax(s, dim=-1) @ vh
            o.backward(dout[b, h].to(f64))
            out[b, h], dq[b, h], dk[b, h], dv[b, h] = o.detach(), qh.grad, kh.grad, vh.grad
    return types.SimpleNamespace(out=out, lse=lse, dq=dq, dk=dk, dv=dv)


def err_vs_ref(got, ref):
    """(shape_ok, finite, max_abs_err) of got against the float64 reference."""
    if tuple(got.shape) != tuple(ref.shape):
        return False, False, float("inf")
    g = got.detach().to(torch.float64)
    if not bool(torch.isfinite(g).all().item()):
        return True, False, float("inf")
    return True, True, float((g - ref).abs().max().item())


# ----------------------------------------------------------------------------------------------- timing
def pct(xs, p):
    s = sorted(xs)
    return s[min(len(s) - 1, int(round(p / 100 * (len(s) - 1))))]


def stat_block(xs):
    return {"median": statistics.median(xs), "min": min(xs), "p90": pct(xs, 90), "max": max(xs), "n": len(xs)}


class Timer:
    def __init__(self, stream, pairs):
        self.stream = stream
        self.pairs = [(torch.cuda.Event(enable_timing=True), torch.cuda.Event(enable_timing=True)) for _ in range(pairs)]

    def batched(self, fn, iters):
        """(event ms per call, host-wall ms per call) for `iters` back-to-back calls between two events."""
        s, e = self.pairs[0]
        t0 = time.perf_counter()
        s.record(self.stream)
        for _ in range(iters):
            fn()
        e.record(self.stream)
        e.synchronize()
        wall = (time.perf_counter() - t0) * 1e3
        return s.elapsed_time(e) / iters, wall / iters

    def per_call(self, fn, n):
        pairs = self.pairs[:n]
        for s, e in pairs:
            s.record(self.stream)
            fn()
            e.record(self.stream)
        pairs[-1][1].synchronize()
        return [s.elapsed_time(e) for s, e in pairs]

    def host_submit_us(self, fn, n):
        self.stream.synchronize()
        out = []
        clock = time.perf_counter_ns
        for _ in range(n):
            t0 = clock()
            fn()
            out.append((clock() - t0) / 1e3)
        self.stream.synchronize()
        return out


def measure_phase(ctx, phase, paths):
    """Interleaved, order-rotated measurement of every path of one phase; returns {path: summary}."""
    a, timer = ctx.args, ctx.timer
    names = list(paths)
    iters = {}
    for name in names:  # warmup (lazy module load, allocator caches) and per-path iteration calibration
        fn = paths[name]
        for _ in range(a.warmup):
            fn()
        ctx.stream.synchronize()
        est_ms, _ = timer.batched(fn, a.calib_iters)
        iters[name] = max(1, min(a.max_iters, int(a.target_ms / est_ms) if est_ms > 0 else a.max_iters))
    raw = {n: {"batched_ms": [], "batched_wall_ms": [], "per_call_ms": [], "host_us": []} for n in names}
    for r in range(a.rounds):
        for name in names[r % len(names):] + names[:r % len(names)]:
            ctx.safety.check()
            ctx.assert_stream()
            fn = paths[name]
            ev_ms, wall_ms = timer.batched(fn, iters[name])
            raw[name]["batched_ms"].append(ev_ms)
            raw[name]["batched_wall_ms"].append(wall_ms)
            raw[name]["per_call_ms"].extend(timer.per_call(fn, min(iters[name], a.per_call_iters)))
            raw[name]["host_us"].extend(timer.host_submit_us(fn, a.host_iters))
    return {n: {"iters_per_round": iters[n], "rounds": a.rounds,
                "gpu_batched_ms": stat_block(raw[n]["batched_ms"]),
                "batched_wall_ms_per_call": stat_block(raw[n]["batched_wall_ms"]),
                "gpu_per_call_ms": stat_block(raw[n]["per_call_ms"]),
                "host_submit_us": stat_block(raw[n]["host_us"])} for n in names}


def profile_path(ctx, fn, n):
    """Per-call CUDA activity (kernels, memsets, memcpys) of one path from torch.profiler; fails if CUPTI saw nothing."""
    from torch.profiler import ProfilerActivity, profile
    ctx.stream.synchronize()
    with profile(activities=[ProfilerActivity.CPU, ProfilerActivity.CUDA]) as prof:
        for _ in range(n):
            fn()
        torch.cuda.synchronize()
    agg = {}
    for ev in prof.events():
        if ev.device_type != torch.autograd.DeviceType.CUDA:
            continue
        rec = agg.setdefault(ev.name, [0, 0.0])
        rec[0] += 1
        rec[1] += ev.time_range.elapsed_us()
    if not agg:
        raise RuntimeError("torch.profiler captured no CUDA activity (CUPTI unavailable?); --kernel-profile cannot be satisfied")
    return [{"name": name, "calls_per_iter": c / n, "us_per_iter": t / n}
            for name, (c, t) in sorted(agg.items(), key=lambda kv: -kv[1][1])]


def classify_kernels(path, phase, kernels):
    names = [k["name"] for k in kernels]
    problems = []
    if path == PATH_XAVIER:
        need = ["xavier_fa_fwd_kernel"] if phase == "forward" else ["xavier_fa_bwd_dkdv_kernel", "xavier_fa_bwd_dq_kernel"]
        problems += [f"expected kernel {n} did not run" for n in need if not any(n in x for x in names)]
        extra = [x for x in names if "xavier_fa_" not in x]
        if extra:
            problems.append(f"non-xavier GPU activity on the xavier path: {extra}")
    else:
        if any("xavier_fa_" in x for x in names):
            problems.append("an xavier kernel ran on a PyTorch path (the PyTorch baseline is not stock)")
        if not any("fmha_cutlass" in x for x in names):
            problems.append("no fmha_cutlass* (CUTLASS memory-efficient) kernel ran on a PyTorch path")
    return problems


# ----------------------------------------------------------------------------------------------- run context
@dataclasses.dataclass
class Ctx:
    args: argparse.Namespace
    lib: XavierLib
    device: torch.device
    stream: object
    timer: Timer
    safety: Safety
    torch_paths: list

    def assert_stream(self):
        cur = torch.cuda.current_stream(self.device)
        if cur.cuda_stream != self.stream.cuda_stream:
            raise RuntimeError(f"current CUDA stream changed: {cur.cuda_stream:#x} != {self.stream.cuda_stream:#x}")


def integration_snapshot():
    """The optional xavier PyTorch integration (torch.ops.xavier_flash): None when the build does not contain it."""
    try:
        stats_op = torch.ops.xavier_flash.stats
    except AttributeError:
        return None
    ops = torch.ops.xavier_flash
    return {"enabled": bool(ops.enabled()), "stats": json.loads(stats_op()), "build_info": str(ops.build_info())}


# ----------------------------------------------------------------------------------------------- one case
def run_case(case, ctx):
    from torch.nn.attention import SDPBackend

    a, lib, stream = ctx.args, ctx.lib, ctx.stream
    B, H, Sq, Sk, D = case.B, case.H, case.Sq, case.Sk, case.D
    scale = scale_for(D)
    causal = case.causal
    rec = {"name": case.name, "shape": dataclasses.asdict(case), "scale": scale, "failures": [], "checks": {}, "timing": None}
    fails = rec["failures"]
    ctx.assert_stream()
    ctx.safety.check()
    rec["devfreq_before"] = gpu_devfreq()

    q, k, v, dout = make_inputs(case, a.seed, ctx.device)
    backups = [t.clone() for t in (q, k, v, dout)]
    for t in (q, k, v):
        t.requires_grad_(True)
    qd, kd, vd = q.detach(), k.detach(), v.detach()
    rec["input_data_ptrs"] = {n: hex(t.data_ptr()) for n, t in zip(("q", "k", "v", "dout"), (q, k, v, dout))}

    # ---- backend selection must be EFFICIENT_ATTENTION under the forced context
    try:
        choice = int(torch._fused_sdp_choice(q, k, v, None, 0.0, causal, scale=scale))
    except RuntimeError as exc:
        fails.append(f"forced EFFICIENT_ATTENTION cannot run this case: {exc}")
        return rec
    rec["fused_sdp_choice"] = choice
    if choice != int(SDPBackend.EFFICIENT_ATTENTION):
        fails.append(f"_fused_sdp_choice returned {choice}, not EFFICIENT_ATTENTION ({int(SDPBackend.EFFICIENT_ATTENTION)})")
        return rec

    # ---- float64 reference
    ref = fp64_reference(q, k, v, dout, scale, causal, ctx.safety)

    # ---- xavier C ABI: preallocated outputs, NaN-filled so that unwritten elements fail the finite check
    half = torch.float16
    out_x = torch.full((B, H, Sq, D), float("nan"), dtype=half, device=ctx.device)
    lse_x = torch.full((B, H, Sq), float("nan"), dtype=torch.float32, device=ctx.device)
    dq_x = torch.full((B, H, Sq, D), float("nan"), dtype=half, device=ctx.device)
    dk_x = torch.full((B, H, Sk, D), float("nan"), dtype=half, device=ctx.device)
    dv_x = torch.full((B, H, Sk, D), float("nan"), dtype=half, device=ctx.device)
    for name, t in (("q", q), ("k", k), ("v", v), ("dout", dout), ("out_x", out_x), ("dq_x", dq_x), ("dk_x", dk_x), ("dv_x", dv_x)):
        if t.data_ptr() % 16 != 0:
            fails.append(f"{name} is not 16-byte aligned; the xavier vectorised path would not be taken")
    handle = stream.cuda_stream
    fwd_args = (q.data_ptr(), k.data_ptr(), v.data_ptr(), out_x.data_ptr(), lse_x.data_ptr(),
                B, H, Sq, Sk, D, scale, int(causal), handle)
    bwd_args = (q.data_ptr(), k.data_ptr(), v.data_ptr(), out_x.data_ptr(), lse_x.data_ptr(), dout.data_ptr(),
                dq_x.data_ptr(), dk_x.data_ptr(), dv_x.data_ptr(), B, H, Sq, Sk, D, scale, int(causal), handle)
    zero_fwd = fwd_args[:5] + (0, H, Sq, Sk, D, scale, int(causal), handle)  # batch=0: validation only, no launch
    zero_bwd = bwd_args[:9] + (0, H, Sq, Sk, D, scale, int(causal), handle)

    def xav_fwd():
        lib.check("xavier_fa_forward", lib.forward(*fwd_args))

    def xav_bwd():
        lib.check("xavier_fa_backward", lib.backward(*bwd_args))

    # ---- PyTorch paths (inside the forced sdpa_kernel context opened by run())
    def sdpa_fwd():
        return F.scaled_dot_product_attention(q, k, v, attn_mask=None, dropout_p=0.0, is_causal=causal, scale=scale)

    use_aten = "aten" in ctx.torch_paths

    def aten_fwd():
        return torch.ops.aten._scaled_dot_product_efficient_attention(qd, kd, vd, None, True, 0.0, causal, scale=scale)

    ctx.assert_stream()
    xav_fwd()
    xav_bwd()
    out_t = sdpa_fwd()
    grads_t = torch.autograd.grad(out_t, (q, k, v), grad_outputs=(dout,), retain_graph=True)
    if use_aten:
        out_a, lse_a, seed_a, off_a = aten_fwd()
        grads_a = torch.ops.aten._scaled_dot_product_efficient_attention_backward(
            dout, qd, kd, vd, None, out_a, lse_a, seed_a, off_a, 0.0, [True, True, True, False], causal, scale=scale)[:3]
    stream.synchronize()
    rec["shared_stream_handle"] = hex(handle)

    # ---- numerical gates against the float64 reference
    got = {PATH_XAVIER: {"O": out_x, "dQ": dq_x, "dK": dk_x, "dV": dv_x},
           PATH_SDPA: {"O": out_t, "dQ": grads_t[0], "dK": grads_t[1], "dV": grads_t[2]}}
    if use_aten:
        got[PATH_ATEN] = {"O": out_a, "dQ": grads_a[0], "dK": grads_a[1], "dV": grads_a[2]}
    refs = {"O": ref.out, "dQ": ref.dq, "dK": ref.dk, "dV": ref.dv}
    for tname, rt in refs.items():
        ref_max = float(rt.abs().max().item())
        tol = a.tol_out if tname == "O" else a.tol_grad_rel * max(1.0, ref_max)
        row = {"ref_absmax": ref_max, "tol": tol, "paths": {}}
        for path, tensors in got.items():
            shape_ok, finite, e = err_vs_ref(tensors[tname], rt)
            row["paths"][path] = {"max_abs_err": e, "finite": finite, "shape_ok": shape_ok}
            if not shape_ok:
                fails.append(f"{path} {tname}: shape {tuple(tensors[tname].shape)} != {tuple(rt.shape)}")
            elif not finite:
                fails.append(f"{path} {tname}: non-finite values")
            elif not e <= tol:
                fails.append(f"{path} {tname}: max abs error {e:.3e} > tolerance {tol:.3e}")
        both_finite = all(row["paths"][p]["finite"] and row["paths"][p]["shape_ok"] for p in (PATH_XAVIER, PATH_SDPA))
        row["xavier_vs_torch_sdpa_max_abs_diff"] = (
            float((got[PATH_XAVIER][tname].double() - got[PATH_SDPA][tname].double()).abs().max().item()) if both_finite else None)
        rec["checks"][tname] = row
    shape_ok, finite, e = err_vs_ref(lse_x, ref.lse)
    rec["checks"]["LSE_xavier"] = {"max_abs_err": e, "tol": a.tol_lse, "finite": finite, "shape_ok": shape_ok}
    if not (shape_ok and finite and e <= a.tol_lse):
        fails.append(f"xavier LSE: shape_ok={shape_ok} finite={finite} max abs error {e:.3e} (tolerance {a.tol_lse:.1e})")
    if use_aten:  # informational: PyTorch's own logsumexp has shape [B,H,ceil32(Sq)] with +inf padding
        pad = ((Sq + 31) // 32) * 32
        if tuple(lse_a.shape) != (B, H, pad):
            fails.append(f"aten logsumexp shape {tuple(lse_a.shape)} != {(B, H, pad)}")
        else:
            _, _, e_t = err_vs_ref(lse_a[..., :Sq], ref.lse)
            rec["checks"]["LSE_torch_aten_informational"] = {"max_abs_err": e_t}
        if not torch.equal(out_t, out_a):
            fails.append("torch SDPA forward output differs bitwise from the aten op it dispatches to; the aten tier is not the same kernel")
    del ref, refs, got, grads_t
    if use_aten:
        del grads_a

    if fails:
        rec["timing_skipped"] = "correctness/accounting gate failed"
        return rec
    if a.check_only:
        rec["timing_skipped"] = "--check-only"
        return rec

    # ---- timing
    xav_floor_fwd = lambda: lib.check("xavier_fa_forward(batch=0)", lib.forward(*zero_fwd))  # noqa: E731
    xav_floor_bwd = lambda: lib.check("xavier_fa_backward(batch=0)", lib.backward(*zero_bwd))  # noqa: E731
    timer = ctx.timer
    rec["host_floors_us"] = {
        "empty_python_call": stat_block(timer.host_submit_us(lambda: None, a.host_iters * 10)),
        "xavier_forward_batch0_ctypes_validation": stat_block(timer.host_submit_us(xav_floor_fwd, a.host_iters * 10)),
        "xavier_backward_batch0_ctypes_validation": stat_block(timer.host_submit_us(xav_floor_bwd, a.host_iters * 10)),
    }
    fwd_paths = {PATH_XAVIER: xav_fwd, PATH_SDPA: sdpa_fwd}

    def sdpa_bwd():
        return torch.autograd.grad(out_t, (q, k, v), grad_outputs=(dout,), retain_graph=True)

    bwd_paths = {PATH_XAVIER: xav_bwd, PATH_SDPA: sdpa_bwd}
    if use_aten:
        fwd_paths[PATH_ATEN] = aten_fwd

        def aten_bwd():
            return torch.ops.aten._scaled_dot_product_efficient_attention_backward(
                dout, qd, kd, vd, None, out_a, lse_a, seed_a, off_a, 0.0, [True, True, True, False], causal, scale=scale)

        bwd_paths[PATH_ATEN] = aten_bwd
    rec["timing"] = {"forward": measure_phase(ctx, "forward", fwd_paths), "backward": measure_phase(ctx, "backward", bwd_paths)}

    if a.kernel_profile:
        rec["kernels"] = {}
        for phase, paths in (("forward", fwd_paths), ("backward", bwd_paths)):
            rec["kernels"][phase] = {}
            for path, fn in paths.items():
                ctx.safety.check()
                for _ in range(2):
                    fn()
                kernels = profile_path(ctx, fn, a.profile_iters)
                problems = classify_kernels(path, phase, kernels)
                rec["kernels"][phase][path] = {"activity": kernels, "device_us_per_call": sum(k["us_per_iter"] for k in kernels),
                                               "problems": problems}
                fails += [f"kernel profile {phase}/{path}: {p}" for p in problems]

    # ---- inputs must be bit-identical after every path ran
    stream.synchronize()
    for name, now, before in zip(("q", "k", "v", "dout"), (q, k, v, dout), backups):
        if not torch.equal(now.detach(), before):
            fails.append(f"input {name} was modified by one of the paths")
    rec["inputs_unmodified"] = not any("was modified" in f for f in fails)
    rec["devfreq_after"] = gpu_devfreq()
    return rec


# ----------------------------------------------------------------------------------------------- reporting
def fmt(x, spec="9.4f"):
    return format(x, spec)


def print_case(rec):
    print(f"\n=== {rec['name']}  [{'FAIL' if rec['failures'] else 'ok'}] ===")
    for tname in ("O", "dQ", "dK", "dV"):
        row = rec["checks"].get(tname)
        if not row:
            continue
        cells = "  ".join(f"{p.replace('torch_', 't_').replace('_efficient', '')}={d['max_abs_err']:.2e}" for p, d in row["paths"].items())
        diff = row["xavier_vs_torch_sdpa_max_abs_diff"]
        print(f"  {tname:3s} err vs fp64 (tol {row['tol']:.1e}, ref|max| {row['ref_absmax']:.2e}): {cells}"
              f"  | xavier-vs-sdpa {'n/a' if diff is None else format(diff, '.2e')}")
    if "LSE_xavier" in rec["checks"]:
        print(f"  LSE xavier err {rec['checks']['LSE_xavier']['max_abs_err']:.2e} (tol {rec['checks']['LSE_xavier']['tol']:.1e})")
    for f in rec["failures"]:
        print(f"  FAIL: {f}")
    if rec.get("timing_skipped"):
        print(f"  timing skipped: {rec['timing_skipped']}")
    if not rec.get("timing"):
        return
    floors = rec["host_floors_us"]
    print("  host floors (us, median): empty python call {:.2f}; xavier fwd batch=0 ctypes+validation {:.2f}; bwd {:.2f}".format(
        floors["empty_python_call"]["median"], floors["xavier_forward_batch0_ctypes_validation"]["median"],
        floors["xavier_backward_batch0_ctypes_validation"]["median"]))
    print("  phase     path                      iters  gpu_batched_ms med/min   gpu_per_call_ms med/p90   host_submit_us med/p90   device_ms")
    for phase in ("forward", "backward"):
        for path, t in rec["timing"][phase].items():
            dev = rec.get("kernels", {}).get(phase, {}).get(path)
            dev_s = f"{dev['device_us_per_call'] / 1e3:9.4f}" if dev else "      n/a"
            print(f"  {phase:9s} {path:25s} {t['iters_per_round']:5d}  {fmt(t['gpu_batched_ms']['median'])}/{fmt(t['gpu_batched_ms']['min'])}"
                  f"   {fmt(t['gpu_per_call_ms']['median'])}/{fmt(t['gpu_per_call_ms']['p90'])}"
                  f"   {fmt(t['host_submit_us']['median'], '9.1f')}/{fmt(t['host_submit_us']['p90'], '9.1f')}   {dev_s}")
        base = rec["timing"][phase][PATH_XAVIER]["gpu_batched_ms"]["median"]
        for path, t in rec["timing"][phase].items():
            if path != PATH_XAVIER:
                print(f"    {phase} ratio gpu_batched xavier/{path}: {base / t['gpu_batched_ms']['median']:.3f}")
    for phase, paths in rec.get("kernels", {}).items():
        for path, d in paths.items():
            print(f"  kernels {phase}/{path} (per call, device {d['device_us_per_call']:.1f} us):")
            for k in d["activity"]:
                print(f"      {k['calls_per_iter']:4.1f}x {k['us_per_iter']:10.1f} us  {k['name'][:110]}")


def sanitize(obj):
    if isinstance(obj, float) and not math.isfinite(obj):
        return repr(obj)
    if isinstance(obj, dict):
        return {str(k): sanitize(v) for k, v in obj.items()}
    if isinstance(obj, (list, tuple)):
        return [sanitize(v) for v in obj]
    return obj


# ----------------------------------------------------------------------------------------------- main
def parse_args(argv):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0], formatter_class=argparse.RawDescriptionHelpFormatter,
                                 epilog="Full documentation: compare_README.md")
    ap.add_argument("--lib", required=True, help="absolute path of libxavier_flash.so (built by compare_build_lib.sh); no search path is used")
    ap.add_argument("--torch-root", required=True, help="directory torch must be imported from (the extracted wheel / install root)")
    ap.add_argument("--device", type=int, default=0)
    ap.add_argument("--stream", choices=("dedicated", "default"), default="dedicated",
                    help="stream both backends use: a new non-default stream (default) or the device's default stream")
    ap.add_argument("--seed", type=int, default=20261116)
    ap.add_argument("--case", action="append", type=parse_case, metavar="B,H,Sq,Sk,D,noncausal|causal",
                    help="repeatable; replaces the default case list")
    ap.add_argument("--quick", action="store_true", help="two small cases and 3 rounds (smoke-level run, still all gates)")
    ap.add_argument("--check-only", action="store_true", help="run the correctness/backend gates, skip all timing")
    ap.add_argument("--torch-paths", choices=("sdpa", "sdpa,aten"), default="sdpa,aten",
                    help="PyTorch tiers to include; 'aten' calls the internal efficient-attention ops directly")
    ap.add_argument("--kernel-profile", action="store_true", help="also record per-call CUDA activity with torch.profiler (needs CUPTI)")
    ap.add_argument("--profile-iters", type=int, default=3)
    ap.add_argument("--warmup", type=int, default=5)
    ap.add_argument("--calib-iters", type=int, default=3)
    ap.add_argument("--target-ms", type=float, default=150.0, help="target duration of one batched timing round per path")
    ap.add_argument("--max-iters", type=int, default=2000)
    ap.add_argument("--rounds", type=int, default=7)
    ap.add_argument("--per-call-iters", type=int, default=50)
    ap.add_argument("--host-iters", type=int, default=20)
    ap.add_argument("--tol-out", type=float, default=ABS_TOL_OUT)
    ap.add_argument("--tol-lse", type=float, default=ABS_TOL_LSE)
    ap.add_argument("--tol-grad-rel", type=float, default=REL_TOL_GRAD)
    ap.add_argument("--max-working-set-mib", type=int, default=1024)
    ap.add_argument("--deadline-sec", type=float, default=900.0)
    ap.add_argument("--lock", default=DEFAULT_LOCK)
    ap.add_argument("--wait", action="store_true", help="wait for the build lock instead of refusing")
    ap.add_argument("--allow-multiple-cudart", action="store_true",
                    help="permit a library that does not share torch's single libcudart (recorded in the report)")
    ap.add_argument("--json", metavar="PATH", help="write the full report here (must not exist)")
    args = ap.parse_args(argv)
    if args.quick and args.case:
        ap.error("--quick and --case are mutually exclusive")
    if args.quick:
        args.rounds = min(args.rounds, 3)
    for name in ("warmup", "calib_iters", "rounds", "per_call_iters", "host_iters", "max_iters", "profile_iters"):
        if getattr(args, name) < 1:
            ap.error(f"--{name.replace('_', '-')} must be >= 1")
    args.torch_paths = args.torch_paths.split(",")
    return args


def run(args, report):
    # ---- environment gates
    if not os.path.isabs(args.lib) or not os.path.isfile(args.lib):
        raise GateError(f"--lib must be an absolute path of an existing file: {args.lib}")
    root = pathlib.Path(args.torch_root).resolve()
    if not pathlib.Path(torch.__file__).resolve().is_relative_to(root):
        raise GateError(f"torch was not imported from --torch-root: {torch.__file__}")
    if os.environ.get("CUDA_LAUNCH_BLOCKING", "0") not in ("", "0"):
        raise GateError("CUDA_LAUNCH_BLOCKING is set; it serialises launches and invalidates host/GPU accounting")
    if torch.version.cuda != "12.6":
        raise GateError(f"expected a CUDA 12.6 PyTorch build (torch.version.cuda={torch.version.cuda!r})")
    cases = args.case or (QUICK_CASES if args.quick else DEFAULT_CASES)
    for c in cases:
        errs = validate_case(c)
        if errs:
            raise GateError(f"{c.name}: " + "; ".join(errs))
        if working_set_bytes(c) > args.max_working_set_mib << 20:
            raise GateError(f"{c.name}: estimated working set {working_set_bytes(c) >> 20} MiB exceeds --max-working-set-mib "
                            f"{args.max_working_set_mib}")
    lock_fd = acquire_lock(args.lock, args.wait)  # noqa: F841 - held for the process lifetime; taken before any GPU use
    safety = Safety(args.deadline_sec)
    safety.require_start()
    if not torch.cuda.is_available() or not 0 <= args.device < torch.cuda.device_count():
        raise GateError(f"CUDA device {args.device} is not available to torch")
    torch.cuda.set_device(args.device)
    if torch.cuda.get_device_capability(args.device) != (7, 2):
        raise GateError(f"device capability {torch.cuda.get_device_capability(args.device)}, need (7, 2); the library is sm_72 only")
    if float((torch.ones(8, device=f"cuda:{args.device}") * 2).sum().item()) != 16.0:
        raise GateError("basic CUDA operation returned a wrong value")

    # ---- one CUDA runtime in the process, shared with the library
    machine, needed = elf_summary(args.lib)
    cudart_paths = mapped_cudart()
    soname = f"libcudart.so.{torch.version.cuda.split('.')[0]}"
    lib_problems = []
    if machine != 183:
        lib_problems.append(f"ELF e_machine {machine} is not AArch64 (183)")
    if soname not in needed:
        lib_problems.append(f"library does not depend on {soname} (static CUDA runtime?); DT_NEEDED={needed}")
    if len(cudart_paths) != 1 or not os.path.basename(cudart_paths[0]).startswith(soname):
        lib_problems.append(f"process maps libcudart files {cudart_paths}, expected exactly one {soname}* shared with the library")
    if lib_problems and not args.allow_multiple_cudart:
        raise GateError("; ".join(lib_problems) + " (use --allow-multiple-cudart to record and accept)")
    cudart = CudaRuntime(cudart_paths[0] if len(cudart_paths) == 1 else None)
    lib = XavierLib(args.lib, cudart)
    after = mapped_cudart()
    if after != cudart_paths and not args.allow_multiple_cudart:
        raise GateError(f"loading the library changed the mapped libcudart set: {cudart_paths} -> {after}")

    integ_before = integration_snapshot()
    if integ_before is not None and integ_before["enabled"]:
        raise GateError("torch.ops.xavier_flash is enabled (XAVIER_FA=1?); the PyTorch baseline would run xavier kernels. "
                        "Unset XAVIER_FA or call torch.ops.xavier_flash.set_enabled(False) before this tool.")

    props = torch.cuda.get_device_properties(args.device)
    device = torch.device("cuda", args.device)
    stream = torch.cuda.Stream(device=device) if args.stream == "dedicated" else torch.cuda.default_stream(device)
    report["meta"] = {
        "script_sha256": sha256_file(__file__), "argv": sys.argv[1:], "python": sys.version, "torch": torch.__version__,
        "torch_git": torch.version.git_version, "torch_cuda": torch.version.cuda, "torch_file": torch.__file__,
        "device": {"index": args.device, "name": props.name, "capability": [props.major, props.minor],
                   "multi_processor_count": props.multi_processor_count, "total_memory": props.total_memory},
        "cuda_versions": cudart.versions(), "library": {"path": args.lib, "sha256": sha256_file(args.lib), "elf_needed": needed,
                                                        "cudart_in_process": cudart_paths, "problems_accepted": lib_problems},
        "stream": {"mode": args.stream, "handle": hex(stream.cuda_stream)},
        "env": {k: os.environ.get(k) for k in ("XAVIER_FA", "XAVIER_FA_TRACE", "CUDA_MODULE_LOADING", "CUDA_VISIBLE_DEVICES",
                                                "CUDA_LAUNCH_BLOCKING", "LD_LIBRARY_PATH")},
        "deterministic_algorithms": torch.are_deterministic_algorithms_enabled(),
        "xavier_integration_before": integ_before, "devfreq": gpu_devfreq(),
        "sensors_start": dict(zip(("temp_mc", "ram_pct"), read_sensors())),
    }
    print(f"torch {torch.__version__} (git {torch.version.git_version}) CUDA {torch.version.cuda} on {props.name} sm_{props.major}{props.minor}")
    print(f"library {args.lib}\n  sha256 {report['meta']['library']['sha256']}\n  libcudart in process: {cudart_paths}  cuda versions: {report['meta']['cuda_versions']}")
    print(f"stream: {args.stream} handle {stream.cuda_stream:#x}; xavier PyTorch integration: "
          f"{'absent (stock build)' if integ_before is None else 'present, disabled'}")
    print(f"GPU devfreq: {report['meta']['devfreq'] if report['meta']['devfreq'] else 'not exposed (no clock context available)'}")

    from torch.nn.attention import SDPBackend, sdpa_kernel

    with torch.cuda.device(device), torch.cuda.stream(stream), sdpa_kernel([SDPBackend.EFFICIENT_ATTENTION]):
        flags = {"flash": torch.backends.cuda.flash_sdp_enabled(), "mem_efficient": torch.backends.cuda.mem_efficient_sdp_enabled(),
                 "math": torch.backends.cuda.math_sdp_enabled(), "cudnn": torch.backends.cuda.cudnn_sdp_enabled()}
        report["meta"]["sdp_flags_in_forced_context"] = flags
        if flags != {"flash": False, "mem_efficient": True, "math": False, "cudnn": False}:
            raise GateError(f"sdpa_kernel(EFFICIENT_ATTENTION) did not isolate the backend: {flags}")
        if not torch.is_grad_enabled():
            raise GateError("autograd is disabled; SDPA would not compute the logsumexp")
        ctx = Ctx(args, lib, device, stream, Timer(stream, max(args.per_call_iters, 1)), safety, args.torch_paths)
        ctx.assert_stream()
        report["cases"] = []
        for case in cases:
            rec = run_case(case, ctx)
            report["cases"].append(rec)
            print_case(rec)
        stream.synchronize()
        ctx.assert_stream()

    integ_after = integration_snapshot()
    if integ_before is not None:
        sel = {d: integ_after["stats"][d]["selected"] - integ_before["stats"][d]["selected"] for d in ("forward", "backward")}
        report["meta"]["xavier_integration_selected_delta"] = sel
        print(f"\nxavier PyTorch integration selections during run: {sel}")
        if any(sel.values()):
            report["cases"].append({"name": "integration_isolation", "failures": [f"PyTorch paths selected xavier kernels: {sel}"],
                                    "checks": {}, "timing": None})
    report["meta"]["sensors_max"] = {"temp_mc": safety.max_temp_mc, "ram_pct": safety.max_ram_pct}


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    if args.json and os.path.exists(args.json):
        print(f"environment gate failed: --json target already exists: {args.json}", file=sys.stderr)
        return 2
    report = {"aborted": None}
    code = 0
    try:
        run(args, report)
    except GateError as exc:
        print(f"environment gate failed: {exc}", file=sys.stderr)
        report["aborted"] = f"gate: {exc}"
        code = 2
    except SafetyAbort as exc:
        print(str(exc), file=sys.stderr)
        report["aborted"] = str(exc)
        code = 1
    except Exception as exc:  # noqa: BLE001 - a raising path invalidates the comparison; reported with its type, never swallowed
        import traceback
        traceback.print_exc()
        report["aborted"] = f"{type(exc).__name__}: {exc}"
        code = 1
    finally:
        if args.json:
            with open(args.json, "x") as f:
                json.dump(sanitize(report), f, indent=2)
                f.write("\n")
            print(f"report written to {args.json}")
    failures = [(c["name"], m) for c in report.get("cases", []) for m in c["failures"]]
    if failures and code == 0:
        code = 1
    if failures:
        print("\nFAILURES:\n  " + "\n  ".join(f"{n}: {m}" for n, m in failures), file=sys.stderr)
    elif code == 0:
        print("\nall gates passed; timings are measurements of this run only")
    return code


if __name__ == "__main__":
    sys.exit(main())
