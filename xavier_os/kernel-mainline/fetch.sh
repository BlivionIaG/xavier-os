#!/usr/bin/env bash
# Fetch + verify sources on the build host into $WORK/src. Idempotent.
#   KVER=7.3.4 ./fetch.sh            kernel tarball (PGP + sha256sums.asc verified) + OOT sources
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=versions.env
. "$HERE/versions.env"
WORK=${WORK:-$HOME/xavier-build/mainline}
KVER=${KVER:-$DEFAULT_KVER}
SRC=$WORK/src
mkdir -p "$SRC" "$WORK/keys"
major=${KVER%%.*}
base=https://cdn.kernel.org/pub/linux/kernel/v${major}.x

# --- kernel tarball: detached PGP signature covers the *uncompressed* tar ---
export GNUPGHOME=$WORK/keys/gnupg; mkdir -p "$GNUPGHOME"; chmod 700 "$GNUPGHOME"
gpg --auto-key-locate local,wkd --locate-keys torvalds@kernel.org gregkh@kernel.org >/dev/null 2>&1 || true
cd "$SRC"
[ -f "linux-$KVER.tar.xz" ] || curl -fsSLO "$base/linux-$KVER.tar.xz"
[ -f "linux-$KVER.tar.sign" ] || curl -fsSLO "$base/linux-$KVER.tar.sign"
curl -fsSL "$base/sha256sums.asc" -o "sha256sums-v$major.asc"
want=$(grep " linux-$KVER.tar.xz\$" "sha256sums-v$major.asc" | cut -d' ' -f1)
have=$(sha256sum "linux-$KVER.tar.xz" | cut -d' ' -f1)
[ -n "$want" ] && [ "$want" = "$have" ] || { echo "sha256 mismatch for linux-$KVER.tar.xz ($have vs '$want')" >&2; exit 1; }
xz -dc "linux-$KVER.tar.xz" > "linux-$KVER.tar"
gpg --status-fd 1 --verify "linux-$KVER.tar.sign" "linux-$KVER.tar" 2>&1 | grep -E 'GOODSIG|VALIDSIG' >&2 \
  || { echo "PGP verification failed" >&2; rm -f "linux-$KVER.tar"; exit 1; }
rm -f "linux-$KVER.tar"
echo "kernel linux-$KVER.tar.xz sha256=$have (PGP + sha256sums.asc OK)"

# --- OE4T nvidia-kernel-oot superproject + submodules at the pinned gitlinks (no --remote!) ---
# --- XUSB firmware (pinned linux-firmware commit, sha256 checked) ---
mkdir -p "$SRC/firmware/nvidia/tegra194"
fw=$SRC/firmware/nvidia/tegra194/xusb.bin
[ -f "$fw" ] || curl -fsSL "https://git.kernel.org/pub/scm/linux/kernel/git/firmware/linux-firmware.git/plain/nvidia/tegra194/xusb.bin?id=$XUSB_FW_COMMIT" -o "$fw"
[ "$(sha256sum "$fw" | cut -d' ' -f1)" = "$XUSB_FW_SHA256" ] || { echo "xusb.bin sha256 mismatch" >&2; exit 1; }
echo "xusb.bin sha256=$XUSB_FW_SHA256 (linux-firmware $XUSB_FW_COMMIT)"

gitrun() { docker run --rm --user "$(id -u):$(id -g)" -e HOME=/tmp -v "$SRC:/src:z" -w /src --entrypoint sh alpine/git -c "git config --global --add safe.directory '*' && $1"; }
[ -d "$SRC/nvidia-kernel-oot/.git" ] || gitrun "git clone -q $OOT_URL nvidia-kernel-oot"
gitrun "cd nvidia-kernel-oot && git checkout -q -f $OOT_REV && git submodule sync -q && git submodule update --init --recursive -q && git submodule status --recursive"
