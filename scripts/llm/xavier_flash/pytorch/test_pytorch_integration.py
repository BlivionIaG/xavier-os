#!/usr/bin/env python3
"""Integration test for the opt-in Xavier sm_72 attention hooks in PyTorch 5c4886908584029761b579af026dcfb627c84070.

Run on the Xavier board with the patched torch build, when no source build holds the GPU:
    python3 scripts/llm/xavier_flash/pytorch/test_pytorch_integration.py [--long] [--only SUBSTRING]
Exit status: 0 all checks passed, 1 a check failed, 2 environment gate failed (wrong torch/device/build; nothing was tested).

What is checked, through the real torch.nn.functional.scaled_dot_product_attention / aten._efficient_attention_* ops:
  * selection is observable (torch.ops.xavier_flash.stats) and exactly the documented cases select the xavier kernels,
    every other case is routed to the stock CUTLASS kernels for the documented reason;
  * forward, LSE contract (shape ceil32(Sq), +inf padding, -inf fully-masked rows) and q/k/v gradients against an independent
    float64 reference, for top-left (SDPA is_causal) and bottom-right (CausalBias) causal masks including Sq != Sk;
  * the runtime switch: with xavier disabled the same call is stock and reported as 'disabled';
  * grouped-query / multi-query attention (Hq a multiple of Hkv, incl. Hkv == 1, with SDPA enable_gqa=True or a single-head
    key/value) is selected with unexpanded K/V; dK/dV are [B, Hkv, Sk, D] group sums checked against float64 autograd of
    repeat_interleave'd K/V, on SDPA and on the raw aten ops; invalid head relations still raise in the stock op;
  * stream use, bitwise backward determinism, and absence of quadratic memory.
  * attention dropout (0 < p < 1, every selected shape incl. GQA/MQA): forward output and q/k/v gradients against a float64
    oracle that applies the stock Philox mask (aten._fill_mem_eff_dropout_mask_ stores the stream uniform of element
    (b, h, i, j); kept iff u > p, scaled by 1/(1-p)); the stock path is held to the same oracle, so a wrong oracle cannot hide a
    wrong kernel. Deterministic manual seeds, a generator that advances by exactly the stock reservation (dropout) or not at all
    (no dropout), host vs device-resident saved state chosen by the tensor's device, CUDA graphs (capture without host
    synchronisation, every replay refreshing the state, replay bitwise equal to the eager call with the same state, a no-dropout
    regression), xavier forward + stock backward and the reverse, and dropout inputs that must stay on the stock path;
Tolerances are acceptance thresholds chosen for fp16 inputs, not measured claims; the stock kernel's error is reported next to
the xavier error for every selected case. Nothing here is evidence until it has been run on the board.
"""
import argparse
import dataclasses
import json
import math
import sys

import torch
import torch.nn.functional as F

PINNED_COMMIT = "5c4886908584029761b579af026dcfb627c84070"
ABS_TOL_OUT = 8e-3  # fp16 output, N(0,1) inputs
REL_TOL_GRAD = 2.5e-2  # relative to max|ref grad|
REJECT_REASONS = [
    "disabled", "dtype", "bias", "dropout", "varlen", "seqlen_k", "window", "gqa", "head_dim", "seq_len", "batch_heads",
    "mask_type", "shared_memory", "backward_option", "rng_state",
]


def gate():
    problems = []
    if torch.version.git_version != PINNED_COMMIT:
        problems.append(f"torch.version.git_version={torch.version.git_version!r}, need {PINNED_COMMIT}")
    if not torch.cuda.is_available():
        problems.append("CUDA is not available")
    elif torch.cuda.get_device_capability() != (7, 2):
        problems.append(f"device capability {torch.cuda.get_device_capability()}, need (7, 2)")
    if not hasattr(torch.ops, "xavier_flash") or not hasattr(torch.ops.xavier_flash, "stats"):
        problems.append("torch.ops.xavier_flash is missing: torch was not built with USE_XAVIER_FLASH=1")
    elif "gqa_routing=1" not in torch.ops.xavier_flash.build_info():
        problems.append(
            f"build_info lacks gqa_routing=1 (a wheel built before GQA/MQA routing?): {torch.ops.xavier_flash.build_info()!r}")
    elif "dropout_rng=1" not in torch.ops.xavier_flash.build_info():
        problems.append(
            f"build_info lacks dropout_rng=1 (a wheel built before dropout routing?): {torch.ops.xavier_flash.build_info()!r}")
    elif "top_left_nonsquare=1" not in torch.ops.xavier_flash.build_info():
        problems.append(
            f"build_info lacks top_left_nonsquare=1 (a wheel built before top-left non-square support?): {torch.ops.xavier_flash.build_info()!r}")
    elif "dim<=256" not in torch.ops.xavier_flash.build_info():
        problems.append(
            f"build_info lacks dim<=256 (a wheel built before head dim 129..256?): {torch.ops.xavier_flash.build_info()!r}")
    if not hasattr(torch.ops.aten, "_fill_mem_eff_dropout_mask_"):
        problems.append("aten._fill_mem_eff_dropout_mask_ (the stock Philox mask oracle for the dropout checks) is missing")
    if problems:
        print("environment gate failed:\n  " + "\n  ".join(problems), file=sys.stderr)
        sys.exit(2)
    # A real GPU operation: torch.cuda.is_available() alone does not prove a usable kernel image.
    if float((torch.ones(8, device="cuda") * 2).sum().item()) != 16.0:
        print("environment gate failed: basic CUDA op returned a wrong value", file=sys.stderr)
        sys.exit(2)
    print(torch.ops.xavier_flash.build_info())


def stats():
    return json.loads(torch.ops.xavier_flash.stats())


def stats_delta(before, after):
    d = {"layout_copies": after["layout_copies"] - before["layout_copies"]}
    for direction in ("forward", "backward"):
        sel = after[direction]["selected"] - before[direction]["selected"]
        grp = after[direction]["grouped"] - before[direction]["grouped"]
        drp = after[direction]["dropout"] - before[direction]["dropout"]
        dev = after[direction]["device_rng"] - before[direction]["device_rng"]
        rej = {r: after[direction]["rejected"][r] - before[direction]["rejected"][r] for r in REJECT_REASONS}
        d[direction] = {
            "selected": sel, "grouped": grp, "dropout": drp, "device_rng": dev, "rejected": {r: n for r, n in rej.items() if n}}
    return d


@dataclasses.dataclass
class Case:
    name: str
    B: int = 1
    H: int = 2
    Sq: int = 64
    Sk: int = 64
    D: int = 64
    dtype: torch.dtype = torch.float16
    mask: str = "none"  # none | top_left (SDPA is_causal) | bottom_right (CausalBias.LOWER_RIGHT)
    layout: str = "bhsd"  # bhsd | bshd (transposed views of [B, S, H, D] storage -> one counted copy per tensor)
    scale: float | None = None
    grad: bool = True
    extra: str = ""  # "" | float_mask | bool_mask
    expect: str = "xavier"  # "xavier" or a reject reason
    numeric: bool = True
    Hk: int = 0  # key/value heads; 0 means H (plain multi-head attention)
    enable_gqa: bool | None = None  # SDPA enable_gqa; None = True exactly when Hk != H (Hk == 1 with False is the MQA broadcast)
    dropout_p: float = 0.0  # SDPA dropout_p; > 0 draws the mask from the CUDA generator, which check() seeds per case

    @property
    def kv_heads(self):
        return self.Hk or self.H

    @property
    def gqa_flag(self):
        return self.kv_heads != self.H if self.enable_gqa is None else self.enable_gqa


