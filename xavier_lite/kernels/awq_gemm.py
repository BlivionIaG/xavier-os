# SPDX-License-Identifier: Apache-2.0
"""Native CUDA 12.6 sm_72 AWQ W4A16 GEMM wrapper for xavier_lite."""

from __future__ import annotations

import ctypes
from pathlib import Path
from typing import Optional

import torch

_LIB_PATH = Path(__file__).resolve().parent / "libxavier_lite_kernels.so"
if not _LIB_PATH.exists():
    raise ImportError(
        f"Missing compiled CUDA library {_LIB_PATH}; run `make -C xavier_lite/kernels` on Xavier"
    )

_lib = ctypes.CDLL(str(_LIB_PATH))
_lib.awq_gemm_f16.argtypes = [
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_void_p,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_void_p,
]
_lib.awq_gemm_f16.restype = ctypes.c_int


def linear(
    x: torch.Tensor,
    qweight: torch.Tensor,
    scales: torch.Tensor,
    qzeros: torch.Tensor,
    bias: Optional[torch.Tensor] = None,
) -> torch.Tensor:
    """Compute y = x @ dequant(qweight, scales, qzeros).T + bias."""
    if x.device.type != "cuda":
        from xavier_lite.model.awq_loader import AWQLayer

        w_fp16 = AWQLayer(qweight, scales, qzeros, bias).dequantize()
        return torch.nn.functional.linear(x, w_fp16, bias)

    x_c = x.to(torch.float16).contiguous()
    qw_c = qweight.to(torch.int32).contiguous()
    sc_c = scales.to(torch.float16).contiguous()
    qz_c = qzeros.to(torch.int32).contiguous()
    b_c = bias.to(torch.float16).contiguous() if bias is not None else None

    batch, in_features = x_c.shape
    out_features = qw_c.shape[0]
    num_groups = sc_c.shape[1]
    out = torch.empty((batch, out_features), dtype=torch.float16, device=x_c.device)

    stream_ptr = ctypes.c_void_p(torch.cuda.current_stream(x_c.device).cuda_stream)
    rc = _lib.awq_gemm_f16(
        ctypes.c_void_p(x_c.data_ptr()),
        ctypes.c_void_p(qw_c.data_ptr()),
        ctypes.c_void_p(sc_c.data_ptr()),
        ctypes.c_void_p(qz_c.data_ptr()),
        ctypes.c_void_p(b_c.data_ptr() if b_c is not None else 0),
        ctypes.c_void_p(out.data_ptr()),
        int(batch),
        int(in_features),
        int(out_features),
        int(num_groups),
        stream_ptr,
    )
    if rc != 0:
        raise RuntimeError(f"awq_gemm_f16 failed with code {rc}")
    return out
