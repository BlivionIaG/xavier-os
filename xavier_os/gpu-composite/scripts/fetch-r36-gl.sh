#!/bin/bash
# Recipe (no NVIDIA bytes in git): extract the R36.5.2 GL/EGL/GBM subset of NVIDIA's Jetson Linux userland into a private
# tree, the layout report 28 used for ~/dsp-egl. Run where the debs can be fetched (the build host has them cached), then copy the tree
# to the board's home dir (rsync). NVIDIA's licence forbids redistribution: keep the tree private, never commit it.
#
#   fetch-r36-gl.sh <debdir> <outdir>
#     debdir  directory holding nvidia-l4t-3d-core_36.5.2-*_arm64.deb, nvidia-l4t-gbm_36.5.2-*_arm64.deb and (G3, report 33 §13)
#             nvidia-l4t-wayland_36.5.2-*_arm64.deb = libnvidia-egl-wayland.so.1.1.11 (not in the e3prep cache: `curl` it from the feed,
#             pool/main/n/nvidia-l4t-wayland/, sha256 08157f1deb2400fc776dd87e8c81344848e83ddd769158bdd8a4972075a86ca4)
#             (apt feed https://repo.download.nvidia.com/jetson/t234 r36.5, index Packages: filenames + sha256; the build host cache:
#              ~/xavier-build/e3prep/cache/)
#     outdir  e.g. ~/dsp-egl  (becomes outdir/usr/lib/aarch64-linux-gnu/{nvidia,tegra-egl,gbm}, outdir/usr/share/egl/...)
set -euo pipefail
debdir=${1:?debdir}
out=${2:?outdir}
mkdir -p "$out"
for pat in nvidia-l4t-3d-core_36.5.2 nvidia-l4t-gbm_36.5.2 nvidia-l4t-wayland_36.5.2; do
  deb=$(ls "$debdir"/${pat}-*_arm64.deb 2>/dev/null | head -1)
  [[ -n $deb ]] || { echo "missing $pat deb in $debdir" >&2; exit 1; }
  echo "extract $(basename "$deb")"
  tmp=$(mktemp -d)
  (cd "$tmp" && ar x "$deb" && tar -xf data.tar.* -C "$out")
  rm -rf "$tmp"
done
# the deb ships tegra-egl/nvidia.json with a bare library name; session/setup-private-dirs.sh generates our own vendor JSON
echo "done: $out"
find "$out" -name 'libEGL_nvidia.so.0' -o -name 'tegra_gbm.so' -o -name 'libnvidia-egl-gbm.so.1.1.0' | sort
