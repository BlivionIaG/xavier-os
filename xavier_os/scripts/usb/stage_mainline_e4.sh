#!/usr/bin/env bash
# stage_mainline_e4.sh - stage rung E4 (report 24): the GPU-driver mainline kernel 6.18.63-xavier1-gpu WITH the out-of-tree tegra-drm (display +
# DRM render node on the OOT host1x) next to nvgpu/nvmap, and the R36.5.2 userland: HDMI desktop AND CUDA on one boot (label arch-mainline-L4).
# Runs ON THE BOARD (booted `primary`, the stock kernel), as root; the NVMe APP partition is the running root, so /boot/omarchy/... and
# /usr/lib/modules/... are plain paths. Nothing here touches extlinux.conf (apply_extlinux_label.sh add --target mainline-l4 does), /boot/Image,
# /boot/initrd, UEFI variables, partitions or the primary entry's userland. Successor of stage_mainline_e3.sh: same kernel Image/DTB/modules
# (same sha256), the OOT tarball is the "display" set (compute set + tegra-drm + tegra_wmark), the loader also loads tegra-drm.
#
#   stage_mainline_e4.sh status [--root DIR]    read only: tarball sha256, staged files, modules, packages, overlay, label
#   stage_mainline_e4.sh stage  [--dir DIR]     verify the three tarballs in DIR (default /tmp/e4), then
#                                                 1. /boot/omarchy/mainline-6.18.63-gpu/{Image-6.18.63-xavier1-gpu,tegra194-p2972-0000.dtb}
#                                                    (the E3 files: Image and padded DTB sha256-pinned; a different existing file is refused, an identical one kept)
#                                                 2. /usr/lib/modules/6.18.63-xavier1-gpu: kernel modules tarball FIRST, OOT display tarball over it (its merged
#                                                    modules.* replace the kernel-only ones; no depmod needed); modules.dep sha256, file count and every
#                                                    modules.dep path checked; /lib -> usr/lib never replaced. An E3 module dir (other modules.dep) needs --replace.
#   stage_mainline_e4.sh unstage                remove exactly what `stage` wrote (refused while running that kernel unless --force)
#   stage_mainline_e4.sh pkgs   [--pkgdir DIR] [--compat 12.6|12.9|both|none]
#                                               pacman -U the R36 userland from a local directory (default /tmp/e4/pkgs; sha256-pinned below):
#                                               l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select (1.1.0: GPU cap)
#                                               [+ cuda-compat-12-6 / -12-9]. An installed xavier-userland-select 1.0.0 (E3) is upgraded in place.
#   stage_mainline_e4.sh unpkgs [--force]       pacman -R those packages (refused while running a *-gpu kernel unless --force)
#   stage_mainline_e4.sh config [--root DIR] [--replace]
#                                               L4 overlay: usr/local/sbin/xavier-gpu-load (ordered loader incl. tegra-drm with a skip_engines fallback),
#                                               xavier-gpu-load.service (ConditionKernelVersion=*-gpu, enabled, ordered before the display manager),
#                                               etc/xavier/gpu.conf (GPU_AUTOLOAD=no GPU_DISPLAY=yes ...; user-editable, created once),
#                                               usr/local/sbin/xavier-nvrm-backend (drm|nvhost: which libnvrm_host1x backend CUDA uses).
#                                               usr/local/sbin/xavier-dockerd + etc/systemd/system/docker.service.d/10-xavier-dockerd.conf (report 27): docker.service starts dockerd
#                                               with --firewall-backend=nftables (+ ip_forward=1) when the kernel has nf_tables/nft_masq but no xt_MASQUERADE (all xavier mainline kernels).
#                                               Takes over an E3 overlay (stage_mainline_e3.sh config) and removes its sddm drop-in (that one would
#                                               stop the display manager on every *-gpu boot).
#   stage_mainline_e4.sh unconfig [--root DIR]  remove exactly what `config` wrote (also the backend rule when present)
#   stage_mainline_e4.sh autoload on|off        GPU_AUTOLOAD in /etc/xavier/gpu.conf (default off: the first boot loads the modules by hand)
#   stage_mainline_e4.sh display on|off         GPU_DISPLAY in /etc/xavier/gpu.conf (default on: the loader also loads tegra-drm)
#   stage_mainline_e4.sh docker on|off          enable/disable docker.socket (socket activation; the config overlay's xavier-dockerd picks the firewall backend, report 27)
#   stage_mainline_e4.sh print loader|unit|conf|backend|rule|dockerd|dropin   show one payload (no root needed)
# Options: --dir DIR  --pkgdir DIR  --compat V  --root DIR (an already mounted rootfs tree; fixtures)  --replace  --force  --dry-run  -h
#          --build xavier1|xavier2|xavier3|xavier4|xavier4k|xavier73  which kernel build stage/unstage/status act on (default xavier1 = 6.18.63-xavier1-gpu, label L4; xavier2 = 6.18.63-xavier2-gpu; xavier3 =
#                                    6.18.63-xavier3-gpu (report 30 sec 8); xavier73 = 7.3.6-xavier1-gpu: own /boot/omarchy dir, own modules dir, own tarballs; the other builds are never touched). Same as env E4_BUILD.
# Env: KREL SHA_BOOT SHA_MODS SHA_OOT SHA_IMAGE SHA_DTB SHA_DEP (override an entry of the chosen build) KDIR_REL, E4_PKG_PINS (file with "sha256  name" lines instead of the built-in pins).
#
# The sha256 of the tarballs come from SHA256SUMS.kernel / SHA256SUMS.oot next to them (the build's own files, see sums_sha below); option --sums FILE adds more.
# xavier1 boot/modules = the E3 kernel build (unchanged); the display OOT set carries the patch series incl. 0200 nvhost-ctrl, 0300/0301 tegra-drm.
# Why the overlay carries no `options ...` in /etc/modprobe.d: that file would also apply on the stock kernel (whose nvgpu has no devfreq_timer, whose
# tegra-drm has no skip_engines) and the primary entry's modprobe would then fail. The loader passes the arguments on its own command line.
# Idempotent: a second run changes nothing. --dry-run prints every write and changes nothing (needs no root).
set -euo pipefail

PROG=stage_mainline_e4.sh
BUILD=${E4_BUILD:-xavier1}
# Per-build pins. xavier1 = the E3/E4 kernel (label L4, DEFAULT); xavier2 = the stabilization kernel (report 28, label L5). Chosen by --build (or env E4_BUILD) AFTER the
# argument parse; every pin can still be overridden from the environment. The two builds use different KREL, module directories and /boot directories, so staging one
# never touches the other (that is the rollback: L4 keeps /boot/omarchy/mainline-6.18.63-gpu and /usr/lib/modules/6.18.63-xavier1-gpu).
pick_build() {
  SHA_BOOT=${SHA_BOOT:-} SHA_MODS=${SHA_MODS:-} SHA_OOT=${SHA_OOT:-}   # optional overrides; default: the SHA256SUMS.kernel / .oot entry of the tarball
  SHA_IMAGE=${SHA_IMAGE:-} SHA_DTB=${SHA_DTB:-} SHA_DEP=${SHA_DEP:-}   # optional pins; default: derived from the verified tarballs (derive_pins)
  case $BUILD in
    xavier1)
      : "${KREL:=6.18.63-xavier1-gpu}"
      : "${KDIR_REL:=boot/omarchy/mainline-6.18.63-gpu}" ;;
    xavier2)
      : "${KREL:=6.18.63-xavier2-gpu}"
      : "${KDIR_REL:=boot/omarchy/mainline-6.18.63-xavier2-gpu}" ;;
    xavier3)
      : "${KREL:=6.18.63-xavier3-gpu}"
      : "${KDIR_REL:=boot/omarchy/mainline-6.18.63-xavier3-gpu}" ;;
    xavier4)
      : "${KREL:=6.18.63-xavier4-gpu}"
      : "${KDIR_REL:=boot/omarchy/mainline-6.18.63-xavier4-gpu}" ;;
    xavier4k)
      : "${KREL:=6.18.63-xavier4k-gpu}"
      : "${KDIR_REL:=boot/omarchy/mainline-6.18.63-xavier4k-gpu}" ;;
    xavier73)
      : "${KREL:=7.3.6-xavier1-gpu}"
      : "${KDIR_REL:=boot/omarchy/mainline-7.3.6-gpu}" ;;
    *) die "--build $BUILD: expected xavier1 (L4), xavier2, xavier3, xavier4, xavier4k or xavier73" ;;
  esac
  TAR_BOOT=xavier-mainline-gpu-boot-$KREL.tar.zst
  TAR_MODS=xavier-mainline-gpu-modules-$KREL.tar.zst
  TAR_OOT=xavier-mainline-gpu-oot-modules-display-$KREL.tar.zst
}
DIR=/tmp/e4 PKGDIR= COMPAT=none ROOT= REPLACE=0 FORCE=0 DRY=0 PRINT_ARG= ARG2=
SUMS=()

