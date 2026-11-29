#!/bin/bash
# Validate omarchy-desktop on your build machine (x86_64 Linux, docker + qemu-user for
# linux/arm64): build in an Arch Linux ARM container, run the upstream shell
# tests on the patched tree, install into a clean one with real dependency
# resolution against the Jetson's repository order, and exercise the result.
#
#   xavier_os/packages/omarchy-desktop/test/run-validation.sh
#
# Everything lives under ~/xavier-build/desktop/ on the build machine; containers run niced,
# --cpus 4 --memory 8g. Needs, on the build machine:
#   ~/xavier-build/desktop/srcdest/omarchy-ac2690c.tar.gz   the pinned upstream archive
#   the images xavier-omarchy-builder and xavier-omarchy-clean (see ../../omarchy/test/Dockerfile.*)
#   ~/xavier-build/omarchy/out/   the omarchy layer's packages (omarchy-jetson-platform, mise-bin, l4t doubles)
# Logs come back to test/evidence/.
# Config: BUILD_HOST (ssh login user@host) and BUILD_KEY (private key) from the environment or
# XOS_BUILDER_HOST / XOS_BUILDER_KEY in ~/.config/xavier-os/config; there is no default (the script stops).
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../../ship/lib/xos-env.sh
. "$here/../../../ship/lib/xos-env.sh"
host=$(xos_need_cfg "ssh login of your build machine, user@host" BUILD_HOST XOS_BUILDER_HOST) || exit 2
key=$(xos_need_cfg "ssh private key for your build machine" BUILD_KEY XOS_BUILDER_KEY) || exit 2
pkgs=$(cd "$here/../.." && pwd)
ssh_() { ssh -i "$key" "$host" "$@"; }
work=xavier-build/desktop

ssh_ "mkdir -p $work/pkgs/omarchy/omarchy-lite $work/pkgs/omarchy-desktop"
rsync -a --delete -e "ssh -i $key" "$pkgs/omarchy-desktop/" "$host:$work/pkgs/omarchy-desktop/"
rsync -a --delete -e "ssh -i $key" --include='*.patch' --exclude='*' "$pkgs/omarchy/omarchy-lite/" "$host:$work/pkgs/omarchy/omarchy-lite/"
mkdir -p "$here/evidence"

ssh_ "bash -s" <<REMOTE 2>&1 | tee "$here/evidence/validation.log"
set -uo pipefail
W=\$HOME/$work
cd "\$W"
mkdir -p srcdest out evidence
rm -f out/*; chmod 777 out srcdest
cp ../omarchy/out/{l4t-init,l4t-tools,mise-bin,omarchy-jetson-platform}-*.pkg.tar.xz out/
D="docker run --rm --platform linux/arm64 --cpus 4 --memory 8g"
echo "builder image: \$(docker image inspect -f '{{.Id}}' xavier-omarchy-builder)"
echo "clean image:   \$(docker image inspect -f '{{.Id}}' xavier-omarchy-clean)"
echo "##### BUILD"
nice -n 19 \$D --user root -v "\$W/pkgs:/pkgs:ro,z" -v "\$W/srcdest:/srcdest:rw,z" -v "\$W/out:/out:rw,z" xavier-omarchy-builder bash /pkgs/omarchy-desktop/test/container/build.sh
echo "BUILD exit status: \$?"
echo "##### INSTALL"
nice -n 19 \$D -v "\$W/pkgs:/pkgs:ro,z" -v "\$W/out:/out:ro,z" xavier-omarchy-clean bash /pkgs/omarchy-desktop/test/container/install-test.sh
echo "INSTALL exit status: \$?"
REMOTE
