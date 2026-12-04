#!/usr/bin/env bash
set -euo pipefail

# Reproducible build & hygiene gate for QuixiAI/nvdriver ARM64 dual-bus port.
# Clones pinned upstream commit f983e916f70311a1de6dcc215885957e5dcf1b07 (or
# uses --src DIR), applies 0001-tegra194-gv11b-igpu-platform.patch (ARM64/Linux
# 7.3 Kbuild & GV11B chip_arch/mmu/fw upstreamed in PRs #224/#355/#356), runs
# unit tests and host fixtures, builds the aarch64-unknown-none kernel Rust
# staticlib/object, runs binary hygiene checks, and optionally runs Linux
# Kbuild if KERNEL_SRC is set.

UPSTREAM_URL="https://github.com/BlivionIaG/nvdriver.git"
PINNED_COMMIT="f983e916f70311a1de6dcc215885957e5dcf1b07"
PORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_0001="${PORT_DIR}/patches/0001-tegra194-gv11b-igpu-platform.patch"

SRC_DIR=""
KEEP_TMP=0
SKIP_TESTS=0
TMP_ROOT=""

usage() {
    cat <<'EOF'
Usage: build_check.sh [--src DIR] [--keep] [--skip-tests]

Options:
  --src DIR     Apply patch and build in existing clone DIR (must be at pinned commit)
  --keep        Keep temporary clone/build directory after exit
  --skip-tests  Skip 'cargo test --workspace' and C host-fixture bridge test

Environment:
  KERNEL_SRC         Optional path to Linux ARM64 kernel build tree for full .ko Kbuild
  CROSS_COMPILE      Optional cross toolchain prefix (e.g. aarch64-linux-gnu-)
  RUST_KERNEL_TARGET Override Rust target (default: aarch64-unknown-none)
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --src)
            SRC_DIR="${2:?--src requires a directory}"
            shift 2
            ;;
        --keep)
            KEEP_TMP=1
            shift
            ;;
        --skip-tests)
            SKIP_TESTS=1
            shift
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

cleanup() {
    if [[ -n "$TMP_ROOT" && -d "$TMP_ROOT" && "$KEEP_TMP" -eq 0 ]]; then
        rm -rf "$TMP_ROOT"
    fi
}
trap cleanup EXIT

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/nvdriver-arm64-check.XXXXXX")"

if [[ -z "$SRC_DIR" ]]; then
    SRC_DIR="${TMP_ROOT}/nvdriver"
    echo "[1/6] Cloning ${UPSTREAM_URL} at ${PINNED_COMMIT}..."
    git clone --quiet "$UPSTREAM_URL" "$SRC_DIR"
    git -C "$SRC_DIR" checkout --quiet "$PINNED_COMMIT"
else
    echo "[1/6] Using existing source tree: ${SRC_DIR}"
fi

HEAD_SHA="$(git -C "$SRC_DIR" rev-parse HEAD)"
if [[ "$HEAD_SHA" != "$PINNED_COMMIT" ]]; then
    echo "Warning: HEAD is ${HEAD_SHA}, expected ${PINNED_COMMIT}" >&2
fi

echo "[2/6] Applying Tegra194 GV11B platform patch (0001)..."
git -C "$SRC_DIR" apply --check "$PATCH_0001"
git -C "$SRC_DIR" apply "$PATCH_0001"

CARGO_BIN="${CARGO:-}"
if [[ -z "$CARGO_BIN" ]]; then
    if [[ -x "${HOME}/.cargo/bin/cargo" ]]; then
        CARGO_BIN="${HOME}/.cargo/bin/cargo"
    else
        CARGO_BIN="$(command -v cargo)"
    fi
fi

RUSTC_BIN="${RUSTC:-}"
if [[ -z "$RUSTC_BIN" ]]; then
    if [[ -x "${HOME}/.cargo/bin/rustc" ]]; then
        RUSTC_BIN="${HOME}/.cargo/bin/rustc"
    else
        RUSTC_BIN="$(command -v rustc)"
    fi
fi

pick_tool() {
    local var_name="$1"
    shift
    local cur="${!var_name:-}"
    if [[ -n "$cur" ]] && command -v "$cur" >/dev/null 2>&1; then
        echo "$cur"
        return 0
    fi
    local cand
    for cand in "$@"; do
        if command -v "$cand" >/dev/null 2>&1; then
            command -v "$cand"
            return 0
        fi
    done
    return 1
}