# R36 userland packages built by xavier_os/packages/l4t-r36 (pacman -U needs the exact files). name-version-release-arch.pkg.tar.zst
PKG_PINS=(
  "807a00d47c94d10d20a373dd05a03d2f67d6f89d22ae3830760d953840c9d651  l4t-r36-core-36.5.2-1-aarch64.pkg.tar.zst"
  "3d94a25314ca4ce3655074311e7cdfb81b10ba661d44c4a701a47f8a15f466a3  l4t-r36-cuda-36.5.2-1-aarch64.pkg.tar.zst"
  "81d189d7938846b6e83101c25f37f3f65b2a6dfb51e133839a8d766f2185414a  l4t-r36-3d-core-36.5.2-1-aarch64.pkg.tar.zst"
  "1eed5b8116b70560c96b561a8eded033f35837c1a7cc83460d525b67c6f936ee  l4t-r36-jetson-cuda-runtime-36.5.2-1-aarch64.pkg.tar.zst"
  "0e7a905224f98ba3b2eb72019905f2e8d57ac291144bef25588b72cb36fb4ab1  xavier-userland-select-1.1.0-1-aarch64.pkg.tar.zst"
  "aa5faf6804f763701f6479b4bc79798146985f8d2b3cd39c64d5c91822ab378c  cuda-compat-12-6-12.6.36890662-1-aarch64.pkg.tar.zst"
  "b4e7b9343dd5897969c036e0a35675adc2476319843a73fe29e2d6f58b6e3a25  cuda-compat-12-9-12.9.40580548-1-aarch64.pkg.tar.zst"
)

die() { echo "$PROG: $*" >&2; exit 1; }
say() { echo "$PROG: $*"; }
act() { if ((DRY)); then say "[dry-run] $*"; else "$@"; fi; }

