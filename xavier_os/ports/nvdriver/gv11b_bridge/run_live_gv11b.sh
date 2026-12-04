#!/usr/bin/env bash
set -euo pipefail

# Live hardware verification runner for the GV11B nvdriver bridge.
# Intended to run on the Jetson AGX Xavier directly or via:
#   ssh xavier 'bash -s' < xavier_os/ports/nvdriver/gv11b_bridge/run_live_gv11b.sh
#   ssh xavier 'bash -s -- --rebuild' < xavier_os/ports/nvdriver/gv11b_bridge/run_live_gv11b.sh

INSTALL_DIR="/opt/nvdriver-gv11b"
RUNNER="${INSTALL_DIR}/bin/nvdriver-gv11b-runner"
UPSTREAM_URL="https://github.com/BlivionIaG/nvdriver.git"
PINNED_COMMIT="f983e916f70311a1de6dcc215885957e5dcf1b07"
SCRATCH="/tmp/nvdriver-gv11b-live"
CUBIN_TMP=""

REBUILD=0
RUNNER_ARGS=()

for arg in "$@"; do
    case "$arg" in
        --rebuild)
            REBUILD=1
            ;;
        -h|--help)
            cat <<'EOF'
Usage: run_live_gv11b.sh [--rebuild] [runner args...]

Options:
  --rebuild       Clone pinned QuixiAI/nvdriver into /tmp/nvdriver-gv11b-live,
                  compile release nvdriver-gv11b-runner, install to
                  /opt/nvdriver-gv11b/bin/nvdriver-gv11b-runner, and clean up.
  runner args     Forwarded to nvdriver-gv11b-runner (e.g. --gate1..--gate8,
                  --usermode, --submit-ioctl, --cubin <file> [--kernel <name>]).
EOF
            exit 0
            ;;
        *)
            RUNNER_ARGS+=("$arg")
            ;;
    esac
done

run_as_priv() {
    if [[ "$(id -u)" -eq 0 ]]; then
        "$@"
    elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        sudo "$@"
    else
        "$@"
    fi
}

cleanup() {
    if [[ "$REBUILD" -eq 1 && -d "$SCRATCH" ]]; then
        rm -rf "$SCRATCH"
    fi
    if [[ -n "$CUBIN_TMP" && -d "$CUBIN_TMP" ]]; then
        rm -rf "$CUBIN_TMP"
    fi
}
trap cleanup EXIT

find_bridge_src() {
    if [[ -n "${BRIDGE_SRC:-}" && -f "${BRIDGE_SRC}/Cargo.toml" ]]; then
        echo "$BRIDGE_SRC"
        return 0
    fi
    if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
        local script_dir
        script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
        if [[ -f "${script_dir}/Cargo.toml" ]]; then
            echo "$script_dir"
            return 0
        fi
    fi
    if [[ -f "${PWD}/Cargo.toml" && -f "${PWD}/src/nvgpu_abi.rs" ]]; then
        echo "$PWD"
        return 0
    fi
    if [[ -f "${INSTALL_DIR}/src/Cargo.toml" ]]; then
        echo "${INSTALL_DIR}/src"
        return 0
    fi
    return 1
}

