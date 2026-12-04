# SPDX-License-Identifier: Apache-2.0
"""AWQ model loader: HuggingFace safetensors -> packed W4A16 weights for native sm_72 kernels."""

import os
import torch
from typing import Dict, Optional, Union
from pathlib import Path

# Try to import safetensors
try:
    from safetensors import safe_open

    HAS_SAFETENSORS = True
except ImportError:
    HAS_SAFETENSORS = False

# Try to import huggingface_hub for model downloads
try:
    from huggingface_hub import snapshot_download

    HAS_HF_HUB = True
except ImportError:
    HAS_HF_HUB = False


class AWQLayer:
    """A single AWQ-quantized linear layer (W4A16).

    Attributes:
        qweight: int4 weights packed into int32, shape [out_features, in_features/8]
        scales: fp16 scales, shape [out_features, num_groups]
        qzeros: int4 zero points packed into int32, shape [out_features, num_groups/8]
        bias: fp16 bias, shape [out_features], optional
    """

    def __init__(
        self,
        qweight: torch.Tensor,
        scales: torch.Tensor,
        qzeros: torch.Tensor,
        bias: Optional[torch.Tensor] = None,
    ):
        self.qweight = qweight  # [out, in/8], int32
        self.scales = scales  # [out, num_groups], fp16
        self.qzeros = qzeros  # [out, num_groups/8], int32
        self.bias = bias  # [out], fp16, optional

    def to(self, device: torch.device) -> "AWQLayer":
        """Move all tensors to device."""
        self.qweight = self.qweight.to(device)
        self.scales = self.scales.to(device)
        self.qzeros = self.qzeros.to(device)
        if self.bias is not None:
            self.bias = self.bias.to(device)
        return self

    def dequantize(self) -> torch.Tensor:
        """Dequantize to fp16 weight matrix (for testing/fallback).

        Each int32 in qweight contains 8 int4 values (packed along the
        in_features dimension). Layout: qweight[i, j] holds 8 consecutive
        int4 weights for in_features indices [j*8, j*8+1, ..., j*8+7].

        Returns: [out_features, in_features] fp16 tensor
        """
        out_features, in_features_packed = self.qweight.shape
        in_features = in_features_packed * 8
        num_groups = self.scales.shape[1]
        group_size = in_features // num_groups

        # Unpack int4 weights from int32.
        # Shift int32 BEFORE masking/narrowing to int8 so nibbles 2..7 (bits 8..31) are preserved.
        qw = torch.zeros(out_features, in_features, dtype=torch.int8, device=self.qweight.device)
        for nibble in range(8):
            qw[:, nibble::8] = ((self.qweight >> (nibble * 4)) & 0x0F).to(torch.int8)
        # Subtract 8 to convert unsigned int4 [0, 15] -> signed int4 [-8, 7]
        qw = qw - 8

        qz = torch.zeros(out_features, num_groups, dtype=torch.int8, device=self.qzeros.device)
        for nibble in range(8):
            qz[:, nibble::8] = ((self.qzeros >> (nibble * 4)) & 0x0F).to(torch.int8)
        qz = qz - 8

        # Dequantize: weight_fp16 = scale * (qweight - zero)
        # Reshape for broadcasting: [out, num_groups, group_size]
        qw = qw.reshape(out_features, num_groups, group_size)
        scales = self.scales.to(torch.float32)  # [out, num_groups]
        zeros = qz.to(torch.float32)  # [out, num_groups]
        # Broadcast: [out, num_groups, 1]
        w_fp32 = scales.unsqueeze(-1) * (qw.to(torch.float32) - zeros.unsqueeze(-1))
        w_fp16 = w_fp32.reshape(out_features, in_features).to(torch.float16)
        return w_fp16

    @property
    def out_features(self) -> int:
        return self.qweight.shape[0]

    @property
    def in_features(self) -> int:
        return self.qweight.shape[1] * 8


# Type alias for entries in AWQModel: either an AWQLayer (quantized linear)
# or a plain Tensor (embedding, norm weights, etc.)
ModelEntry = Union[AWQLayer, torch.Tensor]


