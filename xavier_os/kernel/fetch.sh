#!/usr/bin/env bash
# Download + verify + extract the inputs of the kernel build into $WORK (default
# ~/xavier-build/kernel). Idempotent. Run on the build host, no root needed.
# Layout afterwards:
#   $WORK/src/            downloaded tarballs
#   $WORK/ks/             kernel_src.tbz2 contents: hardware/ kernel/{kernel-5.10,nvgpu,nvidia,nvethernetrm} nvbuild.sh
#   $WORK/toolchain/aarch64--glibc--stable-2020.08-1/   Bootlin gcc 9.3.0 (NVIDIA's documented toolchain)
set -euo pipefail
WORK=${WORK:-$HOME/xavier-build/kernel}
SRC=$WORK/src

SOURCES_URL=https://developer.download.nvidia.com/embedded/L4T/r35_Release_v6.5/sources/public_sources.tbz2
SOURCES_SHA256=720a3d39bdfc03df86245233fb0815d94aab19bbe00ccb670d35cc90eda13f56
KSRC_SHA1=03585950f99bc22693c4a2edb5d12af99e376ea5   # from public/kernel_src.tbz2.sha1sum inside the bundle
# https://docs.nvidia.com/jetson/archives/r35.6.5/DeveloperGuide/AT/JetsonLinuxToolchain.html
TC_URL=https://toolchains.bootlin.com/downloads/releases/toolchains/aarch64/tarballs/aarch64--glibc--stable-2020.08-1.tar.bz2
TC_SHA256=8ab7a2f17cb96621b048ab0a872650dd62faa54cd74c961b9902b8c04bff7dd1

mkdir -p "$SRC" "$WORK/toolchain" "$WORK/out"
cd "$SRC"
fetch() { # url sha256 file
  if [ ! -f "$3" ]; then nice -n 19 curl -fL --retry 3 -o "$3.part" "$1"; mv "$3.part" "$3"; fi
  echo "$2  $3" | sha256sum -c -
}
fetch "$SOURCES_URL" "$SOURCES_SHA256" public_sources.tbz2
fetch "$TC_URL" "$TC_SHA256" "$(basename "$TC_URL")"

KS_TBZ=Linux_for_Tegra/source/public/kernel_src.tbz2
[ -f "$KS_TBZ" ] || nice -n 19 tar xf public_sources.tbz2 "$KS_TBZ"
echo "$KSRC_SHA1  $KS_TBZ" | sha1sum -c -
if [ ! -d "$WORK/ks" ]; then
  mkdir -p "$WORK/ks.tmp"; nice -n 19 tar xf "$KS_TBZ" -C "$WORK/ks.tmp"; mv "$WORK/ks.tmp" "$WORK/ks"
fi
[ -d "$WORK/toolchain/aarch64--glibc--stable-2020.08-1" ] || nice -n 19 tar xf "$(basename "$TC_URL")" -C "$WORK/toolchain"
echo "fetch OK: $WORK/ks  $WORK/toolchain/aarch64--glibc--stable-2020.08-1"
