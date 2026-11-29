#!/usr/bin/env bash
set -euo pipefail

# Reproducible Linux 7.3.6 ARM64 Kbuild .ko + binary hygiene + modinfo audit
# for QuixiAI/nvdriver dual-bus (PCIe + Tegra194 GV11B) port.
# Intended to run on an ARM64 Linux 7.3.6 host (or with KERNEL_SRC pointing
# to a prepared ARM64 Linux 7.3.6 Kbuild tree).

UPSTREAM_URL="https://github.com/QuixiAI/nvdriver.git"
PINNED_COMMIT="4e77c1b9a13a581e73143428e0cca0369beca0b1"
KERNEL_TARBALL_URL="https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.6.tar.xz"

PORT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PATCH_0001="${PORT_DIR}/patches/0001-arm64-pcie-xavier-support.patch"
PATCH_0002="${PORT_DIR}/patches/0002-tegra194-gv11b-igpu-platform.patch"

SRC_DIR=""
KERNEL_SRC="${KERNEL_SRC:-}"
REPORT_PATH=""
KEEP_TMP=0
TMP_ROOT=""

usage() {
    cat <<'EOF'
Usage: kbuild_736_check.sh [--src DIR] [--kernel-src DIR] [--report PATH] [--keep]

Options:
  --src DIR         Use existing upstream clone DIR (at pinned commit)
  --kernel-src DIR  Use existing prepared Linux 7.3.6 ARM64 Kbuild tree
                    (otherwise downloads/prepares linux-7.3.6 from /proc/config.gz)
  --report PATH     Write check_kernel_module.py JSON report to PATH
  --keep            Keep temporary workspace after exit

Environment:
  KERNEL_SRC         Alternative to --kernel-src
  RUST_SRC_DIR       Optional path to rust/library sources (if target sysroot absent)
  RUST_KERNEL_TARGET Override Rust target (default: aarch64-unknown-none)
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --src)
            SRC_DIR="${2:?--src requires a directory}"
            shift 2
            ;;
        --kernel-src)
            KERNEL_SRC="${2:?--kernel-src requires a directory}"
            shift 2
            ;;
        --report)
            REPORT_PATH="${2:?--report requires a path}"
            shift 2
            ;;
        --keep)
            KEEP_TMP=1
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

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/nvdriver-kbuild736-check.XXXXXX")"

if [[ -z "$SRC_DIR" ]]; then
    SRC_DIR="${TMP_ROOT}/nvdriver"
    echo "[1/5] Cloning ${UPSTREAM_URL} at ${PINNED_COMMIT}..."
    git clone --quiet "$UPSTREAM_URL" "$SRC_DIR"
    git -C "$SRC_DIR" checkout --quiet "$PINNED_COMMIT"
else
    echo "[1/5] Using existing source tree: ${SRC_DIR}"
fi

echo "[2/5] Applying 0001 and 0002 patches..."
git -C "$SRC_DIR" apply --check "$PATCH_0001"
git -C "$SRC_DIR" apply "$PATCH_0001"
git -C "$SRC_DIR" apply --check "$PATCH_0002"
git -C "$SRC_DIR" apply "$PATCH_0002"

RUSTC_BIN="${RUSTC:-$(command -v rustc)}"
RUST_TARGET="${RUST_KERNEL_TARGET:-aarch64-unknown-none}"
SYSROOT="$("$RUSTC_BIN" --print sysroot)"
EXTRA_RUST_FLAGS=""
NEED_BOOTSTRAP=0

