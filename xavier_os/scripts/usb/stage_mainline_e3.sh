#!/usr/bin/env bash
# stage_mainline_e3.sh - stage rung E3 (report 21, plan 16): the GPU-driver mainline kernel 6.18.63-xavier1-gpu (out-of-tree nvgpu/nvmap/host1x/
# nvidia built) with the NVIDIA R36.5.2 userland on the NVMe Arch root. Runs ON THE BOARD (booted `primary`, the stock kernel), as root;
# the NVMe APP partition is the running root, so /boot/omarchy/... and /usr/lib/modules/... are plain paths (no key to mount).
# Nothing here touches extlinux.conf (apply_extlinux_label.sh add --target mainline-l3 does), /boot/Image, /boot/initrd, UEFI variables,
# partitions or the primary entry's userland.
#
#   stage_mainline_e3.sh status [--root DIR]    read only: tarball sha256, staged files, modules, packages, overlay, label
#   stage_mainline_e3.sh stage  [--dir DIR]     verify the three tarballs in DIR (default /tmp/e3), then
#                                                 1. /boot/omarchy/mainline-6.18.63-gpu/{Image-6.18.63-xavier1-gpu,tegra194-p2972-0000.dtb}
#                                                    (Image and padded DTB sha256-pinned; a different existing file is refused, an identical one kept)
#                                                 2. /usr/lib/modules/6.18.63-xavier1-gpu: kernel modules tarball FIRST, OOT tarball over it (its merged
#                                                    modules.* replace the kernel-only ones; no depmod needed); modules.dep sha256, file count (938) and
#                                                    every modules.dep path checked; /lib -> usr/lib never replaced
#   stage_mainline_e3.sh unstage                remove exactly what `stage` wrote (refused while running that kernel unless --force)
#   stage_mainline_e3.sh pkgs   [--pkgdir DIR] [--compat 12.6|12.9|both|none]
#                                               pacman -U the R36 userland from a local directory (default /tmp/e3/pkgs; sha256-pinned below):
#                                               l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select
#                                               [+ cuda-compat-12-6 / -12-9]. They install only under .../aarch64-linux-gnu/nvidia and
#                                               /usr/local/cuda-12.{6,9}/compat; the R35 userland and the primary boot are untouched (the selector
#                                               only acts on a kernel matching *-gpu).
#   stage_mainline_e3.sh unpkgs [--force]       pacman -R those packages (refused while running a *-gpu kernel unless --force)
#   stage_mainline_e3.sh config [--root DIR] [--replace]
#                                               L3-only overlay: usr/local/sbin/xavier-gpu-load (ordered module loader), xavier-gpu-load.service
#                                               (ConditionKernelVersion=*-gpu, enabled), etc/xavier/gpu.conf (GPU_AUTOLOAD=no GPU_NVIDIA=no
#                                               GPU_NVGPU_ARGS=devfreq_timer=delayed; user-editable, created once), sddm drop-in
#                                               ConditionKernelVersion=!*-gpu (no display driver on this kernel, headless)
#   stage_mainline_e3.sh unconfig [--root DIR]  remove exactly what `config` wrote
#   stage_mainline_e3.sh autoload on|off        GPU_AUTOLOAD in /etc/xavier/gpu.conf (default off: the first boot loads the modules by hand)
#   stage_mainline_e3.sh nvidia on|off          GPU_NVIDIA in /etc/xavier/gpu.conf (X2: load the NVRM-only nvidia.ko as well; default off)
#   stage_mainline_e3.sh print loader|unit|conf|sddm   show one payload (no root needed)
# Options: --dir DIR  --pkgdir DIR  --compat V  --root DIR (an already mounted rootfs tree; fixtures)  --replace  --force  --dry-run  -h
# Env: KREL SHA_BOOT SHA_MODS SHA_OOT SHA_IMAGE SHA_DTB SHA_DEP (overrides) KDIR_REL (another build), E3_PKG_PINS (file with "sha256  name" lines instead of the built-in pins). Option --sums FILE.
#
# The sha256 of the tarballs come from SHA256SUMS.kernel / SHA256SUMS.oot next to them (the build's own files), see sums_sha below.
# Why the module overlay carries no `options nvgpu ...` in /etc/modprobe.d: that file would also apply on the stock kernel, whose nvgpu has no
# devfreq_timer parameter, and the primary entry's modprobe would then fail. The loader passes the arguments on its own command line.
# Idempotent: a second run changes nothing. --dry-run prints every write and changes nothing (needs no root).
set -euo pipefail

