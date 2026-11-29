#!/usr/bin/env bash
set -euo pipefail

# Opt-in installer for the pinned CUDA 13.0.2 (linux-sbsa) developer toolchain
# on Jetson AGX Xavier, paired with volta-forever (/opt/volta-forever).
#
# - NVIDIA archives are strictly FETCH-ONLY from NVIDIA's public redist mirror
#   and verified by SHA-256 before extraction.
# - Installs strictly opt-in into /opt/cuda-13.0 and /usr/local/bin/xavier-{nvcc-13,cuda-13-env}.
# - Never modifies /usr/local/cuda-12.6, /etc/profile, login PATH, or NVIDIA header files.

CUDA13_PREFIX=${CUDA13_PREFIX:-/opt/cuda-13.0}
VF_PREFIX=${VF_PREFIX:-/opt/volta-forever}
CUDA12_PREFIX=${CUDA12_PREFIX:-/usr/local/cuda-12.6}
CACHE_DIR=${CUDA13_CACHE_DIR:-}
REDIST_BASE="https://developer.download.nvidia.com/compute/cuda/redist"

ARCHIVES=(
    "cuda_nvcc/linux-sbsa/cuda_nvcc-linux-sbsa-13.0.88-archive.tar.xz|01b01e10aa2662ad1b3aeab3317151d7d6d4a650eeade55ded504f6b7fced18e"
    "libnvvm/linux-sbsa/libnvvm-linux-sbsa-13.0.88-archive.tar.xz|f94feb1a0da0c55ceb5c7f039c1f0ffad5d162e0fedfb565efb87771187ddcfd"
    "cuda_cudart/linux-sbsa/cuda_cudart-linux-sbsa-13.0.96-archive.tar.xz|e2c78564330a09d890f98a066a2082a32c78256ffcc6bccca1696bd2abbaf445"
    "cuda_cccl/linux-sbsa/cuda_cccl-linux-sbsa-13.0.85-archive.tar.xz|eca22ded176804a78afcba3fe1909e7d473366ee1cb9f3784080df23bc8e74d5"
    "cuda_crt/linux-sbsa/cuda_crt-linux-sbsa-13.0.88-archive.tar.xz|c03b92941ba7bf58a4992231ceb572477784ef450ce678f6545bed02392cae50"
    "libnvjitlink/linux-sbsa/libnvjitlink-linux-sbsa-13.0.88-archive.tar.xz|b7c25896af24ea88309301c8325449cd3d4907b3f1db4060f43a8ca8f4738cdc"
)

usage() {
    cat <<'EOF'
Usage: install_cuda13_toolchain.sh [--prefix DIR] [--cache-dir DIR]

Environment overrides:
  CUDA13_PREFIX     Target prefix (default: /opt/cuda-13.0)
  VF_PREFIX         volta-forever install prefix (default: /opt/volta-forever)
  CUDA12_PREFIX     Native CUDA 12.6 prefix for math headers absent from base tarballs
  CUDA13_CACHE_DIR  Optional local download cache directory for *.tar.xz archives
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --prefix)
            CUDA13_PREFIX="${2:?--prefix requires a directory}"
            shift 2
            ;;
        --cache-dir)
            CACHE_DIR="${2:?--cache-dir requires a directory}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

[ "$(uname -m)" = "aarch64" ] || { echo "error: expected aarch64 host" >&2; exit 2; }
[ -x "$VF_PREFIX/bin/vf" ] || { echo "error: install volta-forever to $VF_PREFIX first" >&2; exit 2; }
[ -d "$VF_PREFIX/forward" ] || { echo "error: missing $VF_PREFIX/forward" >&2; exit 2; }
command -v curl >/dev/null || { echo "error: curl is required" >&2; exit 2; }
command -v sha256sum >/dev/null || { echo "error: sha256sum is required" >&2; exit 2; }
command -v tar >/dev/null || { echo "error: tar is required" >&2; exit 2; }

TMP_DL=""
cleanup() {
    if [[ -n "$TMP_DL" && -d "$TMP_DL" ]]; then
        rm -rf "$TMP_DL"
    fi
}
trap cleanup EXIT