if [[ "$REBUILD" -eq 1 ]]; then
    SRC_DIR="$(find_bridge_src)" || {
        echo "FAIL: cannot locate gv11b_bridge source (set BRIDGE_SRC or install ${INSTALL_DIR}/src)" >&2
        exit 1
    }
    echo "[rebuild] Using bridge source: ${SRC_DIR}"
    rm -rf "$SCRATCH"
    mkdir -p "$SCRATCH"

    UPSTREAM_SRC="${UPSTREAM_DIR:-${SCRATCH}/upstream}"
    if [[ -z "${UPSTREAM_DIR:-}" ]]; then
        echo "[rebuild] Cloning ${UPSTREAM_URL} at ${PINNED_COMMIT}..."
        git clone --quiet "$UPSTREAM_URL" "$UPSTREAM_SRC"
        git -C "$UPSTREAM_SRC" checkout --quiet "$PINNED_COMMIT"
        for p in 0001-tegra194-gv11b-igpu-platform.patch; do
            PATCH_CANDIDATE=""
            if [[ -f "${SRC_DIR}/../patches/${p}" ]]; then
                PATCH_CANDIDATE="${SRC_DIR}/../patches/${p}"
            elif [[ -f "${INSTALL_DIR}/patches/${p}" ]]; then
                PATCH_CANDIDATE="${INSTALL_DIR}/patches/${p}"
            elif [[ -f "${INSTALL_DIR}/${p}" ]]; then
                PATCH_CANDIDATE="${INSTALL_DIR}/${p}"
            fi
            if [[ -n "$PATCH_CANDIDATE" ]]; then
                echo "[rebuild] Applying $(basename "$PATCH_CANDIDATE")..."
                git -C "$UPSTREAM_SRC" apply "$PATCH_CANDIDATE"
            fi
        done
    fi

    BUILD_DIR="${SCRATCH}/gv11b_bridge"
    mkdir -p "${BUILD_DIR}/src"
    cp "${SRC_DIR}/Cargo.toml" "${BUILD_DIR}/Cargo.toml"
    cp "${SRC_DIR}/src/"*.rs "${BUILD_DIR}/src/"
    sed -i "s|nv-rs-abi = {.*|nv-rs-abi = { path = \"${UPSTREAM_SRC}/src/common/abi\" }|" "${BUILD_DIR}/Cargo.toml"
    sed -i "s|nv-rs-core = {.*|nv-rs-core = { path = \"${UPSTREAM_SRC}/src/nvidia\" }|" "${BUILD_DIR}/Cargo.toml"

    echo "[rebuild] Running unit tests (qmd + cubin)..."
    (cd "$BUILD_DIR" && cargo test --quiet)

    echo "[rebuild] Building release nvdriver-gv11b-runner..."
    (cd "$BUILD_DIR" && cargo build --release)

    echo "[rebuild] Installing binary to ${RUNNER}..."
    run_as_priv mkdir -p "${INSTALL_DIR}/bin" "${INSTALL_DIR}/src/src" "${INSTALL_DIR}/patches"
    run_as_priv install -m 0755 "${BUILD_DIR}/target/release/nvdriver-gv11b-runner" "$RUNNER"
    for p in 0001-tegra194-gv11b-igpu-platform.patch; do
        if [[ -f "${SRC_DIR}/../patches/${p}" ]]; then
            run_as_priv install -m 0644 "${SRC_DIR}/../patches/${p}" "${INSTALL_DIR}/patches/${p}"
        fi
    done
    if [[ "$SRC_DIR" != "${INSTALL_DIR}/src" ]]; then
        run_as_priv install -m 0644 "${SRC_DIR}/Cargo.toml" "${INSTALL_DIR}/src/Cargo.toml"
        for f in "${SRC_DIR}/src/"*.rs; do
            run_as_priv install -m 0644 "$f" "${INSTALL_DIR}/src/src/$(basename "$f")"
        done
    fi
fi

if [[ ! -x "$RUNNER" ]]; then
    echo "FAIL: ${RUNNER} not found or not executable (pass --rebuild to build from source)" >&2
    exit 1
fi

echo "[check] Verifying zero libcuda/libcudart linkage on ${RUNNER}..."
LDD_OUT="$(ldd "$RUNNER")"
echo "$LDD_OUT"
if echo "$LDD_OUT" | grep -qE 'libcuda|libcudart'; then
    echo "FAIL: unexpected CUDA library linkage detected in ${RUNNER}" >&2
    exit 1
fi
echo "PASS  ldd check: zero libcuda/libcudart linkage"

DMESG_BEFORE=0
CAN_DMESG=0
if dmesg >/dev/null 2>&1; then
    CAN_DMESG=1
    DMESG_BEFORE="$(dmesg | wc -l)"
elif command -v sudo >/dev/null 2>&1 && sudo -n dmesg >/dev/null 2>&1; then
    CAN_DMESG=2
    DMESG_BEFORE="$(sudo -n dmesg | wc -l)"
fi

echo "[run] Executing ${RUNNER} ${RUNNER_ARGS[*]+"${RUNNER_ARGS[*]}"}..."
"$RUNNER" "${RUNNER_ARGS[@]+"${RUNNER_ARGS[@]}"}"

