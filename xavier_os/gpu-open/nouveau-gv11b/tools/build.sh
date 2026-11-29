#!/usr/bin/env bash
# Compile-test the W1 patch series: nouveau as an arm64 module against a pinned mainline tree, in the existing
# xavier-mainline-build container (Ubuntu 24.04, gcc 13 aarch64 cross; see ../../../kernel-mainline/Dockerfile).
# Runs on the build host under ~/xavier-build/nouveaugv11b (never touches anything else). Nothing is installed or booted.
#
#   ./build.sh baseline   # unpatched tree: proves the environment and records the pre-existing warning set
#   ./build.sh patched    # apply patches/*.patch (git-am style, zero fuzz via `patch -F0`) then build
#   ./build.sh check      # patched + W=1 on the touched files + checkpatch.pl on every patch
# Env: KVER (default from ../../../kernel-mainline/versions.env), CPUS=4 MEM=8g JOBS=4, WORK=$HOME/xavier-build/nouveaugv11b,
#      The tree is shared per KVER: `baseline` always starts from a fresh extraction and leaves a finished build; `patched`/`check`
#      reuse that tree once (patches applied in place, make rebuilds only what changed, so it is equivalent to a clean build) and
#      fall back to a fresh full build if no unpatched baseline tree is present.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ "${IN_CONTAINER:-0}" = 1 ] || . "$HERE/../../../kernel-mainline/versions.env"
KVER=${KVER:-${DEFAULT_KVER:-}}
WORK=${WORK:-$HOME/xavier-build/nouveaugv11b}
CPUS=${CPUS:-4}; MEM=${MEM:-8g}; JOBS=${JOBS:-4}
IMAGE=${IMAGE:-xavier-mainline-build:ubuntu24.04}
MODE=${1:-patched}
TARBALL=${TARBALL:-$HOME/xavier-build/mainline/src/linux-$KVER.tar.xz}   # sha256/PGP verified by kernel-mainline/fetch.sh
mkdir -p "$WORK/tree" "$WORK/logs"
if [ "${IN_CONTAINER:-0}" != 1 ]; then
  # host side: re-exec inside the container (invoking uid; SELinux relabel :z as on the build host)
  exec nice -n 19 docker run --rm --name "nouveaugv11b-build-$$" --cpus "$CPUS" --memory "$MEM" \
    -u "$(id -u):$(id -g)" -e IN_CONTAINER=1 -e KVER="$KVER" -e JOBS="$JOBS" -e MODE="$MODE" \
    -v "$WORK:/work:z" -v "$HERE/..:/pkg:ro,z" -v "$TARBALL:/src.tar.xz:ro,z" \
    "$IMAGE" bash /pkg/tools/build.sh "$MODE"
fi
# ---- container side ----
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
S=/work/tree/linux-$KVER; B=/work/tree/build-$KVER; L=/work/logs/$KVER-$MODE
rm -rf "$L"; mkdir -p "$L"
t0=$SECONDS
if [ "$MODE" = baseline ] || [ ! -e "$S/.baseline" ] || [ -e "$S/.patched" ]; then
  rm -rf "$S" "$B"; mkdir -p "$B"
  X=/work/tree/extract-$KVER; rm -rf "$X"; mkdir -p "$X"
  tar -xf /src.tar.xz -C "$X" && mv "$X/linux-$KVER" "$S" && rmdir "$X"
fi
if [ "$MODE" != baseline ]; then
  for p in /pkg/patches/*.patch; do
    echo "== apply $(basename "$p")"; patch -p1 -F0 --no-backup-if-mismatch -d "$S" < "$p"
  done 2>&1 | tee "$L/apply.log"
  touch "$S/.patched"
fi
MK=(make -C "$S" O="$B" -j"$JOBS")
"${MK[@]}" defconfig >/dev/null
( cd "$S" && scripts/kconfig/merge_config.sh -m -O "$B" "$B/.config" /pkg/tools/nouveau.config ) > "$L/merge.log" 2>&1
"${MK[@]}" olddefconfig >/dev/null
grep -E '^CONFIG_(DRM_NOUVEAU|ARCH_TEGRA|DRM_GPUVM|DRM_EXEC|DRM_SCHED|DRM_TTM|TEGRA_HOST1X|ARM_SMMU)\b' "$B/.config" | tee "$L/config.txt"
"${MK[@]}" modules_prepare >"$L/prepare.log" 2>&1
# External-module flow on a modules_prepare tree: no Module.symvers of the DRM core/vmlinux exists (a full kernel build takes hours),
# so modpost cannot resolve imported symbols; KBUILD_MODPOST_WARN=1 downgrades that to warnings. Every .c is still fully compiled
# and nouveau.ko is linked; symbol resolution is covered by the full kernel build in xavier_os/kernel-mainline.
( set -o pipefail; "${MK[@]}" M=drivers/gpu/drm/nouveau KBUILD_MODPOST_WARN=1 modules 2>&1 | tee "$L/nouveau.log" )
KO=$S/drivers/gpu/drm/nouveau/nouveau.ko      # external-module output lands next to the sources
{ ls -l "$KO"; aarch64-linux-gnu-size "$KO"; sha256sum "$KO"; } | tee "$L/ko.txt"
{ echo "gcc warnings: $(grep -c -E '\.[ch]:[0-9]+:[0-9]+: warning:' "$L/nouveau.log" || true)"
  echo "modpost warnings (unresolved imports; expected without Module.symvers): $(grep -c '^WARNING: modpost' "$L/nouveau.log" || true)"; } | tee "$L/warnings-count.txt"
[ "$MODE" != baseline ] || touch "$S/.baseline"
echo "build $MODE $KVER $((SECONDS-t0))s" | tee "$L/timing.txt"
if [ "$MODE" = check ]; then
  # W=1 on the files the series touches (objects removed so they are recompiled with the extra warnings)
  files=$(grep -h '^+++ b/' /pkg/patches/*.patch | sed 's|^+++ b/||' | grep '\.c$' | sed 's|^drivers/gpu/drm/nouveau/||' | sort -u)
  for f in $files; do rm -f "$S/drivers/gpu/drm/nouveau/${f%.c}.o"; done
  for f in $files; do make -C "$S" O="$B" M=drivers/gpu/drm/nouveau W=1 "${f%.c}.o" 2>&1; done | tee "$L/w1.log" | grep -E 'warning|error' || echo "W=1: no warnings in the touched files"
  for p in /pkg/patches/*.patch; do (cd "$S" && perl scripts/checkpatch.pl --no-tree --show-types -q - < "$p") || true; done 2>&1 | tee "$L/checkpatch.log"
fi
