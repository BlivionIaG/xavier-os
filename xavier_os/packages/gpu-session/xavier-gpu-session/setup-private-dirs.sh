#!/bin/bash
# Generates the per-user EGL vendor dir for the GPU session (a JSON of ours that points into the private NVIDIA tree) and
# checks that the private tree looks complete. Touches only $GPUC_STATE. No root, nothing system-wide.
#   setup-private-dirs.sh            create/refresh
#   setup-private-dirs.sh --check    verify only
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=env.sh
. "$here/env.sh"

need=(
  "$GPUC_R/tegra-egl/libEGL_nvidia.so.0"
  "$GPUC_R/tegra-egl/libGLESv2_nvidia.so.2"
  "$GPUC_R/nvidia/libnvidia-glsi.so.540.5.0"
  "$GPUC_R/nvidia/libnvidia-eglcore.so.540.5.0"
  "$GPUC_R/nvidia/libnvidia-glcore.so.540.5.0"
  "$GPUC_R/gbm/tegra_gbm.so"
  "$GPUC_R/nvidia/libnvidia-allocator.so.1"
)
rc=0
for f in "${need[@]}"; do
  [[ -e $f ]] && echo "ok      $f" || { echo "MISSING $f"; rc=1; }
done
((rc == 0)) || { echo "private NVIDIA tree incomplete at $GPUC_NV_ROOT: see scripts/fetch-r36-gl.sh" >&2; exit 1; }

[[ ${1:-} == --check ]] && { [[ -f $GPUC_VENDOR_DIR/10_nvidia.json ]] && echo "ok      $GPUC_VENDOR_DIR/10_nvidia.json" || { echo "MISSING $GPUC_VENDOR_DIR/10_nvidia.json"; exit 1; }; exit 0; }

mkdir -p "$GPUC_VENDOR_DIR"
cat >"$GPUC_VENDOR_DIR/10_nvidia.json" <<EOF
{
    "file_format_version" : "1.0.0",
    "ICD" : {
        "library_path" : "$GPUC_R/tegra-egl/libEGL_nvidia.so.0"
    }
}
EOF
echo "wrote   $GPUC_VENDOR_DIR/10_nvidia.json"
# NVIDIA's EGL only: the compositor must see NVIDIA's EGL device (with its DRM node) first and no Mesa software device
# next to it (report 18: with only a software device aquamarine fails; with both, the vendor order decides the match).
ls -la "$GPUC_VENDOR_DIR"
