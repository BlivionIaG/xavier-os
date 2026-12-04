# SPDX-License-Identifier: Apache-2.0
"""Native Volta sm_72 CUDA kernel bindings for xavier_lite.

Wraps the native CUDA 12.6 sm_72 shared library (libxavier_lite_kernels.so)
built from xavier_lite/kernels/xavier_kernels.cu:
    - awq_gemm: W4A16 dequantize-on-the-fly GEMM/GEMV kernel
    - flash_attn_v100: Paged GQA FlashAttention kernel with online softmax

Build on Xavier:
    make -C xavier_lite/kernels

When the compiled CUDA library is not present (for example on a CPU host),
awq_linear falls back transparently to pure PyTorch ops so tests can run
without a GPU.
"""

import torch

# Placeholder imports — replaced after kernel build
try:
    from xavier_lite.kernels import awq_gemm
    from xavier_lite.kernels import flash_attn_v100

    HAS_KERNELS = True
except ImportError:
    HAS_KERNELS = False


def awq_linear(
    x: "torch.Tensor",
    qweight: "torch.Tensor",
    scales: "torch.Tensor",
    qzeros: "torch.Tensor",
    bias: "torch.Tensor" = None,
) -> "torch.Tensor":
    """AWQ W4A16 linear: y = scale * (qweight - qzero) @ x.T + bias

    Args:
        x: [batch, in_features] fp16
        qweight: [out_features, in_features/8] int32 (packed int4)
        scales: [out_features, num_groups] fp16
        qzeros: [out_features, num_groups/8] int32 (packed int4)
        bias: [out_features] fp16, optional

    Returns:
        y: [batch, out_features] fp16
    """
    if not HAS_KERNELS:
        # Fallback: dequantize + PyTorch matmul
        # This is slow (~10x slower than the kernel) but correct
        from xavier_lite.model.awq_loader import AWQLayer

        layer = AWQLayer(qweight, scales, qzeros, bias)
        w_fp16 = layer.dequantize()  # [out, in]
        y = torch.nn.functional.linear(x, w_fp16, bias)
        return y

    # Kernel path: call the native sm_72 AWQ GEMM kernel
    return awq_gemm.linear(x, qweight, scales, qzeros, bias)


def flash_attn_paged(
    q: "torch.Tensor",
    k: "torch.Tensor",
    v: "torch.Tensor",
    page_table: "torch.Tensor",
    block_size: int,
) -> "torch.Tensor":
    """FlashAttention-2 with paged KV cache.

    Args:
        q: [batch, num_heads, head_dim] fp16
        k: [num_blocks, block_size, num_kv_heads, head_dim] fp16
        v: [num_blocks, block_size, num_kv_heads, head_dim] fp16
        page_table: [batch, max_blocks] int32 - mapping from logical to physical blocks

    Returns:
        output: [batch, num_heads, head_dim] fp16
    """
    if not HAS_KERNELS:
        # Fallback: gather K, V from pages and use standard attention
        raise NotImplementedError("FlashAttention-2 fallback not implemented")

    return flash_attn_v100.paged_forward(q, k, v, page_table, block_size)
