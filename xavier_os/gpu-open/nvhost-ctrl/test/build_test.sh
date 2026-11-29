#!/usr/bin/env bash
# Build nvhost_ctrl_test as a static aarch64 binary in the xavier-mainline-build container (the image of
# xavier_os/kernel-mainline: Ubuntu 24.04 + aarch64-linux-gnu-gcc). Run on the build host, nice 19, 1 CPU:
#   ./build_test.sh [outdir]          # default outdir: ./out ; prints the sha256 of the binary
# The binary needs nothing on the board (static, no libc dependency, no kernel headers).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:-$HERE/out}
IMG=${IMG:-xavier-mainline-build:ubuntu24.04}
mkdir -p "$OUT"
nice -n 19 docker run --rm --cpus 1 --user "$(id -u):$(id -g)" \
  -v "$HERE:/src:ro,z" -v "$OUT:/out:z" "$IMG" \
  aarch64-linux-gnu-gcc -static -O2 -g0 -Wall -Wextra -Werror -pthread -o /out/nvhost_ctrl_test /src/nvhost_ctrl_test.c
file "$OUT/nvhost_ctrl_test" 2>/dev/null || true
sha256sum "$OUT/nvhost_ctrl_test"
