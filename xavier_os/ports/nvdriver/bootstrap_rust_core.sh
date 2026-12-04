#!/usr/bin/env bash
# Shared helper sourced by build_check.sh and kbuild_736_check.sh to resolve an
# installed aarch64 no-std target or bootstrap & cache libcore/libcompiler_builtins.

resolve_or_bootstrap_rust_core() {
    local rustc_bin="${1:?rustc_bin required}"
    local rust_target="${2:?rust_target required}"
    local tmp_root="${3:?tmp_root required}"
    local step_tag="${4:-[3]}"

    local sysroot
    sysroot="$("$rustc_bin" --print sysroot)"
    EXTRA_RUST_FLAGS=""
    NEED_BOOTSTRAP=0

    if [[ -d "${sysroot}/lib/rustlib/${rust_target}/lib" ]]; then
        echo "${step_tag} Using installed ${rust_target} sysroot target."
        return 0
    fi

    local rust_ver cache_base cache_dir
    rust_ver="$("$rustc_bin" --version | awk '{print $2}')"
    cache_base="${XAVIER_RUST_CORE_CACHE:-${XDG_CACHE_HOME:-${HOME}/.cache}/xavier-nvdriver-rust-core}"
    cache_dir="${cache_base}/${rust_ver}-${rust_target}"

    if [[ -f "${cache_dir}/libcore.rlib" && -f "${cache_dir}/libcompiler_builtins.rlib" ]]; then
        echo "${step_tag} Using cached ${rust_target} core/compiler_builtins (${cache_dir})."
        EXTRA_RUST_FLAGS="-L ${cache_dir}"
        NEED_BOOTSTRAP=1
        return 0
    fi

    local src_base core_src cb_src
    src_base="${RUST_SRC_DIR:-${sysroot}/lib/rustlib/src/rust/library}"
    core_src="${src_base}/core/src/lib.rs"
    cb_src="${src_base}/compiler-builtins/compiler-builtins/src/lib.rs"

    if [[ ! -f "$core_src" || ! -f "$cb_src" ]]; then
        echo "${step_tag} Fetching rust-src-${rust_ver} to bootstrap ${rust_target} core/compiler_builtins..."
        mkdir -p "${tmp_root}/rust-src"
        curl -fLsS -o "${tmp_root}/rust-src.tar.xz" \
            "https://static.rust-lang.org/dist/rust-src-${rust_ver}.tar.xz"
        tar -xf "${tmp_root}/rust-src.tar.xz" -C "${tmp_root}/rust-src"
        rm -f "${tmp_root}/rust-src.tar.xz"
        local lib_dir="${tmp_root}/rust-src/rust-src-${rust_ver}/rust-src/lib/rustlib/src/rust/library"
        core_src="${lib_dir}/core/src/lib.rs"
        cb_src="${lib_dir}/compiler-builtins/compiler-builtins/src/lib.rs"
    fi

    if [[ ! -f "$core_src" || ! -f "$cb_src" ]]; then
        echo "Error: ${rust_target} target not installed and rust-src not found in ${sysroot}" >&2
        echo "Install with: rustup target add ${rust_target}" >&2
        return 1
    fi

    echo "${step_tag} Building core + compiler_builtins for ${rust_target} from rust-src..."
    local stage_dir="${tmp_root}/rust-core-${rust_target}"
    mkdir -p "$stage_dir"

    local core_feat_flags=()
    if [[ "$rust_target" != "aarch64-unknown-none-softfloat" ]]; then
        core_feat_flags=(-C "target-feature=-fp-armv8,-neon,+strict-align")
    fi

    RUSTC_BOOTSTRAP=1 "$rustc_bin" --edition=2024 --crate-type=rlib --crate-name=core \
        --target="$rust_target" -C opt-level=2 -C panic=abort -C debuginfo=1 \
        "${core_feat_flags[@]}" "$core_src" -o "${stage_dir}/libcore.rlib"
    RUSTC_BOOTSTRAP=1 "$rustc_bin" --edition=2024 --crate-type=rlib --crate-name=compiler_builtins \
        --cfg 'feature="compiler-builtins"' --cfg 'feature="mem"' \
        --target="$rust_target" -C opt-level=2 -C panic=abort -C debuginfo=1 \
        "${core_feat_flags[@]}" --extern "core=${stage_dir}/libcore.rlib" \
        "$cb_src" -o "${stage_dir}/libcompiler_builtins.rlib"

    if mkdir -p "$cache_base" 2>/dev/null; then
        local cache_tmp="${cache_base}/.${rust_ver}-${rust_target}.tmp.$$"
        rm -rf "$cache_tmp"
        if cp -a "$stage_dir" "$cache_tmp" 2>/dev/null; then
            if [[ ! -d "$cache_dir" ]] && mv "$cache_tmp" "$cache_dir" 2>/dev/null; then
                EXTRA_RUST_FLAGS="-L ${cache_dir}"
                NEED_BOOTSTRAP=1
                return 0
            fi
            rm -rf "$cache_tmp"
        fi
    fi

    if [[ -f "${cache_dir}/libcore.rlib" && -f "${cache_dir}/libcompiler_builtins.rlib" ]]; then
        EXTRA_RUST_FLAGS="-L ${cache_dir}"
    else
        EXTRA_RUST_FLAGS="-L ${stage_dir}"
    fi
    NEED_BOOTSTRAP=1
}
