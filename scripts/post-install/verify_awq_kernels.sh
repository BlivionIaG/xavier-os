#!/bin/bash
# Verify the 1Cat-VLLM AWQ kernels were built correctly for sm_72.
#
# Run this AFTER scripts/post-install/build_awq_kernels.sh to confirm
# the build succeeded and the kernels are usable. Exits 0 if all checks
# pass, 1 otherwise.
#
# Checks:
#   1. CUDA toolkit is available (nvcc, nvidia-smi)
#   2. PyTorch was built with CUDA support (torch.cuda.is_available())
#   3. The 1Cat-VLLM source tree exists at ~/1Cat-vLLM
#   4. The build_awq_kernels.sh produced the .so files
#   5. The kernels are importable from xavier_lite.kernels (HAS_KERNELS=True)
#   6. A simple xavier_lite.kernels.awq_linear() call returns the right shape
#   7. The kernels are built for sm_72 (cuobjdump --dump-elf-style)
#
# Usage:
#   bash scripts/post-install/verify_awq_kernels.sh
#   bash scripts/post-install/verify_awq_kernels.sh --verbose

set -euo pipefail

VERBOSE="${VERBOSE:-false}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
ICAT_VLLM_DIR="${ICAT_VLLM_DIR:-${HOME}/1Cat-vLLM}"

# ─── helpers ──────────────────────────────────────────────────────────────────

PASS=0
FAIL=0
SKIP=0

pass() {
    echo "  PASS: $1"
    PASS=$((PASS + 1))
}

fail() {
    echo "  FAIL: $1" >&2
    FAIL=$((FAIL + 1))
}

skip() {
    echo "  SKIP: $1"
    SKIP=$((SKIP + 1))
}

section() {
    echo
    echo "=== $1 ==="
}

# ─── 1. CUDA toolkit available ─────────────────────────────────────────────────

section "1. CUDA toolkit"

if command -v nvcc >/dev/null 2>&1; then
    NVCC_VER=$(nvcc --version 2>&1 | grep -E "release" | awk '{print $5}' | tr -d ',')
    if [[ "$NVCC_VER" =~ ^12\. ]]; then
        pass "nvcc 12.x found: $NVCC_VER"
    else
        fail "nvcc found but version is $NVCC_VER (expected 12.x)"
    fi
else
    fail "nvcc not found (post_flash_r3561.sh should install CUDA 12.4)"
fi

if command -v nvidia-smi >/dev/null 2>&1; then
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>&1 | head -1 | while read line; do
        pass "nvidia-smi: $line"
    done
else
    fail "nvidia-smi not found"
fi

# ─── 2. PyTorch CUDA support ─────────────────────────────────────────────────

section "2. PyTorch CUDA support"

if python3 -c "import torch; assert torch.cuda.is_available()" 2>/dev/null; then
    pass "PyTorch sees CUDA"
    python3 -c "
import torch
print(f'  torch={torch.__version__}, cuda={torch.version.cuda}, device={torch.cuda.get_device_name(0)}')
"
else
    fail "PyTorch does not see CUDA (rebuild with scripts/post-install/build_pytorch.sh)"
fi

# ─── 3. 1Cat-vLLM source tree exists ──────────────────────────────────────────

section "3. 1Cat-vLLM source tree"

if [[ -d "$ICAT_VLLM_DIR" ]]; then
    pass "1Cat-vLLM source at $ICAT_VLLM_DIR"
    if [[ -d "$ICAT_VLLM_DIR/csrc/sm70_turbomind" ]]; then
        pass "  sm70_turbomind/ source present"
    else
        fail "  sm70_turbomind/ source missing (run git clone)"
    fi
    if [[ -d "$ICAT_VLLM_DIR/flash-attention-v100" ]]; then
        pass "  flash-attention-v100/ source present"
    else
        fail "  flash-attention-v100/ source missing"
    fi
else
    fail "1Cat-vLLM source not found at $ICAT_VLLM_DIR (git clone https://github.com/1CatAI/1Cat-vLLM ~/)"
fi

# ─── 4. Build artifacts present ───────────────────────────────────────────────

section "4. Build artifacts"

for artifact in \
    "$ICAT_VLLM_DIR/csrc/sm70_turbomind/libawq_kernel.so" \
    "$ICAT_VLLM_DIR/flash-attention-v100/*.so"