class AWQModel:
    """AWQ-quantized transformer model loaded from HuggingFace.

    Stores all parameters in a flat dict for efficient GPU access. The dict
    mixes AWQLayer entries (for quantized linear projections) and plain
    Tensor entries (for embeddings, RMSNorm weights, and possibly the
    unquantized LM head). Use get() to fetch by HF key name and let the
    forward pass branch on isinstance(entry, AWQLayer).

    Keys follow HuggingFace naming, e.g.:
      "model.embed_tokens.weight"             -> Tensor [vocab, hidden]
      "model.norm.weight"                     -> Tensor [hidden]
      "lm_head.weight"                        -> Tensor or AWQLayer
      "model.layers.0.input_layernorm.weight" -> Tensor [hidden]
      "model.layers.0.self_attn.q_proj"       -> AWQLayer
      "model.layers.0.mlp.gate_proj"          -> AWQLayer
    """

    def __init__(self, config, entries: Dict[str, ModelEntry]):
        self.config = config  # ModelConfig
        self.layers = entries  # Dict of layer_name -> AWQLayer | Tensor

    @classmethod
    def from_hf(cls, model_path: str, config) -> "AWQModel":
        """Load AWQ model from HuggingFace model path.

        Args:
            model_path: HuggingFace model ID or local path
            config: ModelConfig with model parameters

        Returns:
            AWQModel with all parameters loaded into CPU memory

        Raises:
            ImportError: if safetensors is not installed
            FileNotFoundError: if no safetensors files found in model_path
        """
        if not HAS_SAFETENSORS:
            raise ImportError("safetensors required: pip install safetensors")

        # Download model if needed (uses HF cache, no --local-dir)
        if not os.path.isdir(model_path) and HAS_HF_HUB:
            print(f"Downloading {model_path} to HF cache...")
            model_path = snapshot_download(model_path)

        # Find safetensors files
        safetensor_files = sorted(Path(model_path).glob("*.safetensors"))
        if not safetensor_files:
            raise FileNotFoundError(f"No safetensors files found in {model_path}")

        # Load all tensors
        all_tensors = {}
        for sf_file in safetensor_files:
            print(f"Loading {sf_file.name}...")
            with safe_open(str(sf_file), framework="pt") as f:
                for key in f.keys():
                    all_tensors[key] = f.get_tensor(key)

        # Build entries: AWQLayer for quantized linears, plain Tensor for everything else
        entries: Dict[str, ModelEntry] = {}
        n_awq = 0
        n_tensor = 0
        for key, tensor in all_tensors.items():
            if key.endswith(".qweight"):
                # Find corresponding scales, qzeros, bias
                base = key[: -len(".qweight")]
                scales = all_tensors.get(f"{base}.scales")
                qzeros = all_tensors.get(f"{base}.qzeros")
                bias = all_tensors.get(f"{base}.bias")
                if scales is None or qzeros is None:
                    print(f"WARNING: {base} missing scales or qzeros, skipping")
                    continue
                entries[base] = AWQLayer(tensor, scales, qzeros, bias)
                n_awq += 1
            else:
                # Plain tensor: embedding, norm weights, possibly lm_head
                entries[key] = tensor
                n_tensor += 1

        print(f"Loaded {n_awq} AWQ layers + {n_tensor} tensors from {model_path}")
        return cls(config, entries)

    def to(self, device: torch.device) -> "AWQModel":
        """Move all entries to device."""
        for k, entry in self.layers.items():
            if isinstance(entry, AWQLayer):
                entry.to(device)
            else:
                self.layers[k] = entry.to(device)
        return self

    def get(self, name: str) -> ModelEntry:
        """Get an entry by name (e.g., 'model.layers.0.self_attn.q_proj').

        Returns either an AWQLayer or a plain Tensor. The forward pass
        branches on isinstance(entry, AWQLayer) to choose the kernel path.
        """
        if name not in self.layers:
            # Surface a small sample of available keys to aid debugging
            sample = list(self.layers.keys())[:8]
            raise KeyError(f"Entry {name!r} not found. Available (first 8): {sample}")
        return self.layers[name]

    def has(self, name: str) -> bool:
        """Check if an entry exists by name."""
        return name in self.layers

    @property
    def device(self) -> torch.device:
        """Device of the first available tensor/weight.

        Used by the scheduler to place input/position tensors.
        """
        for entry in self.layers.values():
            if isinstance(entry, AWQLayer):
                return entry.qweight.device
            return entry.device
        raise RuntimeError("AWQModel has no entries; cannot determine device")

    def memory_mb(self) -> float:
        """Total memory usage in MB (AWQ layers + plain tensors)."""
        total_bytes = 0
        for entry in self.layers.values():
            if isinstance(entry, AWQLayer):
                total_bytes += entry.qweight.numel() * entry.qweight.element_size()
                total_bytes += entry.scales.numel() * entry.scales.element_size()
                total_bytes += entry.qzeros.numel() * entry.qzeros.element_size()
                if entry.bias is not None:
                    total_bytes += entry.bias.numel() * entry.bias.element_size()
            else:
                total_bytes += entry.numel() * entry.element_size()
        return total_bytes / (1024 * 1024)


# TODO: Replace dequantize() + PyTorch matmul with direct call to:
#   from xavier_lite.kernels import awq_gemm
#   output = awq_gemm.linear(x, layer.qweight, layer.scales, layer.qzeros, layer.bias)
# This calls the native sm_72 AWQ GEMM kernel (`xavier_kernels.cu`).
# The kernel takes int4 qweight + fp16 scales + int4 qzeros and produces
# fp16 output directly, avoiding the dequantization step.