cmd=${1:-}
[[ -n $cmd ]] || { sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift
while (($#)); do
  case $1 in
    --dir) (($# >= 2)) || die "--dir needs a directory"; DIR=${2%/}; shift 2 ;;
    --sums) (($# >= 2)) || die "--sums needs a sha256sum-format file"; SUMS+=("$2"); shift 2 ;;
    --pkgdir) (($# >= 2)) || die "--pkgdir needs a directory"; PKGDIR=${2%/}; shift 2 ;;
    --compat) (($# >= 2)) || die "--compat needs 12.6|12.9|both|none"; COMPAT=$2; shift 2 ;;
    --build) (($# >= 2)) || die "--build needs xavier1|xavier2|xavier3|xavier4|xavier4k|xavier73"; BUILD=$2; shift 2 ;;
    --root) (($# >= 2)) || die "--root needs a mounted rootfs directory"; ROOT=${2%/}; shift 2 ;;
    --replace) REPLACE=1; shift ;;
    --force) FORCE=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h | --help) sed -n '2,45p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    loader | unit | conf | backend | rule | dockerd | dropin | on | off) if [[ $cmd == print ]]; then PRINT_ARG=$1; else ARG2=$1; fi; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done
case $COMPAT in none | 12.6 | 12.9 | both) ;; *) die "--compat $COMPAT: expected none, 12.6, 12.9 or both" ;; esac
pick_build
[[ -n $PKGDIR ]] || PKGDIR=$DIR/pkgs
((EUID == 0)) || ((DRY)) || [[ $cmd == status || $cmd == print ]] || die "run as root (sudo)"

KDIR=$ROOT/$KDIR_REL
MODS=$ROOT/usr/lib/modules
DEST=$MODS/$KREL
WORK= MADE_MODS=0
cleanup() {
  if ((MADE_MODS)) && [[ -d $DEST ]]; then say "ROLLBACK: removing the incomplete $DEST"; rm -rf -- "$DEST"; fi
  [[ -z $WORK ]] || rm -rf "$WORK"
}
trap cleanup EXIT

sha() { sha256sum "$1" | cut -d' ' -f1; }
zstd_dc() { command -v zstd >/dev/null 2>&1 || die "zstd not installed (pacman -S zstd)"; zstd -dc <"$1"; }
running_gpu_kernel() { [[ -z $ROOT && $(uname -r) == "$KREL" ]]; }
# sha256 of the artifacts: SHA256SUMS.kernel / SHA256SUMS.oot in <DIR> as written by xavier_os/kernel-mainline/container-build.sh (sha256sum -c
# format), or the files named with --sums FILE (repeatable). Env SHA_BOOT/SHA_MODS/SHA_OOT override one entry. A missing sums file or entry stops
# the run. SHA_IMAGE / SHA_DTB / SHA_DEP (Image, padded DTB and merged modules.dep) are not in those files: they are derived from the verified
# tarballs (the same bytes), unless the env pins them.
sums_sha() { # NAME -> its sha256 from the sums files (first hit); rc 1 when there is none
  local f s
  for f in ${SUMS[@]+"${SUMS[@]}"} "$DIR/SHA256SUMS.kernel" "$DIR/SHA256SUMS.oot"; do
    [[ -f $f ]] || continue
    s=$(awk -v n="$1" '{ sub(/^\*/, "", $2); if ($2 == n) { print $1; exit } }' "$f")
    [[ -n $s ]] && { printf '%s' "$s"; return 0; }
  done
  return 1
}
tar_sha() { local v=${!2:-}; [[ -n $v ]] || v=$(sums_sha "$1" || true); printf '%s' "$v"; }   # $1 file name, $2 name of the SHA_* override variable
verdict() { # FILE PIN OK-TEXT BAD-TEXT
  [[ -n $2 ]] || { echo "unknown (no sums entry / artifact to take the sha256 from)"; return 0; }
  [[ $(sha "$1") == "$2" ]] && echo "$3" || echo "$4"
}
derive_pins() {
  local t
  if [[ -z $SHA_IMAGE || -z $SHA_DTB ]] && [[ -f $DIR/$TAR_BOOT ]]; then
    t=$(mktemp -d /tmp/pins-e4.XXXXXX)
    zstd_dc "$DIR/$TAR_BOOT" | tar -xf - -C "$t" "boot/Image-$KREL" boot/tegra194-p2972-0000.dtb
    [[ -n $SHA_IMAGE ]] || SHA_IMAGE=$(sha "$t/boot/Image-$KREL")
    [[ -n $SHA_DTB ]] || SHA_DTB=$(sha "$t/boot/tegra194-p2972-0000.dtb")
    rm -rf "$t"
  fi
  if [[ -z $SHA_DEP && -f $DIR/$TAR_OOT ]]; then
    SHA_DEP=$(zstd_dc "$DIR/$TAR_OOT" | tar -xOf - "lib/modules/$KREL/modules.dep" | sha256sum | cut -d' ' -f1)
  fi
}

check_tarballs() {
  local f exp
  for f in "$TAR_BOOT:SHA_BOOT" "$TAR_MODS:SHA_MODS" "$TAR_OOT:SHA_OOT"; do
    exp=$(tar_sha "${f%%:*}" "${f#*:}"); f=${f%%:*}
    [[ -f $DIR/$f ]] || die "$DIR/$f missing (copy it from the build output, next to its SHA256SUMS.kernel / SHA256SUMS.oot)"
    [[ -n $exp ]] || die "no sha256 for $f: put the build's SHA256SUMS.kernel / SHA256SUMS.oot in $DIR or pass --sums FILE (or set SHA_BOOT/SHA_MODS/SHA_OOT)"
    [[ $(sha "$DIR/$f") == "$exp" ]] || die "$DIR/$f: sha256 mismatch (expected $exp)"
    say "sha256 OK $f"
  done
}

# ---- 1. kernel Image + padded DTB -> /boot/omarchy/mainline-6.18.63-gpu (identical to E3) -----------------------------------------------------
stage_app() {
  local d=$WORK/boot f src dst want
  mkdir -p "$d"
  zstd_dc "$DIR/$TAR_BOOT" | tar -xf - -C "$d" "boot/Image-$KREL" boot/tegra194-p2972-0000.dtb
  [[ $(sha "$d/boot/Image-$KREL") == "$SHA_IMAGE" ]] || die "Image-$KREL inside $TAR_BOOT: sha256 is not the pinned $SHA_IMAGE"
  [[ $(sha "$d/boot/tegra194-p2972-0000.dtb") == "$SHA_DTB" ]] || die "padded DTB inside $TAR_BOOT: sha256 is not the pinned $SHA_DTB"
  for f in "Image-$KREL" tegra194-p2972-0000.dtb; do
    src=$d/boot/$f dst=$KDIR/$f
    if [[ -e $dst ]]; then
      cmp -s "$src" "$dst" && { say "keep $KDIR_REL/$f (identical)"; continue; }
      die "$dst exists and differs: not overwriting"
    fi
    if ((DRY)); then say "[dry-run] write $KDIR_REL/$f ($(stat -c %s "$src") B)"; continue; fi
    mkdir -p "$KDIR"
    cp -- "$src" "$dst.part"
    sync "$dst.part" 2>/dev/null || sync
    mv -- "$dst.part" "$dst"
    chmod 0644 "$dst"
  done
  ((DRY)) && return 0
  sync
  [[ -n $ROOT ]] || echo 3 >/proc/sys/vm/drop_caches   # the read-back below must come from the NVMe, not the page cache
  for f in "Image-$KREL" tegra194-p2972-0000.dtb; do
    want=$([[ $f == Image-* ]] && echo "$SHA_IMAGE" || echo "$SHA_DTB")
    [[ $(sha "$KDIR/$f") == "$want" ]] || die "read-back of $KDIR/$f differs from the pinned sha256"
  done
  say "APP: $(sha256sum "$KDIR/Image-$KREL" "$KDIR/tegra194-p2972-0000.dtb" | tr '\n' ' ')"
}

# ---- 2. modules: kernel tarball, then the OOT display tarball over it -------------------------------------------------------------------------
OOT_MODULES=(updates/nvgpu.ko updates/drivers/video/tegra/nvmap/nvmap.ko updates/drivers/gpu/host1x/host1x.ko updates/opensrc-disp/nvidia.ko
  updates/drivers/gpu/drm/tegra/tegra-drm.ko updates/drivers/devfreq/tegra_wmark.ko)
stage_modules() {
  local n_union n_fs f bad=0
  [[ -d $MODS ]] || die "$MODS missing: not the Arch rootfs"
  if [[ -e $ROOT/lib || -L $ROOT/lib ]]; then
    [[ -L $ROOT/lib && $(readlink "$ROOT/lib") == usr/lib ]] || die "$ROOT/lib is not the usr/lib symlink (merged-usr rootfs expected)"
  fi
  { zstd_dc "$DIR/$TAR_MODS" | tar -tf -; zstd_dc "$DIR/$TAR_OOT" | tar -tf -; } | grep -v '/$' | sort -u >"$WORK/modules.union"
  n_union=$(wc -l <"$WORK/modules.union")
  if [[ -d $DEST ]]; then
    n_fs=$(find "$DEST" ! -type d | wc -l)
    if [[ -f $DEST/modules.dep && $(sha "$DEST/modules.dep") == "$SHA_DEP" && $n_fs == "$n_union" ]]; then
      say "keep $DEST (merged modules.dep $SHA_DEP, $n_fs files)"
    elif ((REPLACE)); then
      running_gpu_kernel && die "--replace refused: $KREL is the running kernel"
      say "--replace: removing $DEST"; act rm -rf -- "$DEST"
    else die "$DEST exists with a different modules.dep or file count (an E3 module dir? --replace to overwrite)"; fi
  fi
  if [[ ! -d $DEST ]]; then
    if ((DRY)); then
      say "[dry-run] extract $TAR_MODS then $TAR_OOT (over it) into $DEST: $n_union files"
      return 0
    fi
    MADE_MODS=1
    # strip "lib/": extracts into <root>/usr/lib/modules/<krel>; the /lib -> usr/lib symlink is never replaced. ORDER MATTERS: the OOT
    # tarball overwrites modules.alias/.dep/.symbols/.devname/.softdep (+ .bin) with the merged set generated over kernel + OOT modules.
    zstd_dc "$DIR/$TAR_MODS" | tar -xpf - -C "$ROOT/usr/lib" --strip-components=1 "lib/modules/$KREL"
    zstd_dc "$DIR/$TAR_OOT" | tar -xpf - -C "$ROOT/usr/lib" --strip-components=1 --overwrite "lib/modules/$KREL"
    sync
  fi
  ((DRY)) && return 0
  n_fs=$(find "$DEST" ! -type d | wc -l)
  [[ $n_fs == "$n_union" ]] || die "file count differs: tarballs $n_union, $DEST $n_fs"
  [[ $(sha "$DEST/modules.dep") == "$SHA_DEP" ]] || die "modules.dep is not the merged (kernel + OOT display) one $SHA_DEP: the tarballs were applied in the wrong order?"
  while IFS= read -r f; do
    [[ -f $DEST/${f%%:*} ]] || { echo "missing: ${f%%:*}"; bad=1; }
  done < <(cut -d: -f1 "$DEST/modules.dep")
  ((bad == 0)) || die "modules.dep lists files that are not there"
  for f in "${OOT_MODULES[@]}"; do
    [[ -f $DEST/$f ]] || die "OOT module missing: $f"
  done
  MADE_MODS=0
  if command -v modinfo >/dev/null 2>&1 && [[ -z $ROOT || -L $ROOT/lib ]]; then
    say "modinfo vermagic tegra_drm: $(modinfo -b "${ROOT:-/}" -k "$KREL" -F vermagic tegra_drm 2>&1 | head -1)"
  fi
  say "modules: $DEST has $n_fs files, merged modules.dep $SHA_DEP, every modules.dep path exists; /lib -> usr/lib intact; module dirs: $(ls "$MODS" | tr '\n' ' ')"
}

cmd_stage() {
  check_tarballs
  derive_pins
  WORK=$(mktemp -d /tmp/stage-e4.XXXXXX)
  stage_modules      # first: it is the check that can fail on the filesystem; the APP files are small and idempotent
  stage_app
  say "done. Next: pkgs (R36 userland + GPU cap), config (overlay), then apply_extlinux_label.sh add --target mainline-l4 --partuuid <NVMe root PARTUUID> --dry-run (remove L3 first if it is in the file)"
}

cmd_unstage() {
  local f
  running_gpu_kernel && ((!FORCE)) && die "refusing: the running kernel is $KREL (--force)"
  for f in "Image-$KREL" tegra194-p2972-0000.dtb; do act rm -f -- "$KDIR/$f" "$KDIR/$f.part"; done
  if ((DRY)); then say "[dry-run] rmdir $KDIR if empty"; else rmdir "$KDIR" 2>/dev/null && say "removed $KDIR" || true; fi
  [[ -n $KREL && $KREL != */* ]] || die "bad KREL '$KREL'"
  act rm -rf -- "${DEST:?}"
  ((DRY)) || sync
  say "removed $DEST; remaining module dirs: $(ls "$MODS" 2>/dev/null | tr '\n' ' ')"
}

# ---- 3. R36 userland packages -----------------------------------------------------------------------------------------------------------
pin_lines() { if [[ -n ${E4_PKG_PINS:-} ]]; then cat "$E4_PKG_PINS"; else printf '%s\n' "${PKG_PINS[@]}"; fi; }

pkg_files() { # prints the package files to install (name of the file in $PKGDIR), verifying sha256 against the pins
  local want=(l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select) n line sum file found
  case $COMPAT in 12.6) want+=(cuda-compat-12-6) ;; 12.9) want+=(cuda-compat-12-9) ;; both) want+=(cuda-compat-12-6 cuda-compat-12-9) ;; esac
  for n in "${want[@]}"; do
    found=
    while read -r sum file; do
      [[ -n ${file:-} && $file == "$n"-[0-9]*.pkg.tar.zst ]] || continue
      [[ $sum != __* ]] || die "the sha256 pin of $n is not set in this script (build the package: report 24)"
      found=$file
      [[ -f $PKGDIR/$file ]] || die "$PKGDIR/$file missing (build: xavier_os/scripts/build_packages.sh build l4t-r36/...; scp the files)"
      [[ $(sha "$PKGDIR/$file") == "$sum" ]] || die "$PKGDIR/$file: sha256 mismatch (pinned $sum)"
    done < <(pin_lines)
    [[ -n $found ]] || die "no sha256 pin for package $n (E4_PKG_PINS / PKG_PINS)"
    echo "$found"
  done
}

pacman_cmd() {
  PACMAN=(pacman)
  [[ -z $ROOT ]] || PACMAN=(pacman --root "$ROOT" --dbpath "$ROOT/var/lib/pacman" --cachedir "$ROOT/var/cache/pacman/pkg")
}

cmd_pkgs() {
  local f files=() n
  command -v pacman >/dev/null 2>&1 || die "no pacman: run this on the Arch rootfs"
  pacman_cmd
  while IFS= read -r f; do files+=("$PKGDIR/$f"); say "sha256 OK $f"; done < <(pkg_files)
  if [[ -z $ROOT ]]; then
    for n in l4t-core l4t-cuda l4t-3d-core l4t-firmware; do
      pacman -Qq "$n" >/dev/null 2>&1 || say "WARNING: $n (the R35 userland of the primary entry) is not installed; E4 needs only l4t-firmware, but primary needs all four"
    done
  fi
  if ((DRY)); then say "[dry-run] ${PACMAN[*]} -U --noconfirm --needed ${files[@]##*/}"; return 0; fi
  "${PACMAN[@]}" -U --noconfirm --needed --noprogressbar "${files[@]}"
  if [[ -z $ROOT ]]; then
    say "installed. selector here ($(uname -r)): $(xavier-userland-select print 2>/dev/null || echo '?'); would choose on $KREL: $(XAVIER_UNAME_R=$KREL XAVIER_CMDLINE=/dev/null xavier-userland-select print 2>/dev/null || echo '?')"
    say "GPU cap here: $(xavier-gpu-cap status 2>&1 | grep -E '^(kernel|config)' | tr '\n' ' ')"
  fi
  say "primary is unchanged: the R36 libs are in $ROOT/usr/lib/aarch64-linux-gnu/nvidia only, no ld.so.conf.d entry points there until a *-gpu boot, the GPU cap only acts on a *-gpu kernel"
}

cmd_unpkgs() {
  local n rm=()
  command -v pacman >/dev/null 2>&1 || die "no pacman"
  pacman_cmd
  if [[ -z $ROOT && $(uname -r) == *-gpu ]] && ((!FORCE)); then die "refusing: the running kernel $(uname -r) uses the R36 userland (--force)"; fi
  for n in cuda-compat-12-9 cuda-compat-12-6 l4t-r36-jetson-cuda-runtime l4t-r36-cuda l4t-r36-3d-core l4t-r36-core xavier-userland-select; do
    "${PACMAN[@]}" -Qq "$n" >/dev/null 2>&1 && rm+=("$n")
  done
  ((${#rm[@]})) || { say "no R36 package installed"; return 0; }
  if ((DRY)); then say "[dry-run] ${PACMAN[*]} -R --noconfirm ${rm[*]}"; return 0; fi
  for n in "${rm[@]}"; do "${PACMAN[@]}" -R --noconfirm "$n"; done
}

# ---- 4. overlay (every file carries MARK) -----------------------------------------------------------------------------------------------------
MARK='managed by stage_mainline_e4.sh config'
MARK_E3='managed by stage_mainline_e3.sh config'

gen_loader() {
  cat <<'EOS'
#!/bin/bash
# managed by stage_mainline_e4.sh config
# xavier-gpu-load - load the out-of-tree Tegra GPU + display stack of the *-gpu mainline kernel (E4, report 24), in this order:
#   host1x; host1x-fence; host1x-nvhost (+ /dev/nvhost-ctrl); nvmap (+nvsciipc); nvgpu (+mc-utils, governor_pod_scaling); then, GPU_DISPLAY=yes,
#   tegra_wmark and tegra-drm (display + DRM render node on the same OOT host1x). The GPU part comes first: CUDA is proven on this order (E3b) before
#   tegra-drm, whose video-engine probes never ran on T194, is tried.
#   xavier-gpu-load load      all of it
#   xavier-gpu-load gpu       only host1x/nvmap/nvgpu (no tegra-drm)
#   xavier-gpu-load display   only tegra-drm (host1x must be loaded): tries `skip_engines` levels GPU_DRM_LEVELS (default "0 1 2") until /dev/dri/renderD* exists
#   xavier-gpu-load unload    rmmod in reverse order (experiment aid; a failing nvgpu unload can hang the board: prefer a reboot)
#   xavier-gpu-load status    lsmod, nodes, devfreq, drm; changes nothing
#   xavier-gpu-load auto      what xavier-gpu-load.service runs: `load` only when GPU_AUTOLOAD=yes
# Config /etc/xavier/gpu.conf: GPU_AUTOLOAD=no|yes GPU_DISPLAY=yes|no GPU_NVGPU_ARGS="devfreq_timer=delayed" GPU_NVMAP_ARGS="" GPU_TEGRA_DRM_ARGS=""
#   GPU_DRM_LEVELS="0 1 2" (skip_engines values to try in order) GPU_DRM_WAIT=40 (seconds to wait for the render node per level)
# Explicit `modprobe NAME` ignores `modprobe.blacklist=` (which the L4 cmdline uses to stop udev/modules-load from autoloading the stack).
# Only acts on a kernel whose release ends in -gpu; the stock kernel's own nvgpu is never touched by this script.
# Exit status: nvgpu part failed -> that modprobe's status; tegra-drm never came up -> 3 (CUDA still works through /dev/nvhost-ctrl).
set -u
CONF=${XAVIER_GPU_CONF:-/etc/xavier/gpu.conf}   # (XAVIER_GPU_CONF, XAVIER_DEVDIR, XAVIER_DRIDIR, XAVIER_RUNDIR, XAVIER_FWPARAM: test hooks)
DEVD=${XAVIER_DEVDIR:-/dev}
DRID=${XAVIER_DRIDIR:-$DEVD/dri}
RUND=${XAVIER_RUNDIR:-/run/xavier}
FWPARAM=${XAVIER_FWPARAM:-/sys/module/firmware_class/parameters/path}   # test hook; report 22: the loader's first search path must hold no symlink
GPU_AUTOLOAD=no GPU_DISPLAY=yes GPU_NVGPU_ARGS="devfreq_timer=delayed" GPU_NVMAP_ARGS="" GPU_TEGRA_DRM_ARGS="" GPU_DRM_LEVELS="0 1 2" GPU_DRM_WAIT=40
# shellcheck disable=SC1090
[ ! -r "$CONF" ] || . "$CONF"
say() { echo "xavier-gpu-load: $*"; }
case "$(uname -r)" in *-gpu) ;; *) say "kernel $(uname -r) is not a *-gpu kernel: nothing to do"; exit 0 ;; esac

step() { # step MODPROBE-ARGS...
  local rc
  say "modprobe -v $*"
  modprobe -v "$@"; rc=$?
  if [ "$rc" -ne 0 ]; then
    say "FAILED (exit $rc): modprobe $*"; dmesg | tail -n 60 >&2; exit "$rc"
  fi
}
nodes() { ls -l "$DEVD/nvmap" "$DEVD/host1x-fence" "$DEVD/nvhost-ctrl" "$DEVD/nvgpu/igpu0/ctrl" "$DEVD/nvgpu/igpu0/as" "$DEVD/nvgpu/igpu0/tsg" "$DEVD/nvgpu/igpu0/channel" "$DRID" 2>&1 || true; }
drm_ready() { ls "$DRID"/renderD* >/dev/null 2>&1; }
drm_log() { dmesg | grep -iE 'tegra|host1x|drm|vic|nvdec|nvenc|nvjpg|dpaux|sor|hdmi|display|devfreq|wmark' | tail -n 50 >&2; }
do_gpu() {
  local i
  # report 22: firmware reads fail with -40 (symlink budget) unless the first search path has no symlink (/lib -> usr/lib)
  echo /usr/lib/firmware >"$FWPARAM" 2>/dev/null || say "WARNING: could not set $FWPARAM (firmware loads may fail with -40)"
  say "firmware_class.path = $(cat "$FWPARAM" 2>&1)"
  step host1x
  step host1x-fence
  step host1x-nvhost
  # shellcheck disable=SC2086
  step nvmap $GPU_NVMAP_ARGS
  # shellcheck disable=SC2086
  step nvgpu $GPU_NVGPU_ARGS
  for i in $(seq 1 30); do [ -c "$DEVD/nvgpu/igpu0/ctrl" ] && [ -c "$DEVD/nvmap" ] && [ -c "$DEVD/nvhost-ctrl" ] && break; sleep 1; done
  nodes
  [ -c "$DEVD/nvgpu/igpu0/ctrl" ] || { say "no $DEVD/nvgpu/igpu0/ctrl after 30 s"; dmesg | tail -n 60 >&2; exit 1; }
  say "GPU stack loaded"
}
do_display() {
  local lvl args i
  [ "$GPU_DISPLAY" = yes ] || { say "GPU_DISPLAY=$GPU_DISPLAY in $CONF: tegra-drm not loaded"; return 0; }
  lsmod | awk '{print $1}' | grep -qx host1x || { say "host1x is not loaded: run '$0 gpu' first"; return 1; }
  # the engine drivers of tegra-drm use the tegra_wmark devfreq governor (MODULE_SOFTDEP pre: tegra_wmark); load it explicitly as well
  step tegra_wmark
  for lvl in $GPU_DRM_LEVELS; do
    args=""; [ "$lvl" = 0 ] || args="skip_engines=$lvl"
    say "tegra-drm level $lvl: modprobe -v tegra-drm $args $GPU_TEGRA_DRM_ARGS"
    # shellcheck disable=SC2086
    if modprobe -v tegra-drm $args $GPU_TEGRA_DRM_ARGS; then
      for i in $(seq 1 "$GPU_DRM_WAIT"); do drm_ready && break; sleep 1; done
      if drm_ready; then
        mkdir -p "$RUND" 2>/dev/null && echo "$lvl" >"$RUND/tegra-drm-level" 2>/dev/null || true
        say "tegra-drm up with skip_engines=$lvl"
        nodes
        return 0
      fi
      say "no $DRID/renderD* after $GPU_DRM_WAIT s with skip_engines=$lvl (the DRM device waits for every listed engine)"
    else
      say "modprobe tegra-drm failed with skip_engines=$lvl"
    fi
    drm_log
    modprobe -r tegra-drm 2>/dev/null || rmmod tegra_drm 2>/dev/null || say "could not unload tegra-drm before the next level"
  done
  say "tegra-drm did not come up at any level ($GPU_DRM_LEVELS): CUDA keeps working through /dev/nvhost-ctrl, no display"
  return 3
}
do_unload() {
  local m
  for m in tegra_drm tegra_wmark nvidia tegra_dce tsecriscv nvgpu governor_pod_scaling nvmap nvsciipc host1x_nvhost host1x_fence mc_utils host1x; do
    if lsmod | awk '{print $1}' | grep -qx "$m"; then say "rmmod $m"; rmmod "$m" || say "rmmod $m failed (in use?)"; fi
  done
}
case "${1:-}" in
  load) do_gpu; do_display ;;
  gpu) do_gpu ;;
  display) do_display ;;
  unload) do_unload ;;
  status)
    lsmod | grep -E '^(nvgpu|nvmap|host1x|host1x_fence|host1x_nvhost|nvsciipc|mc_utils|nvidia|tegra_dce|tsecriscv|governor_pod_scaling|nvhwpm|tegra_drm|tegra_wmark|drm_display_helper|cec) ' || echo "no GPU module loaded"
    nodes
    [ ! -r "$RUND/tegra-drm-level" ] || echo "tegra-drm skip_engines level that worked: $(cat "$RUND/tegra-drm-level")"
    for f in /sys/class/devfreq/*/cur_freq /sys/class/devfreq/*/available_frequencies; do [ -r "$f" ] && echo "$f: $(cat "$f")"; done 2>/dev/null || true
    for f in /sys/class/drm/card*-*/status; do [ -r "$f" ] && echo "$f: $(cat "$f")"; done 2>/dev/null || true
    ;;
  auto)
    if [ "$GPU_AUTOLOAD" = yes ]; then do_gpu; do_display
    else say "GPU_AUTOLOAD=$GPU_AUTOLOAD in $CONF: modules not loaded (load them with: xavier-gpu-load load)"; fi ;;
  *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
EOS
}

