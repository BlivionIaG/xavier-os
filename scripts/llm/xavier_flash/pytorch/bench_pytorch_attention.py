#!/usr/bin/env python3
"""Benchmark the opt-in xavier sm_72 attention kernels against the stock SDPA efficient backend.

Measures the same PyTorch SDPA call with the xavier hook disabled (stock CUTLASS memory-efficient kernels,
the only sm_72 backend PyTorch selects) and enabled (xavier_fa_*). Forward and forward+backward, median of
several timed iterations after warmup. Also reports peak allocated memory and a numeric comparison against
the stock output. The GPU clock is ramped to its top devfreq OPP before timing: the podgov starts at the
minimum and would otherwise bias the first configs (measured 2026-11-25: d64 prefill 6.0 vs 11.2 ms,
same binary). The observed clock is printed and stored in the JSON.

This is a measurement script, not a correctness gate: correctness lives in test_pytorch_integration.py.
Run on the board with the private wheel or a temporary linked library, when no source build holds the GPU:

  xavier-cuda-12.6-env python bench_pytorch_attention.py [--json OUT] [--check]

Exit 0 on a completed run; 2 when the environment gate fails. --check additionally compares xavier and
stock outputs (fp16 tolerance 2e-2 max abs) and gradients, and exits 1 on a mismatch.
"""
import argparse
import json
import math
import statistics
import sys

import torch
import torch.nn.functional as F


def gate():
    problems = []
    if not torch.cuda.is_available():
        problems.append("CUDA is not available")
    else:
        cap = torch.cuda.get_device_capability()
        if cap != (7, 2):
            problems.append(f"device capability {cap}, need sm_72")
    try:
        info = torch.ops.xavier_flash.build_info()
    except AttributeError:
        problems.append("torch.ops.xavier_flash is missing (wheel built without USE_XAVIER_FLASH?)")
    else:
        for marker in ("top_left_nonsquare=1", "dim<=256", "gqa_routing=1", "dropout_rng=1"):
            if marker not in info:
                problems.append(f"build_info lacks {marker}: {info!r}")
    if problems:
        print("environment gate failed:\n  " + "\n  ".join(problems), file=sys.stderr)
        sys.exit(2)
    return info


def stats():
    return json.loads(torch.ops.xavier_flash.stats())


def time_pair(fn_a, fn_b, warmup=2, iters=5):
    """Time two variants alternately so a drifting GPU clock affects both equally."""
    for _ in range(warmup):
        fn_a()
        fn_b()
    torch.cuda.synchronize()
    times = {"a": [], "b": []}
    for i in range(iters):
        order = (("a", fn_a), ("b", fn_b)) if i % 2 == 0 else (("b", fn_b), ("a", fn_a))
        for key, fn in order:
            start = torch.cuda.Event(enable_timing=True)
            end = torch.cuda.Event(enable_timing=True)
            start.record()
            fn()
            end.record()
            torch.cuda.synchronize()
            times[key].append(start.elapsed_time(end))
    return statistics.median(times["a"]), statistics.median(times["b"])


def sdpa(q, k, v, mask, enable_gqa):
    from torch.nn.attention import SDPBackend, sdpa_kernel
    from torch.nn.attention.bias import causal_lower_right

    attn_mask, is_causal = None, False
    if mask == "top_left":
        is_causal = True
    elif mask == "bottom_right":
        attn_mask = causal_lower_right(q.shape[-2], k.shape[-2])
    with sdpa_kernel([SDPBackend.EFFICIENT_ATTENTION]):
        return F.scaled_dot_product_attention(
            q, k, v, attn_mask=attn_mask, is_causal=is_causal, enable_gqa=enable_gqa)


CONFIGS = [
    # name, B, Hq, Hkv, Sq, Sk, D, mask
    ("mha_prefill_2048_d64", 1, 8, 8, 2048, 2048, 64, "top_left"),
    ("mha_prefill_2048_d128", 1, 8, 8, 2048, 2048, 128, "top_left"),
    ("mha_prefill_1024_d128", 1, 8, 8, 1024, 1024, 128, "top_left"),
    ("gqa_prefill_2048_d128", 1, 8, 2, 2048, 2048, 128, "top_left"),
    ("mha_decode_2048_d128", 1, 8, 8, 1, 2048, 128, "top_left"),
    ("mha_prefill_2048_d256", 1, 4, 4, 2048, 2048, 256, "top_left"),
    ("mha_prefill_1024_d128_nocausal", 1, 8, 8, 1024, 1024, 128, "none"),
]