HOST_ARCH="$(uname -m)"
if [[ "$HOST_ARCH" == "aarch64" || "$HOST_ARCH" == "arm64" ]] && [[ "$(uname -s)" == "Linux" ]]; then
    LD_BIN="$(pick_tool LD ${CROSS_COMPILE:+${CROSS_COMPILE}ld} ld)"
    OBJCOPY_BIN="$(pick_tool OBJCOPY ${CROSS_COMPILE:+${CROSS_COMPILE}objcopy} objcopy)"
    OBJDUMP_BIN="$(pick_tool OBJDUMP ${CROSS_COMPILE:+${CROSS_COMPILE}objdump} objdump)"
    READELF_BIN="$(pick_tool READELF ${CROSS_COMPILE:+${CROSS_COMPILE}readelf} readelf)"
    NM_BIN="$(pick_tool NM ${CROSS_COMPILE:+${CROSS_COMPILE}nm} nm)"
    CC_AARCH64="$(pick_tool CC_AARCH64 ${CROSS_COMPILE:+${CROSS_COMPILE}gcc} gcc || true)"
else
    LD_BIN="$(pick_tool LD ${CROSS_COMPILE:+${CROSS_COMPILE}ld} aarch64-linux-gnu-ld aarch64-elf-ld)"
    OBJCOPY_BIN="$(pick_tool OBJCOPY ${CROSS_COMPILE:+${CROSS_COMPILE}objcopy} aarch64-linux-gnu-objcopy aarch64-elf-objcopy)"
    OBJDUMP_BIN="$(pick_tool OBJDUMP ${CROSS_COMPILE:+${CROSS_COMPILE}objdump} aarch64-linux-gnu-objdump aarch64-elf-objdump)"
    READELF_BIN="$(pick_tool READELF ${CROSS_COMPILE:+${CROSS_COMPILE}readelf} aarch64-linux-gnu-readelf aarch64-elf-readelf)"
    NM_BIN="$(pick_tool NM ${CROSS_COMPILE:+${CROSS_COMPILE}nm} aarch64-linux-gnu-nm aarch64-elf-nm)"
    CC_AARCH64="$(pick_tool CC_AARCH64 ${CROSS_COMPILE:+${CROSS_COMPILE}gcc} aarch64-linux-gnu-gcc aarch64-elf-gcc || true)"
fi

RUST_TARGET="${RUST_KERNEL_TARGET:-aarch64-unknown-none}"
# shellcheck source=bootstrap_rust_core.sh
source "${PORT_DIR}/bootstrap_rust_core.sh"
resolve_or_bootstrap_rust_core "$RUSTC_BIN" "$RUST_TARGET" "$TMP_ROOT" "[3/6]"

if [[ "$SKIP_TESTS" -eq 0 ]]; then
    echo "[4/6] Running cargo test --workspace and tools/test_pci_bridge.sh (incl. platform_fixture.c)..."
    (cd "$SRC_DIR" && "$CARGO_BIN" test --workspace -- --quiet)
    (cd "$SRC_DIR" && RUSTC="$RUSTC_BIN" sh tools/test_pci_bridge.sh)
else
    echo "[4/6] Skipping unit tests (--skip-tests)."
fi

echo "[5/6] Building ${RUST_TARGET} kernel Rust staticlib & nv-rust.o_binary..."
MAKE_ENV=()
if [[ "$NEED_BOOTSTRAP" -eq 1 ]]; then
    MAKE_ENV+=(RUSTC_BOOTSTRAP=1)
fi
(
    cd "$SRC_DIR" && \
    env "${MAKE_ENV[@]}" make -C src/nvidia clean && \
    env "${MAKE_ENV[@]}" make -C src/nvidia all \
        ARCH=arm64 \
        RUSTC="$RUSTC_BIN" \
        RUST_KERNEL_TARGET="$RUST_TARGET" \
        RUST_KERNEL_EXTRA_FLAGS="$EXTRA_RUST_FLAGS" \
        LD="$LD_BIN" \
        OBJCOPY="$OBJCOPY_BIN"
)