if [[ ! -d "${SYSROOT}/lib/rustlib/${RUST_TARGET}/lib" ]]; then
    CORE_SRC="${RUST_SRC_DIR:-${SYSROOT}/lib/rustlib/src/rust/library}/core/src/lib.rs"
    CB_SRC="${RUST_SRC_DIR:-${SYSROOT}/lib/rustlib/src/rust/library}/compiler-builtins/compiler-builtins/src/lib.rs"
    if [[ ! -f "$CORE_SRC" || ! -f "$CB_SRC" ]]; then
        RUST_VER="$("$RUSTC_BIN" --version | awk '{print $2}')"
        echo "[3/5] Fetching rust-src-${RUST_VER} to bootstrap ${RUST_TARGET} core/compiler_builtins..."
        mkdir -p "${TMP_ROOT}/rust-src"
        curl -fLsS -o "${TMP_ROOT}/rust-src.tar.xz" \
            "https://static.rust-lang.org/dist/rust-src-${RUST_VER}.tar.xz"
        tar -xf "${TMP_ROOT}/rust-src.tar.xz" -C "${TMP_ROOT}/rust-src"
        rm -f "${TMP_ROOT}/rust-src.tar.xz"
        LIB_DIR="${TMP_ROOT}/rust-src/rust-src-${RUST_VER}/rust-src/lib/rustlib/src/rust/library"
        CORE_SRC="${LIB_DIR}/core/src/lib.rs"
        CB_SRC="${LIB_DIR}/compiler-builtins/compiler-builtins/src/lib.rs"
    fi
    CORE_DIR="${TMP_ROOT}/rust-core-${RUST_TARGET}"
    mkdir -p "$CORE_DIR"
    if [[ "$RUST_TARGET" == "aarch64-unknown-none-softfloat" ]]; then
        CORE_FEAT_FLAGS=()
    else
        CORE_FEAT_FLAGS=(-C "target-feature=-fp-armv8,-neon,+strict-align")
    fi
    RUSTC_BOOTSTRAP=1 "$RUSTC_BIN" --edition=2024 --crate-type=rlib --crate-name=core \
        --target="$RUST_TARGET" -C opt-level=2 -C panic=abort -C debuginfo=1 \
        "${CORE_FEAT_FLAGS[@]}" "$CORE_SRC" -o "${CORE_DIR}/libcore.rlib"
    RUSTC_BOOTSTRAP=1 "$RUSTC_BIN" --edition=2024 --crate-type=rlib --crate-name=compiler_builtins \
        --cfg 'feature="compiler-builtins"' --cfg 'feature="mem"' \
        --target="$RUST_TARGET" -C opt-level=2 -C panic=abort -C debuginfo=1 \
        "${CORE_FEAT_FLAGS[@]}" --extern "core=${CORE_DIR}/libcore.rlib" \
        "$CB_SRC" -o "${CORE_DIR}/libcompiler_builtins.rlib"
    EXTRA_RUST_FLAGS="-L ${CORE_DIR}"
    NEED_BOOTSTRAP=1
else
    echo "[3/5] Using installed ${RUST_TARGET} sysroot target."
fi

if [[ -z "$KERNEL_SRC" ]]; then
    if [[ -d "/lib/modules/$(uname -r)/build" ]]; then
        KERNEL_SRC="/lib/modules/$(uname -r)/build"
        echo "[4/5] Using host kernel build tree: ${KERNEL_SRC}"
    else
        echo "[4/5] Preparing Linux 7.3.6 ARM64 modules_prepare tree from /proc/config.gz..."
        if [[ ! -r /proc/config.gz ]]; then
            echo "Error: KERNEL_SRC not set and /proc/config.gz is unreadable" >&2
            exit 1
        fi
        curl -fLsS -o "${TMP_ROOT}/linux-7.3.6.tar.xz" "$KERNEL_TARBALL_URL"
        tar -xf "${TMP_ROOT}/linux-7.3.6.tar.xz" -C "$TMP_ROOT"
        rm -f "${TMP_ROOT}/linux-7.3.6.tar.xz"
        KERNEL_SRC="${TMP_ROOT}/linux-7.3.6"
        zcat /proc/config.gz > "${KERNEL_SRC}/.config"
        "${KERNEL_SRC}/scripts/config" --file "${KERNEL_SRC}/.config" \
            --disable MODULE_SIG_ALL --disable MODULE_SIG \
            --disable DEBUG_INFO_BTF --disable DEBUG_INFO_BTF_MODULES
        make -C "$KERNEL_SRC" -j"$(nproc)" ARCH=arm64 olddefconfig modules_prepare
    fi
else
    echo "[4/5] Using provided KERNEL_SRC=${KERNEL_SRC}"
fi

MAKE_ENV=()
if [[ "$NEED_BOOTSTRAP" -eq 1 ]]; then
    MAKE_ENV+=(RUSTC_BOOTSTRAP=1)
fi

