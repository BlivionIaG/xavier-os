#!/bin/bash
# Build PyTorch 2.7+ from source against CUDA 12.4 on Xavier (r35.6.1)
# This runs ON THE JETSON after CUDA 12.4 is installed
#
# Prereqs:
#   - L4T r35.6.1 (driver reports CUDA 12.x)
#   - CUDA 12.4 toolkit at /usr/local/cuda-12.4/
#   - cuDNN 9.x
#   - At least 16 GB free disk (PyTorch build is large)
#   - 8 GB RAM (Xavier has 32 GB shared)
#
# Build time: 4-8 hours on Xavier MODE_15W
# Disk usage: ~10 GB during build

set -euo pipefail

echo "=========================================="
echo "  PyTorch 2.7 Build for Xavier (sm_72)"
echo "=========================================="
echo

# Verify CUDA 12.4 is installed
if [ ! -f /usr/local/cuda-12.4/bin/nvcc ]; then
    echo "ERROR: CUDA 12.4 not found at /usr/local/cuda-12.4/"
    echo "Run scripts/post-install/post_flash_r3561.sh first"
    exit 1
fi

export PATH=/usr/local/cuda-12.4/bin:$PATH
export LD_LIBRARY_PATH=/usr/local/cuda-12.4/lib64:$LD_LIBRARY_PATH
export CUDA_HOME=/usr/local/cuda-12.4

echo "=== CUDA version ==="
nvcc --version
echo

# Verify L4T version
echo "=== L4T version ==="
cat /etc/nv_tegra_release
echo

# Install build dependencies
echo "=== Installing build dependencies ==="
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y \
    build-essential cmake git python3-dev python3-pip \
    libopenblas-dev libopenmpi-dev libomp-dev \
    libjpeg-dev libpng-dev libwebp-dev 2>&1 | tail -5
echo

# Install Python deps
echo "=== Installing Python deps ==="
pip3 install --upgrade pip setuptools wheel
pip3 install numpy==1.26.4
echo

# Clone PyTorch
echo "=== Cloning PyTorch 2.7.1 ==="
cd /opt
if [ ! -d pytorch ]; then
    sudo git clone --depth 1 --branch v2.7.1 https://github.com/pytorch/pytorch.git
    PT_OWNER="${SUDO_USER:-$(id -un)}"
    sudo chown -R "$PT_OWNER:$(id -gn "$PT_OWNER")" pytorch
fi
cd pytorch
echo

# Checkout submodules
echo "=== Checking out submodules ==="
git submodule sync
git submodule update --init --recursive
echo

# Set build env vars for sm_72
echo "=== Setting build env for sm_72 (Volta) ==="
export USE_NCCL=0
export USE_DISTRIBUTED=0
export USE_QNNPACK=0
export USE_PYTORCH_QNNPACK=0
export TORCH_CUDA_ARCH_LIST="7.2"
export PYTORCH_BUILD_VERSION=2.7.1
export PYTORCH_BUILD_NUMBER=1
export MAX_JOBS=8
echo "TORCH_CUDA_ARCH_LIST=$TORCH_CUDA_ARCH_LIST"
echo

# Build wheel
echo "=== Building PyTorch 2.7.1 wheel (4-8 hours) ==="
echo "Start time: $(date)"
python3 setup.py bdist_wheel 2>&1 | tail -30
echo "End time: $(date)"
echo

# Install wheel
echo "=== Installing PyTorch 2.7.1 wheel ==="
pip3 install dist/torch-2.7.1*.whl
echo

# Verify
echo "=== Verify PyTorch on Xavier GPU ==="
python3 -c "
import torch
print(f'PyTorch version: {torch.__version__}')
print(f'CUDA available: {torch.cuda.is_available()}')
print(f'CUDA version: {torch.version.cuda}')
print(f'Device count: {torch.cuda.device_count()}')
if torch.cuda.is_available():
    print(f'Device name: {torch.cuda.get_device_name(0)}')
    print(f'Compute capability: {torch.cuda.get_device_capability(0)}')
    # Simple tensor op test
    x = torch.randn(1024, 1024, device='cuda')
    y = torch.randn(1024, 1024, device='cuda')
    z = x @ y
    print(f'Matrix mul result: sum={z.sum().item():.2f}, shape={z.shape}')
    print('SUCCESS: PyTorch 2.7.1 works on Xavier GPU')
else:
    print('FAIL: CUDA not available')
    exit(1)
"
echo

echo "=========================================="
echo "  PyTorch 2.7.1 build complete!"
echo "=========================================="
echo
echo "Next steps:"
echo "  - Build torchvision: cd /opt && git clone --depth 1 --branch v0.22.1 https://github.com/pytorch/vision.git && cd vision && python3 setup.py bdist_wheel && pip3 install dist/*.whl"
echo "  - Phase 2: port 1Cat-vLLM kernels to sm_72 + CUDA 12.4"