CASES = [
    Case("plain_64", expect="xavier"),
    Case("plain_scale", D=32, scale=0.37),
    Case("plain_multi_bh", B=2, H=3, Sq=96, Sk=96, D=40),
    Case("plain_d8", D=8),
    Case("plain_d128", D=128, Sq=80, Sk=80),
    Case("decode_sq1", Sq=1, Sk=257, D=64),
    Case("tiny_1x1", Sq=1, Sk=1, D=16),
    Case("cross_sq_lt_sk", Sq=48, Sk=200, D=64),
    Case("cross_sq_gt_sk", Sq=200, Sk=48, D=64),
    Case("causal_top_left_square_100", Sq=100, Sk=100, mask="top_left"),
    Case("causal_top_left_square_128", Sq=128, Sk=128, mask="top_left", D=128),
    Case("causal_top_left_square_33", Sq=33, Sk=33, mask="top_left", D=8),
    Case("causal_bottom_right_square", Sq=64, Sk=64, mask="bottom_right"),
    Case("causal_bottom_right_sq_lt_sk", Sq=64, Sk=128, mask="bottom_right"),
    Case("causal_bottom_right_sq_gt_sk", Sq=128, Sk=64, mask="bottom_right"),  # first 64 rows fully masked
    Case("causal_bottom_right_decode", Sq=1, Sk=200, mask="bottom_right"),
    Case("causal_bottom_right_k1", Sq=200, Sk=1, mask="bottom_right"),
    Case("layout_bshd", Sq=64, Sk=64, layout="bshd"),
    Case("layout_bshd_causal", Sq=64, Sk=64, layout="bshd", mask="top_left"),
    Case("inference_no_grad", Sq=100, Sk=100, grad=False, mask="top_left"),
    # Grouped-query / multi-query: routed to the grouped xavier kernels with unexpanded K/V; dK/dV are group sums.
    Case("gqa_h4_hk2", H=4, Hk=2, Sq=64, Sk=64),
    Case("gqa_group3_top_left", H=6, Hk=2, Sq=100, Sk=100, D=40, mask="top_left"),
    Case("gqa_group4_cross_sq_lt_sk", B=2, H=8, Hk=2, Sq=48, Sk=200, D=64),
    Case("gqa_bottom_right_sq_gt_sk", H=4, Hk=2, Sq=128, Sk=64, mask="bottom_right"),  # first 64 rows fully masked
    Case("gqa_bottom_right_sq_lt_sk", H=4, Hk=2, Sq=64, Sk=128, mask="bottom_right"),
    Case("gqa_decode_sq1", B=2, H=8, Hk=2, Sq=1, Sk=257, D=64),
    Case("gqa_d128_scale", H=4, Hk=2, Sq=80, Sk=80, D=128, scale=0.21),
    Case("gqa_d8", H=4, Hk=2, Sq=33, Sk=33, D=8, mask="top_left"),
    Case("gqa_layout_bshd", H=4, Hk=2, Sq=64, Sk=64, layout="bshd", mask="top_left"),
    Case("gqa_inference_no_grad", H=4, Hk=2, Sq=100, Sk=100, grad=False, mask="top_left"),
    Case("mqa_enable_gqa_hk1", H=4, Hk=1, Sq=96, Sk=160, D=32),
    Case("mqa_broadcast_no_flag", H=4, Hk=1, Sq=64, Sk=64, enable_gqa=False),
    Case("mqa_h16_top_left", H=16, Hk=1, Sq=64, Sk=64, D=32, mask="top_left"),
    Case("gqa_flag_equal_heads", H=2, Hk=2, Sq=64, Sk=64, enable_gqa=True),
    # Dropout (0 < p < 1) on the same shapes: selected, mask/outputs/gradients against the stock Philox mask oracle.
    Case("dropout_plain_64", dropout_p=0.25),
    Case("dropout_high_p", D=32, dropout_p=0.5),
    Case("dropout_multi_bh", B=2, H=3, Sq=96, Sk=96, D=40, dropout_p=0.1),
    Case("dropout_d8", D=8, dropout_p=0.3),
    Case("dropout_d128", D=128, Sq=80, Sk=80, dropout_p=0.3),
    Case("dropout_decode_sq1", Sq=1, Sk=257, D=64, dropout_p=0.25),
    Case("dropout_cross_sq_lt_sk", Sq=48, Sk=200, D=64, dropout_p=0.2),
    Case("dropout_cross_sq_gt_sk", Sq=200, Sk=48, D=64, dropout_p=0.2),
    Case("dropout_causal_top_left_100", Sq=100, Sk=100, mask="top_left", dropout_p=0.25),
    Case("dropout_bottom_right_sq_lt_sk", Sq=64, Sk=128, mask="bottom_right", dropout_p=0.25),
    Case("dropout_bottom_right_sq_gt_sk", Sq=128, Sk=64, mask="bottom_right", dropout_p=0.25),  # first 64 rows fully masked
    Case("dropout_layout_bshd", Sq=64, Sk=64, layout="bshd", mask="top_left", dropout_p=0.1),
    Case("dropout_scale", D=32, scale=0.37, dropout_p=0.25),
    Case("dropout_inference_no_grad", Sq=100, Sk=100, grad=False, mask="top_left", dropout_p=0.25),
    Case("dropout_gqa_h4_hk2", H=4, Hk=2, Sq=64, Sk=64, dropout_p=0.25),
    Case("dropout_gqa_group3_top_left", H=6, Hk=2, Sq=100, Sk=100, D=40, mask="top_left", dropout_p=0.1),
    Case("dropout_gqa_group4_cross", B=2, H=8, Hk=2, Sq=48, Sk=200, D=64, dropout_p=0.2),
    Case("dropout_gqa_bottom_right_sq_gt_sk", H=4, Hk=2, Sq=128, Sk=64, mask="bottom_right", dropout_p=0.2),
    Case("dropout_gqa_decode_sq1", B=2, H=8, Hk=2, Sq=1, Sk=257, D=64, dropout_p=0.3),
    Case("dropout_gqa_inference_no_grad", H=4, Hk=2, Sq=100, Sk=100, grad=False, mask="top_left", dropout_p=0.25),
    Case("dropout_mqa_enable_gqa_hk1", H=4, Hk=1, Sq=96, Sk=160, D=32, dropout_p=0.25),
    Case("dropout_mqa_broadcast_no_flag", H=4, Hk=1, Sq=64, Sk=64, enable_gqa=False, dropout_p=0.25),
    Case("dropout_mqa_h16_top_left", H=16, Hk=1, Sq=64, Sk=64, D=32, mask="top_left", dropout_p=0.25),
    # Newly expressible in the ABI: top-left non-square causal and head dim 129..256.
    Case("causal_top_left_sq_lt_sk", Sq=64, Sk=128, mask="top_left"),
    Case("causal_top_left_sq_gt_sk", Sq=128, Sk=64, mask="top_left"),
    Case("head_dim_136", D=136),
    Case("head_dim_192", D=192),
    Case("head_dim_256", D=256),
    Case("gqa_head_dim_136", H=4, Hk=2, D=136),
    Case("gqa_top_left_sq_lt_sk", H=4, Hk=2, Sq=64, Sk=128, mask="top_left"),
    Case("gqa_top_left_sq_gt_sk", H=4, Hk=2, Sq=128, Sk=64, mask="top_left"),
    Case("gqa_dropout_top_left_sq_lt_sk", H=4, Hk=2, Sq=64, Sk=128, mask="top_left", dropout_p=0.1),
    Case("dropout_top_left_sq_lt_sk", Sq=64, Sk=128, mask="top_left", dropout_p=0.1),
    # Stock-routed cases: must NOT be selected, must report why, and must still be numerically right.
    Case("stock_fp32", dtype=torch.float32, expect="dtype"),
    Case("stock_gqa_fp32", H=4, Hk=2, dtype=torch.float32, expect="dtype"),
    Case("stock_float_mask", extra="float_mask", expect="bias"),
    Case("stock_bool_mask", extra="bool_mask", expect="bias"),
]
LONG_CASES = [
    Case("long_causal_2048", B=1, H=4, Sq=2048, Sk=2048, D=64, mask="top_left"),
    Case("long_full_1500x700", B=1, H=2, Sq=1500, Sk=700, D=96),
    Case("long_bottom_right_700x1500", B=1, H=2, Sq=700, Sk=1500, D=64, mask="bottom_right"),
    Case("long_gqa_causal_2048", B=1, H=8, Hk=2, Sq=2048, Sk=2048, D=64, mask="top_left"),
    Case("long_mqa_cross_1500x700", B=1, H=8, Hk=1, Sq=1500, Sk=700, D=96),
    Case("long_dropout_gqa_causal_1024", B=1, H=4, Hk=2, Sq=1024, Sk=1024, D=64, mask="top_left", dropout_p=0.2),
    Case("long_dropout_mqa_cross_768x1024", B=1, H=4, Hk=1, Sq=768, Sk=1024, D=64, dropout_p=0.25),
]


# ----------------------------------------------------------------------------- independent float64 reference
def visible(sq, sk, mask):
    i = torch.arange(sq).view(-1, 1)
    j = torch.arange(sk).view(1, -1)
    if mask == "top_left":
        return j <= i
    if mask == "bottom_right":
        return j <= i + (sk - sq)
    return torch.ones(sq, sk, dtype=torch.bool)


def ref_attention(q, k, v, scale, vis, bias=None, drop=None):
    """q [B,H,Sq,D], k/v [B,H,Sk,D] float64 CPU; vis [Sq,Sk] bool; rows with no visible key give 0 (and -inf lse).

    drop: optional float64 [B,H,Sq,Sk] dropout factor (keep / (1 - p)) applied to the softmax weights; lse stays the undropped one."""
    s = (q @ k.transpose(-1, -2)) * scale
    if bias is not None:
        s = s + bias
    s = s.masked_fill(~vis, float("-inf"))
    m = s.amax(-1, keepdim=True).detach()
    m = torch.where(torch.isfinite(m), m, torch.zeros_like(m))
    p = torch.exp(s - m)
    den = p.sum(-1, keepdim=True)
    weights = torch.where(den > 0, p / den.clamp_min(1e-300), torch.zeros_like(p))
    if drop is not None:
        weights = weights * drop
    out = weights @ v
    lse = torch.where(den > 0, m + torch.log(den.clamp_min(1e-300)), torch.full_like(den, float("-inf"))).squeeze(-1)
    return out, lse


# ----------------------------------------------------------------------------- dropout oracle and generator helpers
def default_generator():
    return torch.cuda.default_generators[torch.cuda.current_device()]


def set_rng(seed, offset):
    """Seed the default CUDA generator and place its Philox offset (a multiple of 4); returns the generator."""
    gen = default_generator()
    gen.manual_seed(seed)
    gen.set_offset(offset)
    return gen