PROG=stage_mainline_e3.sh
KREL=${KREL:-6.18.63-xavier1-gpu}
SHA_BOOT=${SHA_BOOT:-} SHA_MODS=${SHA_MODS:-} SHA_OOT=${SHA_OOT:-}   # optional overrides; default: the SHA256SUMS.kernel / .oot entry of the tarball
SHA_IMAGE=${SHA_IMAGE:-} SHA_DTB=${SHA_DTB:-} SHA_DEP=${SHA_DEP:-}   # optional pins; default: derived from the verified tarballs (derive_pins)
TAR_BOOT=xavier-mainline-gpu-boot-$KREL.tar.zst
TAR_MODS=xavier-mainline-gpu-modules-$KREL.tar.zst
TAR_OOT=xavier-mainline-gpu-oot-modules-$KREL-nvhost1.tar.zst
KDIR_REL=${KDIR_REL:-boot/omarchy/mainline-6.18.63-gpu}
DIR=/tmp/e3 PKGDIR= COMPAT=none ROOT= REPLACE=0 FORCE=0 DRY=0 PRINT_ARG= ARG2=
SUMS=()

# R36 userland packages built by xavier_os/packages/l4t-r36 (pacman -U needs the exact files). name-version-release-arch.pkg.tar.zst
PKG_PINS=(
  "807a00d47c94d10d20a373dd05a03d2f67d6f89d22ae3830760d953840c9d651  l4t-r36-core-36.5.2-1-aarch64.pkg.tar.zst"
  "3d94a25314ca4ce3655074311e7cdfb81b10ba661d44c4a701a47f8a15f466a3  l4t-r36-cuda-36.5.2-1-aarch64.pkg.tar.zst"
  "81d189d7938846b6e83101c25f37f3f65b2a6dfb51e133839a8d766f2185414a  l4t-r36-3d-core-36.5.2-1-aarch64.pkg.tar.zst"
  "1eed5b8116b70560c96b561a8eded033f35837c1a7cc83460d525b67c6f936ee  l4t-r36-jetson-cuda-runtime-36.5.2-1-aarch64.pkg.tar.zst"
  "8fc9e1a99397dc0463a5f8157f36b26eb8982f930c461a0ce2eb39ca927f2460  xavier-userland-select-1.0.0-1-aarch64.pkg.tar.zst"
  "aa5faf6804f763701f6479b4bc79798146985f8d2b3cd39c64d5c91822ab378c  cuda-compat-12-6-12.6.36890662-1-aarch64.pkg.tar.zst"
  "b4e7b9343dd5897969c036e0a35675adc2476319843a73fe29e2d6f58b6e3a25  cuda-compat-12-9-12.9.40580548-1-aarch64.pkg.tar.zst"
)

die() { echo "$PROG: $*" >&2; exit 1; }
say() { echo "$PROG: $*"; }
act() { if ((DRY)); then say "[dry-run] $*"; else "$@"; fi; }