gen_unit() {
  cat <<EOF
# $MARK (report 24). The out-of-tree GPU/display modules only exist on the *-gpu kernel; on every other kernel this unit is skipped.
[Unit]
Description=Load the out-of-tree Tegra GPU and display stack (nvgpu, nvmap, host1x, tegra-drm) on the E4 kernel
ConditionKernelVersion=*-gpu
ConditionPathExists=/etc/xavier/gpu.conf
After=systemd-udevd.service systemd-udev-trigger.service xavier-userland-select.service
# the display manager needs the DRM device: when both are in the boot transaction the loader goes first
Before=multi-user.target display-manager.service sddm.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/xavier-gpu-load auto
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF
}

gen_conf() {
  cat <<EOF
# $MARK (report 24). User-editable: created once, never refreshed (\`config --replace\` rewrites it).
# GPU_AUTOLOAD        yes = xavier-gpu-load.service loads the GPU + display stack at every *-gpu boot; no = load by hand: sudo xavier-gpu-load load   [first boot: no]
# GPU_DISPLAY         yes = after nvgpu also load tegra_wmark + tegra-drm (HDMI + DRM render node); no = headless like L3
# GPU_NVGPU_ARGS      module arguments for nvgpu (jetson-nixos: devfreq_timer=delayed). Not in /etc/modprobe.d on purpose (it would hit the stock kernel).
# GPU_TEGRA_DRM_ARGS  extra module arguments for tegra-drm
# GPU_DRM_LEVELS      tegra-drm skip_engines values tried in order until /dev/dri/renderD* exists: 0 = every engine the DT lists, 1 = without NVENC/NVJPG/OFA,
#                     2 = display only (patch 0300; one engine whose probe fails keeps the whole DRM device from registering)
# GPU_DRM_WAIT        seconds to wait for the render node per level
GPU_AUTOLOAD=no
GPU_DISPLAY=yes
GPU_NVGPU_ARGS="devfreq_timer=delayed"
GPU_NVMAP_ARGS=""
GPU_TEGRA_DRM_ARGS=""
GPU_DRM_LEVELS="0 1 2"
GPU_DRM_WAIT=40
EOF
}