def reserved(B, H, Sq, Sk):
    """Philox stream values the stock op reserves per dropout call: B * H * Sq * Sk rounded up to a multiple of 4."""
    return (B * H * Sq * Sk + 3) // 4 * 4


def dropout_factor(B, H, Sq, Sk, p, seed, offset):
    """float64 CPU [B, H, Sq, Sk] = keep / (1 - p) of the stock Philox mask for the generator state (seed, offset).

    aten._fill_mem_eff_dropout_mask_ (the stock test helper) stores the Philox uniform of stream element
    offset + ((b * H + h) * Sq + i) * Sk + j at [b, h, i, j]; the stock kernels keep an element iff that uniform > p (float32
    compare) and scale the kept ones by 1 / (1 - p). H is the number of query heads."""
    if Sq > 1024:
        raise ValueError("the stock helper launches one thread per query row")

    def signed(x):  # the op takes int64; the state is a uint64 reinterpreted
        return x - 2**64 if x >= 2**63 else x

    u = torch.empty(B, H, Sq, Sk, dtype=torch.float32, device="cuda")
    torch.ops.aten._fill_mem_eff_dropout_mask_(u, p, signed(seed), signed(offset))
    p32 = torch.tensor(p, dtype=torch.float32)
    return (u.cpu() > p32).double() / (1.0 - float(p32))


def dropout_oracle(q, k, v, go, mask, p, seed, offset):
    """float64 dropout attention with the stock mask for BHSD fp16 CUDA q [B,Hq,Sq,D], k/v [B,Hk,Sk,D], upstream grad go.

    Returns (out [B,Hq,Sq,D], undropped lse [B,Hq,Sq], [dq, dk, dv]); dk/dv are the group sums over query heads."""
    B, Hq, Sq, D = q.shape
    Hk, Sk = k.shape[1], k.shape[2]
    rep = Hq // Hk
    qd, kd, vd = (t.detach().double().cpu().requires_grad_(True) for t in (q, k, v))
    drop = dropout_factor(B, Hq, Sq, Sk, p, seed, offset)
    out, lse = ref_attention(
        qd, kd.repeat_interleave(rep, 1), vd.repeat_interleave(rep, 1), 1.0 / math.sqrt(D), visible(Sq, Sk, mask), drop=drop)
    out.backward(go.double().cpu())
    return out.detach(), lse.detach(), [qd.grad, kd.grad, vd.grad]


def make_inputs(case, seed):
    g = torch.Generator().manual_seed(seed)
    kv_heads = case.kv_heads

    def rnd(*shape):
        return torch.randn(*shape, generator=g)

    if case.layout == "bshd":
        q = rnd(case.B, case.Sq, case.H, case.D).to(case.dtype).cuda().transpose(1, 2)
        k = rnd(case.B, case.Sk, kv_heads, case.D).to(case.dtype).cuda().transpose(1, 2)
        v = rnd(case.B, case.Sk, kv_heads, case.D).to(case.dtype).cuda().transpose(1, 2)
    else:
        q = rnd(case.B, case.H, case.Sq, case.D).to(case.dtype).cuda()
        k = rnd(case.B, kv_heads, case.Sk, case.D).to(case.dtype).cuda()
        v = rnd(case.B, kv_heads, case.Sk, case.D).to(case.dtype).cuda()
    w = rnd(case.B, case.H, case.Sq, case.D).to(case.dtype).cuda()  # upstream gradient
    mask = None
    if case.extra == "float_mask":
        mask = (rnd(case.Sq, case.Sk) * 0.5).to(case.dtype).cuda()
    elif case.extra == "bool_mask":
        mask = (torch.rand(case.Sq, case.Sk, generator=g) > 0.3)
        mask |= torch.eye(case.Sq, case.Sk, dtype=torch.bool)  # keep the diagonal visible
        mask = mask.cuda()
    return q, k, v, w, mask


def sdpa(case, q, k, v, mask):
    from torch.nn.attention import SDPBackend, sdpa_kernel
    from torch.nn.attention.bias import causal_lower_right

    attn_mask, is_causal = mask, False
    if case.mask == "top_left":
        is_causal = True
    elif case.mask == "bottom_right":
        attn_mask = causal_lower_right(case.Sq, case.Sk)
    with sdpa_kernel([SDPBackend.EFFICIENT_ATTENTION]):
        return F.scaled_dot_product_attention(
            q, k, v, attn_mask=attn_mask, dropout_p=case.dropout_p, is_causal=is_causal,
            scale=case.scale, enable_gqa=case.gqa_flag)


def reference(case, q, k, v, w, mask, drop=None):
    qd, kd, vd = (t.detach().double().cpu().requires_grad_(case.grad) for t in (q, k, v))
    scale = case.scale if case.scale is not None else 1.0 / math.sqrt(case.D)
    vis = visible(case.Sq, case.Sk, case.mask)
    bias = None
    if mask is not None and mask.dtype == torch.bool:
        vis = vis & mask.cpu()
    elif mask is not None:
        bias = mask.double().cpu()
    rep = case.H // kd.shape[1]
    kr = kd.repeat_interleave(rep, dim=1) if rep > 1 else kd
    vr = vd.repeat_interleave(rep, dim=1) if rep > 1 else vd
    out, _ = ref_attention(qd, kr, vr, scale, vis, bias, drop)
    grads = None
    if case.grad:
        out.backward(w.double().cpu())
        grads = [qd.grad, kd.grad, vd.grad]
    return out.detach(), grads


def run_once(case, inputs, enabled, rng):
    torch.ops.xavier_flash.set_enabled(enabled)
    q, k, v, w, mask = inputs
    # clone() preserves the strides of dense (including transposed-view) tensors, so the bshd layout is kept
    leaves = [t.detach().clone() for t in (q, k, v)]
    for t in leaves:
        t.requires_grad_(case.grad)
    gen = set_rng(*rng)
    before = stats()
    out = sdpa(case, *leaves, mask)
    grads = None
    if case.grad:
        out.backward(w)
        grads = [t.grad for t in leaves]
    torch.cuda.synchronize()
    advance = (gen.get_offset() - rng[1]) % 2**64
    return out.detach(), grads, stats_delta(before, stats()), advance


def err(got, ref):
    got = got.detach().double().cpu()
    if not torch.isfinite(got).all():
        return float("inf")
    return float((got - ref).abs().max())


def has_masked_rows(case):
    return case.mask == "bottom_right" and case.Sq > case.Sk  # the first Sq - Sk rows see no key


def check(case):
    """Returns (list of failure strings, one-line summary)."""
    fails = []
    inputs = make_inputs(case, seed=sum(map(ord, case.name)))
    # Both modes start from the same generator state. A no-dropout call must leave it untouched; a dropout call must advance it by
    # exactly the stock reservation whichever kernel serves it.
    rng = (7000 + sum(map(ord, case.name)), 4 * (5 + len(case.name)))
    want_advance = reserved(case.B, case.H, case.Sq, case.Sk) if case.dropout_p > 0 else 0
    drop = None
    if case.dropout_p > 0 and case.numeric:
        drop = dropout_factor(case.B, case.H, case.Sq, case.Sk, case.dropout_p, *rng)
    ref_out, ref_grads = reference(case, *inputs, drop=drop) if case.numeric else (None, None)
    results = {}
    for mode in (True, False):
        results[mode] = run_once(case, inputs, mode, rng)
    x_out, x_grads, x_delta, x_advance = results[True]
    s_out, s_grads, s_delta, s_advance = results[False]
    for label, advance in (("xavier-enabled", x_advance), ("stock", s_advance)):
        if advance != want_advance:
            fails.append(f"{label} run advanced the generator offset by {advance}, expected {want_advance}")

    # ---- selection
    want_dropout = 1 if case.dropout_p > 0 else 0
    for direction in ("forward", "backward") if case.grad else ("forward",):
        got = x_delta[direction]
        if case.expect == "xavier":
            want_grouped = 1 if case.kv_heads != case.H else 0
            if (got["selected"] != 1 or got["rejected"] or got["grouped"] != want_grouped or got["dropout"] != want_dropout
                    or got["device_rng"] != 0):
                fails.append(
                    f"{direction}: expected exactly one xavier selection (dropout={want_dropout}, host RNG state), got {got}")
        else:
            if got["selected"] != 0 or got["rejected"].get(case.expect, 0) < 1:
                fails.append(f"{direction}: expected stock routing for '{case.expect}', got {got}")
        stock = s_delta[direction]
        if stock["selected"] != 0 or stock["rejected"].get("disabled", 0) < 1:
            fails.append(f"{direction}: runtime switch off must report 'disabled', got {stock}")
    if case.expect == "xavier":
        if case.layout == "bshd" and x_delta["layout_copies"] < 3:
            fails.append(f"bshd layout should have been copied for q/k/v, layout_copies={x_delta['layout_copies']}")
        if case.layout == "bhsd" and case.Sq % 32 == 0 and x_delta["layout_copies"] != 0:
            fails.append(f"unexpected layout copies on a BHSD-contiguous case: {x_delta['layout_copies']}")

    # ---- numerics
    summary = f"sel f={x_delta['forward']['selected']} b={x_delta['backward']['selected']} copies={x_delta['layout_copies']}"
    if not case.numeric:
        for name, t in (("out", x_out), ("grad", x_grads[0] if x_grads else None)):
            if t is not None and not torch.isfinite(t.float()).all():
                fails.append(f"{name} is not finite")
        return fails, summary + " (numerics not compared)"
    tol_out = ABS_TOL_OUT if case.dtype == torch.float16 else 1e-3
    # With dropout the stock path (same generator state) is held to the same fixed-mask oracle: if it disagrees, the oracle is
    # wrong and the xavier comparison below proves nothing. Fully masked rows are skipped (the stock kernel's own convention).
    oracle_valid = case.dropout_p > 0 and not has_masked_rows(case)
    e_x, e_s = err(x_out, ref_out), err(s_out, ref_out)
    if oracle_valid and not e_s <= tol_out:
        fails.append(f"stock out error {e_s:.3e} > {tol_out:.1e} against the fixed-mask oracle: the oracle does not match the stock mask")
    if not e_x <= max(tol_out, 2 * e_s):
        fails.append(f"out error xavier={e_x:.3e} stock={e_s:.3e} tol={tol_out:.1e}")
    summary += f" out_err x={e_x:.2e}/s={e_s:.2e}"
    if case.grad:
        for name, gx, gs, gr in zip("qkv", x_grads, s_grads, ref_grads):
            rel_tol = REL_TOL_GRAD if case.dtype == torch.float16 else 2e-3
            tol = rel_tol * max(1.0, float(gr.abs().max()))
            ex, es = err(gx, gr), err(gs, gr)
            if oracle_valid and name == "q" and not es <= tol:
                fails.append(f"stock dq error {es:.3e} > {tol:.1e} against the fixed-mask oracle: the oracle does not match the stock mask")
            if gx.shape != gr.shape or not ex <= max(tol, 2 * es):
                fails.append(f"d{name} error xavier={ex:.3e} stock={es:.3e} tol={tol:.1e}")
            summary += f" d{name}={ex:.1e}/{es:.1e}"
    return fails, summary