cmd=${1:-}
[[ -n $cmd ]] || { sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift
while (($#)); do
  case $1 in
    --dir) (($# >= 2)) || die "--dir needs a directory"; DIR=${2%/}; shift 2 ;;
    --sums) (($# >= 2)) || die "--sums needs a sha256sum-format file"; SUMS+=("$2"); shift 2 ;;
    --pkgdir) (($# >= 2)) || die "--pkgdir needs a directory"; PKGDIR=${2%/}; shift 2 ;;
    --compat) (($# >= 2)) || die "--compat needs 12.6|12.9|both|none"; COMPAT=$2; shift 2 ;;
    --root) (($# >= 2)) || die "--root needs a mounted rootfs directory"; ROOT=${2%/}; shift 2 ;;
    --replace) REPLACE=1; shift ;;
    --force) FORCE=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h | --help) sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    loader | unit | conf | sddm | on | off) if [[ $cmd == print ]]; then PRINT_ARG=$1; else ARG2=$1; fi; shift ;;
    *) die "unknown argument: $1" ;;
  esac
done
case $COMPAT in none | 12.6 | 12.9 | both) ;; *) die "--compat $COMPAT: expected none, 12.6, 12.9 or both" ;; esac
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
zstd_dc() { command -v zstd >/dev/null 2>&1 || die "zstd not installed (pacman -S zstd)"; zstd -dc "$1"; }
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
    t=$(mktemp -d /tmp/pins-e3.XXXXXX)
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

# ---- 1. kernel Image + padded DTB -> /boot/omarchy/mainline-6.18.63-gpu -----------------------------------------------------------------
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

# ---- 2. modules: kernel tarball, then the OOT tarball over it ---------------------------------------------------------------------------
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
    else die "$DEST exists with a different modules.dep or file count (--replace to overwrite)"; fi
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
  [[ $(sha "$DEST/modules.dep") == "$SHA_DEP" ]] || die "modules.dep is not the merged (kernel + OOT) one $SHA_DEP: the tarballs were applied in the wrong order?"
  while IFS= read -r f; do
    [[ -f $DEST/${f%%:*} ]] || { echo "missing: ${f%%:*}"; bad=1; }
  done < <(cut -d: -f1 "$DEST/modules.dep")
  ((bad == 0)) || die "modules.dep lists files that are not there"
  for f in updates/nvgpu.ko updates/drivers/video/tegra/nvmap/nvmap.ko updates/drivers/gpu/host1x/host1x.ko updates/opensrc-disp/nvidia.ko; do
    [[ -f $DEST/$f ]] || die "OOT module missing: $f"
  done
  MADE_MODS=0
  if command -v modinfo >/dev/null 2>&1 && [[ -z $ROOT || -L $ROOT/lib ]]; then
    say "modinfo vermagic nvgpu: $(modinfo -b "${ROOT:-/}" -k "$KREL" -F vermagic nvgpu 2>&1 | head -1)"
  fi
  say "modules: $DEST has $n_fs files, merged modules.dep $SHA_DEP, every modules.dep path exists; /lib -> usr/lib intact; module dirs: $(ls "$MODS" | tr '\n' ' ')"
}