if [[ -z "$CACHE_DIR" ]]; then
    TMP_DL=$(mktemp -d "${TMPDIR:-/tmp}/cuda13-dl.XXXXXX")
    DL_DIR="$TMP_DL"
else
    mkdir -p "$CACHE_DIR"
    DL_DIR="$CACHE_DIR"
fi

STAGE_DIR=$(mktemp -d "${TMPDIR:-/tmp}/cuda13-stage.XXXXXX")
trap 'rm -rf "$STAGE_DIR"; cleanup' EXIT

verify_sha256() {
    local file="$1" want="$2" got
    got=$(sha256sum "$file" | awk '{print $1}')
    [ "$got" = "$want" ] || {
        echo "error: SHA-256 mismatch for $file: got $got, expected $want" >&2
        return 1
    }
}

echo "[1/4] Fetching and verifying 6 pinned CUDA 13.0.2 linux-sbsa archives..."
for entry in "${ARCHIVES[@]}"; do
    rel="${entry%%|*}"
    want_sha="${entry##*|}"
    fname=$(basename "$rel")
    fpath="$DL_DIR/$fname"
    if [[ -f "$fpath" ]] && verify_sha256 "$fpath" "$want_sha" 2>/dev/null; then
        echo "  cached OK: $fname"
    else
        echo "  fetching:  $REDIST_BASE/$rel"
        curl -fL --retry 3 -o "${fpath}.part" "$REDIST_BASE/$rel"
        mv -f "${fpath}.part" "$fpath"
        verify_sha256 "$fpath" "$want_sha"
        echo "  verified:  $fname ($want_sha)"
    fi
done

echo "[2/4] Extracting archives into staging tree ($STAGE_DIR)..."
for entry in "${ARCHIVES[@]}"; do
    rel="${entry%%|*}"
    fname=$(basename "$rel")
    if [[ "$fname" == libnvjitlink-* ]]; then
        tar -xf "$DL_DIR/$fname" --strip-components=1 -C "$STAGE_DIR" --wildcards '*/include/*'
    else
        tar -xf "$DL_DIR/$fname" --strip-components=1 -C "$STAGE_DIR"
    fi
done

# Ensure lib64 -> lib symlink exists inside CUDA 13 prefix.
if [[ -d "$STAGE_DIR/lib" && ! -e "$STAGE_DIR/lib64" ]]; then
    ln -s lib "$STAGE_DIR/lib64"
fi