# ----------------------------------------------------------------------------- direct-op contract checks
def direct_op(q, k, v, mask_type, lse, dropout_p=0.0):
    return torch.ops.aten._efficient_attention_forward(
        q.transpose(1, 2), k.transpose(1, 2), v.transpose(1, 2), bias=None, cu_seqlens_q=None, cu_seqlens_k=None,
        max_seqlen_q=None, max_seqlen_k=None, dropout_p=dropout_p, custom_mask_type=mask_type, compute_log_sumexp=lse)


def check_direct_ops():
    """LSE shape/padding/fully-masked contract and mask-type routing on aten._efficient_attention_forward directly."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    for (sq, sk, mask_type, expect, hq, hk) in [
            (100, 100, 0, "xavier", 2, 2), (100, 100, 1, "xavier", 2, 2), (100, 100, 2, "xavier", 2, 2),
            (64, 128, 2, "xavier", 2, 2), (128, 64, 2, "xavier", 2, 2), (64, 128, 1, "xavier", 2, 2),
            (128, 64, 1, "xavier", 2, 2),
            (100, 100, 1, "xavier", 6, 2), (64, 128, 2, "xavier", 4, 2), (128, 64, 2, "xavier", 4, 1),
            (33, 77, 0, "xavier", 4, 1), (64, 128, 1, "xavier", 4, 2)]:
        name = f"direct sq={sq} sk={sk} mask_type={mask_type} hq={hq} hk={hk}"
        g = torch.Generator().manual_seed(sq * 1000 + sk + mask_type + 7 * hq + hk)
        q = torch.randn(2, hq, sq, 32, generator=g).half().cuda()
        k, v = (torch.randn(2, hk, sk, 32, generator=g).half().cuda() for _ in range(2))
        before = stats()
        out, lse, _, _, _, _ = direct_op(q, k, v, mask_type, True)
        torch.cuda.synchronize()
        d = stats_delta(before, stats())["forward"]
        ok = d["selected"] == 1 if expect == "xavier" else d["rejected"].get(expect, 0) == 1 and d["selected"] == 0
        if not ok:
            fails.append(f"{name}: routing expected '{expect}', got {d}")
        if expect == "xavier" and d["grouped"] != (1 if hq != hk else 0):
            fails.append(f"{name}: grouped counter {d['grouped']} does not match hq={hq} hk={hk}")
        padded = ((sq + 31) // 32) * 32
        if tuple(lse.shape) != (2, hq, padded):
            fails.append(f"{name}: lse shape {tuple(lse.shape)} != (2, {hq}, {padded})")
            continue
        mode = {0: "none", 1: "top_left", 2: "bottom_right"}[mask_type]
        rep = hq // hk
        ref_out, ref_lse = ref_attention(
            q.double().cpu(), k.double().cpu().repeat_interleave(rep, 1), v.double().cpu().repeat_interleave(rep, 1),
            1 / math.sqrt(32), visible(sq, sk, mode))
        e = err(out.transpose(1, 2), ref_out)
        if not e <= ABS_TOL_OUT:
            fails.append(f"{name}: out error {e:.3e}")
        lse_c = lse.double().cpu()
        rows_visible = torch.isfinite(ref_lse)
        if expect == "xavier":
            if not torch.isinf(lse_c[..., :sq][~rows_visible]).all() or (lse_c[..., :sq][~rows_visible] > 0).any():
                fails.append(f"{name}: fully masked rows must have lse -inf on the xavier path")
            if padded > sq and not (lse_c[..., sq:] == float("inf")).all():
                fails.append(f"{name}: lse padding must be +inf")
        if not (lse_c[..., :sq][rows_visible] - ref_lse[rows_visible]).abs().max() <= 5e-3:
            fails.append(f"{name}: lse mismatch")
        # no-LSE call: stock shape contract is [B, H, 0]
        _, lse0, _, _, _, _ = direct_op(q, k, v, mask_type, False)
        if tuple(lse0.shape) != (2, hq, 0):
            fails.append(f"{name}: compute_log_sumexp=False must return lse shape (2, {hq}, 0), got {tuple(lse0.shape)}")
    return fails


def check_direct_invalid_heads():
    """Head relations the stock op rejects must keep raising there; the xavier hook must never select them."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    for name, hq, hk, hv in [("hq=4 hk=3", 4, 3, 3), ("hq=4 hk=2 hv=1", 4, 2, 1), ("hq=2 hk=4", 2, 4, 4)]:
        q = torch.randn(1, hq, 32, 32).half().cuda()
        k = torch.randn(1, hk, 32, 32).half().cuda()
        v = torch.randn(1, hv, 32, 32).half().cuda()
        before = stats()
        try:
            direct_op(q, k, v, 0, True)
            fails.append(f"{name}: expected the stock op to raise on an invalid head relation")
        except RuntimeError:
            pass
        torch.cuda.synchronize()
        if stats_delta(before, stats())["forward"]["selected"] != 0:
            fails.append(f"{name}: xavier selected an invalid head relation")
    return fails


