#!/usr/bin/env bash
set -euo pipefail

# Isolate R36.5.2 GL/Vulkan userspace under /opt/xavier-vulkan/r36 so Mesa/Hyprland/SDDM stay untouched.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VULKAN_PREFIX="/opt/xavier-vulkan/r36"
ICD_DIR="/etc/vulkan/icd.d"
ICD_JSON="$ICD_DIR/nvidia_icd.json"
DEB_NAME="nvidia-l4t-3d-core_36.5.2-20260716114719_arm64.deb"
DEB_URL="https://repo.download.nvidia.com/jetson/t234/pool/main/n/nvidia-l4t-3d-core/${DEB_NAME}"
DEB_SHA256="78944c0ca8a1f12f5bf890746f3920f7aed6d2e8fa883c996d7e4ebba6901996"
NVIDIA_LIBS=(
  "libGLX_nvidia.so.0"
  "libnvidia-glcore.so.540.5.0"
  "libnvidia-glvkspirv.so.540.5.0"
  "libnvidia-glsi.so.540.5.0"
  "libnvidia-eglcore.so.540.5.0"
)
TEGRA_EGL_LIBS=(
  "libEGL_nvidia.so.0"
  "libGLESv1_CM_nvidia.so.1"
  "libGLESv2_nvidia.so.2"
)

STAGE_DIR=
cleanup() {
  [[ -z $STAGE_DIR ]] || rm -rf -- "$STAGE_DIR"
}
trap cleanup EXIT

usage() {
  cat >&2 <<EOF
usage: $0 install <--fetch | PATH_TO_3D_CORE_DEB | EXTRACTED_LIBDIR>
       $0 status
       $0 uninstall

Pinned deb (from xavier_os/lock/inputs.lock):
  $DEB_NAME
  sha256: $DEB_SHA256
EOF
}

extract_from_deb() {
  local deb=$1
  command -v bsdtar >/dev/null || { echo "bsdtar is required" >&2; exit 2; }
  command -v sha256sum >/dev/null || { echo "sha256sum is required" >&2; exit 2; }
  local got
  got=$(sha256sum "$deb" | awk '{print $1}')
  [[ $got == "$DEB_SHA256" ]] || {
    echo "sha256 mismatch for $deb: got $got, expected $DEB_SHA256" >&2
    exit 1
  }
  STAGE_DIR=$(mktemp -d)
  bsdtar -xOf "$deb" 'data.tar.*' |
    bsdtar -xpf - --no-same-owner -C "$STAGE_DIR" \
      './usr/lib/aarch64-linux-gnu/nvidia/*' './usr/lib/aarch64-linux-gnu/tegra-egl/*'
  src_root="$STAGE_DIR/usr/lib/aarch64-linux-gnu"
}

cmd="${1:-}"
src_arg="${2:-}"

case "$cmd" in
  install)
    [[ -n $src_arg ]] || { usage; exit 2; }
    if [[ $src_arg == "--fetch" ]]; then
      command -v curl >/dev/null || { echo "curl is required for --fetch" >&2; exit 2; }
      STAGE_DIR=$(mktemp -d)
      dl="$STAGE_DIR/$DEB_NAME"
      curl -fL --retry 3 -o "$dl" "$DEB_URL"
      deb_copy=$dl
      STAGE_DIR_DL=$STAGE_DIR
      STAGE_DIR=
      extract_from_deb "$deb_copy"
      rm -rf -- "$STAGE_DIR_DL"
    elif [[ -f $src_arg ]]; then
      extract_from_deb "$src_arg"
    elif [[ -d $src_arg ]]; then
      echo "INFO: using pre-extracted directory: $src_arg"
      src_root="$src_arg"
    else
      echo "invalid install source: $src_arg" >&2
      usage
      exit 2
    fi

    [[ -d "$src_root/nvidia" && -d "$src_root/tegra-egl" ]] || {
      echo "missing R36 nvidia/tegra-egl dirs under: $src_root" >&2
      exit 2
    }
    command -v patchelf >/dev/null || { echo "patchelf is required" >&2; exit 2; }
    command -v gcc >/dev/null || { echo "gcc is required" >&2; exit 2; }
    [[ -f "$SCRIPT_DIR/xavier_vk_icd.c" ]] || { echo "missing $SCRIPT_DIR/xavier_vk_icd.c" >&2; exit 2; }

    install -d -m 0755 -o root -g root "$VULKAN_PREFIX" "$VULKAN_PREFIX/egl_vendor.d" "$ICD_DIR"
    for lib in "${NVIDIA_LIBS[@]}"; do
      install -m 0755 -o root -g root "$src_root/nvidia/$lib" "$VULKAN_PREFIX/$lib"
      patchelf --force-rpath --set-rpath '$ORIGIN:/usr/lib/aarch64-linux-gnu/nvidia' "$VULKAN_PREFIX/$lib"
    done
    for lib in "${TEGRA_EGL_LIBS[@]}"; do
      install -m 0755 -o root -g root "$src_root/tegra-egl/$lib" "$VULKAN_PREFIX/$lib"
      patchelf --force-rpath --set-rpath '$ORIGIN:/usr/lib/aarch64-linux-gnu/nvidia' "$VULKAN_PREFIX/$lib"
    done

    cat >"$VULKAN_PREFIX/egl_vendor.d/10_nvidia.json" <<EOF
{
    "file_format_version" : "1.0.0",
    "ICD" : {
        "library_path" : "$VULKAN_PREFIX/libEGL_nvidia.so.0"
    }
}
EOF
    chmod 0644 "$VULKAN_PREFIX/egl_vendor.d/10_nvidia.json"

    gcc -O2 -Wall -Wextra -Werror -shared -fPIC -ffile-prefix-map="$SCRIPT_DIR=." \
      "$SCRIPT_DIR/xavier_vk_icd.c" \
      -DXAVIER_VK_DIR="\"$VULKAN_PREFIX\"" -Wl,-rpath,"$VULKAN_PREFIX:/usr/lib/aarch64-linux-gnu/nvidia" -Wl,--disable-new-dtags -Wl,--build-id=none \
      -ldl -lpthread -o "$VULKAN_PREFIX/libxavier_vk_icd.so"
    chmod 0755 "$VULKAN_PREFIX/libxavier_vk_icd.so"

    cat >"$ICD_JSON" <<EOF
{
    "file_format_version" : "1.0.0",
    "ICD": {
        "library_path": "$VULKAN_PREFIX/libxavier_vk_icd.so",
        "api_version" : "1.3.251"
    }
}
EOF
    chmod 0644 "$ICD_JSON"
    sha256sum "$VULKAN_PREFIX"/libxavier_vk_icd.so "$VULKAN_PREFIX"/libGLX_nvidia.so.0 "$VULKAN_PREFIX"/libEGL_nvidia.so.0 "$ICD_JSON"
    ;;
  status)
    ls -la "$VULKAN_PREFIX" "$VULKAN_PREFIX/egl_vendor.d" "$ICD_JSON" 2>&1 || true
    [[ -f "$ICD_JSON" ]] && cat "$ICD_JSON" || true
    ;;
  uninstall)
    rm -f "$ICD_JSON"
    rm -rf "$VULKAN_PREFIX"
    ;;
  *)
    usage
    exit 2
    ;;
esac
