#!/usr/bin/env bash
# Runs inside the xavier-mainline-build container (build.sh mounts /work/{src,tree,out}, /kernel-mainline ro).
#   container-build.sh prep|config|dtb|dla-dtb|kernel|package|oot|ootpackage|all
# Env: KVER (required) PROFILE=boot|gpu (default boot) VARIANT(e.g. e2: extra series.<profile>-<variant>, own tree/out) PATCHES=series|none JOBS FRAGMENTS(optional list) TEGRA_ONLY=1|0 TRIM_DGPU=1|0 CONFIG_ONLY USB_BUILTIN_FW=1|0 OOT_DISPLAY=1 (ootpackage: also the display set)
#   boot: mainline host1x/tegra-drm, no OOT (E1/E2 boot + display bring-up). gpu: OOT owns host1x/tegra-drm (E3+ CUDA).
set -euo pipefail
K=/kernel-mainline
. "$K/versions.env"
: "${KVER:?}"; LV=${XAVIER_LOCALVERSION}; JOBS=${JOBS:-6}
KMM=${KVER%.*}                       # 7.3 / 6.18: selects patches/linux/$KMM and patches/oot/$KMM
PROFILE=${PROFILE:-boot}; TAG=$KVER-$PROFILE${VARIANT:+-$VARIANT}
# The gpu profile has a different config (ARM64_PMEM, no in-tree host1x/tegra-drm) and therefore different module CRCs: its release
# string must differ from boot's, or both would share /usr/lib/modules/<KREL> on one rootfs (E1/E2 boot kernel vs E3 gpu kernel).
[ "$PROFILE" != gpu ] || LV=$LV-gpu
KREL=$KVER$LV
S=/work/tree/linux-$TAG; B=/work/tree/build-$TAG; O=${OOT_DIR:-/work/tree/oot-$TAG}; OUT=/work/out/$TAG
USB_BUILTIN_FW=${USB_BUILTIN_FW:-1}
case $PROFILE in
  boot) PROFILE_FRAGS="00-boot 10-tegra194 20-systemd-arch 40-hardening 32-mainline-display" ;;
  gpu)  PROFILE_FRAGS="00-boot 10-tegra194 20-systemd-arch 40-hardening 30-gpu-oot 31-oot-owns-host1x 33-display-spec" ;;
  *) echo "PROFILE must be boot|gpu" >&2; exit 2 ;;
esac
SERIES=$K/patches/linux/$KMM/series.$PROFILE; SERIES_EXTRA=
# VARIANT=e2: a separate tree/out (TAG suffix) and series.<profile>-<variant> applied after the base series, so a variant build never
# overwrites the artifacts of the plain build (whose sha256 are pinned in the staging scripts). Needs its own XAVIER_LOCALVERSION.
if [ -n "${VARIANT:-}" ]; then
  SERIES_EXTRA=$K/patches/linux/$KMM/series.$PROFILE-$VARIANT
  [ -s "$SERIES_EXTRA" ] || { echo "no $SERIES_EXTRA for VARIANT=$VARIANT" >&2; exit 2; }
  [ "$LV" != -xavier1 ] || { echo "VARIANT=$VARIANT needs XAVIER_LOCALVERSION other than -xavier1 (module dir and Image names would collide)" >&2; exit 2; }
fi
[ "${PATCHES:-series}" = none ] && SERIES= SERIES_EXTRA=
mkdir -p "$OUT" /work/tree
export ARCH=arm64 CROSS_COMPILE=aarch64-linux-gnu-
# Build identity embedded in the kernel banner (/proc/version): neutral by default; set KBUILD_BUILD_USER/KBUILD_BUILD_HOST (passed through by build.sh) for your own.
export KBUILD_BUILD_USER=${KBUILD_BUILD_USER:-xavier} KBUILD_BUILD_HOST=${KBUILD_BUILD_HOST:-xavier-build}
export KBUILD_BUILD_TIMESTAMP=${KBUILD_BUILD_TIMESTAMP:-"$(date -u -d @"${SOURCE_DATE_EPOCH:-$(stat -c %Y /work/src/linux-$KVER.tar.xz)}")"}
MK=(make -C "$S" O="$B" -j"$JOBS")

timed() { # timed <label> cmd... : wall seconds appended to $OUT/timings.txt
  local l=$1; shift; local t0=$SECONDS
  "$@"; echo "$l ${KVER} $((SECONDS-t0))s $(date -u +%FT%TZ)" >> "$OUT/timings.txt"
}