def check_direct_backward_gqa():
    """aten._efficient_attention_backward on grouped inputs: shapes, group-sum gradients, backward-option fallbacks."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    B, D = 2, 40
    for (hq, hk, sq, sk, mask_type) in [(6, 2, 96, 96, 1), (4, 1, 70, 130, 2), (8, 4, 50, 50, 0),
                                        (4, 2, 90, 50, 2), (4, 2, 130, 50, 2), (4, 1, 65, 1, 2)]:
        name = f"direct backward hq={hq} hk={hk} sq={sq} sk={sk} mask_type={mask_type}"
        g = torch.Generator().manual_seed(hq * 100 + sq)
        q = torch.randn(B, hq, sq, D, generator=g).half().cuda()
        k, v = (torch.randn(B, hk, sk, D, generator=g).half().cuda() for _ in range(2))
        go = torch.randn(B, hq, sq, D, generator=g).half().cuda()
        mode = {0: "none", 1: "top_left", 2: "bottom_right"}[mask_type]
        rep = hq // hk
        qd, kd, vd = (t.double().cpu().requires_grad_(True) for t in (q, k, v))
        ref_out, _ = ref_attention(qd, kd.repeat_interleave(rep, 1), vd.repeat_interleave(rep, 1), 1 / math.sqrt(D),
                                   visible(sq, sk, mode))
        ref_out.backward(go.double().cpu())
        ref_grads = [qd.grad, kd.grad, vd.grad]
        out, lse, seed, offset, _, _ = direct_op(q, k, v, mask_type, True)

        def backward(**opts):
            return torch.ops.aten._efficient_attention_backward(
                go.transpose(1, 2), q.transpose(1, 2), k.transpose(1, 2), v.transpose(1, 2), None, out, None, None, sq,
                sk, lse, 0.0, seed, offset, mask_type, False, **opts)

        def compare(label, grads):
            for nm, gt, gr, heads in zip("qkv", grads, ref_grads, (hq, hk, hk)):
                if tuple(gt.shape) != (B, sq if nm == "q" else sk, heads, D):
                    fails.append(f"{name} [{label}]: d{nm} shape {tuple(gt.shape)}")
                    continue
                tol = REL_TOL_GRAD * max(1.0, float(gr.abs().max()))
                e = err(gt.transpose(1, 2), gr)
                if not e <= tol:
                    fails.append(f"{name} [{label}]: d{nm} error {e:.3e} tol={tol:.1e}")

        before = stats()
        gq, gk, gv, _ = backward()
        torch.cuda.synchronize()
        d = stats_delta(before, stats())["backward"]
        if d["selected"] != 1 or d["rejected"] or d["grouped"] != (1 if hq != hk else 0):
            fails.append(f"{name}: expected one (grouped={int(hq != hk)}) xavier backward, got {d}")
        compare("xavier", (gq, gk, gv))

        for splits in (1, 2):
            before = stats()
            gq, gk, gv, _ = backward(num_splits_key=splits)
            torch.cuda.synchronize()
            d = stats_delta(before, stats())["backward"]
            if d["selected"] != 0 or d["rejected"].get("backward_option", 0) != 1:
                fails.append(f"{name}: num_splits_key={splits} must route to stock as 'backward_option', got {d}")
            compare(f"stock num_splits_key={splits}", (gq, gk, gv))

        if hq != hk:
            before = stats()
            try:
                backward(shared_storage_dqdkdv=True)
                fails.append(f"{name}: shared_storage_dqdkdv with grouped heads must raise in the stock op")
            except RuntimeError:
                pass
            d = stats_delta(before, stats())["backward"]
            if d["selected"] != 0 or d["rejected"].get("backward_option", 0) != 1:
                fails.append(f"{name}: shared_storage_dqdkdv must route to stock as 'backward_option', got {d}")
    return fails


def check_gqa_group_reduction():
    """dK/dV group sums against float64 and against the stock-style path (expanded K/V, fp16 sum by autograd); determinism."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    for name, hq, hk, s, mask in [("mqa_h16", 16, 1, 64, "none"), ("gqa_h8_hk2_causal", 8, 2, 100, "top_left"),
                                  ("gqa_h12_hk4_bottom_right", 12, 4, 33, "bottom_right")]:
        case = Case(name, H=hq, Hk=hk, Sq=s, Sk=s, D=32, mask=mask)
        inputs = make_inputs(case, seed=sum(map(ord, name)))
        _, ref_grads = reference(case, *inputs)
        q, k, v, w, _ = inputs
        rep = hq // hk

        def run(expand):
            leaves = [t.detach().clone().requires_grad_(True) for t in (q, k, v)]
            kk, vv = (t.repeat_interleave(rep, 1) for t in leaves[1:]) if expand else leaves[1:]
            use = dataclasses.replace(case, Hk=0, enable_gqa=False) if expand else case
            before = stats()
            sdpa(use, leaves[0], kk, vv, None).backward(w)
            torch.cuda.synchronize()
            return [t.grad for t in leaves], stats_delta(before, stats())

        grouped, d = run(False)
        if d["backward"]["selected"] != 1 or d["backward"]["grouped"] != 1:
            fails.append(f"{name}: grouped backward not selected: {d}")
        expanded, d_exp = run(True)
        if d_exp["backward"]["grouped"] != 0:
            fails.append(f"{name}: expanded reference path must not be counted as grouped: {d_exp}")
        for nm, gg, ge, gr in zip("qkv", grouped, expanded, ref_grads):
            tol = REL_TOL_GRAD * max(1.0, float(gr.abs().max()))
            e_g, e_e = err(gg, gr), err(ge, gr)
            if gg.shape != gr.shape or not e_g <= max(tol, 2 * e_e):
                fails.append(f"{name}: d{nm} grouped error {e_g:.3e} vs expanded-path {e_e:.3e} tol={tol:.1e}")
        for rep_i in range(2):
            again, _ = run(False)
            if not all(torch.equal(a, b) for a, b in zip(grouped, again)):
                fails.append(f"{name}: grouped backward is not bitwise deterministic (repeat {rep_i})")
    return fails


def check_dispatch_preserved():
    from torch.nn.attention import SDPBackend

    fails = []
    q, k, v = (torch.randn(1, 2, 64, 64).half().cuda() for _ in range(3))
    for enabled in (True, False):
        torch.ops.xavier_flash.set_enabled(enabled)
        if torch._fused_sdp_choice(q, k, v) != SDPBackend.EFFICIENT_ATTENTION.value:
            fails.append(f"_fused_sdp_choice changed (enabled={enabled}); the hooks must not alter backend selection")
    return fails


def check_stream_and_determinism():
    fails = []
    case = Case("stream", B=2, H=2, Sq=96, Sk=96, D=64, mask="top_left")
    inputs = make_inputs(case, seed=7)
    ref_out, ref_grads = reference(case, *inputs)
    torch.ops.xavier_flash.set_enabled(True)
    side = torch.cuda.Stream()
    side.wait_stream(torch.cuda.current_stream())
    q, k, v, w, _ = inputs
    leaves = [t.detach().clone().requires_grad_(True) for t in (q, k, v)]
    before = stats()
    with torch.cuda.stream(side):
        out = sdpa(case, *leaves, None)
        out.backward(w)
    side.synchronize()
    d = stats_delta(before, stats())
    if d["forward"]["selected"] != 1 or d["backward"]["selected"] != 1:
        fails.append(f"stream: expected xavier selection, got {d}")
    if not err(out, ref_out) <= ABS_TOL_OUT:
        fails.append("stream: output mismatch on a non-default stream")
    first = [t.grad.clone() for t in leaves]
    for rep in range(2):
        leaves2 = [t.detach().clone().requires_grad_(True) for t in (q, k, v)]
        sdpa(case, *leaves2, None).backward(w)
        torch.cuda.synchronize()
        if not all(torch.equal(a, b.grad) for a, b in zip(first, leaves2)):
            fails.append(f"backward is not bitwise deterministic (repeat {rep})")
    return fails


def check_memory():
    """No Sq x Sk allocation anywhere; spot-check rows against float64."""
    fails = []
    B, H, S, D = 1, 4, 8192, 64
    torch.ops.xavier_flash.set_enabled(True)
    g = torch.Generator().manual_seed(11)
    q, k, v, w = (torch.randn(B, H, S, D, generator=g).half().cuda() for _ in range(4))
    for t in (q, k, v):
        t.requires_grad_(True)
    torch.cuda.synchronize()
    torch.cuda.reset_peak_memory_stats()
    base = torch.cuda.memory_allocated()
    before = stats()
    case = Case("mem", B=B, H=H, Sq=S, Sk=S, D=D, mask="top_left")
    out = sdpa(case, q, k, v, None)
    out.backward(w)
    torch.cuda.synchronize()
    extra = torch.cuda.max_memory_allocated() - base
    quadratic = B * H * S * S * 2
    d = stats_delta(before, stats())
    if d["forward"]["selected"] != 1 or d["backward"]["selected"] != 1:
        fails.append(f"memory case was not routed to xavier: {d}")
    if extra >= quadratic // 8:
        fails.append(f"peak extra memory {extra >> 20} MiB is not far below one fp16 score matrix ({quadratic >> 20} MiB)")
    for row in (0, 17, 4095, 8191):
        qd, kd, vd = (t.detach().double().cpu() for t in (q, k, v))
        s = (qd[:, :, row:row + 1] @ kd[:, :, :row + 1].transpose(-1, -2)) / math.sqrt(D)
        ref = torch.softmax(s, -1) @ vd[:, :, :row + 1]
        if not err(out[:, :, row:row + 1], ref) <= ABS_TOL_OUT:
            fails.append(f"row {row} mismatch against float64")
    if not all(torch.isfinite(t.grad).all() for t in (q, k, v)):
        fails.append("non-finite gradients at S=8192")
    print(f"  memory: peak extra {extra >> 20} MiB vs one fp16 score matrix {quadratic >> 20} MiB")
    return fails


# ----------------------------------------------------------------------------- dropout: direct ops, RNG state, CUDA graphs
MASK_NAMES = {0: "none", 1: "top_left", 2: "bottom_right"}


def efficient_backward(go, q, k, v, out, lse, p, seed_t, offset_t, mask_type, **opts):
    """aten._efficient_attention_backward on BHSD tensors; returns (dq, dk, dv, dbias) in the op's [B, S, H, D] layout."""
    return torch.ops.aten._efficient_attention_backward(
        go.transpose(1, 2), q.transpose(1, 2), k.transpose(1, 2), v.transpose(1, 2), None, out, None, None, q.shape[2],
        k.shape[2], lse, p, seed_t, offset_t, mask_type, False, **opts)


def compare_out(fails, tag, out, ref_out, stock_out=None):
    """BHSD output against the float64 oracle; the stock error relaxes the tolerance exactly as in check()."""
    e = err(out, ref_out)
    e_s = err(stock_out, ref_out) if stock_out is not None else 0.0
    if not math.isfinite(e) or not e <= max(ABS_TOL_OUT, 2 * e_s if math.isfinite(e_s) else ABS_TOL_OUT):
        fails.append(f"{tag}: out error xavier={e:.3e} stock={e_s:.3e} tol={ABS_TOL_OUT:.1e}")


