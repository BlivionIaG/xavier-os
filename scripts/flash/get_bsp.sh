#!/usr/bin/env bash
# scripts/flash/get_bsp.sh
#
# Purpose: Fetch L4T R35.6.5 driver package + sample rootfs and verify them.
# Idempotent — skips download if both tarballs already exist.
#
# Why: NVIDIA's CDN redirects direct-download URLs to a 403 unless you're
# logged in to developer.nvidia.com. We try the public URLs first; if that
# fails we expect the user to have downloaded them manually to ~/l4t/.
#
# Usage:
#   ./scripts/flash/get_bsp.sh
#   L4T_VERSION=r35.6.5 L4T_DIR=/path/to/host/l4t ./scripts/flash/get_bsp.sh
#
# Env:
#   L4T_VERSION  (default r35.6.5)
#   L4T_DIR      (default ~/l4t)

set -euo pipefail

L4T_VERSION="${L4T_VERSION:-r35.6.5}"
L4T_DIR="${L4T_DIR:-$HOME/l4t}"

# Landing-page URLs from https://developer.nvidia.com/embedded/jetson-linux-r3565
# (they 302 → the public CDN; no login required — verified 2026-08-03).
declare -A URLS=(
  [driver]="https://developer.nvidia.com/downloads/embedded/l4t/r35_release_v6.5/release/jetson_linux_r35.6.5_aarch64.tbz2"
  [rootfs]="https://developer.nvidia.com/downloads/embedded/l4t/r35_release_v6.5/release/tegra_linux_sample-root-filesystem_r35.6.5_aarch64.tbz2"
)

DRIVER_FILE="$L4T_DIR/Jetson_Linux_R35.6.5_aarch64.tbz2"
ROOTFS_FILE="$L4T_DIR/tegra_linux_sample-root-filesystem_R35.6.5_aarch64.tbz2"

EXPECTED_SHA_DRIVER="0341d43c72d4b71f5d56a1bd90cf7631f6d6a00736137e40aa066258afd2fe59"
EXPECTED_SHA_ROOTFS="f9b10e679d32b6e4747da49d1fc72775fc84aa7d7eeebc05b8ae8a2787fbaf38"

mkdir -p "$L4T_DIR"

sha256_of() { sha256sum "$1" | awk '{print $1}'; }

download_one() {
  local key="$1"
  local url="${URLS[$key]}"
  local outpath="$2"
  printf "    trying %s ... " "$url"
  if curl -sLf --max-time 600 -A "Mozilla/5.0" -o "${outpath}.partial" "$url" 2>/dev/null; then
    mv "${outpath}.partial" "$outpath"
    echo "ok"
    return 0
  fi
  rm -f "${outpath}.partial"
  echo "fail"
  return 1
}

manual_instructions() {
  cat <<EOF

────────────────────────────────────────────────────────────────────────
The download URLs above failed. They normally work without login
(verified 2026-08-03). If this is a CDN outage, you can fetch the
same files manually from
https://developer.nvidia.com/embedded/jetson-linux-r3565

Place the two files into $L4T_DIR/:
  Jetson_Linux_R35.6.5_aarch64.tbz2
  tegra_linux_sample-root-filesystem_R35.6.5_aarch64.tbz2
────────────────────────────────────────────────────────────────────────
EOF
}

download_and_verify() {
  local key="$1"
  local outpath="$2"
  local expected_sha="$3"

  if [ -f "$outpath" ]; then
    printf "    ✓ already present: %s (%s bytes)\n" \
      "$outpath" "$(stat -c %s "$outpath")"
  else
    if ! download_one "$key" "$outpath"; then
      manual_instructions
      if [ ! -f "$outpath" ]; then
        echo "ERROR: $(basename "$outpath") not present. Aborting." >&2
        exit 1
      fi
    fi
  fi

  local actual_sha
  actual_sha="$(sha256_of "$outpath")"
  if [ -n "$expected_sha" ] && [ "$actual_sha" != "$expected_sha" ]; then
    echo "ERROR: SHA-256 mismatch for $(basename "$outpath")" >&2
    echo "  expected: $expected_sha" >&2
    echo "  actual:   $actual_sha" >&2
    echo "Refusing to continue. Delete the file to force a re-download." >&2
    exit 1
  fi
}

echo "=== L4T ${L4T_VERSION} driver package ==="
download_and_verify driver "$DRIVER_FILE" "$EXPECTED_SHA_DRIVER"

echo
echo "=== L4T ${L4T_VERSION} sample rootfs ==="
download_and_verify rootfs "$ROOTFS_FILE" "$EXPECTED_SHA_ROOTFS"

echo
echo "=== SHA-256 (re-verified) ==="
sha256sum "$DRIVER_FILE" "$ROOTFS_FILE"

echo
echo "=== ready ==="
echo "  L4T_DIR:  $L4T_DIR"
echo "  Driver:   $DRIVER_FILE"
echo "  Rootfs:   $ROOTFS_FILE"
echo
echo "  Next: ./scripts/flash/extract_bsp.sh"