# Symlink math library headers (cuBLAS/cuFFT/cuRAND/cuSOLVER/cuSPARSE/NVRTC/nvJitLink/cuDNN)
# from native CUDA 12.6 ONLY when absent from the 5 base CUDA 13 archives (never overwrite CUDA 13 headers).
if [[ -d "$CUDA12_PREFIX/include" ]]; then
    for h in "$CUDA12_PREFIX"/include/*.h "$CUDA12_PREFIX"/include/*.hpp; do
        [[ -e "$h" ]] || continue
        base=$(basename "$h")
        if [[ ! -e "$STAGE_DIR/include/$base" ]]; then
            ln -s "$h" "$STAGE_DIR/include/$base"
        fi
    done
fi

echo "[3/4] Wiring link-time CUDA 13 .so stubs to $VF_PREFIX/forward & $VF_PREFIX/lib..."
ln -sfn "$VF_PREFIX/forward/libcudart.so.13"   "$STAGE_DIR/lib/libcudart.so"
ln -sfn "$VF_PREFIX/forward/libcublas.so.13"   "$STAGE_DIR/lib/libcublas.so"
ln -sfn "$VF_PREFIX/forward/libcublasLt.so.13" "$STAGE_DIR/lib/libcublasLt.so"
ln -sfn "$VF_PREFIX/forward/libcufft.so.12"    "$STAGE_DIR/lib/libcufft.so"
ln -sfn "$VF_PREFIX/forward/libcurand.so.10"   "$STAGE_DIR/lib/libcurand.so"
ln -sfn "$VF_PREFIX/forward/libcusolver.so.12" "$STAGE_DIR/lib/libcusolver.so"
ln -sfn "$VF_PREFIX/forward/libcusparse.so.12" "$STAGE_DIR/lib/libcusparse.so"
ln -sfn "$VF_PREFIX/forward/libnvrtc.so.13"    "$STAGE_DIR/lib/libnvrtc.so"
ln -sfn "$VF_PREFIX/lib/libnvJitLink.so.13"    "$STAGE_DIR/lib/libnvJitLink.so"
ln -sfn "$VF_PREFIX/forward/libcudnn.so.9"     "$STAGE_DIR/lib/libcudnn.so"

echo "[4/4] Installing opt-in toolchain to $CUDA13_PREFIX and wrappers to /usr/local/bin..."
sudo rm -rf "$CUDA13_PREFIX"
sudo install -d -m 755 "$CUDA13_PREFIX"
chmod 755 "$STAGE_DIR"
sudo cp -a "$STAGE_DIR/." "$CUDA13_PREFIX/"
sudo chown -R root:root "$CUDA13_PREFIX"
sudo chmod 755 "$CUDA13_PREFIX"

NVCC_HOST_INC=""
if [[ -d "$VF_PREFIX/nvcc-host" ]]; then
    NVCC_HOST_INC="$VF_PREFIX/nvcc-host"
fi

sudo tee /usr/local/bin/xavier-nvcc-13 >/dev/null <<EOF
#!/usr/bin/env bash
set -euo pipefail

CUDA13_PREFIX="${CUDA13_PREFIX}"
VF_PREFIX="${VF_PREFIX}"
EXTRA_ARGS=()

has_ccbin=0
has_cudart=0
for arg in "\$@"; do
    case "\$arg" in
        -ccbin|--compiler-bindir|-ccbin=*|--compiler-bindir=*) has_ccbin=1 ;;
        -cudart|--cudart|-cudart=*|--cudart=*) has_cudart=1 ;;
    esac
done

if [[ "\$has_ccbin" -eq 0 && -x /usr/bin/g++-12 ]]; then
    EXTRA_ARGS+=(-ccbin /usr/bin/g++-12)
fi
if [[ -d "\${VF_PREFIX}/nvcc-host" ]]; then
    EXTRA_ARGS+=(-isystem "\${VF_PREFIX}/nvcc-host")
fi
if [[ "\$has_cudart" -eq 0 ]]; then
    EXTRA_ARGS+=(-cudart shared)
fi
EXTRA_ARGS+=("-L\${CUDA13_PREFIX}/lib64")

exec "\${CUDA13_PREFIX}/bin/nvcc" "\${EXTRA_ARGS[@]}" "\$@"
EOF
sudo chmod 755 /usr/local/bin/xavier-nvcc-13

sudo tee /usr/local/bin/xavier-cuda-13-env >/dev/null <<EOF
#!/usr/bin/env bash
set -euo pipefail

export CUDA_HOME="${CUDA13_PREFIX}"
export CUDA_PATH="${CUDA13_PREFIX}"
export PATH="${CUDA13_PREFIX}/bin:\$PATH"
export VF_CUBLAS_BF16_TC="\${VF_CUBLAS_BF16_TC:-1}"
export VF_CUBLAS_BF16_SKINNY="\${VF_CUBLAS_BF16_SKINNY:-1}"

if [[ "\${1:-}" == "--print-env" ]]; then
    printf 'export CUDA_HOME=%q\nexport CUDA_PATH=%q\nexport PATH=%q\nexport VF_CUBLAS_BF16_TC=%q\nexport VF_CUBLAS_BF16_SKINNY=%q\n' "\$CUDA_HOME" "\$CUDA_PATH" "\$PATH" "\$VF_CUBLAS_BF16_TC" "\$VF_CUBLAS_BF16_SKINNY"
    exit 0
fi

if [[ \$# -eq 0 ]]; then
    echo "Usage: xavier-cuda-13-env [--print-env | COMMAND [ARGS...]]" >&2
    exit 2
fi

exec "${VF_PREFIX}/bin/vf" "\$@"
EOF
sudo chmod 755 /usr/local/bin/xavier-cuda-13-env

echo "CUDA 13.0.2 toolchain installed cleanly:"
/usr/local/bin/xavier-nvcc-13 --version | tail -n 2