def compare_grads(fails, tag, grads, ref_grads, stock_grads=None):
    """BHSD dq/dk/dv against the float64 oracle (relative tolerance as in check(), relaxed by the stock error)."""
    for i, nm in enumerate("qkv"):
        tol = REL_TOL_GRAD * max(1.0, float(ref_grads[i].abs().max()))
        ex = err(grads[i], ref_grads[i])
        es = err(stock_grads[i], ref_grads[i]) if stock_grads is not None else 0.0
        if grads[i].shape != ref_grads[i].shape or not math.isfinite(ex) or not ex <= max(tol, 2 * es if math.isfinite(es) else tol):
            fails.append(f"{tag}: d{nm} error xavier={ex:.3e} stock={es:.3e} tol={tol:.1e}")


def expect_selected(fails, tag, d, dropout, device_rng):
    """Exactly one xavier selection with/without dropout and host/device-resident RNG state; nothing rejected."""
    want = {"selected": 1, "dropout": int(dropout), "device_rng": int(device_rng)}
    if any(d[key] != val for key, val in want.items()) or d["rejected"]:
        fails.append(f"{tag}: expected {want} with no rejection, got {d}")


DROPOUT_DIRECT = [
    # name, B, Hq, Hk, Sq, Sk, D, mask_type, p
    ("mha_full", 2, 2, 2, 64, 64, 64, 0, 0.25),
    ("top_left_square_100", 1, 3, 3, 100, 100, 40, 1, 0.1),
    ("bottom_right_sq_lt_sk", 2, 2, 2, 48, 200, 32, 2, 0.3),
    ("bottom_right_sq_gt_sk_masked_rows", 1, 2, 2, 128, 64, 64, 2, 0.2),  # first 64 rows fully masked
    ("gqa_group3_top_left", 2, 6, 2, 100, 100, 40, 1, 0.25),
    ("gqa_cross_d8", 1, 8, 2, 33, 77, 8, 0, 0.5),
    ("mqa_bottom_right_d128", 2, 4, 1, 64, 160, 128, 2, 0.1),
    ("mqa_decode", 2, 4, 1, 1, 257, 64, 0, 0.3),
    ("gqa_sk1_masked_rows", 1, 4, 2, 65, 1, 32, 2, 0.25),  # only the last row sees the single key
]


def check_dropout_direct():
    """Dropout on aten._efficient_attention_{forward,backward} directly (eager, host seed/offset): selection, the stock op's saved
    state and generator accounting left intact, the undropped-LSE contract, outputs/gradients against the stock-mask oracle,
    the device-resident state path chosen by the saved tensors' device (bitwise equal to the host path), and xavier <-> stock
    interoperability in both directions on the same seed/offset/out/lse."""
    fails = []
    gen = default_generator()
    for (name, B, Hq, Hk, Sq, Sk, D, mt, p) in DROPOUT_DIRECT:
        tag = f"dropout direct {name}"
        g = torch.Generator().manual_seed(sum(map(ord, name)))
        q = torch.randn(B, Hq, Sq, D, generator=g).half().cuda()
        k, v = (torch.randn(B, Hk, Sk, D, generator=g).half().cuda() for _ in range(2))
        go = torch.randn(B, Hq, Sq, D, generator=g).half().cuda()
        seed, offset = 31337 + len(name), 4 * (3 + Sq % 5)
        masked_rows = mt == 2 and Sq > Sk
        ref_out, ref_lse, ref_grads = dropout_oracle(q, k, v, go, MASK_NAMES[mt], p, seed, offset)

        def forward(enabled):
            torch.ops.xavier_flash.set_enabled(enabled)
            set_rng(seed, offset)
            before = stats()
            res = direct_op(q, k, v, mt, True, p)
            torch.cuda.synchronize()
            return res, stats_delta(before, stats())["forward"], (gen.get_offset() - offset) % 2**64

        def backward(out_, lse_, seed_t, offset_t, enabled=True, **opts):
            torch.ops.xavier_flash.set_enabled(enabled)
            before = stats()
            grads = efficient_backward(go, q, k, v, out_, lse_, p, seed_t, offset_t, mt, **opts)[:3]
            torch.cuda.synchronize()
            return [t.transpose(1, 2) for t in grads], stats_delta(before, stats())["backward"]

        (out, lse, seed_t, offset_t, _, _), d, advance = forward(True)
        expect_selected(fails, f"{tag} forward", d, dropout=True, device_rng=False)
        if seed_t.is_cuda or offset_t.is_cuda or int(seed_t) != seed or int(offset_t) != offset:
            fails.append(f"{tag}: the stock op's saved Philox state was altered: seed={seed_t!r} offset={offset_t!r}")
        if advance != reserved(B, Hq, Sq, Sk):
            fails.append(f"{tag}: forward advanced the generator by {advance}, expected {reserved(B, Hq, Sq, Sk)}")
        (s_out, s_lse, s_seed, s_offset, _, _), d_s, _ = forward(False)
        if d_s["selected"] != 0 or d_s["rejected"].get("disabled", 0) != 1:
            fails.append(f"{tag}: switch off must report 'disabled', got {d_s}")

        padded = (Sq + 31) // 32 * 32
        if tuple(lse.shape) != (B, Hq, padded):
            fails.append(f"{tag}: lse shape {tuple(lse.shape)} != {(B, Hq, padded)}")
        else:
            lse_c = lse.double().cpu()
            seen = torch.isfinite(ref_lse)
            if not (lse_c[..., :Sq][seen] - ref_lse[seen]).abs().max() <= 5e-3:
                fails.append(f"{tag}: lse must be that of the undropped scores")
            if not (lse_c[..., :Sq][~seen] == float("-inf")).all():
                fails.append(f"{tag}: fully masked rows must keep lse -inf under dropout")
            if padded > Sq and not (lse_c[..., Sq:] == float("inf")).all():
                fails.append(f"{tag}: lse padding must be +inf")

        xo, so = out.transpose(1, 2), s_out.transpose(1, 2)
        if not masked_rows and not err(so, ref_out) <= ABS_TOL_OUT:
            fails.append(f"{tag}: stock out error {err(so, ref_out):.3e} against the fixed-mask oracle: the oracle does not match the stock mask")
        compare_out(fails, f"{tag} forward", xo, ref_out, so)

        gs, d_s = backward(s_out, s_lse, s_seed, s_offset, enabled=False)
        if d_s["selected"] != 0 or d_s["rejected"].get("disabled", 0) != 1:
            fails.append(f"{tag}: switch off must report 'disabled' for backward, got {d_s}")
        gx, d = backward(out, lse, seed_t, offset_t)
        expect_selected(fails, f"{tag} backward (host state)", d, dropout=True, device_rng=False)
        compare_grads(fails, f"{tag} backward", gx, ref_grads, gs)

        # Saved state on the device (as left by a captured forward): chosen by the tensors' device, same values -> same bits.
        # Only attempted when the host-state call was really selected: a stock backward would dereference the CUDA pointer on the host.
        if d["selected"] == 1:
            gd, d = backward(out, lse, seed_t.cuda(), offset_t.cuda())
            expect_selected(fails, f"{tag} backward (device state)", d, dropout=True, device_rng=True)
            if not all(torch.equal(a, b) for a, b in zip(gx, gd)):
                fails.append(f"{tag}: backward with CUDA seed/offset tensors differs from the host-state backward for equal values")

        # xavier forward -> stock backward (same seed/offset, out, undropped lse); stock forward -> xavier backward.
        gi, d = backward(out, lse, seed_t, offset_t, num_splits_key=1)
        if d["selected"] != 0 or d["rejected"] != {"backward_option": 1}:
            fails.append(f"{tag}: num_splits_key=1 must route backward to stock as 'backward_option', got {d}")
        compare_grads(fails, f"{tag} xavier forward + stock backward", gi, ref_grads, gs)
        # A captured forward saves device state; an eager stock fallback must not dereference it on the CPU.
        gi_device, d = backward(out, lse, seed_t.cuda(), offset_t.cuda(), num_splits_key=1)
        if d["selected"] != 0 or d["rejected"] != {"backward_option": 1}:
            fails.append(f"{tag}: device-state num_splits_key=1 must route to stock, got {d}")
        compare_grads(fails, f"{tag} device-state stock backward", gi_device, ref_grads, gs)
        if not masked_rows:
            gj, d = backward(s_out, s_lse, s_seed, s_offset)
            expect_selected(fails, f"{tag} stock forward + xavier backward", d, dropout=True, device_rng=False)
            compare_grads(fails, f"{tag} stock forward + xavier backward", gj, ref_grads, gs)
    return fails


