"""
xavier_lite: PagedAttention-lite inference server for Jetson AGX Xavier (sm_72)

A W4A16 inference server using 1Cat-vLLM's arch-agnostic kernels for Volta GPUs.
Targets 2-3× llama.cpp throughput with ~4 concurrent slots.

Architecture:
    model/awq_loader.py     - AWQ model loader (HF safetensors → packed weights)
    engine/paged_kv_cache.py - Paged KV cache (block_size=16)
    engine/scheduler.py     - Continuous batching scheduler (4 slots)
    engine/forward.py       - Forward pass (AWQ GEMM + FlashAttention-2)
    server/app.py           - OpenAI-compatible HTTP API (FastAPI + SSE)
    kernels/                - CUDA kernel bindings (1Cat-vLLM, built for sm_72)

Usage:
    from xavier_lite import Server, Config
    config = Config(model_path="google/gemma-2-9b-it-awq")
    server = Server(config)
    server.run()  # starts on http://0.0.0.0:8000
"""

__version__ = "0.1.0"