cmd_stage() {
  check_tarballs
  derive_pins
  WORK=$(mktemp -d /tmp/stage-e3.XXXXXX)
  stage_modules      # first: it is the check that can fail on the filesystem; the APP files are small and idempotent
  stage_app
  say "done. Next: pkgs (R36 userland), config (overlay), then apply_extlinux_label.sh add --target mainline-l3 --partuuid <NVMe root PARTUUID> --dry-run"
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
pin_lines() { if [[ -n ${E3_PKG_PINS:-} ]]; then cat "$E3_PKG_PINS"; else printf '%s\n' "${PKG_PINS[@]}"; fi; }

pkg_files() { # prints the package files to install (name of the file in $PKGDIR), verifying sha256 against the pins
  local want=(l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select) n line sum file found
  case $COMPAT in 12.6) want+=(cuda-compat-12-6) ;; 12.9) want+=(cuda-compat-12-9) ;; both) want+=(cuda-compat-12-6 cuda-compat-12-9) ;; esac
  for n in "${want[@]}"; do
    found=
    while read -r sum file; do
      [[ -n ${file:-} && $file == "$n"-[0-9]*.pkg.tar.zst ]] || continue
      found=$file
      [[ -f $PKGDIR/$file ]] || die "$PKGDIR/$file missing (build: xavier_os/scripts/build_packages.sh build l4t-r36/...; scp the files)"
      [[ $(sha "$PKGDIR/$file") == "$sum" ]] || die "$PKGDIR/$file: sha256 mismatch (pinned $sum)"
    done < <(pin_lines)
    [[ -n $found ]] || die "no sha256 pin for package $n (E3_PKG_PINS / PKG_PINS)"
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
      pacman -Qq "$n" >/dev/null 2>&1 || say "WARNING: $n (the R35 userland of the primary entry) is not installed; E3 needs only l4t-firmware, but primary needs all four"
    done
  fi
  if ((DRY)); then say "[dry-run] ${PACMAN[*]} -U --noconfirm --needed ${files[@]##*/}"; return 0; fi
  "${PACMAN[@]}" -U --noconfirm --needed --noprogressbar "${files[@]}"
  if [[ -z $ROOT ]]; then
    say "installed. selector here ($(uname -r)): $(xavier-userland-select print 2>/dev/null || echo '?'); would choose on $KREL: $(XAVIER_UNAME_R=$KREL XAVIER_CMDLINE=/dev/null xavier-userland-select print 2>/dev/null || echo '?')"
  fi
  say "primary is unchanged: the R36 libs are in $ROOT/usr/lib/aarch64-linux-gnu/nvidia only and no ld.so.conf.d entry points there until a *-gpu boot"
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

# ---- 4. overlay (L3-only; every file carries MARK) --------------------------------------------------------------------------------------
MARK='managed by stage_mainline_e3.sh config'