do
    if compgen -G "$artifact" >/dev/null 2>&1; then
        for f in $(compgen -G "$artifact"); do
            pass "  $f"
        done
    else
        fail "  $artifact (not found — re-run build_awq_kernels.sh)"
    fi
done

# ─── 5. Kernels importable ─────────────────────────────────────────────────────

section "5. Kernels importable"

if python3 -c "
from xavier_lite.kernels import HAS_KERNELS, awq_linear, flash_attn_paged
assert HAS_KERNELS, 'HAS_KERNELS is False — kernels not registered'
" 2>&1; then
    pass "HAS_KERNELS=True, awq_linear and flash_attn_paged importable"
else
    fail "kernels not importable (check paths in scripts/post-install/build_awq_kernels.sh)"
fi

# ─── 6. Simple kernel call works ─────────────────────────────────────────────

section "6. Kernel smoke test"

if python3 -c "
import torch
from xavier_lite.kernels import awq_linear, HAS_KERNELS

if not HAS_KERNELS:
    raise SystemExit('kernels not built — cannot test')

# Smallest non-trivial AWQ linear: 8 in -> 4 out, 1 group
x = torch.randn(1, 8, dtype=torch.float16, device='cuda')
qw = torch.randint(0, 16, (4, 1), dtype=torch.int32, device='cuda')  # 8 int4 packed
sc = torch.ones(4, 1, dtype=torch.float16, device='cuda')
qz = torch.zeros(4, 1, dtype=torch.int32, device='cuda')

y = awq_linear(x, qw, sc, qz)
assert y.shape == (1, 4), f'expected (1, 4), got {y.shape}'
assert y.dtype == torch.float16, f'expected fp16, got {y.dtype}'
assert torch.isfinite(y).all(), 'output has NaN/Inf'
print(f'  ok: shape={tuple(y.shape)}, dtype={y.dtype}, finite=True')
" 2>&1; then
    pass "awq_linear() returned correct shape, dtype, finite values"
else
    fail "awq_linear() smoke test failed"
fi

# ─── 7. Kernels built for sm_72 ───────────────────────────────────────────────

section "7. sm_72 ELF verification"

SO_FILE=$(find "$ICAT_VLLM_DIR" -name "*.so" -path "*awq*" 2>/dev/null | head -1)
if [[ -z "$SO_FILE" ]]; then
    SO_FILE=$(find "$ICAT_VLLM_DIR" -name "*.so" 2>/dev/null | head -1)
fi

if [[ -n "$SO_FILE" ]] && command -v cuobjdump >/dev/null 2>&1; then
    SM_VER=$(cuobjdump --list-elf "$SO_FILE" 2>/dev/null | grep -oE "sm_[0-9]+" | sort -u | head -3)
    if [[ -n "$SM_VER" ]]; then
        pass "ELF SM_ versions: $SM_VER"
        if echo "$SM_VER" | grep -q "sm_72"; then
            pass "sm_72 (Xavier) is in the ELF — kernel will load on Xavier"
        else
            fail "sm_72 NOT in ELF ($SM_VER) — rebuild with sm_72 arch flag"
        fi
    else
        fail "could not parse ELF SM_ versions from $SO_FILE"
    fi
else
    if [[ -z "$SO_FILE" ]]; then
        skip "no .so file found to inspect"
    else
        skip "cuobjdump not available (install CUDA toolkit)"
    fi
fi

# ─── summary ──────────────────────────────────────────────────────────────────

echo
echo "=========================================="
echo "  Verification summary"
echo "=========================================="
echo "  PASS: $PASS"
echo "  FAIL: $FAIL"
echo "  SKIP: $SKIP"
echo

if [[ $FAIL -eq 0 ]]; then
    echo "All checks passed. The AWQ kernels are ready for use."
    echo
    echo "Next steps:"
    echo "  bash scripts/llm/bench_xavier_lite_vs_llama.sh"
    echo "  bash xavier_lite/deploy/start.sh"
    exit 0
else
    echo "Some checks failed. Re-run scripts/post-install/build_awq_kernels.sh"
    echo "with --verbose to see the build output, then run this script again."
    exit 1
fi
