#!/bin/bash
# Runs INSIDE xavier-gpucomposite-builder: makepkg of the candidate package. Nothing is installed anywhere.
set -eu
W=${W:-/w}
export HOME=${HOME:-/tmp}
export PKGDEST=$W/out/pkg SRCDEST=$W/srcdest BUILDDIR=$W/pkgbuild-tmp
export MAKEFLAGS=-j2 PACKAGER="xavier_os <local>"
mkdir -p "$PKGDEST" "$SRCDEST" "$BUILDDIR"
cd "$W/gpu-composite/pkgbuilds/aquamarine-xavier-gpu"
# deps are baked into the image; --nodeps avoids sudo/pacman, the check() step runs the hardware-free unit tests
nice -n 19 makepkg -f --nodeps --noconfirm --skippgpcheck 2>&1 | tail -60
ls -la "$PKGDEST"
for p in "$PKGDEST"/*.pkg.tar.*; do
  echo "== $p"
  tar -tf "$p"
  sha256sum "$p"
done