prep() {
  # (re-)extract + patch whenever the tarball or the patch series changed (stamp = sha256 of KVER + series + patches)
  local stamp sf; stamp=$( { echo "$KVER ${SERIES:-none}${SERIES_EXTRA:+ $SERIES_EXTRA}"; for sf in $SERIES $SERIES_EXTRA; do cat "$sf"; sed 's/^/ /' "$sf" | while read -r p; do cat "$K/patches/linux/$KMM/$p"; done; done; } | sha256sum | cut -d' ' -f1)
  if [ "$(cat "$S/.xavier-stamp" 2>/dev/null)" != "$stamp" ]; then
    rm -rf "$S" "$B"; mkdir -p /work/tree/x-$$ && tar -xf "/work/src/linux-$KVER.tar.xz" -C /work/tree/x-$$ && mv /work/tree/x-$$/linux-$KVER "$S" && rmdir /work/tree/x-$$
    : > "$OUT/patches-linux.log"
    for sf in $SERIES $SERIES_EXTRA; do "$K/apply-patches.sh" "$S" "$sf" | tee -a "$OUT/patches-linux.log"; done
    echo "$stamp" > "$S/.xavier-stamp"
  fi
}

config() {
  mkdir -p "$B"
  "${MK[@]}" defconfig >/dev/null
  local frags=()
  # generated fragment: the release suffix is a parameter (XAVIER_LOCALVERSION), not a literal in the tree
  printf 'CONFIG_LOCALVERSION="%s"\n# CONFIG_LOCALVERSION_AUTO is not set\n' "$LV" > "$OUT/99-localversion.config"
  if [ -n "${FRAGMENTS:-}" ]; then read -ra frags <<<"$FRAGMENTS"; else for f in $PROFILE_FRAGS; do frags+=("$K/fragments/$f.config"); done; fi
  # a VARIANT may carry its own fragment, e.g. fragments/variant-gds64k.config (64 KiB pages)
  if [ -n "${VARIANT:-}" ] && [ -e "$K/fragments/variant-$VARIANT.config" ]; then frags+=("$K/fragments/variant-$VARIANT.config"); fi
  # TEGRA_ONLY=1 (default): switch off every other arm64 SoC platform (arch/arm64/Kconfig.platforms) - defconfig otherwise builds
  # ~2x the code (Rockchip/Qualcomm/... clk, pinctrl, phy, soc drivers). Generated from the tree so it follows renames.
  if [ "${TEGRA_ONLY:-1}" = 1 ]; then
    grep -oP '^config \KARCH_\w+' "$S/arch/arm64/Kconfig.platforms" | grep -v '^ARCH_TEGRA' | sort -u | sed 's/.*/# CONFIG_&  is not set/;s/  is not set/ is not set/' > "$OUT/05-tegra-only.config"
    frags=("$OUT/05-tegra-only.config" "${frags[@]}")
  fi
  # TRIM_DGPU: default 1 for profile gpu (compute track), 0 for boot (keeps amdgpu/radeon/nouveau for a PCIe dGPU desktop)
  if [ "${TRIM_DGPU:-$([ "$PROFILE" = gpu ] && echo 1 || echo 0)}" = 1 ]; then frags+=("$K/fragments/50-no-dgpu.config"); fi
  # per-kernel-series fragments (symbol renames between series), e.g. hardening-kmalloc-7.3.config
  for f in "$K"/fragments/*-"$KMM".config; do [ -e "$f" ] && frags+=("$f"); done
  if [ "$USB_BUILTIN_FW" = 1 ]; then
    # xhci-tegra built in + xusb.bin embedded: a USB-rooted boot needs neither an initramfs nor late module loading
    printf 'CONFIG_USB_XHCI_TEGRA=y\nCONFIG_EXTRA_FIRMWARE="nvidia/tegra194/xusb.bin"\nCONFIG_EXTRA_FIRMWARE_DIR="/work/src/firmware"\n' > "$OUT/98-usb-builtin-fw.config"
    frags+=("$OUT/98-usb-builtin-fw.config")
  fi
  # module signing: persistent key outside git (build.sh keygen creates it; mounted ro at /keys). FORCE=1 refuses unsigned modules
  # (all in-tree and OOT modules are signed by this build); runtime equivalent: module.sig_enforce=1 on the kernel cmdline.
  [ -r /keys/xavier-module-signing.pem ] || { echo "missing /keys/xavier-module-signing.pem (run ./build.sh keygen)" >&2; exit 1; }
  printf 'CONFIG_MODULE_SIG_KEY="/keys/xavier-module-signing.pem"\nCONFIG_MODULE_SIG_FORCE=%s\n' "$([ "${MODULE_SIG_FORCE:-1}" = 1 ] && echo y || echo n)" > "$OUT/97-modsig.config"
  [ "${MODULE_SIG_FORCE:-1}" = 1 ] || sed -i 's/^CONFIG_MODULE_SIG_FORCE=n/# CONFIG_MODULE_SIG_FORCE is not set/' "$OUT/97-modsig.config"
  frags+=("$OUT/97-modsig.config" "$OUT/99-localversion.config")
  # merge_config.sh -m: merge only (no make); -O sets output dir. Warnings about overridden values go to the log.
  ( cd "$S" && KCONFIG_CONFIG="$B/.config" scripts/kconfig/merge_config.sh -m -O "$B" "$B/.config" "${frags[@]}" ) > "$OUT/merge_config.log" 2>&1
  "${MK[@]}" olddefconfig > "$OUT/olddefconfig.log" 2>&1
  "$K/check-config.sh" "$B/.config" "${frags[@]}" | tee "$OUT/check-config.log"
  "$K/fragment-report.sh" "$B/.config" "${frags[@]}" > "$OUT/fragment-symbols.tsv" || true   # every requested symbol with wanted/resolved/status (check-config.sh above is the gate)
  cp "$B/.config" "$OUT/config-$KREL"
}

kernel() {
  timed kernel-Image-dtbs-modules "${MK[@]}" Image dtbs modules
  "${MK[@]}" -s kernelrelease | tee "$OUT/kernelrelease"
  [ "$(cat "$OUT/kernelrelease")" = "$KREL" ] || { echo "kernelrelease $(cat "$OUT/kernelrelease") != $KREL" >&2; exit 1; }
  du -sh "$B" | tee "$OUT/disk-build-tree.txt"
}

prepare() { # kernel build tree sufficient for OOT API-drift triage (headers, generated files, conftest inputs; no Module.symvers of vmlinux)
  timed modules_prepare "${MK[@]}" modules_prepare
}

dtb() { # DTB only (fast: validates the DT patches without building the kernel)
  "${MK[@]}" nvidia/tegra194-p2972-0000.dtb
}

dla_dtb() ( # Separate experimental DTB; never change the existing source/build tree or default boot artifacts.
  [ "$PROFILE" = gpu ] || { echo "dla-dtb requires PROFILE=gpu" >&2; exit 1; }
  local baseline="$B/arch/arm64/boot/dts/nvidia/tegra194-p2972-0000.dtb"
  local variant="$K/variants/tegra194-p2972-0000-dla.dts"
  [ -f "$baseline" ] && [ -f "$S/arch/arm64/boot/dts/nvidia/tegra194-p2972-0000.dts" ] || {
    echo "dla-dtb requires the existing kernel source and built baseline DTB" >&2; exit 1;
  }
  local tmp
  tmp=$(mktemp -d "$OUT/.dla-dtb.XXXXXXXX")
  trap 'rm -rf "$tmp"' EXIT
  gcc -E -nostdinc -undef -D__DTS__ -x assembler-with-cpp \
    -I"$S/include" -I"$S/arch/arm64/boot/dts/nvidia" "$variant" > "$tmp/variant.pp"
  dtc -@ -q -p 65536 -I dts -O dtb -i "$S/arch/arm64/boot/dts/nvidia" \
    -o "$tmp/variant.dtb" "$tmp/variant.pp"
  cp "$tmp/variant.dtb" "$tmp/without-dla.dtb"
  fdtput -r "$tmp/without-dla.dtb" /bus@0/host1x@13e00000/nvdla0@15880000 /bus@0/host1x@13e00000/nvdla1@158c0000
  dtc -q -s -I dtb -O dts -o "$tmp/without-dla.dts" "$tmp/without-dla.dtb"
  dtc -q -s -I dtb -O dts -o "$tmp/baseline.dts" "$baseline"
  cmp "$tmp/baseline.dts" "$tmp/without-dla.dts" || {
    echo "dla-dtb differs from the baseline beyond the DLA nodes; refusing output" >&2; exit 1;
  }
  mv "$tmp/variant.dtb" "$OUT/tegra194-p2972-0000-dla.dtb"
  sha256sum "$OUT/tegra194-p2972-0000-dla.dtb"
  echo "Experimental DTB only: not installed, booted, or hardware-validated."
)

objects() { # compile only the listed objects (OBJS="drivers/net/.../x.o ..."): checks a patch compiles without the 28 min kernel build
  [ -n "${OBJS:-}" ] || { echo "objects needs OBJS=\"path/to/file.o ...\"" >&2; exit 2; }
  # shellcheck disable=SC2086
  "${MK[@]}" $OBJS
}

package() {
  local st=/work/tree/stage-$TAG; rm -rf "$st"; mkdir -p "$st/boot" "$st/root"
  "${MK[@]}" INSTALL_MOD_PATH="$st/root" INSTALL_MOD_STRIP=1 modules_install >/dev/null
  rm -f "$st/root/lib/modules/$KREL"/{build,source}
  install -m644 "$B/arch/arm64/boot/Image" "$st/boot/Image-$KREL"
  local dtb=$B/arch/arm64/boot/dts/nvidia/tegra194-p2972-0000.dtb
  # NVIDIA UEFI applies overlays to a replacement FDT in place: reserve 64 KiB of free capacity in the *declared* totalsize
  # (jetson-nixos pkgs/uefi-dtb.nix; without it the EFI stub reports an invalid FDT header). Tree contents must not change.
  install -m644 "$dtb" "$st/boot/tegra194-p2972-0000.unpadded.dtb"
  dtc -q -I dtb -O dtb -p 65536 -o "$st/boot/tegra194-p2972-0000.dtb" "$dtb"
  dtc -q -s -I dtb -O dts -o /tmp/before.dts "$dtb"; dtc -q -s -I dtb -O dts -o /tmp/after.dts "$st/boot/tegra194-p2972-0000.dtb"
  cmp /tmp/before.dts /tmp/after.dts
  local u p; u=$(stat -c %s "$dtb"); p=$(stat -c %s "$st/boot/tegra194-p2972-0000.dtb")
  echo "dtb: unpadded $u bytes, padded $p bytes (+$((p-u)))" | tee "$OUT/dtb-padding.txt"
  fdtdump -s "$st/boot/tegra194-p2972-0000.dtb" 2>/dev/null | head -3 || true
  install -m644 "$B/System.map" "$st/boot/System.map-$KREL"
  install -m644 "$B/.config" "$st/boot/config-$KREL"
  local tarflags=(--sort=name --owner=0 --group=0 --numeric-owner --mtime="$KBUILD_BUILD_TIMESTAMP")
  tar "${tarflags[@]}" -C "$st" -cf - boot | zstd -19 -T0 -q -f -o "$OUT/xavier-mainline-$PROFILE-boot-$KREL.tar.zst"
  tar "${tarflags[@]}" -C "$st/root" -cf - lib | zstd -19 -T0 -q -f -o "$OUT/xavier-mainline-$PROFILE-modules-$KREL.tar.zst"
  (cd "$OUT" && sha256sum xavier-mainline-"$PROFILE"-*-"$KREL".tar.zst > SHA256SUMS.kernel)
  du -sh "$st/root/lib/modules/$KREL" "$B" | tee "$OUT/disk-usage.txt"
  ls -l "$OUT"; cat "$OUT/SHA256SUMS.kernel"
}

oot_prep() {
  rm -rf "$O"; mkdir -p "$O"
  # copy without .git metadata (submodule .git files/dirs excluded) so the patched tree is the pure source
  tar -C /work/src/nvidia-kernel-oot --exclude=.git -cf - . | tar -C "$O" -xf -
  "$K/apply-patches.sh" "$O" "$K/patches/oot/series" | tee "$OUT/patches-oot.log"
  [ ! -s "$K/patches/oot/$KMM/series" ] || "$K/apply-patches.sh" "$O" "$K/patches/oot/$KMM/series" | tee -a "$OUT/patches-oot.log"
}

oot_make() {
  # OOT_COMPUTE_ONLY=1: only the compute-stack modules (patches/oot/7.3/0005 gates nvidia-oot; nvdisplay builds just nvidia.ko)
  local compute_args=(); [ "${OOT_COMPUTE_ONLY:-0}" != 1 ] || compute_args=(NV_OOT_COMPUTE_ONLY=y "NV_EXCLUDE_KERNEL_MODULES=nvidia-modeset nvidia-drm")
  local display_args=(); [ "${OOT_DISPLAY:-0}" = 1 ] && display_args=(NV_OOT_DISPLAY_ONLY=y)
  # CONFIG_MEDIA_SUPPORT= (empty on the command line): the kernel has MEDIA_SUPPORT=m, so nvidia-oot would build host/{vi,isp,nvcsi}
  # whose providers (drivers/media/platform/tegra) the headless patch removes -> unresolved camera symbols in modpost.
  # OOT_MAKE_EXTRA: extra make words for triage on a modules_prepare-only tree, e.g.
  #   OOT_MAKE_EXTRA="-k IGNORE_MISSING_MODULE_SYMVERS=1 KBUILD_MODPOST_WARN=1"
  # shellcheck disable=SC2086
  make -C "$O" "$@" ${OOT_MAKE_EXTRA:-} ARCH=arm64 CROSS_COMPILE=$CROSS_COMPILE \
    KERNEL_PATH="$B" KERNEL_HEADERS="$B" KERNEL_OUTPUT="$B" KERNEL_SRC="$S" KBUILD_OUTPUT="$B" \
    CONFIG_TEGRA_HOST1X=y CONFIG_TEGRA_OOT_MODULE=y NV_OOT_BPMP_SKIP_BUILD=y NV_OOT_HEADLESS=y CONFIG_MEDIA_SUPPORT= "${compute_args[@]}" "${display_args[@]}" \
    IGNORE_PREEMPT_RT_PRESENCE=1 IGNORE_CC_MISMATCH=1 \
    CC="${CROSS_COMPILE}gcc -std=gnu17" CXX="${CROSS_COMPILE}g++" HOSTCC=gcc LD="${CROSS_COMPILE}ld.bfd"
}

oot() {
  # OOT_REUSE=1: keep the existing patched OOT tree and only re-run make (incremental after a failed/partial build)
  if [ "${OOT_REUSE:-0}" = 1 ] && [ -d "$O" ]; then echo "OOT_REUSE: reusing $O"; else oot_prep; fi
  # extra patches for this kernel series (API-drift fixes) were applied by oot_prep
  timed oot-modules oot_make modules -j"$JOBS" 2>&1 | tee "$OUT/oot-build.log"; return "${PIPESTATUS[0]}"
}

# dependency closure (OOT modules only) of the compute roots plus the extra roots in "$@", by `modinfo -F depends`; prints the .ko paths
oot_compute_set() {
  local st=$1; shift
  local ko n d seen=" " todo=(nvgpu nvmap nvidia host1x host1x-fence host1x-nvhost nvhwpm nvhost-nvdla governor-pod-scaling "$@"); declare -A path
  while IFS= read -r ko; do n=$(basename "$ko" .ko); path[${n//_/-}]=$ko; done < <(find "$st" -name '*.ko')
  while [ ${#todo[@]} -gt 0 ]; do
    n=${todo[0]}; todo=("${todo[@]:1}")
    case "$seen" in *" $n "*) continue ;; esac
    seen+="$n "; ko=${path[$n]:-}; [ -n "$ko" ] || continue
    echo "$ko"
    for d in $(modinfo -F depends "$ko" | tr , ' '); do todo+=("${d//_/-}"); done
  done
}

# Pack one OOT module set: oot_pack <set dir> <tarball name> <suffix of the depmod report file ("" or -display)>.
# merged tree (kernel modules + this OOT set): depmod it so the OOT tarball carries modules.dep/alias/symbols/softdep that cover
# BOTH sets; extract the kernel modules tarball first and the OOT tarball over it, no depmod needed on the board.
oot_pack() {
  local ct=$1 tarball=$2 sfx=$3
  local tarflags=(--sort=name --owner=0 --group=0 --numeric-owner --mtime="$KBUILD_BUILD_TIMESTAMP")
  local m=/work/tree/abi-$TAG; rm -rf "$m"; mkdir -p "$m"
  zstd -dc "$OUT/xavier-mainline-$PROFILE-modules-$KREL.tar.zst" | tar -C "$m" -xf -
  tar -C "$ct" -cf - lib | tar -C "$m" -xf -
  cat "$B/Module.symvers" $(find "$O" -name Module.symvers) > "$m/all.symvers"
  # ABI check the way the kernel does it at load time: depmod -e -E <all Module.symvers> (CRC + unknown symbols)
  local rc=0; depmod -b "$m" -e -E "$m/all.symvers" "$KREL" > "$OUT/oot-depmod$sfx.txt" 2>&1 || rc=$?
  echo "depmod -e -E (kernel + $tarball): rc=$rc, $(grep -c . "$OUT/oot-depmod$sfx.txt") messages (must be 0)" | tee -a "$OUT/oot-modinfo.txt"
  depmod -b "$m" "$KREL"
  local md=$m/lib/modules/$KREL f
  for f in modules.dep modules.dep.bin modules.alias modules.alias.bin modules.symbols modules.symbols.bin modules.softdep modules.devname; do
    [ -e "$md/$f" ] && { install -D -m644 "$md/$f" "$ct/lib/modules/$KREL/$f"; }
  done
  tar "${tarflags[@]}" -C "$ct" -cf - lib | zstd -19 -T0 -q -f -o "$OUT/$tarball"
  rm -rf "$m"
}

# Tarballs: "oot-modules" = compute set (E3: what CUDA needs; no tegra-drm/nvidia-drm/nvidia-modeset, no camera/CAN/T234 modules
# that could autoload by DT compatible); "oot-modules-all" = everything that built (all OOT modules, for reference);
# OOT_DISPLAY=1 adds "oot-modules-display" = compute set + tegra-drm (display + render node on the OOT host1x, E4) + its closure and the
# tegra_wmark devfreq governor that the engine drivers of tegra-drm need (MODULE_SOFTDEP, not in `depends`). Extract kernel modules, then it.
ootpackage() {
  local st=/work/tree/oot-stage-$TAG ct=/work/tree/oot-stage-compute-$TAG dt=/work/tree/oot-stage-display-$TAG; rm -rf "$st" "$ct" "$dt"; mkdir -p "$st" "$ct"
  [ "${OOT_DISPLAY:-0}" != 1 ] || [ "${OOT_COMPUTE_ONLY:-0}" != 1 ] || { echo "OOT_DISPLAY=1 needs the full OOT build (OOT_COMPUTE_ONLY unset)" >&2; return 2; }
  oot_make modules_install -j"$JOBS" MODLIB="$st/lib/modules/$KREL" INSTALL_MOD_PATH="$st" INSTALL_MOD_STRIP=1 > "$OUT/oot-install.log" 2>&1
  find "$st" -name '*.ko' | sort > "$OUT/oot-modules.list"
  local ko; while IFS= read -r ko; do install -D -m644 "$ko" "$ct/${ko#"$st"/}"; done < <(oot_compute_set "$st")
  find "$ct" -name '*.ko' | sort > "$OUT/oot-modules-compute.list"
  : > "$OUT/oot-modinfo.txt"
  oot_pack "$ct" "xavier-mainline-$PROFILE-oot-modules-$KREL.tar.zst" ""
  if [ "${OOT_DISPLAY:-0}" = 1 ]; then
    mkdir -p "$dt"
    while IFS= read -r ko; do install -D -m644 "$ko" "$dt/${ko#"$st"/}"; done < <(oot_compute_set "$st" tegra-drm tegra-wmark)
    find "$dt" -name 'tegra-drm.ko' | grep -q . || { echo "OOT_DISPLAY=1: tegra-drm.ko did not build/install" >&2; return 1; }
    find "$dt" -name 'tegra_wmark.ko' | grep -q . || { echo "OOT_DISPLAY=1: tegra_wmark.ko did not build/install" >&2; return 1; }
    find "$dt" -name '*.ko' | sort > "$OUT/oot-modules-display.list"
    oot_pack "$dt" "xavier-mainline-$PROFILE-oot-modules-display-$KREL.tar.zst" "-display"
  fi
  local tarflags=(--sort=name --owner=0 --group=0 --numeric-owner --mtime="$KBUILD_BUILD_TIMESTAMP")
  tar "${tarflags[@]}" -C "$st" -cf - lib | zstd -19 -T0 -q -f -o "$OUT/xavier-mainline-$PROFILE-oot-modules-all-$KREL.tar.zst"
  (cd "$OUT" && sha256sum xavier-mainline-"$PROFILE"-oot-modules-*"$KREL".tar.zst > SHA256SUMS.oot)
  "$K/check-modules.sh" "$B" "$st/lib/modules/$KREL" "$KREL" | tee -a "$OUT/oot-modinfo.txt"
}

case ${1:-all} in
  prep) prep ;; config) prep; config ;; prepare) prep; config; prepare ;; dtb) prep; config; dtb ;; dla-dtb) dla_dtb ;; kernel) kernel ;; package) package ;;
  objects) prep; config; prepare; objects ;;
  oot) oot ;; ootpackage) ootpackage ;;
  all) prep; config; [ -n "${CONFIG_ONLY:-}" ] && exit 0; kernel; package ;;
  *) echo "usage: $0 prep|config|prepare|dtb|dla-dtb|objects|kernel|package|oot|ootpackage|all" >&2; exit 2 ;;
esac
