#!/usr/bin/env bash
# Runs INSIDE the build container (see build.sh). Layout inside:
#   /work/ks         NVIDIA kernel_src (read-write; only the O= dir is written to)
#   /work/out        artifacts + build trees (out/stock, out/arch, ...)
#   /toolchain       Bootlin aarch64 gcc 9.3.0
#   /kernel          this directory (fragments, scripts), read-only
#   /keys            persistent module-signing key (stage arch only)
# Usage: container-build.sh stock|arch
set -euo pipefail
STAGE=${1:?usage: container-build.sh stock|arch}
export CROSS_COMPILE_AARCH64_PATH=/toolchain/aarch64--glibc--stable-2020.08-1
export CROSS_COMPILE_AARCH64=$CROSS_COMPILE_AARCH64_PATH/bin/aarch64-buildroot-linux-gnu-
export PATH=$CROSS_COMPILE_AARCH64_PATH/bin:$PATH
export TZ=America/Los_Angeles
KS=/work/ks
SRCDIR=$KS/kernel/kernel-5.10
OUT=/work/out/build-$STAGE
JOBS=${JOBS:-$(nproc)}
[ "$STAGE" = package ] || mkdir -p "$OUT"
cd "$KS"
t0=$(date +%s)

# make wrapper identical to nvbuild.sh's invocations (R35.6.5)
kmake() { make -C "$SRCDIR" ARCH=arm64 LOCALVERSION=-tegra CROSS_COMPILE="$CROSS_COMPILE_AARCH64" O="$OUT" "$@"; }

case $STAGE in
stock)
  # Reproduce NVIDIA's build: unmodified nvbuild.sh. Banner identity of the NVIDIA build farm
  # (taken from the board's /proc/version) so linux_banner/UTS_VERSION match.
  export KBUILD_BUILD_USER=buildbrain KBUILD_BUILD_HOST=mobile-u64-6200-d8000
  export KBUILD_BUILD_TIMESTAMP='Wed Jul  1 02:07:52 PDT 2026'
  ./nvbuild.sh -o "$OUT"
  ;;
arch)
  export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-xavier-os} KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-xavier-build}
  # Deterministic banner timestamp: default = mtime of the kernel Makefile in NVIDIA's source drop.
  SDE=${SOURCE_DATE_EPOCH:-$(stat -c %Y "$SRCDIR/Makefile")}
  export KBUILD_BUILD_TIMESTAMP="$(date -d @"$SDE")"
  # gcc >= 7 expands __DATE__/__TIME__ from SOURCE_DATE_EPOCH; NVIDIA's DTS stamp them into
  # the DTB root node (nvidia,dtbbuildtime), which otherwise makes the .dtb differ on every build.
  export SOURCE_DATE_EPOCH=$SDE
  # Persistent module/Image signing key (outside the tree => kernel does not regenerate it).
  if [ ! -f /keys/signing_key.pem ]; then
    cat > /keys/x509.genkey <<'KEY'
[ req ]
default_bits = 4096
distinguished_name = req_distinguished_name
prompt = no
string_mask = utf8only
x509_extensions = myexts
[ req_distinguished_name ]
O = xavier-os
CN = xavier-os kernel module signing key
emailAddress = nobody@invalid
[ myexts ]
basicConstraints=critical,CA:FALSE
keyUsage=digitalSignature
subjectKeyIdentifier=hash
authorityKeyIdentifier=keyid
KEY
    openssl req -new -nodes -utf8 -sha256 -days 36500 -batch -x509 -config /keys/x509.genkey \
      -outform PEM -out /keys/signing_key.pem -keyout /keys/signing_key.pem
    chmod 600 /keys/signing_key.pem
  fi
  kmake tegra_defconfig
  # fragment + persistent key path, merged without prompting
  printf 'CONFIG_MODULE_SIG_KEY="/keys/signing_key.pem"\n' > "$OUT/.sign-key.config"
  "$SRCDIR/scripts/kconfig/merge_config.sh" -m -O "$OUT" "$OUT/.config" /kernel/fragments/arch.config "$OUT/.sign-key.config"
  kmake olddefconfig
  cp "$OUT/.config" /work/out/config-arch-merged
  /kernel/check-config.sh "$OUT/.config" /kernel/fragments/arch.config
  [ -z "${CONFIG_ONLY:-}" ] || { echo "CONFIG_ONLY set: stopping after config validation"; exit 0; }
  for t in ${TARGETS:-Image dtbs modules}; do kmake -j"$JOBS" --output-sync=target "$t"; done
  ;;
package)
  # usage: container-build.sh package <stage> <artifact-tag>   (stage = stock|arch)
  PSTAGE=${2:?stage}; TAG=${3:?artifact tag}
  OUT=/work/out/build-$PSTAGE
  STG=/work/out/stage-$PSTAGE
  REL=$(cat "$OUT/include/config/kernel.release")
  SDE=${SOURCE_DATE_EPOCH:-$(stat -c %Y "$SRCDIR/Makefile")}
  rm -rf "$STG"; mkdir -p "$STG/boot"
  # INSTALL_MOD_STRIP=1: stripped like NVIDIA's deb (CONFIG_DEBUG_INFO=y => unstripped .ko are ~GBs);
  # signing (MODULE_SIG_ALL) happens after strip in 5.10.
  kmake INSTALL_MOD_PATH="$STG" INSTALL_MOD_STRIP=1 modules_install
  rm -f "$STG/lib/modules/$REL/build" "$STG/lib/modules/$REL/source"   # dangling: point into the build dir
  install -m644 "$OUT/arch/arm64/boot/Image" "$STG/boot/Image"
  install -m644 "$OUT/arch/arm64/boot/dts/nvidia/tegra194-p2888-0001-p2822-0000.dtb" "$STG/boot/"
  install -m644 "$OUT/.config" "$STG/boot/config-$REL"
  install -m644 "$OUT/System.map" "$STG/boot/System.map-$REL"
  echo "$REL" > "$STG/boot/kernel.release"
  tarflags=(--sort=name --owner=0 --group=0 --numeric-owner --mtime="@$SDE" --format=gnu)
  tar "${tarflags[@]}" -C "$STG" -cf "/work/out/boot-$TAG.tar" boot
  tar "${tarflags[@]}" -C "$STG" -cf - lib/modules | zstd -19 -T4 -q -f -o "/work/out/modules-$TAG.tar.zst"
  chmod 644 "/work/out/boot-$TAG.tar" "/work/out/modules-$TAG.tar.zst"
  (cd /work/out && sha256sum "boot-$TAG.tar" "modules-$TAG.tar.zst" "stage-$PSTAGE/boot/Image" \
      "stage-$PSTAGE/boot/tegra194-p2888-0001-p2822-0000.dtb" > "SHA256SUMS-$TAG")
  echo "release: $REL"; cat "/work/out/SHA256SUMS-$TAG"
  ;;
*) echo "unknown stage $STAGE" >&2; exit 2;;
esac

echo "stage $STAGE build finished in $(( $(date +%s) - t0 )) s"