gen_rule() {
  cat <<'EOF'
# managed by stage_mainline_e4.sh config (xavier-nvrm-backend nvhost; remove with: xavier-nvrm-backend drm)
# DRM render nodes root-only: libnvrm_host1x cannot open them, so CUDA processes use the legacy /dev/nvhost-ctrl backend (patch 0200) instead of the
# tegra-drm DRM backend. 71- sorts after systemd's 50-udev-default (GROUP=render MODE=0666) and 70-uaccess (TAG+=uaccess) and before 73-seat-late (uaccess ACL).
SUBSYSTEM=="drm", KERNEL=="renderD*", GROUP="root", MODE="0600", TAG-="uaccess"
EOF
}

gen_backend() {
  cat <<'EOS'
#!/bin/bash
# managed by stage_mainline_e4.sh config
# xavier-nvrm-backend - choose which syncpoint backend the R36.5.2 libnvrm_host1x gives CUDA (report 24).
# The library (NvRmHost1xOpen) scans /dev/dri/render*; if a node can be opened O_RDWR and DRM_IOCTL_VERSION says its driver is "tegra" it uses the DRM
# backend (DRM_TEGRA_SYNCPOINT_WAIT + /dev/host1x-fence of the OOT tegra-drm); otherwise (no node, open() fails, other driver name) the legacy NvHost
# backend on /dev/nvhost-ctrl (host1x-nvhost patch 0200). Both end in the same OOT host1x syncpoints.
#   xavier-nvrm-backend status   rule present?, render/nvhost-ctrl/host1x-fence nodes with modes, can THIS user open a render node (-> DRM backend)
#   xavier-nvrm-backend drm      default: remove the rule; render nodes stay as udev/logind set them (user session + CUDA share the node)
#   xavier-nvrm-backend nvhost   install the rule: render nodes root:root 0600, CUDA falls back to /dev/nvhost-ctrl. The desktop loses the render node too
#                                (llvmpipe/kms_swrast and the Wayland shm path need none; the compositor keeps /dev/dri/card*)
# Env (tests): XAVIER_UDEV_DIR (default /etc/udev/rules.d) XAVIER_DEVDIR (default /dev) XAVIER_NO_UDEVADM=1
set -u
RULE=${XAVIER_UDEV_DIR:-/etc/udev/rules.d}/71-xavier-nvrm-backend.rules
DEVD=${XAVIER_DEVDIR:-/dev}
say() { echo "xavier-nvrm-backend: $*"; }
reload() {
  [ "${XAVIER_NO_UDEVADM:-0}" != 1 ] || return 0
  command -v udevadm >/dev/null 2>&1 || { say "no udevadm: reboot for the rule to take effect"; return 0; }
  # action=add, not change: on a change event udev keeps the owner/mode of the node, so removing the rule would leave root:root 0600 behind (measured, E4)
  udevadm control --reload && udevadm trigger --subsystem-match=drm --action=add && udevadm settle --timeout=10 || say "udevadm reload/trigger failed"
}
status() {
  local n pick=nvhost
  if [ -e "$RULE" ]; then echo "rule        : present ($RULE) -> render nodes root-only, CUDA uses /dev/nvhost-ctrl"; else echo "rule        : absent -> render nodes as udev/logind set them"; fi
  for n in "$DEVD"/dri/renderD* "$DEVD/nvhost-ctrl" "$DEVD/host1x-fence"; do
    if [ -e "$n" ]; then echo "node        : $(ls -l "$n")"; else echo "node        : $n absent"; fi
  done
  for n in "$DEVD"/dri/renderD*; do [ -e "$n" ] && [ -r "$n" ] && [ -w "$n" ] && pick=drm; done
  echo "this user ($(id -un)): would pick the $pick backend (a render node is $([ "$pick" = drm ] && echo openable || echo 'absent or not openable'); libnvrm_host1x also requires the driver name \"tegra\")"
}
case "${1:-status}" in
  nvhost)
    [ "$(id -u)" = 0 ] || { say "needs root"; exit 1; }
    mkdir -p "$(dirname "$RULE")"
    cat >"$RULE.tmp" <<'EOF'
