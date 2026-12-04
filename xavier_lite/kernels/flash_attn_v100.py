# SPDX-License-Identifier: Apache-2.0
"""Native CUDA 12.6 sm_72 paged GQA attention kernel wrapper for xavier_lite."""

from __future__ import annotations

import ctypes
import math
from pathlib import Path

import torch
import torch.nn.functional as F

_LIB_PATH = Path(__file__).resolve().parent / "libxavier_lite_kernels.so"
if not _LIB_PATH.exists():
    raise ImportError(
        f"Missing compiled CUDA library {_LIB_PATH}; run `make -C xavier_lite/kernels` on Xavier"
    )

_lib = ctypes.CDLL(str(_LIB_PATH))
_lib.flash_attn_paged_f16.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_void_p,
]
_lib.flash_attn_paged_f16.restype = ctypes.c_int


def _cpu_paged_reference(
    q: torch.Tensor,
    k: torch.Tensor,
    v: torch.Tensor,
    page_table: torch.Tensor,
    block_size: int,
) -> torch.Tensor:
    batch, num_heads, head_dim = q.shape
    num_kv_heads = k.shape[2]
    ratio = num_heads // num_kv_heads
    scale = 1.0 / math.sqrt(head_dim)
    outputs = []
    for b in range(batch):
        valid_blocks = [int(idx) for idx in page_table[b].tolist() if idx >= 0]
        if not valid_blocks:
            outputs.append(torch.zeros((num_heads, head_dim), dtype=q.dtype, device=q.device))
            continue
        k_seq = torch.cat([k[idx] for idx in valid_blocks], dim=0)
        v_seq = torch.cat([v[idx] for idx in valid_blocks], dim=0)
        if ratio > 1:
            k_seq = k_seq.repeat_interleave(ratio, dim=1)
            v_seq = v_seq.repeat_interleave(ratio, dim=1)
        q32 = q[b].to(torch.float32).unsqueeze(1)
        k32 = k_seq.permute(1, 0, 2).to(torch.float32)
        v32 = v_seq.permute(1, 0, 2).to(torch.float32)
        scores = torch.matmul(q32, k32.transpose(-2, -1)) * scale
        probs = F.softmax(scores, dim=-1)
        out_b = torch.matmul(probs, v32).squeeze(1).to(q.dtype)
        outputs.append(out_b)
    return torch.stack(outputs, dim=0)


def paged_forward(
    q: torch.Tensor,
    k: torch.Tensor,
    v: torch.Tensor,
    page_table: torch.Tensor,
    block_size: int,
) -> torch.Tensor:
    """Paged attention over KV blocks [num_blocks, block_size, num_kv_heads, head_dim]."""
    if q.device.type != "cuda":
        return _cpu_paged_reference(q, k, v, page_table, block_size)

    q_c = q.to(torch.float16).contiguous()
    k_c = k.to(torch.float16).contiguous()
    v_c = v.to(torch.float16).contiguous()
    pt_c = page_table.to(torch.int32).contiguous()

    batch, num_heads, head_dim = q_c.shape
    num_blocks, blk_sz, num_kv_heads, _ = k_c.shape
    max_blocks = pt_c.shape[1]
    out = torch.empty((batch, num_heads, head_dim), dtype=torch.float16, device=q_c.device)

    stream_ptr = ctypes.c_void_p(torch.cuda.current_stream(q_c.device).cuda_stream)
    rc = _lib.flash_attn_paged_f16(
        ctypes.c_void_p(q_c.data_ptr()),
        ctypes.c_void_p(k_c.data_ptr()),
        ctypes.c_void_p(v_c.data_ptr()),
        ctypes.c_void_p(pt_c.data_ptr()),
        ctypes.c_void_p(out.data_ptr()),
        int(batch),
        int(num_heads),
        int(num_kv_heads),
        int(head_dim),
        int(num_blocks),
        int(blk_sz if blk_sz > 0 else block_size),
        int(max_blocks),
        stream_ptr,
    )
    if rc != 0:
        raise RuntimeError(f"flash_attn_paged_f16 failed with code {rc}")
    return out
