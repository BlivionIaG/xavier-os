#!/usr/bin/env python3
"""freeze_shapes.py - replace symbolic (dim_param) dimensions with fixed values.

Why: ONNX Runtime keeps symbolic-shape bookkeeping on the CPU. A model exported with a dynamic batch (or
sequence) dimension can carry hundreds of Shape/Gather/Concat/Cast nodes that the graph partitioner assigns to
the CPU EP, so `session.disable_cpu_ep_fallback=1` fails even though every compute op has a CUDA kernel. Fixing
the dimensions lets ORT constant-fold the shape subgraph at load; on the board this took TFBertForQuestionAnswering
from 1235 CPU nodes to 0 (report 45). The trade-off is explicit: the frozen model no longer accepts other sizes.

The model is also re-stamped to IR version 10 when it is newer, because this ONNX Runtime (1.22) refuses IR 11+;
and it refuses opset 23+. Opset conversion is not attempted here: print the command and stop.

Usage:
  freeze_shapes.py --model in.onnx --output out.onnx [--default 1] [--dim NAME=VALUE ...] [--check]
    --default N      value for every dim_param dimension (default 1)
    --dim NAME=VALUE set the first dim_param dimension of input NAME to VALUE; NAME:INDEX=VALUE picks a dimension
    --check          after saving, create a CUDA-only session (CPU fallback disabled) and report PASS/FAIL

Exit: 0 PASS, 1 FAIL, 2 usage error. Owner: OrtCuda.
"""
import argparse
import sys

try:
    import numpy as np
    import onnx
    import onnxruntime as ort
except ImportError as e:
    sys.exit(f"FAIL missing {e.name}: run with the venv interpreter "
             f"(e.g. /var/tmp/ort-venv/bin/python {sys.argv[0]})")

MAX_IR = 10
MAX_OPSET = 22


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True)
    ap.add_argument("--output", required=True)
    ap.add_argument("--default", type=int, default=1)
    ap.add_argument("--dim", action="append", default=[])
    ap.add_argument("--check", action="store_true")
    args = ap.parse_args()

    model = onnx.load(args.model)
    opsets = [(o.domain or "ai.onnx", o.version) for o in model.opset_import]
    for domain, version in opsets:
        if domain == "ai.onnx" and version > MAX_OPSET:
            print(f"FAIL opset {version} > {MAX_OPSET}: this ORT build cannot load it; convert first, e.g.\n"
                  f"  python -c 'import onnx; m=onnx.load(\"{args.model}\"); "
                  f"m=onnx.version_converter.convert_version(m, {MAX_OPSET}); onnx.save(m, \"{args.output}\")'",
                  file=sys.stderr)
            return 1
    if model.ir_version > MAX_IR:
        print(f"INFO IR version {model.ir_version} -> {MAX_IR} (ORT 1.22 max)")
        model.ir_version = MAX_IR

    overrides = {}
    for item in args.dim:
        if "=" not in item:
            print(f"FAIL --dim needs NAME=VALUE, got {item!r}", file=sys.stderr)
            return 2
        name, value = item.rsplit("=", 1)
        try:
            value = int(value)
        except ValueError:
            print(f"FAIL --dim value is not an integer: {item!r}", file=sys.stderr)
            return 2
        overrides[name] = value

    changed = 0
    used = set()
    for inp in model.graph.input:
        dims = inp.type.tensor_type.shape.dim
        for idx, dim in enumerate(dims):
            if not dim.dim_param:
                continue
            key = f"{inp.name}:{idx}"
            if key in overrides:
                value = overrides[key]
                used.add(key)
            elif inp.name in overrides and inp.name not in used:
                value = overrides[inp.name]
                used.add(inp.name)
            else:
                value = args.default
            print(f"INFO {inp.name}[{idx}] {dim.dim_param} -> {value}")
            dim.ClearField("dim_param")
            dim.dim_value = value
            changed += 1

    for key in overrides:
        if key not in used and not any(key == i.name for i in model.graph.input):
            print(f"WARN --dim {key} matched no symbol", file=sys.stderr)

    if changed == 0:
        print("INFO no symbolic dimensions to freeze")
    try:
        onnx.shape_inference.infer_shapes(model, strict_mode=False)
    except Exception as e:
        print(f"WARN shape inference failed ({str(e).splitlines()[0][:200]}); saving without inferred shapes")
    onnx.save(model, args.output)
    print(f"INFO wrote {args.output} ({changed} dimension(s) frozen)")

    if args.check:
        so = ort.SessionOptions()
        so.log_severity_level = 4
        so.add_session_config_entry("session.disable_cpu_ep_fallback", "1")
        try:
            sess = ort.InferenceSession(args.output, sess_options=so, providers=["CUDAExecutionProvider"])
        except Exception as e:
            print(f"FAIL CUDA-only session: {str(e).splitlines()[0][:300]}")
            return 1
        feeds = {}
        rng = np.random.default_rng(0)
        for i in sess.get_inputs():
            shape = [d if isinstance(d, int) else 1 for d in i.shape]
            if i.type == "tensor(float)":
                feeds[i.name] = rng.standard_normal(shape).astype(np.float32)
            elif i.type == "tensor(float16)":
                feeds[i.name] = rng.standard_normal(shape).astype(np.float16)
            elif i.type in ("tensor(int64)", "tensor(int32)", "tensor(int8)", "tensor(uint8)", "tensor(bool)"):
                feeds[i.name] = np.zeros(shape, dtype=i.type.split("(")[1].rstrip(")"))
            else:
                print(f"FAIL unsupported input type {i.type} for the check")
                return 1
        sess.run(None, feeds)
        print(f"PASS whole graph on {sess.get_providers()[0]} ({len(feeds)} input(s) run)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