# managed by stage_mainline_e4.sh config (xavier-nvrm-backend nvhost; remove with: xavier-nvrm-backend drm)
# DRM render nodes root-only: libnvrm_host1x cannot open them, so CUDA processes use the legacy /dev/nvhost-ctrl backend (patch 0200) instead of the
# tegra-drm DRM backend. 71- sorts after systemd's 50-udev-default (GROUP=render MODE=0666) and 70-uaccess (TAG+=uaccess) and before 73-seat-late (uaccess ACL).
SUBSYSTEM=="drm", KERNEL=="renderD*", GROUP="root", MODE="0600", TAG-="uaccess"
EOF
    mv -f "$RULE.tmp" "$RULE"
    reload; say "nvhost backend: render nodes are root-only now (new CUDA processes use /dev/nvhost-ctrl)"; status ;;
  drm)
    [ "$(id -u)" = 0 ] || { say "needs root"; exit 1; }
    rm -f "$RULE"; reload; say "drm backend: render nodes are back to the udev defaults"; status ;;
  status) status ;;
  *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
EOS
}

gen_dockerd() {
  cat <<'EOS'
#!/bin/bash
# managed by stage_mainline_e4.sh config
# xavier-dockerd - dockerd with the firewall backend the running kernel can do (report 27).
# Docker's default firewall backend is iptables (iptables-nft here): it needs the xtables targets/matches MASQUERADE, comment, ... The xavier mainline
# kernels have nf_tables with nft_nat/nft_masq/nft_ct/nft_fib/nft_reject but NOT those xtables modules, so there dockerd dies with
# "iptables ... RULE_INSERT failed (No such file or directory): rule in chain POSTROUTING". On such a kernel this wrapper starts dockerd with
# --firewall-backend=nftables (Docker's own native backend, no iptables at all) and switches IPv4 forwarding on, which the nftables backend leaves to the
# host (Docker's iptables mode does it itself). A kernel that has xt_MASQUERADE keeps the default backend (ufw-docker's DOCKER-USER rules need it).
# XAVIER_DOCKER_FIREWALL=iptables|nftables|auto (default auto) forces the choice, e.g. in a docker.service drop-in. Extra arguments go to dockerd.
# Env (tests): XAVIER_DOCKERD (default /usr/bin/dockerd)
set -u
want=${XAVIER_DOCKER_FIREWALL:-auto}
have() { modinfo "$1" >/dev/null 2>&1; }
fw=()
case $want in
  auto)
    if ! have xt_MASQUERADE && have nf_tables && have nft_nat && have nft_masq && have nft_ct; then fw=(--firewall-backend=nftables); fi ;;
  nftables) fw=(--firewall-backend=nftables) ;;
  iptables) ;;
  *) echo "xavier-dockerd: XAVIER_DOCKER_FIREWALL=$want: expected auto|iptables|nftables" >&2; exit 2 ;;