def make_inputs(b, hq, hkv, sq, sk, d, dtype):
    g = torch.Generator(device="cpu").manual_seed(1234)
    q = torch.randn(b, hq, sq, d, generator=g).to(dtype).cuda()
    k = torch.randn(b, hkv, sk, d, generator=g).to(dtype).cuda()
    v = torch.randn(b, hkv, sk, d, generator=g).to(dtype).cuda()
    return q, k, v


def run_config(cfg, check):
    name, b, hq, hkv, sq, sk, d, mask = cfg
    q, k, v = make_inputs(b, hq, hkv, sq, sk, d, torch.float16)
    enable_gqa = hq != hkv
    fwd_flops = 4 * b * hq * sq * sk * d  # two matmuls, full rectangle
    rows = {}
    outputs = {}
    for mode in ("stock", "xavier"):
        torch.ops.xavier_flash.set_enabled(mode == "xavier")
        torch.cuda.empty_cache()
        torch.cuda.reset_peak_memory_stats()
        base = torch.cuda.memory_allocated()
        torch.ops.xavier_flash.reset_stats()
        with torch.no_grad():
            out = sdpa(q, k, v, mask, enable_gqa)
        torch.cuda.synchronize()
        peak = torch.cuda.max_memory_allocated() - base
        s = stats()
        selected = s["forward"]["selected"]
        if mode == "xavier" and selected != 1:
            raise RuntimeError(f"{name}: xavier forward not selected: {s['forward']}")
        if mode == "stock" and selected != 0:
            raise RuntimeError(f"{name}: stock forward unexpectedly selected the xavier hook")
        rows[mode] = dict(peak_mib=peak / 2**20)
        outputs[mode] = out
        torch.ops.xavier_flash.set_enabled(False)

    def fwd_run(mode):
        def run():
            torch.ops.xavier_flash.set_enabled(mode == "xavier")
            with torch.no_grad():
                return sdpa(q, k, v, mask, enable_gqa)
        return run

    ms_stock, ms_xavier = time_pair(fwd_run("stock"), fwd_run("xavier"))
    torch.ops.xavier_flash.set_enabled(False)
    for mode, ms in (("stock", ms_stock), ("xavier", ms_xavier)):
        rows[mode]["ms"] = ms
        rows[mode]["tflops"] = fwd_flops / ms / 1e9

    # backward: same upstream gradient for both paths, and the xavier backward must be selected.
    w = torch.ones_like(q)
    bwd = {}
    for mode in ("stock", "xavier"):
        torch.ops.xavier_flash.set_enabled(mode == "xavier")
        torch.ops.xavier_flash.reset_stats()

        def step():
            qq = q.detach().requires_grad_(True)
            kk = k.detach().requires_grad_(True)
            vv = v.detach().requires_grad_(True)
            o = sdpa(qq, kk, vv, mask, enable_gqa)
            o.backward(w)
            return qq.grad, kk.grad, vv.grad

        grads = step()
        torch.cuda.synchronize()
        s = stats()
        if mode == "xavier" and s["backward"]["selected"] != 1:
            raise RuntimeError(f"{name}: xavier backward not selected: {s['backward']}")
        torch.ops.xavier_flash.set_enabled(False)
        if mode == "xavier":
            xgrads = grads
        else:
            sgrads = grads

    def bwd_run(mode):
        def run():
            torch.ops.xavier_flash.set_enabled(mode == "xavier")
            qq = q.detach().requires_grad_(True)
            kk = k.detach().requires_grad_(True)
            vv = v.detach().requires_grad_(True)
            o = sdpa(qq, kk, vv, mask, enable_gqa)
            o.backward(w)
            return qq.grad, kk.grad, vv.grad
        return run

    ms_stock, ms_xavier = time_pair(bwd_run("stock"), bwd_run("xavier"))
    torch.ops.xavier_flash.set_enabled(False)
    for mode, ms in (("stock", ms_stock), ("xavier", ms_xavier)):
        bwd[mode] = dict(ms=ms, tflops=2 * fwd_flops / ms / 1e9)

    diff = None
    if check:
        diff = float((outputs["xavier"].float() - outputs["stock"].float()).abs().max())
        gdiff = max(float((a.float() - b.float()).abs().max()) for a, b in zip(xgrads, sgrads))
        if diff > 2e-2 or gdiff > 2e-2:
            raise RuntimeError(f"{name}: xavier/stock mismatch out={diff} grad={gdiff}")

    return dict(
        name=name, b=b, hq=hq, hkv=hkv, sq=sq, sk=sk, d=d, mask=mask,
        fwd_stock_ms=rows["stock"]["ms"], fwd_xavier_ms=rows["xavier"]["ms"],
        fwd_speedup=rows["stock"]["ms"] / rows["xavier"]["ms"],
        fwd_stock_tflops=rows["stock"]["tflops"], fwd_xavier_tflops=rows["xavier"]["tflops"],
        fwd_stock_peak_mib=rows["stock"]["peak_mib"], fwd_xavier_peak_mib=rows["xavier"]["peak_mib"],
        bwd_stock_ms=bwd["stock"]["ms"], bwd_xavier_ms=bwd["xavier"]["ms"],
        bwd_speedup=bwd["stock"]["ms"] / bwd["xavier"]["ms"],
        out_max_abs_diff=diff,
    )


