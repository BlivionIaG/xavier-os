#!/bin/bash
# Runs inside xavier-omarchy-builder (as user "builder"):
#   /pkgs     the packages/omarchy tree (read-only)
#   /srcdest  cache with the upstream tarballs (omarchy-ac2690c.tar.gz, mise-*.tar.xz)
#   /tip      optional: a tree of the upstream branch tip, to check the patches still apply
#   /out      packages and logs go here
set -uo pipefail
cd "$HOME"
rm -rf work && mkdir work && cp -a /pkgs/. work/
export SRCDEST=/srcdest PKGDEST=/out BUILDDIR=$HOME/build
mkdir -p "$BUILDDIR" /out
rc=0

for pkg in mise-bin omarchy-jetson-platform omarchy-lite; do
  echo "=== makepkg $pkg"
  (cd "work/$pkg" && nice -n 19 makepkg -f --nodeps --noconfirm --nocolor) || { echo "MAKEPKG FAILED: $pkg"; rc=1; continue; }
  (cd "work/$pkg" && makepkg --printsrcinfo > "/out/$pkg.SRCINFO")
  echo "=== namcap PKGBUILD $pkg"
  namcap "work/$pkg/PKGBUILD" || true
  for f in /out/"$pkg"-*.pkg.tar.*; do
    echo "=== namcap $f"
    namcap "$f" || true
    echo "=== contents $f"
    tar -tvf "$f" | head -80
  done
done

echo "=== makepkg the fake kernel (test fixture only)"
(cd work/test/fixtures/fake-kernel && makepkg -f --nodeps --noconfirm --nocolor) || { echo "MAKEPKG FAILED: fake kernel"; rc=1; }
echo "=== makepkg the l4t-init / l4t-tools test doubles (test fixture only)"
(cd work/test/fixtures/fake-l4t && makepkg -f --nodeps --noconfirm --nocolor) || { echo "MAKEPKG FAILED: fake l4t"; rc=1; }

echo "=== upstream shell tests on the patched tree"
bash /pkgs/test/container/upstream-tests.sh || rc=1

echo "=== patches against the upstream branch tip"
if [[ -d /tip/bin ]]; then
  rm -rf tipwork && cp -a /tip tipwork && cd tipwork
  for p in /pkgs/omarchy-lite/*.patch; do
    if patch -Np1 --dry-run -s -i "$p" >/dev/null 2>&1; then patch -Np1 -s -i "$p" && echo "applies: ${p##*/}"; else echo "DOES NOT APPLY: ${p##*/}"; patch -Np1 --dry-run -i "$p" | tail -15; fi
  done
  cd ..
fi

echo "=== sha256"
( cd /out && sha256sum ./*.pkg.tar.* )
exit $rc