esac
if ((${#fw[@]})); then
  echo "xavier-dockerd: kernel $(uname -r): firewall backend nftables (no xt_MASQUERADE); enabling IPv4 forwarding" >&2
  sysctl -qw net.ipv4.ip_forward=1 || echo "xavier-dockerd: could not set net.ipv4.ip_forward=1" >&2
fi
exec "${XAVIER_DOCKERD:-/usr/bin/dockerd}" -H fd:// --containerd=/run/containerd/containerd.sock "${fw[@]}" "$@"
EOS
}

gen_docker_dropin() {
  cat <<EOS
# $MARK (report 27). docker.service starts dockerd through xavier-dockerd, which picks the firewall backend the running kernel can do.
# The first ExecStart= clears the packaged one; keep the arguments in xavier-dockerd in step with /usr/lib/systemd/system/docker.service.
[Service]
ExecStart=
ExecStart=/usr/local/sbin/xavier-dockerd
EOS
}

# mode:path-relative-to-root:generator
OVERLAY=(
  "755:usr/local/sbin/xavier-gpu-load:gen_loader"
  "644:etc/systemd/system/xavier-gpu-load.service:gen_unit"
  "644:etc/xavier/gpu.conf:gen_conf"
  "755:usr/local/sbin/xavier-nvrm-backend:gen_backend"
  "755:usr/local/sbin/xavier-dockerd:gen_dockerd"
  "644:etc/systemd/system/docker.service.d/10-xavier-dockerd.conf:gen_docker_dropin"
)
WANTS=etc/systemd/system/multi-user.target.wants/xavier-gpu-load.service
WANTS_TARGET=/etc/systemd/system/xavier-gpu-load.service
E3_SDDM=etc/systemd/system/sddm.service.d/20-xavier-l3-nogpu.conf
RULE_REL=etc/udev/rules.d/71-xavier-nvrm-backend.rules

put() { # $1 mode, $2 path relative to $ROOT, $3 generator; atomic, idempotent, refuses a foreign file, takes over an E3-managed one
  local mode=$1 rel=$2 gen=$3 dest tmp
  dest=$ROOT/$rel
  if [[ -e $dest || -L $dest ]]; then
    if grep -q "$MARK_E3" "$dest" 2>/dev/null; then
      say "taking over $rel from the E3 overlay"
    else
      grep -q "$MARK" "$dest" 2>/dev/null || die "$rel exists and is not managed by this script: not overwriting"
      if [[ $rel == etc/xavier/gpu.conf && $REPLACE != 1 ]]; then say "keep $rel (user-editable; --replace refreshes it)"; return 0; fi
      if [[ -f $dest && $(stat -c %a "$dest") == "$mode" ]] && "$gen" | cmp -s - "$dest"; then say "keep $rel (identical)"; return 0; fi
    fi
  fi
  if ((DRY)); then say "[dry-run] write $rel (mode $mode)"; return 0; fi
  mkdir -p "$(dirname "$dest")"
  tmp=$(mktemp "$dest.tmp.XXXXXX")
  "$gen" >"$tmp"
  chmod "$mode" "$tmp"
  sync "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$dest"
  say "wrote $rel"
}

drop_e3_sddm() { # the E3 sddm drop-in stops the display manager on every *-gpu boot: only ever remove it when it is the E3 script's own file
  local f=$ROOT/$E3_SDDM
  [[ -e $f ]] || return 0
  if grep -q "$MARK_E3" "$f" 2>/dev/null; then
    act rm -f -- "$f"; say "removed $E3_SDDM (E3 headless drop-in; E4 has a display)"
    ((DRY)) || rmdir "$ROOT/${E3_SDDM%/*}" 2>/dev/null || true
  else say "keep $E3_SDDM (not managed by the E3 script): check it does not stop sddm on *-gpu kernels"; fi
}

overlay_apply() {
  local e mode rel gen link
  drop_e3_sddm
  for e in "${OVERLAY[@]}"; do
    mode=${e%%:*}; e=${e#*:}; rel=${e%%:*}; gen=${e#*:}
    put "$mode" "$rel" "$gen"
  done
  link=$ROOT/$WANTS
  if [[ -L $link && $(readlink "$link") == "$WANTS_TARGET" ]]; then say "keep $WANTS (identical)"
  elif [[ -e $link || -L $link ]]; then die "$WANTS exists and is not our symlink"
  elif ((DRY)); then say "[dry-run] link $WANTS -> $WANTS_TARGET"
  else mkdir -p "$(dirname "$link")"; ln -s "$WANTS_TARGET" "$link"; say "wrote $WANTS -> $WANTS_TARGET"; fi
}

overlay_verify() { # every managed file is exactly what the generator prints (gpu.conf: present with the marker); the scripts parse
  local e mode rel gen bad=0
  ((DRY)) && return 0
  for e in "${OVERLAY[@]}"; do
    mode=${e%%:*}; e=${e#*:}; rel=${e%%:*}; gen=${e#*:}
    if [[ $rel == etc/xavier/gpu.conf ]]; then
      grep -q "$MARK" "$ROOT/$rel" || { echo "no marker: $rel"; bad=1; }
      continue
    fi
    "$gen" | cmp -s - "$ROOT/$rel" || { echo "differs: $rel"; bad=1; }
  done
  bash -n "$ROOT/usr/local/sbin/xavier-gpu-load" || bad=1
  bash -n "$ROOT/usr/local/sbin/xavier-nvrm-backend" || bad=1
  bash -n "$ROOT/usr/local/sbin/xavier-dockerd" || bad=1
  if [[ -e $ROOT/$E3_SDDM ]] && grep -q "$MARK_E3" "$ROOT/$E3_SDDM" 2>/dev/null; then echo "E3 sddm drop-in still present: $E3_SDDM"; bad=1; fi
  [[ -L $ROOT/$WANTS && $(readlink "$ROOT/$WANTS") == "$WANTS_TARGET" ]] || { echo "missing: $WANTS"; bad=1; }
  ((bad == 0)) || die "overlay verification FAILED"
  say "overlay verified: ${#OVERLAY[@]} managed files + enable symlink"
}

cmd_config() {
  if [[ -n $ROOT ]]; then [[ -d $ROOT/etc && -d $ROOT/usr ]] || die "--root $ROOT does not look like a rootfs"; fi
  overlay_apply
  overlay_verify
  say "done. Takes effect at the next *-gpu boot; GPU_AUTOLOAD=no: load the stack by hand (sudo xavier-gpu-load load). Primary/L1/L2 are skipped by ConditionKernelVersion."
}

cmd_unconfig() {
  local e rel link
  link=$ROOT/$WANTS
  # docker.socket was enabled by `docker on` only when our launcher is there: undo that first (the unit would otherwise start dockerd with the stock iptables backend)
  if [[ -f $ROOT/usr/local/sbin/xavier-dockerd ]] && grep -q "$MARK" "$ROOT/usr/local/sbin/xavier-dockerd" 2>/dev/null; then ARG2=off; cmd_docker; fi
  if [[ -L $link && $(readlink "$link") == "$WANTS_TARGET" ]]; then act rm -f -- "$link"; say "removed $WANTS"; fi
  for e in "${OVERLAY[@]}" "644:$RULE_REL:gen_rule"; do
    e=${e#*:}; rel=${e%%:*}
    [[ -e $ROOT/$rel ]] || continue
    if grep -q "$MARK" "$ROOT/$rel" 2>/dev/null; then act rm -f -- "$ROOT/$rel"; say "removed $rel"
    else say "keep $rel (not managed by this script)"; fi
  done
  ((DRY)) || sync
}

cmd_setvar() { # autoload|display on|off : rewrite one GPU_* line of the managed gpu.conf (awk into a temp file, then mv)
  local var=$1 val tmp f=$ROOT/etc/xavier/gpu.conf
  case $ARG2 in on) val=yes ;; off) val=no ;; *) die "$var needs on|off" ;; esac
  [[ -f $f ]] && grep -q "$MARK" "$f" || die "$f missing or not managed by this script (run config first)"
  if ((DRY)); then say "[dry-run] $var=$val in $f"; return 0; fi
  tmp=$(mktemp "$f.tmp.XXXXXX")
  awk -v k="$var" -v v="$val" -F= '$1 == k { print k "=" v; next } { print }' "$f" >"$tmp"
  chmod 644 "$tmp"; mv -f -- "$tmp" "$f"
  say "$f: $(grep "^$var=" "$f")"
}

DOCKER_SOCK_LINK=etc/systemd/system/sockets.target.wants/docker.socket
cmd_docker() { # on|off : (de)activate docker.socket; the managed docker.service drop-in (config) makes dockerd start with a firewall backend this kernel can do
  local link=$ROOT/$DOCKER_SOCK_LINK
  case $ARG2 in on | off) ;; *) die "docker needs on|off" ;; esac
  if [[ $ARG2 == on ]]; then
    [[ -f $ROOT/usr/local/sbin/xavier-dockerd ]] && grep -q "$MARK" "$ROOT/usr/local/sbin/xavier-dockerd" || die "xavier-dockerd missing: run config first (docker would use the iptables backend this kernel cannot do)"
    [[ -f $ROOT/usr/lib/systemd/system/docker.socket ]] || die "docker.socket not installed (pacman -S docker)"
  fi
  if [[ -z $ROOT ]]; then
    if [[ $ARG2 == on ]]; then act systemctl daemon-reload; act systemctl enable --now docker.socket; else act systemctl disable --now docker.socket; fi
  elif [[ $ARG2 == on ]]; then
    if [[ -L $link ]]; then say "keep $DOCKER_SOCK_LINK (identical)"
    elif ((DRY)); then say "[dry-run] link $DOCKER_SOCK_LINK"
    else mkdir -p "$(dirname "$link")"; ln -s /usr/lib/systemd/system/docker.socket "$link"; say "wrote $DOCKER_SOCK_LINK"; fi
  else
    if [[ -L $link ]]; then act rm -f -- "$link"; say "removed $DOCKER_SOCK_LINK"; else say "keep: $DOCKER_SOCK_LINK absent"; fi
  fi
}