def _devfreq_attr(name):
    import glob
    for path in glob.glob(f"/sys/class/devfreq/*gpu*/{name}"):
        try:
            with open(path, encoding="ascii") as f:
                return int(f.read().strip())
        except (OSError, ValueError):
            continue
    return None


def warm_clock(budget_s=8.0):
    """Ramp the podgov to its top devfreq OPP; a cold GPU biases the first configs."""
    import time

    max_hz = _devfreq_attr("max_freq")
    a = torch.randn(2048, 2048, device="cuda", dtype=torch.float16)
    b = torch.randn(2048, 2048, device="cuda", dtype=torch.float16)
    end = time.monotonic() + budget_s
    while time.monotonic() < end:
        a @ b
        torch.cuda.synchronize()
        if max_hz and _devfreq_attr("cur_freq") == max_hz:
            break
    del a, b
    torch.cuda.empty_cache()
    return _devfreq_attr("cur_freq"), max_hz


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--json", help="write the measurements as JSON to this path")
    ap.add_argument("--check", action="store_true", help="compare xavier and stock outputs/gradients")
    args = ap.parse_args()
    info = gate()
    print(info)
    print(f"torch {torch.__version__} cuda {torch.version.cuda} device {torch.cuda.get_device_name()}")
    clock_warmup, clock_max = warm_clock()
    print(f"gpu clock after warmup: {clock_warmup} Hz (max {clock_max})")
    results = []
    print(f"{'config':34s} {'fwd stock':>10s} {'fwd xavier':>10s} {'speedup':>8s} "
          f"{'bwd stock':>10s} {'bwd xavier':>10s} {'speedup':>8s} {'peak x/st':>10s}")
    for cfg in CONFIGS:
        r = run_config(cfg, args.check)
        results.append(r)
        print(f"{r['name']:34s} {r['fwd_stock_ms']:10.2f} {r['fwd_xavier_ms']:10.2f} {r['fwd_speedup']:7.2f}x "
              f"{r['bwd_stock_ms']:10.2f} {r['bwd_xavier_ms']:10.2f} {r['bwd_speedup']:7.2f}x "
              f"{r['fwd_xavier_peak_mib']:6.1f}/{r['fwd_stock_peak_mib']:5.1f}")
    clock_end = _devfreq_attr("cur_freq")
    print(f"gpu clock after run: {clock_end} Hz")
    if args.json:
        with open(args.json, "w", encoding="utf-8") as f:
            json.dump(dict(build_info=info, torch=torch.__version__, cuda=torch.version.cuda,
                           device=torch.cuda.get_device_name(), clock_hz_warmup=clock_warmup,
                           clock_hz_max=clock_max, clock_hz_end=clock_end, results=results), f, indent=2)
        print(f"wrote {args.json}")


if __name__ == "__main__":
    main()
