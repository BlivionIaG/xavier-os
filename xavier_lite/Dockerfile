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

LABEL maintainer="BlivionIaG" \
      description="xavier_lite: PagedAttention-lite W4A16 inference on Xavier" \
      version="0.1.0"

# Build dependencies for native sm_72 kernels + xavier_lite
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential cmake ninja-build \
        huggingface-cli \
    && rm -rf /var/lib/apt/lists/*

# Install xavier_lite and build native sm_72 CUDA kernels
WORKDIR /opt/xavier
COPY xavier_lite/ /opt/xavier/xavier_lite/
COPY pyproject.toml /opt/xavier/
RUN make -C xavier_lite/kernels && pip install -e .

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