cmd_print() {
  case ${PRINT_ARG:-} in
    loader) gen_loader ;; unit) gen_unit ;; conf) gen_conf ;; backend) gen_backend ;; rule) gen_rule ;; dockerd) gen_dockerd ;; dropin) gen_docker_dropin ;;
    *) die "print needs one of: loader unit conf backend rule dockerd dropin" ;;
  esac
}

cmd_status() {
  local f n v exp
  derive_pins || true
  echo "artifacts in $DIR:"
  for f in "$TAR_BOOT:SHA_BOOT" "$TAR_MODS:SHA_MODS" "$TAR_OOT:SHA_OOT"; do
    if [[ -f $DIR/${f%%:*} ]]; then echo "  ${f%%:*} sha256 $(verdict "$DIR/${f%%:*}" "$(tar_sha "${f%%:*}" "${f#*:}")" OK MISMATCH)"
    else echo "  ${f%%:*} absent"; fi
  done
  echo "APP $KDIR:"
  for f in "Image-$KREL:$SHA_IMAGE" "tegra194-p2972-0000.dtb:$SHA_DTB"; do
    if [[ -f $KDIR/${f%%:*} ]]; then echo "  ${f%%:*} $(verdict "$KDIR/${f%%:*}" "${f#*:}" 'sha256 OK' 'sha256 DIFFERS')"
    else echo "  ${f%%:*} absent"; fi
  done
  echo "modules $DEST:"
  if [[ -f $DEST/modules.dep ]]; then
    echo "  $(find "$DEST" ! -type d | wc -l) files; modules.dep $(verdict "$DEST/modules.dep" "$SHA_DEP" 'merged (kernel+OOT display) OK' 'NOT the E4 merged one (E3 set or other)')"
    for f in "${OOT_MODULES[@]}"; do
      [[ -f $DEST/$f ]] && echo "  has $f" || echo "  MISSING $f"
    done
  else echo "  absent"; fi
  echo "R36 packages:"
  if command -v pacman >/dev/null 2>&1; then
    pacman_cmd
    for n in l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select cuda-compat-12-6 cuda-compat-12-9 l4t-core l4t-cuda l4t-firmware; do
      v=$("${PACMAN[@]}" -Q "$n" 2>/dev/null || true); echo "  ${v:-$n: not installed}"
    done
  else echo "  (no pacman)"; fi
  if [[ -x $ROOT/usr/bin/xavier-userland-select ]]; then echo "selector:"; "$ROOT/usr/bin/xavier-userland-select" status 2>&1 | sed 's/^/  /' || true; fi
  if [[ -x $ROOT/usr/bin/xavier-gpu-cap ]]; then echo "gpu cap (the stock kernel has no 17000000.gpu devfreq: status says so):"; "$ROOT/usr/bin/xavier-gpu-cap" status 2>&1 | sed 's/^/  /' || true; fi
  echo "overlay:"
  for f in "${OVERLAY[@]}"; do f=${f#*:}; f=${f%%:*}; if [[ -e $ROOT/$f ]]; then echo "  present $f$(grep -q "$MARK_E3" "$ROOT/$f" 2>/dev/null && echo ' (E3 version)')"; else echo "  absent  $f"; fi; done
  [[ -L $ROOT/$WANTS ]] && echo "  enabled xavier-gpu-load.service" || echo "  not enabled: xavier-gpu-load.service"
  [[ -e $ROOT/$E3_SDDM ]] && echo "  WARNING: $E3_SDDM present (E3 headless drop-in: stops sddm on *-gpu; run config)" || true
  [[ -e $ROOT/$RULE_REL ]] && echo "  present $RULE_REL (nvhost backend: render nodes root-only)" || echo "  absent  $RULE_REL (drm backend)"
  [[ -L $ROOT/$DOCKER_SOCK_LINK ]] && echo "  enabled docker.socket (socket activation)" || echo "  not enabled: docker.socket (stage_mainline_e4.sh docker on)"
  [[ -f $ROOT/etc/xavier/gpu.conf ]] && grep -E '^GPU_' "$ROOT/etc/xavier/gpu.conf" | sed 's/^/  gpu.conf /' || true
  [[ -f $ROOT/etc/xavier/emc-pin.conf ]] && echo "  EMC pin: $(grep -E '^EMC_PIN_MHZ=' "$ROOT/etc/xavier/emc-pin.conf")" || echo "  WARNING: no etc/xavier/emc-pin.conf (E2 overlay: stage_mainline_e1.sh config)"
  n=$(grep -c '^LABEL arch-mainline-L4$' "$ROOT/boot/extlinux/extlinux.conf" 2>/dev/null || true)
  echo "label: ${n:-0} x arch-mainline-L4 in $ROOT/boot/extlinux/extlinux.conf (apply_extlinux_label.sh status)"
  echo "running kernel: $(uname -r)"
}

case $cmd in
  status) cmd_status ;;
  stage) cmd_stage ;;
  unstage) cmd_unstage ;;
  pkgs) cmd_pkgs ;;
  unpkgs) cmd_unpkgs ;;
  config) cmd_config ;;
  unconfig) cmd_unconfig ;;
  autoload) cmd_setvar GPU_AUTOLOAD ;;
  display) cmd_setvar GPU_DISPLAY ;;
  docker) cmd_docker ;;
  print) cmd_print ;;
  *) die "unknown command '$cmd' (status|stage|unstage|pkgs|unpkgs|config|unconfig|autoload|display|docker|print)" ;;
esac