echo "[6/6] Running ARM64 binary hygiene check & ioctl_policy LP64 ABI check..."
(
    cd "$SRC_DIR" && \
    OBJDUMP="$OBJDUMP_BIN" READELF="$READELF_BIN" NM="$NM_BIN" \
        python3 tools/check_kernel_module.py kernel-open/nvidia/nv-rust.o_binary kernel-open/nvidia_rs.ko --object-only
)

if [[ -n "$CC_AARCH64" ]]; then
    STUB_INC="${TMP_ROOT}/stub-inc"
    mkdir -p "${STUB_INC}/linux"
    cat > "${STUB_INC}/linux/types.h" <<'EOF'
#include <stdint.h>
typedef uint32_t u32;
typedef uint64_t u64;
EOF
    cat > "${STUB_INC}/linux/ioctl.h" <<'EOF'
#define _IOC_NRBITS 8
#define _IOC_TYPEBITS 8
#define _IOC_SIZEBITS 14
#define _IOC_DIRBITS 2
#define _IOC_NRSHIFT 0
#define _IOC_TYPESHIFT (_IOC_NRSHIFT + _IOC_NRBITS)
#define _IOC_SIZESHIFT (_IOC_TYPESHIFT + _IOC_TYPEBITS)
#define _IOC_DIRSHIFT (_IOC_SIZESHIFT + _IOC_SIZEBITS)
#define _IOC_NONE 0U
#define _IOC_WRITE 1U
#define _IOC_READ 2U
#define _IOC_TYPE(nr) (((nr) >> _IOC_TYPESHIFT) & ((1U << _IOC_TYPEBITS) - 1))
#define _IOC_NR(nr)   (((nr) >> _IOC_NRSHIFT) & ((1U << _IOC_NRBITS) - 1))
#define _IOC_SIZE(nr) (((nr) >> _IOC_SIZESHIFT) & ((1U << _IOC_SIZEBITS) - 1))
#define _IOC_DIR(nr)  (((nr) >> _IOC_DIRSHIFT) & ((1U << _IOC_DIRBITS) - 1))
EOF
    "$CC_AARCH64" -ffreestanding -std=gnu11 -Wall -Wextra -Werror -D__KERNEL__ \
        -I "$STUB_INC" -I "${SRC_DIR}/kernel-open/nvidia" \
        -c -x c - -o "${TMP_ROOT}/ioctl_check.o" <<'EOF'
#include "ioctl_policy.h"
int nv_rs_abi_check(unsigned int cmd, u64 ptr, const struct nv_rs_xfer *x, struct nv_rs_request *r) {
    return nv_rs_plan(cmd, ptr, x, r);
}
EOF
    echo "ioctl_policy.h AArch64 LP64 static-assert check: PASS (${CC_AARCH64})"

    "$CC_AARCH64" -ffreestanding -std=gnu11 -Wall -Wextra -Werror -DNV_RS_PLATFORM_HOST_FIXTURE \
        -I "${SRC_DIR}/kernel-open/nvidia" \
        -c "${SRC_DIR}/kernel-open/nvidia/platform_driver.c" -o "${TMP_ROOT}/platform_driver_check.o"
    echo "platform_driver.c AArch64 host-fixture compile check: PASS (${CC_AARCH64})"
fi

if [[ -n "${KERNEL_SRC:-}" ]]; then
    echo "[Kbuild] KERNEL_SRC=${KERNEL_SRC} provided; building nvidia_rs.ko..."
    (
        cd "$SRC_DIR" && \
        env "${MAKE_ENV[@]}" make modules \
            ARCH=arm64 \
            KDIR="$KERNEL_SRC" \
            RUSTC="$RUSTC_BIN" \
            RUST_KERNEL_TARGET="$RUST_TARGET" \
            RUST_KERNEL_EXTRA_FLAGS="$EXTRA_RUST_FLAGS" \
            LD="$LD_BIN" \
            OBJCOPY="$OBJCOPY_BIN"
    )
    (
        cd "$SRC_DIR" && \
        OBJDUMP="$OBJDUMP_BIN" READELF="$READELF_BIN" NM="$NM_BIN" \
            python3 tools/check_kernel_module.py
    )
    echo "Full Kbuild (.ko) + module hygiene check: PASS"
else
    echo "Kbuild (.ko): NOT-TESTED (KERNEL_SRC not set)"
fi

if [[ "$KEEP_TMP" -eq 1 ]]; then
    echo "Kept workspace at: ${SRC_DIR}"
fi
