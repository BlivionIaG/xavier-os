#!/bin/bash
# Validate the omarchy layer packages on your build machine (x86_64 Linux, docker + qemu-user
# for linux/arm64): build in an Arch Linux ARM container, then install into a
# clean one and exercise the result. Run from the repo, as the ansible user's host:
#
#   xavier_os/packages/omarchy/test/run-validation.sh
#
# Everything lives under ~/xavier-build/omarchy/ on the build machine; containers run niced,
# --cpus 4 --memory 8g. Logs come back to test/evidence/.
# Config: BUILD_HOST (ssh login user@host) and BUILD_KEY (private key) from the environment or
# XOS_BUILDER_HOST / XOS_BUILDER_KEY in ~/.config/xavier-os/config; there is no default (the script stops).
set -euo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../../ship/lib/xos-env.sh
. "$here/../../../ship/lib/xos-env.sh"
host=$(xos_need_cfg "ssh login of your build machine, user@host" BUILD_HOST XOS_BUILDER_HOST) || exit 2
key=$(xos_need_cfg "ssh private key for your build machine" BUILD_KEY XOS_BUILDER_KEY) || exit 2
pkgs=$(cd "$here/.." && pwd)
ssh_() { ssh -i "$key" "$host" "$@"; }
work=xavier-build/omarchy

rsync -a --delete -e "ssh -i $key" "$pkgs/" "$host:$work/pkgs/"
mkdir -p "$here/evidence"

ssh_ "bash -s" <<EOF 2>&1 | tee "$here/evidence/validation.log"
set -uo pipefail
W=\$HOME/$work
cd "\$W"
mkdir -p srcdest out evidence
cp -n dl/omarchy-ac2690c.tar.gz srcdest/ 2>/dev/null || true
[ -f srcdest/mise-v2026.11.5-linux-arm64.tar.xz ] || cp dl/mise.tar.xz srcdest/mise-v2026.11.5-linux-arm64.tar.xz
rm -f out/*
D="docker run --rm --platform linux/arm64 --cpus 4 --memory 8g"
docker image inspect xavier-omarchy-builder >/dev/null
docker image inspect xavier-omarchy-clean >/dev/null 2>&1 || nice -n 19 docker build --platform linux/arm64 -t xavier-omarchy-clean -f pkgs/test/Dockerfile.clean pkgs/test
echo "builder image: \$(docker image inspect -f '{{.Id}}' xavier-omarchy-builder)"
echo "clean image:   \$(docker image inspect -f '{{.Id}}' xavier-omarchy-clean)"
echo "##### BUILD"
tipmount=(); [ -d tip ] && tipmount=(-v "\$W/tip:/tip:ro,z")
nice -n 19 \$D --user builder -v "\$W/pkgs:/pkgs:ro,z" -v "\$W/srcdest:/srcdest:rw,z" -v "\$W/out:/out:rw,z" "\${tipmount[@]}" xavier-omarchy-builder bash /pkgs/test/container/build.sh
echo "BUILD exit status: \$?"
echo "##### INSTALL"
nice -n 19 \$D -v "\$W/pkgs:/pkgs:ro,z" -v "\$W/out:/out:ro,z" xavier-omarchy-clean bash /pkgs/test/container/install-test.sh
echo "INSTALL exit status: \$?"
EOF