gen_loader() {
  cat <<'EOS'
#!/bin/bash
# managed by stage_mainline_e3.sh config
# xavier-gpu-load - load the out-of-tree Tegra GPU stack (R36.5 nvgpu/nvmap/host1x) of the *-gpu mainline kernel, in the order of report 16:
#   xavier-gpu-load load      host1x; host1x-fence; host1x-nvhost; nvmap (+nvsciipc); nvgpu (+mc-utils, governor_pod_scaling); waits for the nodes
#   xavier-gpu-load nvidia    X2: also the NVRM-only nvidia.ko (+tegra-dce, tsecriscv, host1x-nvhost); makes /dev/nvidiactl + /dev/nvidia0 if udev did not
#   xavier-gpu-load unload    rmmod in reverse order (experiment aid; a failing nvgpu unload can hang the board: prefer a reboot)
#   xavier-gpu-load status    lsmod, nodes, devfreq; changes nothing
#   xavier-gpu-load auto      what xavier-gpu-load.service runs: `load` (and `nvidia` if GPU_NVIDIA=yes) only when GPU_AUTOLOAD=yes
# Config /etc/xavier/gpu.conf: GPU_AUTOLOAD=no|yes  GPU_NVIDIA=no|yes  GPU_NVGPU_ARGS="devfreq_timer=delayed"  GPU_NVMAP_ARGS=""
# Explicit `modprobe NAME` ignores `modprobe.blacklist=` (which the L3 cmdline uses to stop udev/modules-load from autoloading the stack).
# Only acts on a kernel whose release ends in -gpu; the stock kernel's own nvgpu is never touched by this script.
set -u
CONF=${XAVIER_GPU_CONF:-/etc/xavier/gpu.conf}   # (XAVIER_GPU_CONF, XAVIER_DEVDIR: test hooks)
DEVD=${XAVIER_DEVDIR:-/dev}
FWPARAM=${XAVIER_FWPARAM:-/sys/module/firmware_class/parameters/path}   # test hook; report 22: the loader's first search path must hold no symlink
GPU_AUTOLOAD=no GPU_NVIDIA=no GPU_NVGPU_ARGS="devfreq_timer=delayed" GPU_NVMAP_ARGS=""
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
nodes() { ls -l "$DEVD/nvmap" "$DEVD/host1x-fence" "$DEVD/nvhost-ctrl" "$DEVD/nvgpu/igpu0/ctrl" "$DEVD/nvgpu/igpu0/as" "$DEVD/nvgpu/igpu0/tsg" "$DEVD/nvgpu/igpu0/channel" "$DEVD/nvidiactl" "$DEVD/nvidia0" 2>&1 || true; }
do_load() {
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
do_nvidia() {
  local maj
  step nvidia
  sleep 2
  maj=$(awk '$2 == "nvidia" || $2 == "nvidia-frontend" || $2 == "nvidiactl" { print $1; exit }' /proc/devices)
  say "nvidia char major in /proc/devices: ${maj:-none}"
  if [ "${maj:-}" = 195 ]; then
    [ -c "$DEVD/nvidiactl" ] || mknod -m 666 "$DEVD/nvidiactl" c 195 255
    [ -c "$DEVD/nvidia0" ] || mknod -m 666 "$DEVD/nvidia0" c 195 0
  fi
  nodes
}
do_unload() {
  local m
  for m in nvidia tegra_dce tsecriscv nvgpu governor_pod_scaling nvmap nvsciipc host1x_nvhost host1x_fence mc_utils host1x; do
    if lsmod | awk '{print $1}' | grep -qx "$m"; then say "rmmod $m"; rmmod "$m" || say "rmmod $m failed (in use?)"; fi
  done
}
case "${1:-}" in
  load) do_load ;;
  nvidia) do_nvidia ;;
  unload) do_unload ;;
  status)
    lsmod | grep -E '^(nvgpu|nvmap|host1x|host1x_fence|host1x_nvhost|nvsciipc|mc_utils|nvidia|tegra_dce|tsecriscv|governor_pod_scaling|nvhwpm) ' || echo "no GPU module loaded"
    nodes
    for f in /sys/class/devfreq/*/cur_freq /sys/class/devfreq/*/available_frequencies; do [ -r "$f" ] && echo "$f: $(cat "$f")"; done 2>/dev/null || true
    ;;
  auto)
    if [ "$GPU_AUTOLOAD" = yes ]; then do_load; [ "$GPU_NVIDIA" != yes ] || do_nvidia
    else say "GPU_AUTOLOAD=$GPU_AUTOLOAD in $CONF: modules not loaded (load them with: xavier-gpu-load load)"; fi ;;
  *) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
EOS
}

gen_unit() {
  cat <<EOF
# $MARK (report 21). The out-of-tree GPU modules only exist on the *-gpu kernel; on every other kernel this unit is skipped.
[Unit]
Description=Load the out-of-tree Tegra GPU stack (nvgpu, nvmap, host1x) on the E3 kernel
Documentation=file:///etc/xavier/gpu.conf
ConditionKernelVersion=*-gpu
ConditionPathExists=/etc/xavier/gpu.conf
After=systemd-udevd.service systemd-udev-trigger.service xavier-userland-select.service
Before=multi-user.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/xavier-gpu-load auto
TimeoutStartSec=180

[Install]
WantedBy=multi-user.target
EOF
}

gen_conf() {
  cat <<EOF
# $MARK (report 21). User-editable: created once, never refreshed (\`config --replace\` rewrites it).
# GPU_AUTOLOAD   yes = xavier-gpu-load.service loads the GPU stack at every *-gpu boot; no = load by hand: sudo xavier-gpu-load load   [E3 first boot: no]
# GPU_NVIDIA     yes = also load the NVRM-only nvidia.ko (X2: does libcuda want /dev/nvidiactl + /dev/nvidia0?)                          [default: no]
# GPU_NVGPU_ARGS module arguments for nvgpu (jetson-nixos: devfreq_timer=delayed). Not in /etc/modprobe.d on purpose (it would hit the stock kernel).
GPU_AUTOLOAD=no
GPU_NVIDIA=no
GPU_NVGPU_ARGS="devfreq_timer=delayed"
GPU_NVMAP_ARGS=""
EOF
}