EXTRA_KBUILD_ARGS=()
VERIFY_KALLSYMS=0
if [[ ! -f "${KERNEL_SRC}/Module.symvers" ]]; then
    if [[ -r /proc/kallsyms ]] && grep -q '^# CONFIG_MODVERSIONS is not set' "${KERNEL_SRC}/.config" 2>/dev/null; then
        SYM_FILE="${TMP_ROOT}/Module.symvers"
        python3 - "$SYM_FILE" <<'PY'
import sys
out_path = sys.argv[1]
seen = set()
with open("/proc/kallsyms") as f, open(out_path, "w") as out:
    for line in f:
        parts = line.split()
        if len(parts) >= 3 and parts[2].startswith("__ksymtab_"):
            sym = parts[2][len("__ksymtab_"):]
            if sym not in seen:
                seen.add(sym)
                out.write(f"0x00000000\t{sym}\tvmlinux\tEXPORT_SYMBOL_GPL\t\n")
print(f"Synthesized {len(seen)} ksymtab entries from /proc/kallsyms")
PY
        EXTRA_KBUILD_ARGS+=(KBUILD_EXTRA_SYMBOLS="$SYM_FILE" KBUILD_MODPOST_WARN=1)
        VERIFY_KALLSYMS=1
    else
        echo "Warning: ${KERNEL_SRC}/Module.symvers missing; using KBUILD_MODPOST_WARN=1"
        EXTRA_KBUILD_ARGS+=(KBUILD_MODPOST_WARN=1)
    fi
fi

echo "[5/5] Building kernel-open/nvidia_rs.ko & running check_kernel_module.py + modinfo audit..."
(
    cd "$SRC_DIR" && \
    env "${MAKE_ENV[@]}" make modules \
        ARCH=arm64 \
        KERNEL_SRC="$KERNEL_SRC" \
        RUSTC="$RUSTC_BIN" \
        RUST_KERNEL_TARGET="$RUST_TARGET" \
        RUST_KERNEL_EXTRA_FLAGS="$EXTRA_RUST_FLAGS" \
        "${EXTRA_KBUILD_ARGS[@]}"
)

REPORT_ARGS=()
if [[ -n "$REPORT_PATH" ]]; then
    REPORT_ARGS=(--report "$REPORT_PATH")
fi
(cd "$SRC_DIR" && python3 tools/check_kernel_module.py "${REPORT_ARGS[@]}")

MODINFO_OUT="$(modinfo "${SRC_DIR}/kernel-open/nvidia_rs.ko")"
echo "$MODINFO_OUT"

python3 - "$MODINFO_OUT" "${SRC_DIR}/kernel-open/nvidia_rs.ko" "$VERIFY_KALLSYMS" <<'PY'
import subprocess, sys

info, ko_path, verify_ksym = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
lines = dict()
params = []
for line in info.splitlines():
    if ":" in line:
        k, v = line.split(":", 1)
        k, v = k.strip(), v.strip()
        if k == "parm":
            params.append(v.split(":", 1)[0])
        else:
            lines[k] = v

assert lines.get("name") == "nvidia_rs", f"Unexpected name: {lines.get('name')}"
assert lines.get("license") == "GPL", f"Unexpected license: {lines.get('license')}"
vermagic = lines.get("vermagic", "")
assert "7.3.6" in vermagic and "aarch64" in vermagic, f"Unexpected vermagic: {vermagic}"
assert "tegra_gv11b" in params, "Missing tegra_gv11b module parameter"
assert "pci_target" in params, "Missing pci_target module parameter"

if verify_ksym:
    undef = {
        l.split()[-1]
        for l in subprocess.check_output(["nm", "-u", ko_path], text=True).splitlines()
        if l.strip()
    }
    ksym = set()
    with open("/proc/kallsyms") as f:
        for line in f:
            parts = line.split()
            if len(parts) >= 3 and parts[2].startswith("__ksymtab_"):
                ksym.add(parts[2][len("__ksymtab_"):])
    missing = sorted(undef - ksym)
    assert not missing, f"Undefined symbols absent from live ksymtab: {missing}"
    print(f"ksymtab audit: all {len(undef)} imported kernel symbols present in /proc/kallsyms")

print("modinfo audit: PASS")
PY

if [[ "$KEEP_TMP" -eq 1 ]]; then
    echo "Kept workspace at: ${TMP_ROOT}"
fi
