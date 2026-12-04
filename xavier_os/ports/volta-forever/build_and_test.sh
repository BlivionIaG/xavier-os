#!/usr/bin/env bash
set -euo pipefail

# Reproducible build, test, and optional install script for the volta-forever
# Jetson AGX Xavier (aarch64, sm_72, Tegra R36 12060, CUDA 12.6.85) port.
# Run directly on the Xavier board (or inside an aarch64 Xavier environment).

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
UPSTREAM_URL=${VF_UPSTREAM_URL:-https://github.com/BlivionIaG/volta-forever.git}
UPSTREAM_COMMIT="184a917916a72271dc6fb358d9211096e6c4b3bc"
PATCH_FILE="$SCRIPT_DIR/patches/0001-aarch64-xavier-sm72-cuda126.patch"
BUILD_DIR=${VF_BUILD_DIR:-/tmp/vf-xavier-build}
INSTALL_PREFIX=${VF_INSTALL_PREFIX:-/opt/volta-forever}

DO_INSTALL=0
for arg in "$@"; do
    case "$arg" in
        --install) DO_INSTALL=1 ;;
        -h|--help)
            echo "usage: $0 [--install]"
            exit 0
            ;;
        *)
            echo "unknown argument: $arg" >&2
            exit 2
            ;;
    esac
done

[ -f "$PATCH_FILE" ] || { echo "missing patch: $PATCH_FILE" >&2; exit 2; }
command -v git >/dev/null || { echo "git is required" >&2; exit 2; }
command -v cargo >/dev/null || { echo "cargo is required (install rust)" >&2; exit 2; }
command -v gcc >/dev/null || { echo "gcc is required" >&2; exit 2; }

rm -rf "$BUILD_DIR"
git clone "$UPSTREAM_URL" "$BUILD_DIR"
cd "$BUILD_DIR"
git checkout "$UPSTREAM_COMMIT"
git apply "$PATCH_FILE"

if [ -x "${NVCC:-/usr/local/cuda-12.6/bin/nvcc}" ]; then
    NVCC="${NVCC:-/usr/local/cuda-12.6/bin/nvcc}" bash scripts/build-bf16-kernels.sh
fi

cargo test --workspace
bash scripts/build.sh
bash scripts/build-forwarders.sh
install -m 755 "$BUILD_DIR/scripts/vf" "$BUILD_DIR/dist/bin/vf"

VF_DIST="$BUILD_DIR/dist" bash "$SCRIPT_DIR/test_xavier_sm72.sh"

if [ "$DO_INSTALL" -eq 1 ]; then
    sudo rm -rf "$INSTALL_PREFIX"
    sudo install -d -m 755 "$INSTALL_PREFIX/bin" "$INSTALL_PREFIX/lib" "$INSTALL_PREFIX/forward"
    sudo cp -a "$BUILD_DIR/dist/bin/." "$INSTALL_PREFIX/bin/"
    sudo cp -a "$BUILD_DIR/dist/lib/." "$INSTALL_PREFIX/lib/"
    sudo cp -a "$BUILD_DIR/dist/forward/." "$INSTALL_PREFIX/forward/"
    if [ -d "$BUILD_DIR/scripts/nvcc-host" ]; then
        sudo rm -rf "$INSTALL_PREFIX/nvcc-host"
        sudo cp -a "$BUILD_DIR/scripts/nvcc-host" "$INSTALL_PREFIX/nvcc-host"
    fi
    sudo install -m 644 "$BUILD_DIR/LICENSE" "$INSTALL_PREFIX/LICENSE"
    sudo install -m 644 "$BUILD_DIR/NOTICE" "$INSTALL_PREFIX/NOTICE"
    sudo install -m 644 "$BUILD_DIR/crates/vf-tables/LICENSE" "$INSTALL_PREFIX/LICENSE.LGPL-2.1"
    sudo ln -sfn "$INSTALL_PREFIX/bin/vf" /usr/local/bin/vf
    sudo ln -sfn "$INSTALL_PREFIX/bin/vf" /usr/local/bin/volta-forever
    echo "installed volta-forever to $INSTALL_PREFIX and /usr/local/bin/vf"
    VF_DIST="$INSTALL_PREFIX" bash "$SCRIPT_DIR/test_xavier_sm72.sh"
fi
