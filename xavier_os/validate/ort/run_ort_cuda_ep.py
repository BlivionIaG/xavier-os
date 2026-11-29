#!/usr/bin/env python3
"""run_ort_cuda_ep.py - does ONNX Runtime execute on the Xavier GPU through the CUDA execution provider?

Builds a small deterministic ONNX graph (conv -> relu -> global average pool -> matmul -> softmax), runs it twice:
once with the CPUExecutionProvider and once with CUDAExecutionProvider as the ONLY provider (no silent CPU fallback),
and compares the outputs against an independent NumPy reference.

Exit: 0 PASS, 1 FAIL, 3 SKIP (no CUDA provider in this ORT build).
Usage: run_ort_cuda_ep.py [--work DIR]
Owner: OrtCuda.
"""
import argparse
import os
import sys
import time

import numpy as np


def reference(x, w, b, wm, bm):
    # conv 3->8, 3x3, no padding, stride 1; then relu; global average pool; matmul; softmax
    n, c, h, wd = x.shape
    oh, ow = h - 2, wd - 2
    y = np.zeros((n, 8, oh, ow), dtype=np.float64)
    for oc in range(8):
        acc = np.zeros((n, oh, ow), dtype=np.float64)
        for ic in range(c):
            for ky in range(3):
                for kx in range(3):
                    acc += x[:, ic, ky:ky + oh, kx:kx + ow] * float(w[oc, ic, ky, kx])
        y[:, oc] = acc + float(b[oc])
    y = np.maximum(y, 0.0)
    g = y.mean(axis=(2, 3))
    z = g @ wm + bm
    z = z - z.max(axis=1, keepdims=True)
    e = np.exp(z)
    return e / e.sum(axis=1, keepdims=True)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default="/var/tmp/ort-cuda-ep")
    ap.add_argument("--model-only", action="store_true", help="write the ONNX model and exit (reused by the OpenCV check)")
    args = ap.parse_args()
    os.makedirs(args.work, exist_ok=True)

    try:
        import onnxruntime as ort
    except ImportError as e:
        print(f"FAIL onnxruntime not importable: {e}")
        return 1
    import onnx
    from onnx import helper, TensorProto

    providers = ort.get_available_providers()
    print(f"INFO onnxruntime {ort.__version__} providers={providers}")

    rng = np.random.default_rng(1234)
    x = rng.standard_normal((1, 3, 32, 32)).astype(np.float32)
    w = (rng.standard_normal((8, 3, 3, 3)) * 0.1).astype(np.float32)
    b = (rng.standard_normal((8,)) * 0.05).astype(np.float32)
    wm = (rng.standard_normal((8, 4)) * 0.2).astype(np.float32)
    bm = (rng.standard_normal((4,)) * 0.05).astype(np.float32)

    nodes = [
        # kernel_shape: onnxruntime infers it from the initializer, OpenCV's importer does not.
        helper.make_node("Conv", ["x", "w", "b"], ["c"], pads=[0, 0, 0, 0], strides=[1, 1], kernel_shape=[3, 3]),
        helper.make_node("Relu", ["c"], ["r"]),
        helper.make_node("GlobalAveragePool", ["r"], ["g"]),
        helper.make_node("Flatten", ["g"], ["f"], axis=1),
        helper.make_node("MatMul", ["f", "wm"], ["m"]),
        helper.make_node("Add", ["m", "bm"], ["a"]),
        helper.make_node("Softmax", ["a"], ["y"], axis=1),
    ]
    graph = helper.make_graph(
        nodes, "xavier-ort-cuda-ep",
        [helper.make_tensor_value_info("x", TensorProto.FLOAT, [1, 3, 32, 32])],
        [helper.make_tensor_value_info("y", TensorProto.FLOAT, [1, 4])],
        [helper.make_tensor("w", TensorProto.FLOAT, list(w.shape), w.ravel().tolist()),
         helper.make_tensor("b", TensorProto.FLOAT, list(b.shape), b.ravel().tolist()),
         helper.make_tensor("wm", TensorProto.FLOAT, list(wm.shape), wm.ravel().tolist()),
         helper.make_tensor("bm", TensorProto.FLOAT, list(bm.shape), bm.ravel().tolist())],
    )
    model = helper.make_model(graph, opset_imports=[helper.make_opsetid("", 17)], producer_name="xavier-validate")
    model.ir_version = 9
    onnx.checker.check_model(model)
    path = os.path.join(args.work, "ort-cuda-ep.onnx")
    onnx.save(model, path)
    print(f"INFO model written to {path}")
    if args.model_only:
        return 0

    if not args.model_only and "CUDAExecutionProvider" not in providers:
        print("SKIP this onnxruntime build has no CUDAExecutionProvider")
        return 3

    want = reference(x.astype(np.float64), w.astype(np.float64), b.astype(np.float64),
                     wm.astype(np.float64), bm.astype(np.float64))

    out = {}
    for name, provs in (("CPU", ["CPUExecutionProvider"]), ("CUDA", ["CUDAExecutionProvider"])):
        t0 = time.monotonic()
        so = ort.SessionOptions()
        so.log_severity_level = 3
        if name == "CUDA":
            # ONNX Runtime always registers the CPU EP as the fallback; this makes session creation fail unless
            # every node was assigned to the CUDA provider, so a "working" session cannot be a silent CPU run.
            so.add_session_config_entry("session.disable_cpu_ep_fallback", "1")
        sess = ort.InferenceSession(path, sess_options=so, providers=provs)
        t_init = time.monotonic() - t0
        if not sess.get_providers() or sess.get_providers()[0] != provs[0]:
            print(f"FAIL {name}: first session provider in {sess.get_providers()} is not {provs[0]}")
            return 1
        if name == "CUDA" and "CPUExecutionProvider" in sess.get_providers():
            print("INFO the CPU EP stays registered as the fallback; disable_cpu_ep_fallback=1 would have failed "
                  "session creation if any node had been assigned to it")
        t0 = time.monotonic()
        out[name] = np.asarray(sess.run(None, {"x": x})[0])
        t_run = time.monotonic() - t0
        print(f"INFO {name}: init {t_init * 1000:.1f} ms, run {t_run * 1000:.2f} ms, providers {sess.get_providers()}")

    diff_gpu = float(np.max(np.abs(out["CUDA"] - want)))
    diff_cpu = float(np.max(np.abs(out["CPU"] - want)))
    diff_x = float(np.max(np.abs(out["CUDA"] - out["CPU"])))
    print(f"INFO max |CUDA - numpy reference| = {diff_gpu:.3e}; |CPU - numpy| = {diff_cpu:.3e}; |CUDA - CPU| = {diff_x:.3e}")
    print(f"INFO output {out['CUDA'].ravel().tolist()}")
    if diff_gpu > 1e-4:
        print("FAIL the CUDA execution provider output disagrees with the NumPy reference")
        return 1
    print("PASS onnxruntime CUDA execution provider ran the whole graph (CPU fallback disabled) and matches NumPy")
    return 0


if __name__ == "__main__":
    sys.exit(main())
