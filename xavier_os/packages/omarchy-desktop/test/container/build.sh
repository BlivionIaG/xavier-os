#!/bin/bash
# Runs inside xavier-omarchy-builder (as user "builder"):
#   /pkgs     packages/ with omarchy/omarchy-lite (the shared 0001-0004) and omarchy-desktop (read-only)
#   /srcdest  cache with the upstream archive (omarchy-ac2690c.tar.gz)
#   /out      packages and logs go here
set -uo pipefail
# Stage 1, as root: the build dependencies (the image's user cannot sudo under
# qemu-user, which does not honour setuid). Stage 2 re-runs this script as "builder".
if [[ ${STAGE:-1} == 1 ]]; then
  echo "=== build dependencies (imagemagick for the hicolor icons)"
  pacman -Syu --noconfirm --needed imagemagick 2>&1 | tail -3
  pacman -S --noconfirm --needed shellcheck >/dev/null 2>&1 || echo "shellcheck is not packaged for aarch64 here"
  exec runuser -u builder -- env STAGE=2 bash "$0" "$@"
fi
cd "$HOME"
rm -rf work && mkdir work
cp -aL /pkgs/omarchy-desktop work/        # -L: 0001-0004 are symlinks into ../omarchy/omarchy-lite
export SRCDEST=/srcdest PKGDEST=/out BUILDDIR=$HOME/build
mkdir -p "$BUILDDIR"
rc=0

echo "=== shellcheck the package's own script (when the image has shellcheck)"
if command -v shellcheck >/dev/null; then
  shellcheck work/omarchy-desktop/omarchy-remote-vnc && echo "shellcheck omarchy-remote-vnc: clean" || rc=1
else
  echo "no shellcheck in the image: run on the workstation (clean as of the commit)"
fi
bash -n work/omarchy-desktop/omarchy-desktop.install && echo "bash -n omarchy-desktop.install: ok"

echo "=== makepkg omarchy-desktop (--nodeps: dependencies are resolved by the install test)"
(cd work/omarchy-desktop && nice -n 19 makepkg -f --nodeps --noconfirm --nocolor) || { echo "MAKEPKG FAILED"; rc=1; }
(cd work/omarchy-desktop && makepkg --printsrcinfo >/out/omarchy-desktop.SRCINFO)
echo "=== namcap PKGBUILD"
namcap work/omarchy-desktop/PKGBUILD || true
for f in /out/omarchy-desktop-*.pkg.tar.*; do
  echo "=== namcap $f"
  namcap "$f" 2>&1 | sort | uniq -c | sort -rn | head -40
  echo "=== file count / size"
  tar -tf "$f" | wc -l
  du -h "$f"
done

echo "=== upstream shell tests on the patched tree"
bash /pkgs/omarchy-desktop/test/container/upstream-tests.sh || rc=1

echo "=== sha256"
( cd /out && sha256sum ./*.pkg.tar.* )
exit $rc