def check_dropout_rng_semantics():
    """Through SDPA: manual seeds are deterministic and map to (seed, offset = n * reservation) of the oracle, the generator
    advances per dropout call by exactly the stock reservation, different seeds give different masks, and a no-dropout call
    leaves the generator alone."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    gen = default_generator()
    case = Case("rng_semantics", B=2, H=4, Hk=2, Sq=64, Sk=64, D=32, mask="top_left", dropout_p=0.3)
    q, k, v, w, _ = make_inputs(case, seed=5)
    inc = reserved(case.B, case.H, case.Sq, case.Sk)

    def run(seed, calls):
        torch.manual_seed(seed)
        outs, grads = [], []
        for _ in range(calls):
            leaves = [t.detach().clone().requires_grad_(True) for t in (q, k, v)]
            out = sdpa(case, *leaves, None)
            out.backward(w)
            outs.append(out.detach())
            grads.append([t.grad for t in leaves])
        torch.cuda.synchronize()
        return outs, grads

    before = stats()
    a_outs, a_grads = run(1234, 2)
    d = stats_delta(before, stats())
    if gen.get_offset() != 2 * inc:
        fails.append(f"two dropout calls advanced the generator to offset {gen.get_offset()}, expected {2 * inc}")
    for direction in ("forward", "backward"):
        got = d[direction]
        if got["selected"] != 2 or got["dropout"] != 2 or got["device_rng"] != 0 or got["rejected"]:
            fails.append(f"{direction}: expected two host-state xavier dropout selections, got {got}")
    for i, off in enumerate((0, inc)):
        drop = dropout_factor(case.B, case.H, case.Sq, case.Sk, case.dropout_p, 1234, off)
        ref_out, ref_grads = reference(case, q, k, v, w, None, drop=drop)
        compare_out(fails, f"manual_seed(1234) call {i}", a_outs[i], ref_out)
        compare_grads(fails, f"manual_seed(1234) call {i}", a_grads[i], ref_grads)
    b_outs, b_grads = run(1234, 2)
    c_outs, _ = run(4321, 1)
    for i in range(2):
        if not torch.equal(a_outs[i], b_outs[i]) or not all(torch.equal(x, y) for x, y in zip(a_grads[i], b_grads[i])):
            fails.append(f"call {i}: the same manual seed did not reproduce output and gradients bitwise")
    if torch.equal(a_outs[0], a_outs[1]):
        fails.append("two consecutive dropout calls produced the identical output: the generator did not advance the mask")
    if torch.equal(a_outs[0], c_outs[0]):
        fails.append("different manual seeds produced identical outputs")

    torch.manual_seed(77)
    leaves = [t.detach().clone().requires_grad_(True) for t in (q, k, v)]
    sdpa(dataclasses.replace(case, dropout_p=0.0), *leaves, None).backward(w)
    torch.cuda.synchronize()
    if gen.get_offset() != 0:
        fails.append(f"a no-dropout call moved the generator offset to {gen.get_offset()}")
    return fails


def check_dropout_rng_rejects():
    """Dropout the xavier path must not take stays on the stock path with the documented reason: p the ABI cannot express,
    RNG tensors it cannot use, and a host-side Philox offset overflow."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    B, Hq, Hk, Sq, Sk, D, p = 1, 2, 2, 32, 32, 32, 0.25
    g = torch.Generator().manual_seed(5)
    q = torch.randn(B, Hq, Sq, D, generator=g).half().cuda()
    k, v = (torch.randn(B, Hk, Sk, D, generator=g).half().cuda() for _ in range(2))
    go = torch.randn(B, Hq, Sq, D, generator=g).half().cuda()

    for bad_p in (1.0, -0.25):  # outside (0, 1): the stock op decides what it means
        before = stats()
        try:
            direct_op(q, k, v, 0, True, bad_p)
        except RuntimeError:
            pass  # the stock op may refuse the value itself; routing is what is checked here
        torch.cuda.synchronize()
        d = stats_delta(before, stats())["forward"]
        if d["selected"] != 0 or d["rejected"] != {"dropout": 1}:
            fails.append(f"dropout_p={bad_p} must be routed to stock as 'dropout', got {d}")

    set_rng(11, 8)
    out, lse, seed_t, offset_t, _, _ = direct_op(q, k, v, 0, True, p)
    before = stats()
    try:
        efficient_backward(go, q, k, v, out, lse, p, seed_t.to(torch.int32), offset_t, 0)
        fails.append("expected the stock backward to raise on an int32 philox_seed")
    except RuntimeError:
        pass
    torch.cuda.synchronize()
    d = stats_delta(before, stats())["backward"]
    if d["selected"] != 0 or d["rejected"] != {"rng_state": 1}:
        fails.append(f"an int32 philox_seed must be routed to stock as 'rng_state', got {d}")

    # offset + B * Hq * Sq * Sk would overflow 2^64: undetectable for device state, detected for host state -> stock (wraps).
    set_rng(11, 2**64 - 4)
    before = stats()
    out, lse, seed_t, offset_t, _, _ = direct_op(q, k, v, 0, True, p)
    grads = efficient_backward(go, q, k, v, out, lse, p, seed_t, offset_t, 0)[:3]
    torch.cuda.synchronize()
    d = stats_delta(before, stats())
    for direction in ("forward", "backward"):
        if d[direction]["selected"] != 0 or d[direction]["rejected"] != {"rng_state": 1}:
            fails.append(f"{direction}: an overflowing host-side Philox offset must be routed to stock as 'rng_state', got {d[direction]}")
    if not (torch.isfinite(out).all() and all(torch.isfinite(t).all() for t in grads)):
        fails.append("the stock path served an overflowing Philox offset with non-finite results")
    set_rng(1, 0)
    return fails


def check_no_dropout_contract():
    """Without dropout nothing changes: the stock contract of the saved state (zero int64 scalars on the query device), no
    generator reservation, no RNG counters -- eager and under graph capture."""
    fails = []
    gen = default_generator()
    g = torch.Generator().manual_seed(21)
    q = torch.randn(2, 4, 64, 32, generator=g).half().cuda()
    k, v = (torch.randn(2, 2, 64, 32, generator=g).half().cuda() for _ in range(2))

    def check_state(tag, seed_t, offset_t):
        for nm, t in (("seed", seed_t), ("offset", offset_t)):
            if t.dtype != torch.int64 or t.dim() != 0 or t.device != q.device or int(t) != 0:
                fails.append(f"{tag}: no-dropout {nm} tensor must be a zero int64 scalar on the query device, got {t!r}")

    for enabled in (True, False):
        torch.ops.xavier_flash.set_enabled(enabled)
        set_rng(11, 64)
        before = stats()
        out, lse, seed_t, offset_t, _, _ = direct_op(q, k, v, 1, True)
        torch.cuda.synchronize()
        d = stats_delta(before, stats())["forward"]
        if enabled:
            expect_selected(fails, "no-dropout forward", d, dropout=False, device_rng=False)
        check_state(f"eager enabled={enabled}", seed_t, offset_t)
        if gen.get_offset() != 64:
            fails.append(f"a no-dropout forward moved the generator offset to {gen.get_offset()} (enabled={enabled})")

    torch.ops.xavier_flash.set_enabled(True)
    graph, (out, lse, seed_t, offset_t, _, _), d = capture_graph(lambda: direct_op(q, k, v, 1, True))
    expect_selected(fails, "no-dropout forward under capture", d["forward"], dropout=False, device_rng=False)
    set_rng(11, 64)
    graph.replay()
    torch.cuda.synchronize()
    check_state("captured", seed_t, offset_t)
    if gen.get_offset() != 64:
        fails.append(f"replaying a no-dropout graph moved the generator offset to {gen.get_offset()}")
    ref_out, _ = ref_attention(
        q.double().cpu(), k.double().cpu().repeat_interleave(2, 1), v.double().cpu().repeat_interleave(2, 1),
        1 / math.sqrt(32), visible(64, 64, "top_left"))
    compare_out(fails, "no-dropout graph replay", out.transpose(1, 2), ref_out)
    del graph
    set_rng(1, 0)
    return fails


def capture_graph(fn, warmup=3):
    """Warm up on a side stream (allocator, kernel attributes), then capture fn.

    Returns (graph, fn's results as captured, stats delta of the capture itself)."""
    side = torch.cuda.Stream()
    side.wait_stream(torch.cuda.current_stream())
    with torch.cuda.stream(side):
        for _ in range(warmup):
            fn()
    torch.cuda.current_stream().wait_stream(side)
    torch.cuda.synchronize()
    graph = torch.cuda.CUDAGraph()
    before = stats()
    with torch.cuda.graph(graph):
        result = fn()
    return graph, result, stats_delta(before, stats())


GRAPH_DIRECT = [
    # name, B, Hq, Hk, Sq, Sk, D, mask_type, p
    ("mha_top_left", 1, 2, 2, 64, 64, 64, 1, 0.25),
    ("gqa_bottom_right_cross", 2, 4, 2, 48, 96, 40, 2, 0.3),
    ("mqa_no_mask", 1, 4, 1, 33, 100, 32, 0, 0.1),
]