if [[ ${#RUNNER_ARGS[@]} -eq 0 ]]; then
    NVCC_BIN="/usr/local/cuda-12.6/bin/nvcc"
    if [[ ! -x "$NVCC_BIN" ]]; then
        echo "FAIL: ${NVCC_BIN} not found for Gate 5 cubin compilation" >&2
        exit 1
    fi
    NVCC_EXTRA=()
    if [[ -x /usr/bin/g++-12 && -d /usr/local/cuda-host-headers-2.35/usr/include ]]; then
        NVCC_EXTRA=(
            -ccbin /usr/bin/g++-12
            "-Xcompiler=-isystem,/usr/local/cuda-host-headers-2.35/usr/include/aarch64-linux-gnu,-isystem,/usr/local/cuda-host-headers-2.35/usr/include"
        )
    fi

    CUBIN_TMP="$(mktemp -d /tmp/nvdriver-cubin-live.XXXXXX)"
    cat > "${CUBIN_TMP}/axpy_kernel.cu" <<'EOF'
extern "C" __global__ void axpy_kernel(float a, const float *x, float *y, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        y[idx] = a * x[idx] + y[idx];
    }
}
EOF
    cat > "${CUBIN_TMP}/wmma_matmul.cu" <<'EOF'
#include <mma.h>
using namespace nvcuda;

extern "C" __global__ void wmma_matmul_16x16x16(const half *a, const half *b, float *c) {
    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> a_frag;
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> b_frag;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> c_frag;
    wmma::fill_fragment(c_frag, 0.0f);
    wmma::load_matrix_sync(a_frag, a, 16);
    wmma::load_matrix_sync(b_frag, b, 16);
    wmma::mma_sync(c_frag, a_frag, b_frag, c_frag);
    wmma::store_matrix_sync(c, c_frag, 16, wmma::mem_row_major);
}
EOF

    cat > "${CUBIN_TMP}/wmma_gemm_256.cu" <<'EOF'
#include <mma.h>
using namespace nvcuda;

extern "C" __global__ void wmma_gemm_256(const half *a, const half *b, float *c, int n) {
    int row = blockIdx.y * 16;
    int col = blockIdx.x * 16;
    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> a_frag;
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> b_frag;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> c_frag;
    wmma::fill_fragment(c_frag, 0.0f);
    for (int k = 0; k < n; k += 16) {
        wmma::load_matrix_sync(a_frag, a + row * n + k, n);
        wmma::load_matrix_sync(b_frag, b + k * n + col, n);
        wmma::mma_sync(c_frag, a_frag, b_frag, c_frag);
    }
    wmma::store_matrix_sync(c + row * n + col, c_frag, n, wmma::mem_row_major);
}
EOF

    cat > "${CUBIN_TMP}/wmma_gemm_smem_512.cu" <<'EOF'
#include <mma.h>
using namespace nvcuda;

extern "C" __global__ void wmma_gemm_smem_512(const half *a, const half *b, float *c, int n) {
    __shared__ half As[32][32];
    __shared__ half Bs[32][32];

    const int tid = threadIdx.x;
    const int warp_id = tid >> 5;
    const int warp_row = (warp_id >> 1) * 16;
    const int warp_col = (warp_id & 1) * 16;
    const int cta_row = blockIdx.y * 32;
    const int cta_col = blockIdx.x * 32;

    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> a_frag;
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> b_frag;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> c_frag;
    wmma::fill_fragment(c_frag, 0.0f);

    for (int kt = 0; kt < n; kt += 32) {
        for (int e = tid; e < 1024; e += 128) {
            int r = e >> 5;
            int col = e & 31;
            As[r][col] = a[(cta_row + r) * n + (kt + col)];
            Bs[r][col] = b[(kt + r) * n + (cta_col + col)];
        }
        __syncthreads();

        for (int ks = 0; ks < 32; ks += 16) {
            wmma::load_matrix_sync(a_frag, &As[warp_row][ks], 32);
            wmma::load_matrix_sync(b_frag, &Bs[ks][warp_col], 32);
            wmma::mma_sync(c_frag, a_frag, b_frag, c_frag);
        }
        __syncthreads();
    }
    wmma::store_matrix_sync(c + (cta_row + warp_row) * n + (cta_col + warp_col), c_frag, n, wmma::mem_row_major);
}
EOF

    cat > "${CUBIN_TMP}/wmma_gemm_smem_1024.cu" <<'EOF'
#include <mma.h>
using namespace nvcuda;

extern "C" __global__ void wmma_gemm_smem_1024(const half *a, const half *b, float *c, int n) {
    // +8 half padding preserves 16-byte alignment for vectorized LDG.128 and WMMA while eliminating SMEM bank conflicts.
    __shared__ half As[32][40];
    __shared__ half Bs[32][40];

    const int tid = threadIdx.x;
    const int warp_id = tid >> 5;
    const int warp_row = (warp_id >> 1) * 16;
    const int warp_col = (warp_id & 1) * 16;
    const int cta_row = blockIdx.y * 32;
    const int cta_col = blockIdx.x * 32;
    const int r = tid >> 2;
    const int col = (tid & 3) * 8;

    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> a_frag;
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> b_frag;
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> c_frag;
    wmma::fill_fragment(c_frag, 0.0f);

    for (int kt = 0; kt < n; kt += 32) {
        *(uint4 *)&As[r][col] = *(const uint4 *)&a[(cta_row + r) * n + (kt + col)];
        *(uint4 *)&Bs[r][col] = *(const uint4 *)&b[(kt + r) * n + (cta_col + col)];
        __syncthreads();

        for (int ks = 0; ks < 32; ks += 16) {
            wmma::load_matrix_sync(a_frag, &As[warp_row][ks], 40);
            wmma::load_matrix_sync(b_frag, &Bs[ks][warp_col], 40);
            wmma::mma_sync(c_frag, a_frag, b_frag, c_frag);
        }
        __syncthreads();
    }
    wmma::store_matrix_sync(c + (cta_row + warp_row) * n + (cta_col + warp_col), c_frag, n, wmma::mem_row_major);
}
EOF

    cat > "${CUBIN_TMP}/swiglu_f32.cu" <<'EOF'
#include <cuda_fp16.h>

extern "C" __global__ void swiglu_f32(const float *gate, const float *up, half *out, int n) {
    int idx = blockIdx.x * blockDim.x + threadIdx.x;
    if (idx < n) {
        float g = gate[idx];
        float silu = g / (1.0f + expf(-g));
        out[idx] = __float2half(silu * up[idx]);
    }
}
EOF

    cat > "${CUBIN_TMP}/wmma_gemm_opt_1024.cu" <<'EOF'
#include <mma.h>
using namespace nvcuda;

extern "C" __global__ void wmma_gemm_opt_1024(const half *a, const half *b, float *c, int n) {
    __shared__ half As[2][64][40];
    __shared__ half Bs[2][32][72];

    const int tid = threadIdx.x;
    const int warp_id = tid >> 5;
    const int warp_row = (warp_id >> 1) * 32;
    const int warp_col = (warp_id & 1) * 32;
    const int cta_row = blockIdx.y * 64;
    const int cta_col = blockIdx.x * 64;

    const int ar0 = tid >> 2;
    const int ac0 = (tid & 3) * 8;
    const int ar1 = (tid + 128) >> 2;
    const int ac1 = ((tid + 128) & 3) * 8;
    const int br0 = tid >> 3;
    const int bc0 = (tid & 7) * 8;
    const int br1 = (tid + 128) >> 3;
    const int bc1 = ((tid + 128) & 7) * 8;

    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> a_frag[2];
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> b_frag[2];
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> c_frag[2][2];
    for (int mi = 0; mi < 2; mi++) {
        for (int nj = 0; nj < 2; nj++) {
            wmma::fill_fragment(c_frag[mi][nj], 0.0f);
        }
    }

    *(uint4 *)&As[0][ar0][ac0] = *(const uint4 *)&a[(cta_row + ar0) * n + ac0];
    *(uint4 *)&As[0][ar1][ac1] = *(const uint4 *)&a[(cta_row + ar1) * n + ac1];
    *(uint4 *)&Bs[0][br0][bc0] = *(const uint4 *)&b[br0 * n + (cta_col + bc0)];
    *(uint4 *)&Bs[0][br1][bc1] = *(const uint4 *)&b[br1 * n + (cta_col + bc1)];
    __syncthreads();

    const int stages = n / 32;
    for (int stage = 0; stage < stages; stage++) {
        const int cur = stage & 1;
        const int nxt = cur ^ 1;
        const int kt_next = (stage + 1) * 32;
        uint4 ra0, ra1, rb0, rb1;
        if (stage + 1 < stages) {
            ra0 = *(const uint4 *)&a[(cta_row + ar0) * n + (kt_next + ac0)];
            ra1 = *(const uint4 *)&a[(cta_row + ar1) * n + (kt_next + ac1)];
            rb0 = *(const uint4 *)&b[(kt_next + br0) * n + (cta_col + bc0)];
            rb1 = *(const uint4 *)&b[(kt_next + br1) * n + (cta_col + bc1)];
        }

        for (int ks = 0; ks < 32; ks += 16) {
            wmma::load_matrix_sync(a_frag[0], &As[cur][warp_row][ks], 40);
            wmma::load_matrix_sync(a_frag[1], &As[cur][warp_row + 16][ks], 40);
            wmma::load_matrix_sync(b_frag[0], &Bs[cur][ks][warp_col], 72);
            wmma::load_matrix_sync(b_frag[1], &Bs[cur][ks][warp_col + 16], 72);
            wmma::mma_sync(c_frag[0][0], a_frag[0], b_frag[0], c_frag[0][0]);
            wmma::mma_sync(c_frag[0][1], a_frag[0], b_frag[1], c_frag[0][1]);
            wmma::mma_sync(c_frag[1][0], a_frag[1], b_frag[0], c_frag[1][0]);
            wmma::mma_sync(c_frag[1][1], a_frag[1], b_frag[1], c_frag[1][1]);
        }

        if (stage + 1 < stages) {
            *(uint4 *)&As[nxt][ar0][ac0] = ra0;
            *(uint4 *)&As[nxt][ar1][ac1] = ra1;
            *(uint4 *)&Bs[nxt][br0][bc0] = rb0;
            *(uint4 *)&Bs[nxt][br1][bc1] = rb1;
            __syncthreads();
        }
    }

    for (int mi = 0; mi < 2; mi++) {
        for (int nj = 0; nj < 2; nj++) {
            wmma::store_matrix_sync(
                c + (cta_row + warp_row + mi * 16) * n + (cta_col + warp_col + nj * 16),
                c_frag[mi][nj],
                n,
                wmma::mem_row_major
            );
        }
    }
}
EOF

    cat > "${CUBIN_TMP}/wmma_gemm_128x128_2048.cu" <<'EOF'
#include <mma.h>
using namespace nvcuda;

extern "C" __global__ void wmma_gemm_128x128_2048(const half *a, const half *b, float *c, int n) {
    __shared__ half As[2][128][24];
    __shared__ half Bs[2][16][136];

    const int tid = threadIdx.x;
    const int warp_id = tid >> 5;
    const int warp_row = (warp_id >> 1) * 32;
    const int warp_col = (warp_id & 1) * 64;
    const int cta_row = blockIdx.y * 128;
    const int cta_col = blockIdx.x * 128;

    const int ar = tid >> 1;
    const int ac = (tid & 1) * 8;
    const int br = tid >> 4;
    const int bc = (tid & 15) * 8;

    wmma::fragment<wmma::matrix_a, 16, 16, 16, half, wmma::row_major> a_frag[2];
    wmma::fragment<wmma::matrix_b, 16, 16, 16, half, wmma::row_major> b_frag[4];
    wmma::fragment<wmma::accumulator, 16, 16, 16, float> c_frag[2][4];
    #pragma unroll
    for (int mi = 0; mi < 2; mi++) {
        #pragma unroll
        for (int nj = 0; nj < 4; nj++) {
            wmma::fill_fragment(c_frag[mi][nj], 0.0f);
        }
    }

    *(uint4 *)&As[0][ar][ac] = *(const uint4 *)&a[(cta_row + ar) * n + ac];
    *(uint4 *)&Bs[0][br][bc] = *(const uint4 *)&b[br * n + (cta_col + bc)];
    __syncthreads();

    const int stages = n / 16;
    for (int stage = 0; stage < stages; stage++) {
        const int cur = stage & 1;
        const int nxt = cur ^ 1;
        uint4 ra, rb;
        if (stage + 1 < stages) {
            const int kt_next = (stage + 1) * 16;
            ra = *(const uint4 *)&a[(cta_row + ar) * n + (kt_next + ac)];
            rb = *(const uint4 *)&b[(kt_next + br) * n + (cta_col + bc)];
        }

        wmma::load_matrix_sync(a_frag[0], &As[cur][warp_row][0], 24);
        wmma::load_matrix_sync(a_frag[1], &As[cur][warp_row + 16][0], 24);
        #pragma unroll
        for (int nj = 0; nj < 4; nj++) {
            wmma::load_matrix_sync(b_frag[nj], &Bs[cur][0][warp_col + nj * 16], 136);
        }
        #pragma unroll
        for (int mi = 0; mi < 2; mi++) {
            #pragma unroll
            for (int nj = 0; nj < 4; nj++) {
                wmma::mma_sync(c_frag[mi][nj], a_frag[mi], b_frag[nj], c_frag[mi][nj]);
            }
        }

        if (stage + 1 < stages) {
            *(uint4 *)&As[nxt][ar][ac] = ra;
            *(uint4 *)&Bs[nxt][br][bc] = rb;
            __syncthreads();
        }
    }

    #pragma unroll
    for (int mi = 0; mi < 2; mi++) {
        #pragma unroll
        for (int nj = 0; nj < 4; nj++) {
            wmma::store_matrix_sync(
                c + (cta_row + warp_row + mi * 16) * n + (cta_col + warp_col + nj * 16),
                c_frag[mi][nj],
                n,
                wmma::mem_row_major
            );
        }
    }
}
EOF

    cat > "${CUBIN_TMP}/attn_qk_scores.cu" <<'EOF'
extern "C" __global__ void attn_qk_scores(
    const float *Q, const float *K, float *Scores, int S, int D, float scale
) {
    int j = blockIdx.x * blockDim.x + threadIdx.x;
    int i = blockIdx.y * blockDim.y + threadIdx.y;
    int h = blockIdx.z;
    if (i < S && j < S) {
        int out_idx = (h * S + i) * S + j;
        if (j > i) {
            Scores[out_idx] = -1e30f;
        } else {
            float acc = 0.0f;
            int q_base = (h * S + i) * D;
            int k_base = (h * S + j) * D;
            for (int d = 0; d < D; d++) {
                acc += Q[q_base + d] * K[k_base + d];
            }
            Scores[out_idx] = acc * scale;
        }
    }
}
EOF

    cat > "${CUBIN_TMP}/attn_causal_softmax.cu" <<'EOF'
extern "C" __global__ void attn_causal_softmax(const float *Scores, float *Probs, int S) {
    __shared__ float smem[128];
    int j = threadIdx.x;
    int i = blockIdx.x;
    int h = blockIdx.y;
    int row_off = (h * S + i) * S;

    float x = (j <= i) ? Scores[row_off + j] : -1e30f;
    smem[j] = x;
    __syncthreads();
    for (int stride = 64; stride > 0; stride >>= 1) {
        if (j < stride && smem[j + stride] > smem[j]) {
            smem[j] = smem[j + stride];
        }
        __syncthreads();
    }
    float row_max = smem[0];
    __syncthreads();

    float e = (j <= i) ? expf(x - row_max) : 0.0f;
    smem[j] = e;
    __syncthreads();
    for (int stride = 64; stride > 0; stride >>= 1) {
        if (j < stride) {
            smem[j] += smem[j + stride];
        }
        __syncthreads();
    }
    float inv_sum = 1.0f / smem[0];
    if (j < S) {
        Probs[row_off + j] = e * inv_sum;
    }
}
EOF

    cat > "${CUBIN_TMP}/attn_pv_matmul.cu" <<'EOF'
extern "C" __global__ void attn_pv_matmul(
    const float *Probs, const float *V, float *Out, int S, int D
) {
    int d = blockIdx.x * blockDim.x + threadIdx.x;
    int i = blockIdx.y * blockDim.y + threadIdx.y;
    int h = blockIdx.z;
    if (i < S && d < D) {
        float acc = 0.0f;
        int row_off = (h * S + i) * S;
        int v_base = h * S * D + d;
        for (int j = 0; j <= i; j++) {
            acc += Probs[row_off + j] * V[v_base + j * D];
        }
        Out[(h * S + i) * D + d] = acc;
    }
}
EOF

    echo "[gate5] Compiling sm_72 cubin fixtures via ${NVCC_BIN} -arch=sm_72 -cubin..."
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/axpy_kernel.cu" -o "${CUBIN_TMP}/axpy_kernel.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/wmma_matmul.cu" -o "${CUBIN_TMP}/wmma_matmul.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/wmma_gemm_256.cu" -o "${CUBIN_TMP}/wmma_gemm_256.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/wmma_gemm_smem_512.cu" -o "${CUBIN_TMP}/wmma_gemm_smem_512.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/wmma_gemm_smem_1024.cu" -o "${CUBIN_TMP}/wmma_gemm_smem_1024.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/wmma_gemm_opt_1024.cu" -o "${CUBIN_TMP}/wmma_gemm_opt_1024.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -O3 -use_fast_math -arch=sm_72 -cubin "${CUBIN_TMP}/wmma_gemm_128x128_2048.cu" -o "${CUBIN_TMP}/wmma_gemm_128x128_2048.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/swiglu_f32.cu" -o "${CUBIN_TMP}/swiglu_f32.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/attn_qk_scores.cu" -o "${CUBIN_TMP}/attn_qk_scores.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/attn_causal_softmax.cu" -o "${CUBIN_TMP}/attn_causal_softmax.cubin"
    "$NVCC_BIN" "${NVCC_EXTRA[@]}" -arch=sm_72 -cubin "${CUBIN_TMP}/attn_pv_matmul.cu" -o "${CUBIN_TMP}/attn_pv_matmul.cubin"

    echo "[gate5] Executing Kernel A (multi-block FP32 AXPY 64x256=16384) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/axpy_kernel.cubin" --kernel axpy_kernel

    echo "[gate5] Executing Kernel B (Volta FP16 WMMA Tensor Core 16x16x16 HMMA) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/wmma_matmul.cubin" --kernel wmma_matmul_16x16x16

    echo "[gate5] Executing Kernel C (Tiled 256x256x256 FP16 WMMA Tensor Core GEMM) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/wmma_gemm_256.cubin" --kernel wmma_gemm_256

    echo "[gate5] Executing Kernel D (SMEM-tiled 4-warp 512x512x512 FP16 WMMA GEMM) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/wmma_gemm_smem_512.cubin" --kernel wmma_gemm_smem_512

    echo "[gate5] Executing Kernel E (Bank-free SMEM 1024x1024x1024 FP16 WMMA GEMM) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/wmma_gemm_smem_1024.cubin" --kernel wmma_gemm_smem_1024

    echo "[gate5] Executing Kernel F (Double-buffered 64x64 CTA 4-WMMA/warp 1024x1024x1024, batched) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/wmma_gemm_opt_1024.cubin" --kernel wmma_gemm_opt_1024

    echo "[gate5] Executing Kernel G (Double-buffered 128x128 CTA 8-warp 2048x2048x2048, batched) directly via ${RUNNER}..."
    "$RUNNER" --cubin "${CUBIN_TMP}/wmma_gemm_128x128_2048.cubin" --kernel wmma_gemm_128x128_2048

    echo "[gate5] Executing Pipeline F (4-kernel chained Transformer SwiGLU MLP) directly via ${RUNNER}..."
    "$RUNNER" --swiglu-pipeline "${CUBIN_TMP}/wmma_gemm_256.cubin" "${CUBIN_TMP}/swiglu_f32.cubin"

    echo "[gate5] Executing Pipeline G (3-kernel chained Multi-Head Causal Self-Attention H=4 S=128 D=64) directly via ${RUNNER}..."
    "$RUNNER" --attention-pipeline "${CUBIN_TMP}"
fi

if [[ "$CAN_DMESG" -gt 0 ]]; then
    if [[ "$CAN_DMESG" -eq 1 ]]; then
        DMESG_NEW="$(dmesg | tail -n +"$((DMESG_BEFORE + 1))")"
    else
        DMESG_NEW="$(sudo -n dmesg | tail -n +"$((DMESG_BEFORE + 1))")"
    fi
    if echo "$DMESG_NEW" | grep -qE 'nvgpu:.*\[ERR\]|fe exception|hww_global_esr'; then
        echo "FAIL: new nvgpu error observed in dmesg:" >&2
        echo "$DMESG_NEW" >&2
        exit 1
    fi
    echo "PASS  dmesg check: zero new nvgpu errors"
else
    echo "INFO  dmesg check skipped (insufficient privileges)"
fi
