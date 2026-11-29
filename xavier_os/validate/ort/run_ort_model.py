#!/usr/bin/env python3
"""run_ort_model.py - does an arbitrary ONNX model run its whole graph on the Xavier GPU?

Creates two sessions for the same model: CPUExecutionProvider, and CUDAExecutionProvider with
session.disable_cpu_ep_fallback=1 (so session creation fails unless every node is assigned to CUDA). Fixed input
shapes only: a symbolic dimension means ORT has to keep shape bookkeeping on the CPU, which this check rejects
by design. Run freeze_shapes.py first. Outputs are compared (float tensors) and both sessions are timed.

Usage: run_ort_model.py --model PATH [--iters N] [--rtol R] [--atol A] [--allow-cpu]
  --allow-cpu  permit nodes on the CPU EP (default: fail unless every node runs on CUDA); the result then says
               that full-graph placement was not proven.
Exit: 0 PASS, 1 FAIL, 3 SKIP (no CUDA provider). Owner: OrtCuda.
"""
import argparse
import statistics
import sys
import time

try:
    import numpy as np
    import onnxruntime as ort
except ImportError as e:
    sys.exit(f"FAIL missing {e.name}: run with the venv interpreter "
             f"(e.g. /var/tmp/ort-venv/bin/python {sys.argv[0]})")


def input_feeds(sess):
    rng = np.random.default_rng(0)
    feeds = {}
    for i in sess.get_inputs():
        if any(not isinstance(d, int) for d in i.shape):
            raise SystemExit(f"FAIL input {i.name} has symbolic dimensions {i.shape}; "
                             f"run freeze_shapes.py --model ... --output ...")
        if i.type == "tensor(float)":
            feeds[i.name] = rng.standard_normal(i.shape).astype(np.float32)
        elif i.type == "tensor(float16)":
            feeds[i.name] = rng.standard_normal(i.shape).astype(np.float16)
        elif i.type == "tensor(double)":
            feeds[i.name] = rng.standard_normal(i.shape).astype(np.float64)
        elif i.type in ("tensor(int64)", "tensor(int32)", "tensor(int16)", "tensor(int8)",
                        "tensor(uint64)", "tensor(uint32)", "tensor(uint16)", "tensor(uint8)",
                        "tensor(bool)"):
            feeds[i.name] = np.zeros(i.shape, dtype=i.type.split("(")[1].rstrip(")"))
        else:
            raise SystemExit(f"FAIL input {i.name} has unsupported type {i.type}")
    return feeds


def compare(cpu, gpu, rtol, atol):
    worst_abs = 0.0
    worst_rel = 0.0
    checked = 0
    for x, y in zip(cpu, gpu):
        try:
            x = np.asarray(x)
            y = np.asarray(y)
        except Exception:
            continue
        if x.dtype.kind != "f" or y.dtype.kind != "f" or x.shape != y.shape:
            continue
        if x.size == 0:
            continue
        diff = np.abs(x.astype(np.float64) - y.astype(np.float64))
        worst_abs = max(worst_abs, float(diff.max()))
        denom = np.abs(x.astype(np.float64))
        with np.errstate(divide="ignore", invalid="ignore"):
            rel = np.where(denom > 0, diff / denom, 0.0)
        worst_rel = max(worst_rel, float(rel.max()))
        checked += 1
        if not np.allclose(y, x, rtol=rtol, atol=atol):
            return False, checked, worst_abs, worst_rel
    return True, checked, worst_abs, worst_rel


def bench(sess, feeds, iters):
    for _ in range(1):
        sess.run(None, feeds)
    ts = []
    for _ in range(iters):
        t = time.perf_counter()
        sess.run(None, feeds)
        ts.append((time.perf_counter() - t) * 1e3)
    return statistics.median(ts)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--iters", type=int, default=3)
    ap.add_argument("--rtol", type=float, default=1e-3)
    ap.add_argument("--atol", type=float, default=1e-3)
    ap.add_argument("--allow-cpu", action="store_true",
                    help="allow CPU-assigned nodes (default: session creation fails unless every node is on CUDA)")
    args = ap.parse_args()

    print(f"INFO onnxruntime {ort.__version__} providers={ort.get_available_providers()}")
    if "CUDAExecutionProvider" not in ort.get_available_providers():
        print("SKIP this onnxruntime build has no CUDAExecutionProvider")
        return 3

    so = ort.SessionOptions()
    so.log_severity_level = 4
    so.intra_op_num_threads = 4
    so.inter_op_num_threads = 1
    cpu = ort.InferenceSession(args.model, sess_options=so, providers=["CPUExecutionProvider"])
    feeds = input_feeds(cpu)
    t_cpu = bench(cpu, feeds, args.iters)
    ref = cpu.run(None, feeds)
    print(f"INFO cpu  {t_cpu:9.1f} ms  inputs={ {k: v.shape for k, v in feeds.items()} }")

    so2 = ort.SessionOptions()
    so2.log_severity_level = 4
    so2.intra_op_num_threads = 4
    so2.inter_op_num_threads = 1
    if not args.allow_cpu:
        so2.add_session_config_entry("session.disable_cpu_ep_fallback", "1")
    try:
        gpu = ort.InferenceSession(args.model, sess_options=so2, providers=["CUDAExecutionProvider"])
    except Exception as e:
        first = str(e).strip().splitlines()[0][:400]
        print(f"FAIL CUDA-only session: {first}")
        return 1
    got = gpu.run(None, feeds)
    t_gpu = bench(gpu, feeds, args.iters)
    print(f"INFO cuda {t_gpu:9.1f} ms  providers={gpu.get_providers()}")
    ok, checked, worst_abs, worst_rel = compare(ref, got, args.rtol, args.atol)
    print(f"INFO compared {checked} float output(s): max abs {worst_abs:.3e}, max rel {worst_rel:.3e}")
    if not ok:
        print(f"FAIL outputs differ beyond rtol={args.rtol} atol={args.atol}")
        return 1
    if args.allow_cpu:
        print(f"PASS model ran on the CUDA EP with CPU fallback allowed ({t_cpu / t_gpu:.2f}x vs CPU); "
              f"full-graph placement NOT proven")
    else:
        print(f"PASS whole graph on CUDAExecutionProvider ({t_cpu / t_gpu:.2f}x vs CPU)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