def check_graph_dropout_direct():
    """CUDA-graph RNG on the raw aten ops: capture (forward + backward) with dropout materialises the replay-time Philox state
    into the saved CUDA seed/offset tensors on the stream (no host synchronisation: capture would fail otherwise) and runs
    the device-state kernels; every replay refreshes the state from the generator (seed, offset before the replay), advances the
    generator by the reservation, and matches the stock-mask oracle on refreshed inputs; equal generator state reproduces the
    replay bitwise and equals the eager (by-value) call."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    gen = default_generator()
    for (name, B, Hq, Hk, Sq, Sk, D, mt, p) in GRAPH_DIRECT:
        tag = f"graph direct {name}"
        q = torch.empty(B, Hq, Sq, D, dtype=torch.half, device="cuda")
        k = torch.empty(B, Hk, Sk, D, dtype=torch.half, device="cuda")
        v = torch.empty(B, Hk, Sk, D, dtype=torch.half, device="cuda")
        go = torch.empty(B, Hq, Sq, D, dtype=torch.half, device="cuda")

        def fill(seed):
            gg = torch.Generator().manual_seed(seed)
            for t in (q, k, v, go):
                t.copy_(torch.randn(t.shape, generator=gg))

        def step():
            out, lse, seed_t, offset_t, _, _ = direct_op(q, k, v, mt, True, p)
            gq, gk, gv, _ = efficient_backward(go, q, k, v, out, lse, p, seed_t, offset_t, mt)
            return out, seed_t, offset_t, gq, gk, gv

        fill(1)
        graph, static, d = capture_graph(step)
        out, seed_t, offset_t, gq, gk, gv = static
        expect_selected(fails, f"{tag} captured forward", d["forward"], dropout=True, device_rng=True)
        expect_selected(fails, f"{tag} captured backward", d["backward"], dropout=True, device_rng=True)
        if not (seed_t.is_cuda and offset_t.is_cuda):
            fails.append(f"{tag}: the captured forward must save CUDA seed/offset tensors, got {seed_t.device}/{offset_t.device}")

        def outputs():
            return [out, gq, gk, gv]

        for rep in range(3):
            fill(10 + rep)  # new inputs in the static tensors, new generator state per replay
            seed, off = gen.initial_seed(), gen.get_offset()
            graph.replay()
            torch.cuda.synchronize()
            got = (int(seed_t.item()) % 2**64, int(offset_t.item()) % 2**64)
            if got != (seed, off):
                fails.append(f"{tag} replay {rep}: saved state {got} != generator (seed, offset) before the replay {(seed, off)}")
                continue
            advance = (gen.get_offset() - off) % 2**64
            if advance != reserved(B, Hq, Sq, Sk):
                fails.append(f"{tag} replay {rep}: generator advanced by {advance}, expected {reserved(B, Hq, Sq, Sk)}")
            ref_out, _, ref_grads = dropout_oracle(q, k, v, go, MASK_NAMES[mt], p, *got)
            compare_out(fails, f"{tag} replay {rep}", out.transpose(1, 2), ref_out)
            compare_grads(fails, f"{tag} replay {rep}", [t.transpose(1, 2) for t in (gq, gk, gv)], ref_grads)

        fill(99)  # identical inputs: only the refreshed mask differs between consecutive replays
        graph.replay()
        torch.cuda.synchronize()
        first = [t.clone() for t in outputs()]
        graph.replay()
        torch.cuda.synchronize()
        second = [t.clone() for t in outputs()]
        if torch.equal(first[0], second[0]):
            fails.append(f"{tag}: two replays on identical inputs gave identical outputs; the RNG state was not refreshed")

        set_rng(4242, 64)
        graph.replay()
        torch.cuda.synchronize()
        replay_a = [t.clone() for t in outputs()]
        set_rng(4242, 64)
        graph.replay()
        torch.cuda.synchronize()
        replay_b = [t.clone() for t in outputs()]
        if not all(torch.equal(a, b) for a, b in zip(replay_a, replay_b)):
            fails.append(f"{tag}: equal generator state did not reproduce the replay bitwise")
        set_rng(4242, 64)
        eager = step()
        torch.cuda.synchronize()
        if not all(torch.equal(a, b) for a, b in zip(replay_a, [eager[0], eager[3], eager[4], eager[5]])):
            fails.append(f"{tag}: graph replay (device-state kernels) != eager call (by-value kernels) for equal generator state")
        del graph, static
    set_rng(1, 0)
    return fails


GRAPH_SDPA = [
    Case("graph_dropout_mha_top_left", B=1, H=2, Sq=64, Sk=64, D=64, mask="top_left", dropout_p=0.25),
    Case("graph_dropout_gqa_bottom_right", B=2, H=4, Hk=2, Sq=48, Sk=96, D=40, mask="bottom_right", dropout_p=0.3),
    Case("graph_dropout_mqa", B=1, H=4, Hk=1, Sq=33, Sk=100, D=32, dropout_p=0.1),
    Case("graph_no_dropout_gqa", B=2, H=4, Hk=2, Sq=64, Sk=64, D=32, mask="top_left"),
]


def check_graph_sdpa():
    """The same through F.scaled_dot_product_attention + autograd inside a CUDA graph (the real consumer path), including a
    no-dropout regression capture: replays on refreshed inputs against the oracle, generator accounting per replay, bitwise
    reproducibility and equality with the eager call."""
    fails = []
    torch.ops.xavier_flash.set_enabled(True)
    gen = default_generator()
    for case in GRAPH_SDPA:
        tag = f"graph sdpa {case.name}"
        drop = case.dropout_p > 0
        q, k, v, w, _ = make_inputs(case, seed=1)
        leaves = [t.detach().clone().requires_grad_(True) for t in (q, k, v)]

        def refill(seed):
            new = make_inputs(case, seed=seed)
            with torch.no_grad():
                for leaf, t in zip(leaves, new[:3]):
                    leaf.copy_(t)
                w.copy_(new[3])

        def step():
            out = sdpa(case, *leaves, None)
            return (out,) + tuple(torch.autograd.grad(out, leaves, w))

        graph, static, d = capture_graph(step)
        for direction in ("forward", "backward"):
            expect_selected(fails, f"{tag} captured {direction}", d[direction], dropout=drop, device_rng=drop)
        want_advance = reserved(case.B, case.H, case.Sq, case.Sk) if drop else 0
        for rep in range(3):
            refill(20 + rep)
            seed, off = gen.initial_seed(), gen.get_offset()
            graph.replay()
            torch.cuda.synchronize()
            advance = (gen.get_offset() - off) % 2**64
            if advance != want_advance:
                fails.append(f"{tag} replay {rep}: generator advanced by {advance}, expected {want_advance}")
            factor = dropout_factor(case.B, case.H, case.Sq, case.Sk, case.dropout_p, seed, off) if drop else None
            ref_out, ref_grads = reference(case, *leaves, w, None, drop=factor)
            compare_out(fails, f"{tag} replay {rep}", static[0], ref_out)
            compare_grads(fails, f"{tag} replay {rep}", list(static[1:]), ref_grads)

        refill(99)
        graph.replay()
        torch.cuda.synchronize()
        first = [t.clone() for t in static]
        graph.replay()
        torch.cuda.synchronize()
        second = [t.clone() for t in static]
        if drop and torch.equal(first[0], second[0]):
            fails.append(f"{tag}: two replays on identical inputs gave identical outputs; the RNG state was not refreshed")
        if not drop and not all(torch.equal(a, b) for a, b in zip(first, second)):
            fails.append(f"{tag}: a no-dropout replay must be deterministic")

        set_rng(4242, 64)
        graph.replay()
        torch.cuda.synchronize()
        replay_a = [t.clone() for t in static]
        set_rng(4242, 64)
        graph.replay()
        torch.cuda.synchronize()
        if not all(torch.equal(a, b) for a, b in zip(replay_a, static)):
            fails.append(f"{tag}: equal generator state did not reproduce the replay bitwise")
        set_rng(4242, 64)
        eager = step()
        torch.cuda.synchronize()
        if not all(torch.equal(a, b) for a, b in zip(replay_a, eager)):
            fails.append(f"{tag}: graph replay != eager call for equal generator state")
        del graph, static
    set_rng(1, 0)
    return fails


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--long", action="store_true", help="also run the larger shapes")
    ap.add_argument(
        "--only", default="",
        help="run only the cases and checks whose name contains this substring (e.g. dropout, graph, gqa)")
    args = ap.parse_args()
    gate()
    failures = []
    for case in CASES + (LONG_CASES if args.long else []):
        if args.only not in case.name:
            continue
        try:
            fails, summary = check(case)
        except Exception as exc:  # noqa: BLE001 - a crash is a failure of that case, reported with its type
            fails, summary = [f"{type(exc).__name__}: {exc}"], "crashed"
        print(f"[{'FAIL' if fails else 'ok  '}] {case.name}: {summary}")
        failures += [f"{case.name}: {f}" for f in fails]
    for (name, fn) in (("direct_ops", check_direct_ops), ("direct_invalid_heads", check_direct_invalid_heads),
                       ("direct_backward_gqa", check_direct_backward_gqa),
                       ("gqa_group_reduction", check_gqa_group_reduction),
                       ("dispatch_preserved", check_dispatch_preserved),
                       ("stream_and_determinism", check_stream_and_determinism), ("memory", check_memory),
                       ("dropout_direct", check_dropout_direct), ("dropout_rng_semantics", check_dropout_rng_semantics),
                       ("dropout_rng_rejects", check_dropout_rng_rejects),
                       ("no_dropout_contract", check_no_dropout_contract),
                       ("graph_dropout_direct", check_graph_dropout_direct), ("graph_sdpa", check_graph_sdpa)):
        if args.only not in name:
            continue
        try:
            fails = fn()
        except Exception as exc:  # noqa: BLE001
            fails = [f"{type(exc).__name__}: {exc}"]
        print(f"[{'FAIL' if fails else 'ok  '}] {name}")
        failures += [f"{name}: {f}" for f in fails]
    print("final stats:", torch.ops.xavier_flash.stats())
    if failures:
        print("\nFAILURES:\n  " + "\n  ".join(failures), file=sys.stderr)
        sys.exit(1)
    print("all integration checks passed (numerical and routing claims hold only for the cases listed above)")


if __name__ == "__main__":
    main()
