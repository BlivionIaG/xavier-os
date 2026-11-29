"""CUDA kernel bindings for 1Cat-vLLM (Volta, sm_72).

This module wraps the compiled CUDA kernels from 1Cat-vLLM:
    - awq_gemm: W4A16 GEMM kernel (TurboMind sm70_turbomind)
    - flash_attn_v100: FlashAttention-2 with paged KV (V100, sm_70)
    - rms_norm: RMSNorm kernel
    - rope: Rotary position embedding kernel

Build status (Phase 2.1): NOT YET BUILT
    The 1Cat-vLLM kernels need to be built for sm_72 (Xavier) before
    this module can be imported. Build instructions in Phase 2.1:
        1. Clone 1Cat-vLLM: git clone https://github.com/1CatAI/1Cat-vLLM
        2. Edit setup.py: change compute_70 → compute_72
        3. Edit CMakeLists.txt: change "7.0" → "7.2" in SM70_TURBOMIND_ARCHS
        4. Set TORCH_CUDA_ARCH_LIST="7.2"
        5. Build: pip install -e flash-attention-v100/
        6. Build awq_sm70_gemm: cd csrc/sm70_turbomind && python setup.py build_ext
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

    # Kernel path: call the compiled 1Cat-vLLM AWQ GEMM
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
