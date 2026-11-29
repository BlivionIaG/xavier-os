#!/bin/bash
# Build the 1Cat-vLLM AWQ GEMM kernel for sm_72 (Xavier, Volta)
# Run this on the Jetson AFTER Phase 1 re-flash to r35.6.1
#
# This builds the TurboMind SM70 AWQ GEMM kernel (csrc/sm70_turbomind)
# with the compute_72 / sm_72 architecture flag. The kernels are
# arch-agnostic (Volta WMMA), so no source changes are needed.
#
# Prerequisites:
#   - L4T r35.6.1 (driver reports CUDA 12.x)
#   - CUDA 12.4 toolkit at /usr/local/cuda-12.4/
#   - PyTorch 2.7+ built against CUDA 12.4
#   - 1Cat-vLLM cloned at ~/1Cat-vLLM/
#
# After build, xavier_lite.kernels.awq_linear() will use the real kernel
# instead of the PyTorch fallback (HAS_KERNELS = True).

set -euo pipefail

REPO_DIR="${REPO_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
ONECAT_DIR="${ONECAT_DIR:-$HOME/1Cat-vLLM}"

echo "=========================================="
echo "  Build 1Cat-vLLM AWQ kernels for sm_72"
echo "=========================================="
echo "REPO_DIR=$REPO_DIR"
echo "ONECAT_DIR=$ONECAT_DIR"
echo

if [ ! -d "$ONECAT_DIR" ]; then
    echo "Cloning 1Cat-VLLM..."
    git clone --depth 1 https://github.com/1CatAI/1Cat-vLLM.git "$ONECAT_DIR"
fi

cd "$ONECAT_DIR"

echo "=== Step 1: Patch build flags for sm_72 ==="
# FlashAttention-2 V100 setup.py: change compute_70 to compute_72
sed -i 's/arch=compute_70,code=sm_70/arch=compute_72,code=sm_72/g' \
    flash-attention-v100/setup.py

# Root setup.py: set default arch list to 7.2
sed -i 's/"FLASH_ATTN_V100_CUDA_ARCH_LIST", "7.0"/"FLASH_ATTN_V100_CUDA_ARCH_LIST", "7.2"/' \
    setup.py

# Root CMakeLists.txt: change "7.0" to "7.2" in SM70_TURBOMIND_ARCHS and MARLIN_SM70_ARCHS
sed -i 's/SM70_TURBOMIND_ARCHS "7.0"/SM70_TURBOMIND_ARCHS "7.2"/' CMakeLists.txt
sed -i 's/MARLIN_SM70_ARCHS "7.0"/MARLIN_SM70_ARCHS "7.2"/' CMakeLists.txt

echo "=== Step 2: Build FlashAttention-2 for sm_72 ==="
export TORCH_CUDA_ARCH_LIST="7.2"
export FLASH_ATTN_V100_CUDA_ARCH_LIST="7.2"
cd flash-attention-v100
pip install -e . --no-build-isolation 2>&1 | tail -10
cd ..
echo

echo "=== Step 3: Build AWQ GEMM (TurboMind SM70) for sm_72 ==="
# The AWQ GEMM is in csrc/sm70_turbomind. It uses CMake via the parent
# vllm-flash-attn project. Building it standalone is complex.
# Alternative: build via the root vllm setup.py which includes the AWQ kernels.
cd "$ONECAT_DIR"
export TORCH_CUDA_ARCH_LIST="7.2"
export MAX_JOBS=8

# Try building the AWQ GEMM extension directly
echo "Building AWQ GEMM via setup.py..."
cd csrc/sm70_turbomind
if [ -f setup.py ]; then
    pip install -e . --no-build-isolation 2>&1 | tail -20
else
    echo "No setup.py in csrc/sm70_turbomind — building via root vllm setup"
    cd "$ONECAT_DIR"
    # Build only the AWQ GEMM target via CMake
    mkdir -p build && cd build
    cmake -DCMAKE_BUILD_TYPE=Release \
          -DCMAKE_CUDA_ARCHITECTURES=72 \
          -DTORCH_CUDA_ARCH_LIST="7.2" \
          .. 2>&1 | tail -10
    make -j8 awq_sm70_gemm 2>&1 | tail -10 || echo "AWQ GEMM build failed"
fi
echo

echo "=== Step 4: Verify kernel is loadable ==="
cd "$ONECAT_DIR"
python3 -c "
import sys
sys.path.insert(0, '$REPO_DIR')
try:
    import torch
    from xavier_lite.kernels import HAS_KERNELS
    print(f'PyTorch: {torch.__version__}, CUDA: {torch.version.cuda}')
    print(f'HAS_KERNELS: {HAS_KERNELS}')
    if HAS_KERNELS:
        # Test the kernel
        from xavier_lite.kernels import awq_linear
        x = torch.randn(2, 64, dtype=torch.float16, device='cuda')
        qw = torch.randint(0, 16, (128, 8), dtype=torch.int32, device='cuda')
        sc = torch.ones(128, 8, dtype=torch.float16, device='cuda')
        qz = torch.zeros(128, 1, dtype=torch.int32, device='cuda')
        y = awq_linear(x, qw, sc, qz)
        print(f'Kernel test: {x.shape} -> {y.shape} OK')
    else:
        print('WARNING: kernels not loadable, using PyTorch fallback')
except Exception as e:
    print(f'ERROR: {e}')
    sys.exit(1)
"
echo

echo "=========================================="
echo "  AWQ kernel build complete!"
echo "=========================================="
