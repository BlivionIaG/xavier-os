# Dockerfile for xavier_lite inference server
# Targets Jetson AGX Xavier (sm_72) with CUDA 12.x runtime (r35.6.1)
#
# Build context: <REPO>
# Build: docker build -f xavier_lite/Dockerfile -t xavier-lite:latest .
# Run:   docker run --runtime nvidia -p 8000:8000 xavier-lite:latest \
#          --model Qwen/Qwen2.5-7B-Instruct-AWQ
#
# Base image: dustynv/l4t-pytorch:r35.6.1-cu124-22.04
#   - L4T r35.6.1 (JetPack 5.1.5)
#   - CUDA 12.4 runtime
#   - cuDNN 9.x
#   - PyTorch 2.7
#   - Ubuntu 22.04 (matters for libc 2.35 needed by TensorRT)

FROM dustynv/l4t-pytorch:r35.6.1-cu124-22.04

LABEL maintainer="BlivionIaG <maintainer@xavier.invalid>" \
      description="xavier_lite: PagedAttention-lite W4A16 inference on Xavier" \
      version="0.1.0"

# Build dependencies for 1Cat-vLLM kernels + xavier_lite
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential cmake git ninja-build \
        libopenblas-dev libopenmpi-dev \
        huggingface-cli \
    && rm -rf /var/lib/apt/lists/*

# Build 1Cat-vLLM kernels for sm_72 (Xavier)
# Phase 2.1: Change compute_70 -> compute_72 in setup.py and CMakeLists.txt
ARG ONECAT_REF=master
RUN git clone --depth 1 --branch ${ONECAT_REF} https://github.com/1CatAI/1Cat-vLLM.git /opt/1Cat-vLLM

# Patch 1Cat-vLLM to target sm_72 (Volta, Xavier) instead of sm_70 (V100)
# The kernels are arch-agnostic; just the build flags change.
RUN cd /opt/1Cat-vLLM && \
    # FlashAttention-2 V100: change compute_70 to compute_72 in setup.py
    sed -i 's/arch=compute_70,code=sm_70/arch=compute_72,code=sm_72/g' \
        flash-attention-v100/setup.py && \
    # Root setup.py: set default arch list to 7.2
    sed -i 's/"FLASH_ATTN_V100_CUDA_ARCH_LIST", "7.0"/"FLASH_ATTN_V100_CUDA_ARCH_LIST", "7.2"/' \
        setup.py && \
    # Root CMakeLists.txt: change "7.0" to "7.2" in SM70_TURBOMIND_ARCHS and MARLIN_SM70_ARCHS
    sed -i 's/SM70_TURBOMIND_ARCHS "7.0"/SM70_TURBOMIND_ARCHS "7.2"/' CMakeLists.txt && \
    sed -i 's/MARLIN_SM70_ARCHS "7.0"/MARLIN_SM70_ARCHS "7.2"/' CMakeLists.txt

# Build flash-attention-v100 for sm_72
ENV TORCH_CUDA_ARCH_LIST="7.2"
ENV FLASH_ATTN_V100_CUDA_ARCH_LIST="7.2"
RUN cd /opt/1Cat-vLLM/flash-attention-v100 && \
    TORCH_CUDA_ARCH_LIST="7.2" FLASH_ATTN_V100_CUDA_ARCH_LIST="7.2" \
    pip install -e . --no-build-isolation

# Build awq_sm70_gemm (TurboMind SM70 AWQ kernels)
# Note: This is a complex build. See scripts/post-install/build_awq_kernels.sh
# for the full build procedure.
RUN cd /opt/1Cat-vLLM/csrc/sm70_turbomind && \
    TORCH_CUDA_ARCH_LIST="7.2" \
    pip install -e . --no-build-isolation || \
    echo "WARNING: awq_sm70_gemm build failed, will use PyTorch fallback"

# Install xavier_lite
WORKDIR /opt/xavier
COPY xavier_lite/ /opt/xavier/xavier_lite/
COPY pyproject.toml /opt/xavier/
RUN pip install -e .

# Pre-download the default AWQ model (Qwen2.5-7B-Instruct-AWQ, ~4 GB)
# Uses HF cache, no --local-dir (matches repo convention)
ARG MODEL_NAME=Qwen/Qwen2.5-7B-Instruct-AWQ
RUN python3 -c "from huggingface_hub import snapshot_download; snapshot_download('${MODEL_NAME}')"

ENV MODEL_NAME=${MODEL_NAME}
ENV SERVER_HOST=0.0.0.0
ENV SERVER_PORT=8000

EXPOSE 8000

# Health check
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
    CMD curl -f http://localhost:8000/health || exit 1

CMD ["python", "-m", "xavier_lite.server.app", \
     "--model", "${MODEL_NAME}", \
     "--host", "${SERVER_HOST}", \
     "--port", "${SERVER_PORT}"]
