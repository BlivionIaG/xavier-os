# SPDX-License-Identifier: Apache-2.0
"""Configuration for xavier_lite inference server."""

from dataclasses import dataclass, field
from typing import Optional


@dataclass
class ModelConfig:
    """AWQ model configuration."""

    model_path: str = "google/gemma-4-12b-it-qat-q4_0-gguf"
    # NOTE: Phase 2 needs AWQ models, not GGUF. Use a W4A16 AWQ model.
    # Candidates: "google/gemma-2-9b-it-awq", "Qwen/Qwen2.5-7B-Instruct-AWQ"
    num_layers: int = 28  # Gemma 2 9B: 28, Gemma 4 12B: TBD
    hidden_size: int = 3584  # Gemma 2 9B: 3584
    num_heads: int = 16  # Gemma 2 9B: 16 (8 KV heads with GQA)
    num_kv_heads: int = 8  # Gemma 2 9B: 8 (GQA)
    head_dim: int = 256  # hidden_size / num_heads
    intermediate_size: int = 14336  # Gemma 2 9B FFN
    vocab_size: int = 256000  # Gemma tokenizer
    max_seq_len: int = 4096
    rope_theta: float = 10000.0
    rms_norm_eps: float = 1e-6
    quant_group_size: int = 128  # AWQ group size
    # AWQ W4A16: weights int4, scales fp16, zeros int4


@dataclass
class EngineConfig:
    """Inference engine configuration."""

    num_slots: int = 4  # Concurrent request slots
    block_size: int = 16  # Tokens per KV cache block
    max_blocks: int = 2048  # Total KV cache blocks (~1 GB at f16)
    temperature: float = 0.7
    top_p: float = 0.9
    top_k: int = 40
    max_new_tokens: int = 2048
    # Kernel selection
    use_awq_gemm: bool = True  # Use native sm_72 AWQ GEMM kernel
    use_flash_attn: bool = True  # Use native sm_72 paged FlashAttention kernel
    use_paged_kv: bool = True  # Use paged KV cache
    # Fallback: if kernels not built, use PyTorch ops
    fallback_to_pytorch: bool = True


@dataclass
class ServerConfig:
    """HTTP server configuration."""

    host: str = "0.0.0.0"
    port: int = 8000
    # OpenAI API compatibility
    api_key: Optional[str] = None  # Optional API key for auth
    # CORS
    cors_origins: list = field(default_factory=lambda: ["*"])


@dataclass
class Config:
    """Top-level configuration."""

    model: ModelConfig = field(default_factory=ModelConfig)
    engine: EngineConfig = field(default_factory=EngineConfig)
    server: ServerConfig = field(default_factory=ServerConfig)

    @classmethod
    def from_dict(cls, d: dict) -> "Config":
        """Create Config from nested dict."""
        return cls(
            model=ModelConfig(**d.get("model", {})),
            engine=EngineConfig(**d.get("engine", {})),
            server=ServerConfig(**d.get("server", {})),
        )