gen_sddm() {
  cat <<EOF
# $MARK (report 21). The E3 kernel has no display driver (tegra_drm/nvidia KMS are not loaded, headless): SDDM and the Hyprland session
# (10-xavier-mainline.conf lets them run on every *xavier* kernel) must not start on a *-gpu boot. ANDed with that condition.
[Unit]
ConditionKernelVersion=!*-gpu
EOF
}

# mode:path-relative-to-root:generator
OVERLAY=(
  "755:usr/local/sbin/xavier-gpu-load:gen_loader"
  "644:etc/systemd/system/xavier-gpu-load.service:gen_unit"
  "644:etc/xavier/gpu.conf:gen_conf"
  "644:etc/systemd/system/sddm.service.d/20-xavier-l3-nogpu.conf:gen_sddm"
)
WANTS=etc/systemd/system/multi-user.target.wants/xavier-gpu-load.service
WANTS_TARGET=/etc/systemd/system/xavier-gpu-load.service

skip_overlay() { # drop-ins are only written when their unit exists in this rootfs
  [[ $1 == *sddm.service.d/* && ! -e $ROOT/usr/lib/systemd/system/sddm.service && ! -e $ROOT/etc/systemd/system/sddm.service ]]
}

put() { # $1 mode, $2 path relative to $ROOT, $3 generator; atomic, idempotent, refuses a foreign file
  local mode=$1 rel=$2 gen=$3 dest tmp
  dest=$ROOT/$rel
  if [[ -e $dest || -L $dest ]]; then
    grep -q "$MARK" "$dest" 2>/dev/null || die "$rel exists and is not managed by this script: not overwriting"
    if [[ $rel == etc/xavier/gpu.conf && $REPLACE != 1 ]]; then say "keep $rel (user-editable; --replace refreshes it)"; return 0; fi
    if [[ -f $dest && $(stat -c %a "$dest") == "$mode" ]] && "$gen" | cmp -s - "$dest"; then say "keep $rel (identical)"; return 0; fi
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

overlay_apply() {
  local e mode rel gen link
  for e in "${OVERLAY[@]}"; do
    mode=${e%%:*}; e=${e#*:}; rel=${e%%:*}; gen=${e#*:}
    if skip_overlay "$rel"; then say "skip $rel (no sddm.service in this rootfs)"; continue; fi
    put "$mode" "$rel" "$gen"
  done
  link=$ROOT/$WANTS
  if [[ -L $link && $(readlink "$link") == "$WANTS_TARGET" ]]; then say "keep $WANTS (identical)"
  elif [[ -e $link || -L $link ]]; then die "$WANTS exists and is not our symlink"
  elif ((DRY)); then say "[dry-run] link $WANTS -> $WANTS_TARGET"
  else mkdir -p "$(dirname "$link")"; ln -s "$WANTS_TARGET" "$link"; say "wrote $WANTS -> $WANTS_TARGET"; fi
}

overlay_verify() { # every managed file is exactly what the generator prints (gpu.conf: present with the marker); the loader parses
  local e mode rel gen bad=0
  ((DRY)) && return 0
  for e in "${OVERLAY[@]}"; do
    mode=${e%%:*}; e=${e#*:}; rel=${e%%:*}; gen=${e#*:}
    skip_overlay "$rel" && continue
    if [[ $rel == etc/xavier/gpu.conf ]]; then
      grep -q "$MARK" "$ROOT/$rel" || { echo "no marker: $rel"; bad=1; }
      continue
    fi
    "$gen" | cmp -s - "$ROOT/$rel" || { echo "differs: $rel"; bad=1; }
  done
  bash -n "$ROOT/usr/local/sbin/xavier-gpu-load" || bad=1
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
  if [[ -L $link && $(readlink "$link") == "$WANTS_TARGET" ]]; then act rm -f -- "$link"; say "removed $WANTS"; fi
  for e in "${OVERLAY[@]}"; do
    e=${e#*:}; rel=${e%%:*}
    [[ -e $ROOT/$rel ]] || continue
    if grep -q "$MARK" "$ROOT/$rel" 2>/dev/null; then act rm -f -- "$ROOT/$rel"; say "removed $rel"
    else say "keep $rel (not managed by this script)"; fi
    case ${rel%/*} in *sddm.service.d) ((DRY)) || rmdir "$ROOT/${rel%/*}" 2>/dev/null || true ;; esac   # a drop-in dir this script created
  done
  ((DRY)) || sync
}

cmd_setvar() { # autoload|nvidia on|off : rewrite one GPU_* line of the managed gpu.conf (awk into a temp file, then mv)
  local var=$1 val tmp f=$ROOT/etc/xavier/gpu.conf
  case $ARG2 in on) val=yes ;; off) val=no ;; *) die "$var needs on|off" ;; esac
  [[ -f $f ]] && grep -q "$MARK" "$f" || die "$f missing or not managed (run config first)"
  if ((DRY)); then say "[dry-run] $var=$val in $f"; return 0; fi
  tmp=$(mktemp "$f.tmp.XXXXXX")
  awk -v k="$var" -v v="$val" -F= '$1 == k { print k "=" v; next } { print }' "$f" >"$tmp"
  chmod 644 "$tmp"; mv -f -- "$tmp" "$f"
  say "$f: $(grep "^$var=" "$f")"
}

cmd_print() {
  case ${PRINT_ARG:-} in
    loader) gen_loader ;; unit) gen_unit ;; conf) gen_conf ;; sddm) gen_sddm ;;
    *) die "print needs one of: loader unit conf sddm" ;;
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
    echo "  $(find "$DEST" ! -type d | wc -l) files; modules.dep $(verdict "$DEST/modules.dep" "$SHA_DEP" 'merged (kernel+OOT) OK' 'NOT the merged one')"
    for f in updates/nvgpu.ko updates/drivers/video/tegra/nvmap/nvmap.ko updates/drivers/gpu/host1x/host1x.ko updates/opensrc-disp/nvidia.ko; do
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
  echo "overlay:"
  for f in "${OVERLAY[@]}"; do f=${f#*:}; f=${f%%:*}; if [[ -e $ROOT/$f ]]; then echo "  present $f"; else echo "  absent  $f"; fi; done
  [[ -L $ROOT/$WANTS ]] && echo "  enabled xavier-gpu-load.service" || echo "  not enabled: xavier-gpu-load.service"
  [[ -f $ROOT/etc/xavier/gpu.conf ]] && grep -E '^GPU_' "$ROOT/etc/xavier/gpu.conf" | sed 's/^/  gpu.conf /' || true
  [[ -f $ROOT/etc/xavier/emc-pin.conf ]] && echo "  EMC pin: $(grep -E '^EMC_PIN_MHZ=' "$ROOT/etc/xavier/emc-pin.conf")" || echo "  WARNING: no etc/xavier/emc-pin.conf (E2 overlay: stage_mainline_e1.sh config)"
  n=$(grep -c '^LABEL arch-mainline-L3$' "$ROOT/boot/extlinux/extlinux.conf" 2>/dev/null || true)
  echo "label: ${n:-0} x arch-mainline-L3 in $ROOT/boot/extlinux/extlinux.conf (apply_extlinux_label.sh status)"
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
  nvidia) cmd_setvar GPU_NVIDIA ;;
  print) cmd_print ;;
  *) die "unknown command '$cmd' (status|stage|unstage|pkgs|unpkgs|config|unconfig|autoload|nvidia|print)" ;;
esac
