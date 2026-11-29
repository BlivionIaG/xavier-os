#!/usr/bin/env bash
# apply_extlinux_label.sh - add / remove ONE managed extlinux label block (arch-usb, or arch-mainline-L1) and the
# Gate-C0 canary token on the board's Ubuntu extlinux.conf. Runs ON THE BOARD (Ubuntu), as root, with the USB key plugged in.
# Why: Ubuntu stays DEFAULT and every experiment is one undoable block (ADRs 0003, 0006, 0007; reports 07 and 14).
# Owner: UsbPrep (arch-usb) / E1Boot (arch-mainline-L1).
#
#   apply_extlinux_label.sh status                         what the file contains now + the menu digit of every label (read only)
#   apply_extlinux_label.sh render --partuuid UUID         print the block that `add` would write (read only)
#   apply_extlinux_label.sh add    --partuuid UUID         add/refresh the marked block
#   apply_extlinux_label.sh remove                         take that block out again
#   apply_extlinux_label.sh canary [--remove]              add/remove ` xavier_canary=1` on the DEFAULT (stock) label
#
# Targets (option --target, default usb; each target has its own markers and `remove` only ever touches its own block):
#   usb          label arch-usb, markers xavier-arch-usb: LINUX/INITRD/FDT/APPEND of the DEFAULT label token for token,
#                only root= replaced (stock kernel, stock initrd).
#   mainline-l1  label arch-mainline-L1, markers xavier-arch-mainline-L1 (report 14, rung E1): mainline kernel, 64 KiB padded
#                p2972 DTB, NO initrd, own cmdline (nothing copied from the stock label). The files must already be on the
#                extlinux filesystem (L4TLauncher reads them from there; `add` checks them when run on the board):
#                  LINUX <kdir>/Image-<krel>      FDT <kdir>/tegra194-p2972-0000.dtb
#                options: --kdir DIR   (default /boot/omarchy/mainline-6.18.63)
#                         --krel REL   (default 6.18.63-xavier1)
#                         --extra-args 'STR'   appended to the cmdline (one change at a time, e.g. 'panic=30')
#   mainline-l2  label arch-mainline-L2, markers xavier-arch-mainline-L2 (report 15, rung E2): the same Image and DTB as L1
#                (nothing new to stage on APP), cmdline = L1 without modprobe.blacklist=tegra_drm,host1x and with cma=256M.
#                Coexists with L1 (menu digit 3 after arch-usb=1, L1=2). Fallback for a staged display bring-up:
#                  --extra-args 'modprobe.blacklist=tegra_drm,host1x'  (then `modprobe host1x; modprobe tegra-drm` by hand)
#   mainline-l3  label arch-mainline-L3, markers xavier-arch-mainline-L3 (report 21, rung E3): the GPU-driver kernel 6.18.63-xavier1-gpu (out-of-tree
#                nvgpu/nvmap/host1x/nvidia; its own Image + padded DTB from stage_mainline_e3.sh), root = the NVMe Arch root (--partuuid), NO initrd,
#                headless (no display driver in that kernel), cmdline = L1 minus the display blacklist plus a blacklist of the whole GPU stack (the
#                modules are loaded by hand/xavier-gpu-load). Defaults: --kdir /boot/omarchy/mainline-6.18.63-gpu, --krel 6.18.63-xavier1-gpu.
#                Coexists with L1/L2 (menu digit 4 after primary=0, arch-usb=1, L1=2, L2=3: read it from `status`).
#   mainline-l4  label arch-mainline-L4, markers xavier-arch-mainline-L4 (report 24, rung E4): the SAME kernel Image + padded DTB as L3 (dir and
#                release default as L3) with the out-of-tree tegra-drm (display + render node on the OOT host1x) loaded by xavier-gpu-load from
#                stage_mainline_e4.sh: HDMI desktop AND CUDA on one boot. cmdline = L3 plus tegra_drm in the blacklist (the loader orders host1x/
#                nvgpu/tegra-drm itself) and cma=512M (scanout buffers are contiguous dma_alloc_wc() without a display IOMMU, nvgpu/nvmap use the
#                same pool). Menu digit 4 when L3 is not in the file (digits follow the label order: read it from `status`); stage one of L3/L4.
#   mainline-l5  label arch-mainline-L5, markers xavier-arch-mainline-L5 (report 28): the stabilization kernel 6.18.63-xavier2-gpu as a TEST entry next to L4: identical
#                cmdline to L4 (same GPU/display blacklist, cma=512M), its own dir (default --kdir /boot/omarchy/mainline-6.18.63-xavier2-gpu, --krel 6.18.63-xavier2-gpu), staged by
#                `stage_mainline_e4.sh stage --build xavier2`. The L4 files (/boot/omarchy/mainline-6.18.63-gpu, modules 6.18.63-xavier1-gpu) are never touched: removing the
#                L5 block is the whole rollback. Add it LAST (it never becomes DEFAULT here; set_default_label.sh owns DEFAULT). Pass the L4 label's extra args
#                (`--extra-args "$XAVIER_VIDEO_ARGS"`, the video= argument of your display, if any) so L5 boots like L4.
#   mainline-l4-prev  label arch-mainline-L4-prev, markers xavier-arch-mainline-prev-L4 (report 30, PROMOTION): the previous L4 kernel (default --kdir /boot/omarchy/mainline-6.18.63-gpu,
#                --krel 6.18.63-xavier1-gpu) kept as a menu entry for rollback after arch-mainline-L4 was rewritten to the xavier2 kernel
#                (`add --target mainline-l4 --kdir .../mainline-6.18.63-xavier2-gpu --krel 6.18.63-xavier2-gpu`: the DEFAULT label's own managed block is rewritten in place, DEFAULT/TIMEOUT untouched). Never DEFAULT. The markers are
#                deliberately not a prefix extension of the L4 ones (block matching is by prefix).
#   example: apply_extlinux_label.sh add --target mainline-l1 --partuuid <KEY_PARTUUID>
#
# Options: --extlinux FILE   operate on FILE instead of /boot/extlinux/extlinux.conf (fixture tests, no root needed)
#          --dry-run         show a unified diff, write nothing
#          --no-device-check do not require /dev/disk/by-partuuid/UUID to exist (default for --extlinux/--dry-run)
#
# Guarantees (checked again on the written file; on failure the previous file is put back):
#   * DEFAULT and TIMEOUT lines are never touched; the stock label is never changed except by `canary`; the other target's
#     block is left byte for byte as it is (it is just another label to this run).
#   * usb: the new label copies LINUX / INITRD / FDT / APPEND of the DEFAULT label token for token and replaces only
#     root=; a canary token is NOT copied. The cmdline of arch-usb therefore differs from stock only in root=.
#   * every block is delimited by its own `# BEGIN xavier-...` / `# END xavier-...` markers (they coexist with
#     omarchy-jetson-boot's `# BEGIN omarchy-jetson` block, which ignores and preserves them).
#   * backups next to the file: .xavier-orig (first state ever seen, kept) and .xavier-prev-<UTC timestamp>.
#   * atomic write (temp file in the same directory, sync, mv). Nothing else on the system is written.
set -euo pipefail

PROG=apply_extlinux_label.sh
EXTLINUX=${EXTLINUX:-/boot/extlinux/extlinux.conf}
CANARY='xavier_canary=1'
MAX_LABELS=10   # L4TLauncher honours at most 10 LABEL entries (edk2-nvidia L4TLauncher.h, as quoted by omarchy-jetson-boot)
# mainline-l1 cmdline, reasons in docs/research/omarchy-port/14-e1-mainline-boot.md section 3:
#   console=ttyTCU0 LAST (= /dev/console, so systemd/emergency output reaches the serial capture); efi=noruntime (T194 UEFI
#   runtime services fault in third-party ports); display modules held back (E1 is serial-only); no panic= (a panic hangs
#   for a cold power-cycle instead of spending warm-reset retry decrements).
MAINLINE_APPEND_L1='rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 modprobe.blacklist=tegra_drm,host1x'
# mainline-l2 (E2, report 15): L1 minus the display blacklist (host1x/tegra-drm autoload from the DT aliases), plus cma=256M:
#   the boot profile's default CMA is 32 MB and tegra-drm has no IOMMU for the display controllers (tegra194.dtsi of 6.18),
#   so every scanout buffer is a contiguous dma_alloc_wc(): a 3840x2160 XRGB8888 fbdev (33 MB) would not fit.
MAINLINE_APPEND_L2='rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 cma=256M'
# mainline-l3 (E3, report 21): headless GPU-compute rung. Differences from L1, each with its reason:
#   modprobe.blacklist=<GPU stack>  udev (DT modalias: nvidia,gv11b / nvidia,carveouts-t19x / nvidia,tegra194-host1x / tegra194-nvrm) and
#                                   systemd-modules-load would load nvgpu/nvmap/host1x/nvidia the moment the root is up; on the first
#                                   boot they are loaded by hand over ssh, one at a time (explicit `modprobe NAME` ignores the blacklist).
#                                   tegra_drm is not listed: the gpu kernel has CONFIG_TEGRA_HOST1X and CONFIG_DRM_TEGRA unset.
#   no cma=                         CONFIG_CMA_SIZE_MBYTES=256 is built into that kernel (E2 needed cma=256M only for the 32 MB default).
#   unchanged from L1               console=ttyTCU0 LAST, no initrd (xHCI firmware built in), efi=noruntime, loglevel=7, no panic=.
MAINLINE_APPEND_L3='rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv'
# mainline-l4 (E4, report 24): L3 + tegra_drm held back too (the loader loads it after nvgpu, with a skip_engines fallback) + cma=512M.
MAINLINE_APPEND_L4='rw rootwait rootfstype=ext4 console=tty0 console=ttyTCU0,115200n8 net.ifnames=0 efi=noruntime loglevel=7 firmware_class.path=/usr/lib/firmware cma=512M modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv,tegra_drm'
MAINLINE_APPEND=$MAINLINE_APPEND_L1
TARGET=usb KDIR=/boot/omarchy/mainline-6.18.63 KREL=6.18.63-xavier1 EXTRA_ARGS= KDIR_SET=0 KREL_SET=0 FDT_NAME=tegra194-p2972-0000.dtb
LABEL_NAME= MENU_LABEL= BEGIN_PREFIX= BEGIN= END_PREFIX=

die() { echo "$PROG: $*" >&2; exit 1; }
say() { echo "$PROG: $*"; }

set_target() {
  case $TARGET in
    usb)
      LABEL_NAME=arch-usb
      MENU_LABEL='Arch Linux ARM (USB key, stock kernel)'
      BEGIN_PREFIX='# BEGIN xavier-arch-usb'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh; undo with: apply_extlinux_label.sh remove)"
      END_PREFIX='# END xavier-arch-usb'
      ;;
    mainline-l1)
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L1
      MENU_LABEL="Arch Linux ARM (USB key, mainline $KREL, E1)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L1
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-L1'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l1; undo with: apply_extlinux_label.sh --target mainline-l1 remove)"
      END_PREFIX='# END xavier-arch-mainline-L1'
      ;;
    mainline-l2)
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L2
      MENU_LABEL="Arch Linux ARM (USB key, mainline $KREL, E2 display)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L2
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-L2'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l2; undo with: apply_extlinux_label.sh --target mainline-l2 remove)"
      END_PREFIX='# END xavier-arch-mainline-L2'
      ;;
    mainline-l3)
      ((KDIR_SET)) || KDIR=/boot/omarchy/mainline-6.18.63-gpu
      ((KREL_SET)) || KREL=6.18.63-xavier1-gpu
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L3
      MENU_LABEL="Arch Linux ARM (NVMe, mainline $KREL, E3 GPU)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L3
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-L3'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l3; undo with: apply_extlinux_label.sh --target mainline-l3 remove)"
      END_PREFIX='# END xavier-arch-mainline-L3'
      ;;
    mainline-l4)
      ((KDIR_SET)) || KDIR=/boot/omarchy/mainline-6.18.63-gpu
      ((KREL_SET)) || KREL=6.18.63-xavier1-gpu
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L4
      MENU_LABEL="Arch Linux ARM (NVMe, mainline $KREL, E4 display+GPU)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L4
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-L4'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l4; undo with: apply_extlinux_label.sh --target mainline-l4 remove)"
      END_PREFIX='# END xavier-arch-mainline-L4'
      ;;
    mainline-l4-dla)
      # Same kernel Image and cmdline as L4, but the experimental DLA device tree (the only difference is the two
      # nvdla nodes; container-build.sh dla-dtb refuses a DTB that differs otherwise). Never DEFAULT.
      ((KDIR_SET)) || KDIR=/boot/omarchy/mainline-6.18.63-xavier3-gpu
      ((KREL_SET)) || KREL=6.18.63-xavier3-gpu
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L4-dla
      MENU_LABEL="Arch Linux ARM (NVMe, mainline $KREL, E4 + DLA test)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L4
      FDT_NAME=tegra194-p2972-0000-dla.dtb
      # not a prefix extension of the L4 markers (block matching is by prefix)
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-dla-L4'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l4-dla; undo with: apply_extlinux_label.sh --target mainline-l4-dla remove)"
      END_PREFIX='# END xavier-arch-mainline-dla-L4'
      ;;
    mainline-l5)
      ((KDIR_SET)) || KDIR=/boot/omarchy/mainline-6.18.63-xavier2-gpu
      ((KREL_SET)) || KREL=6.18.63-xavier2-gpu
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L5
      MENU_LABEL="Arch Linux ARM (NVMe, mainline $KREL, L5 test)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L4
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-L5'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l5; undo with: apply_extlinux_label.sh --target mainline-l5 remove)"
      END_PREFIX='# END xavier-arch-mainline-L5'
      ;;
    mainline-l4-prev)
      ((KDIR_SET)) || KDIR=/boot/omarchy/mainline-6.18.63-gpu
      ((KREL_SET)) || KREL=6.18.63-xavier1-gpu
      [[ $KDIR == /* && $KDIR != *[[:space:]]* ]] || die "--kdir must be an absolute path without blanks: '$KDIR'"
      [[ $KREL =~ ^[0-9A-Za-z._+-]+$ ]] || die "--krel has odd characters: '$KREL'"
      LABEL_NAME=arch-mainline-L4-prev
      MENU_LABEL="Arch Linux ARM (NVMe, mainline $KREL, L4-prev rollback)"
      MAINLINE_APPEND=$MAINLINE_APPEND_L4
      # the markers are NOT a prefix-extension of the L4 ones (marker matching is by prefix): `xavier-arch-mainline-prev-L4`
      BEGIN_PREFIX='# BEGIN xavier-arch-mainline-prev-L4'
      BEGIN="$BEGIN_PREFIX (managed by apply_extlinux_label.sh --target mainline-l4-prev; undo with: apply_extlinux_label.sh --target mainline-l4-prev remove)"
      END_PREFIX='# END xavier-arch-mainline-prev-L4'
      ;;
    *) die "unknown --target '$TARGET' (usb|mainline-l1|mainline-l2|mainline-l3|mainline-l4|mainline-l4-dla|mainline-l5|mainline-l4-prev)" ;;
  esac
}

cmd=${1:-}
[[ -n $cmd ]] || { sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift
PARTUUID= DRY=0 DEVCHECK=1 REMOVE=0 CUSTOM=0 FDT_OVERRIDE=
while (($#)); do
  case $1 in
    --partuuid) (($# >= 2)) || die "--partuuid needs a value"; PARTUUID=${2,,}; shift 2 ;;
    --extlinux) (($# >= 2)) || die "--extlinux needs a file"; EXTLINUX=$2; CUSTOM=1; shift 2 ;;
    --target) (($# >= 2)) || die "--target needs a value"; TARGET=$2; shift 2 ;;
    --kdir) (($# >= 2)) || die "--kdir needs a directory"; KDIR=${2%/}; KDIR_SET=1; shift 2 ;;
    --krel) (($# >= 2)) || die "--krel needs a kernel release"; KREL=$2; KREL_SET=1; shift 2 ;;
    --fdt) (($# >= 2)) || die "--fdt needs a DTB filename"; FDT_OVERRIDE=$2; shift 2 ;;
    --extra-args) (($# >= 2)) || die "--extra-args needs a string"; EXTRA_ARGS=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    --no-device-check) DEVCHECK=0; shift ;;
    --remove) REMOVE=1; shift ;;
    -h | --help) sed -n '2,55p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
set_target
if [[ -n $FDT_OVERRIDE ]]; then
  [[ $FDT_OVERRIDE =~ ^[0-9A-Za-z._-]+$ ]] || die "--fdt must be a filename (no slashes/spaces): '$FDT_OVERRIDE'"
  FDT_NAME=$FDT_OVERRIDE
fi
((CUSTOM == 0 && DRY == 0)) || DEVCHECK=0

trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }

# --- parse -------------------------------------------------------------------------------------------
lines=() base_lines=() block_present=0
load() {
  [[ -f $EXTLINUX ]] || die "$EXTLINUX does not exist"
  mapfile -t lines <"$EXTLINUX"
  base_lines=() block_present=0
  local in=0 line
  for line in "${lines[@]}"; do
    if [[ $line == "$BEGIN_PREFIX"* ]]; then
      if ((in)); then die "$EXTLINUX: nested '$BEGIN_PREFIX' markers"; fi
      in=1; block_present=1; continue
    fi
    if [[ $line == "$END_PREFIX"* ]]; then
      if ((!in)); then die "$EXTLINUX: '$END_PREFIX' without a begin marker"; fi
      in=0; continue
    fi
    if ((!in)); then base_lines+=("$line"); fi
  done
  if ((in)); then die "$EXTLINUX: '$BEGIN_PREFIX' has no end marker (hand-edited?). Fix by hand."; fi
}

d_default= d_timeout= lab_names=() lab_linux=() lab_initrd=() lab_fdt=() lab_append=() lab_append_line=()
parse() { # of base_lines
  d_default= d_timeout= lab_names=() lab_linux=() lab_initrd=() lab_fdt=() lab_append=() lab_append_line=()
  local i=-1 n line rest
  for n in "${!base_lines[@]}"; do
    line=$(trim "${base_lines[n]%%#*}")
    [[ -n $line ]] || continue
    case $line in
      DEFAULT | DEFAULT\ *) d_default=$(trim "${line#DEFAULT}") ;;
      TIMEOUT | TIMEOUT\ *) d_timeout=$(trim "${line#TIMEOUT}") ;;
      LABEL\ *)
        i=$((i + 1)); lab_names[i]=$(trim "${line#LABEL}")
        lab_linux[i]= lab_initrd[i]= lab_fdt[i]= lab_append[i]= lab_append_line[i]=
        ;;
      LINUX\ *) if ((i >= 0)); then lab_linux[i]=$(trim "${line#LINUX}"); fi ;;
      INITRD\ *) if ((i >= 0)); then lab_initrd[i]=$(trim "${line#INITRD}"); fi ;;
      FDT\ *) if ((i >= 0)); then lab_fdt[i]=$(trim "${line#FDT}"); fi ;;
      APPEND\ *) if ((i >= 0)); then rest=$(trim "${line#APPEND}"); lab_append[i]=$rest; lab_append_line[i]=$n; fi ;;
    esac
  done
}

default_index() { # prints the index of the DEFAULT label or fails
  local i
  [[ -n $d_default ]] || die "$EXTLINUX has no DEFAULT line"
  for i in "${!lab_names[@]}"; do
    if [[ ${lab_names[i]} == "$d_default" ]]; then printf '%s' "$i"; return 0; fi
  done
  die "DEFAULT '$d_default' matches no LABEL in $EXTLINUX"
}

# stock append minus canary, with root= replaced
make_append() { # $1 stock append, $2 partuuid
  local tok out= seen=0
  for tok in $1; do   # intentional word splitting; no globbing of ${cbootargs} (no wildcard chars)
    [[ $tok != "$CANARY" ]] || continue
    if [[ $tok == root=* ]]; then
      if ((!seen)); then out+="${out:+ }root=PARTUUID=$2"; seen=1; fi
      continue
    fi
    out+="${out:+ }$tok"
  done
  ((seen)) || out+="${out:+ }root=PARTUUID=$2"
  printf '%s' "$out"
}

check_partuuid() {
  [[ $PARTUUID =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
    || die "--partuuid must be a lowercase GUID (NVIDIA's initrd only accepts [0-9a-f] in root=PARTUUID=...): '$PARTUUID'"
}

render_block_usb() { # needs parse() done on base_lines
  local di stock_append
  check_partuuid
  di=$(default_index)
  [[ ${lab_names[di]} != "$LABEL_NAME" ]] || die "DEFAULT is already $LABEL_NAME: refusing"
  [[ -n ${lab_linux[di]} ]] || die "the DEFAULT label '${lab_names[di]}' has no LINUX line"
  [[ -n ${lab_append[di]} ]] || die "the DEFAULT label '${lab_names[di]}' has no APPEND line"
  stock_append=${lab_append[di]}
  [[ $stock_append == *'${cbootargs}'* ]] || die "stock APPEND has no \${cbootargs}: unexpected layout, not guessing"
  printf '%s\n' "$BEGIN"
  printf 'LABEL %s\n' "$LABEL_NAME"
  printf '      MENU LABEL %s\n' "$MENU_LABEL"
  printf '      LINUX %s\n' "${lab_linux[di]}"
  [[ -z ${lab_fdt[di]} ]] || printf '      FDT %s\n' "${lab_fdt[di]}"
  [[ -z ${lab_initrd[di]} ]] || printf '      INITRD %s\n' "${lab_initrd[di]}"
  printf '      APPEND %s\n' "$(make_append "$stock_append" "$PARTUUID")"
  printf '%s\n' "$END_PREFIX"
}

# The mainline label shares nothing with the stock label except the DEFAULT guard: own kernel, own DTB, no INITRD,
# no ${cbootargs} (Phase C showed UEFI contributes nothing visible; one unknown less on a first boot).
render_block_mainline() {
  local di
  check_partuuid
  di=$(default_index)
  [[ ${lab_names[di]} != "$LABEL_NAME" ]] || die "DEFAULT is already $LABEL_NAME: refusing"
  printf '%s\n' "$BEGIN"
  printf 'LABEL %s\n' "$LABEL_NAME"
  printf '      MENU LABEL %s\n' "$MENU_LABEL"
  printf '      LINUX %s/Image-%s\n' "$KDIR" "$KREL"
  printf '      FDT %s/%s\n' "$KDIR" "$FDT_NAME"
  printf '      APPEND root=PARTUUID=%s %s%s\n' "$PARTUUID" "$MAINLINE_APPEND" "${EXTRA_ARGS:+ $EXTRA_ARGS}"
  printf '%s\n' "$END_PREFIX"
}

render_block() {
  case $TARGET in
    usb) render_block_usb ;;
    mainline-l1 | mainline-l2 | mainline-l3 | mainline-l4 | mainline-l4-dla | mainline-l5 | mainline-l4-prev) render_block_mainline ;;
  esac
}

# big-endian u32 at byte offset $2 of file $1
be32() { local h; h=$(od -An -tx1 -j"$2" -N4 "$1" | tr -d ' \n'); echo $((16#$h)); }

# The files L4TLauncher will load must exist on this filesystem, be an arm64 Image and a DTB with 64 KiB of free
# space (a DTB without free capacity is rejected by the EFI stub when UEFI applies overlays; report 09 section 2.1).
check_mainline_files() {
  local img=$KDIR/Image-$KREL dtb=$KDIR/$FDT_NAME tot used size
  [[ -f $img && -f $dtb ]] || die "missing $img or $dtb: stage them first (L4TLauncher loads them from this filesystem)"
  [[ $(od -An -tx1 -N2 "$img" | tr -d ' \n') == 4d5a ]] || die "$img: no 'MZ' at offset 0 (not an EFI-stub arm64 Image)"
  [[ $(od -An -tx1 -j56 -N4 "$img" | tr -d ' \n') == 41524d64 ]] || die "$img: no 'ARM\\x64' magic at offset 56"
  [[ $(od -An -tx1 -N4 "$dtb" | tr -d ' \n') == d00dfeed ]] || die "$dtb: not a flattened device tree"
  tot=$(be32 "$dtb" 4); used=$(($(be32 "$dtb" 12) + $(be32 "$dtb" 32))); size=$(wc -c <"$dtb")
  ((size >= tot)) || die "$dtb: file ($size B) is shorter than its totalsize ($tot B): truncated copy"
  ((tot - used >= 32768)) || die "$dtb: only $((tot - used)) free bytes inside totalsize: use the 64 KiB padded DTB, not *.unpadded.dtb"
}

# --- write -------------------------------------------------------------------------------------------
require_root() { ((CUSTOM || DRY || EUID == 0)) || die "run as root (sudo), or use --dry-run / --extlinux FILE"; }

# commit FILE_CONTENT_PATH: diff / backup / atomic replace / verify
commit() { # $1 temp file holding the new content, $2 verifier function name
  local new=$1 verifier=$2 ts bak tmp k=0
  if cmp -s "$EXTLINUX" "$new"; then say "no change: $EXTLINUX already up to date"; return 0; fi
  if ((DRY)); then say "dry run, would change $EXTLINUX:"; diff -u "$EXTLINUX" "$new" || true; return 0; fi
  require_root
  ts=$(date -u +%Y%m%dT%H%M%SZ)
  [[ -e $EXTLINUX.xavier-orig ]] || cp -p -- "$EXTLINUX" "$EXTLINUX.xavier-orig"
  bak=$EXTLINUX.xavier-prev-$ts
  while [[ -e $bak || -L $bak ]]; do k=$((k + 1)); bak=$EXTLINUX.xavier-prev-$ts.$k; done
  cp -p -- "$EXTLINUX" "$bak"
  tmp=$(mktemp "$EXTLINUX.tmp.XXXXXX")
  cat "$new" >"$tmp"
  chmod --reference="$EXTLINUX" "$tmp" 2>/dev/null || chmod 644 "$tmp"
  sync "$tmp" 2>/dev/null || sync
  mv -f -- "$tmp" "$EXTLINUX"
  sync
  if ! "$verifier"; then
    cp -p -- "$bak" "$EXTLINUX.restore.$$" && mv -f -- "$EXTLINUX.restore.$$" "$EXTLINUX" && sync
    die "verification of the written file FAILED; the previous content was restored (backup $bak)"
  fi
  say "wrote $EXTLINUX (backups: $EXTLINUX.xavier-orig = first state seen, $bak = before this change)"
}

# verification state captured before the change
pre_default= pre_timeout= pre_labels= pre_count=0
snapshot_pre() { load; parse; pre_default=$d_default; pre_timeout=$d_timeout; pre_labels=${lab_names[*]}; pre_count=${#lab_names[@]}; }

verify_add() {
  load; parse
  local fail=0 i found=-1 root_ok=0
  [[ $d_default == "$pre_default" ]] || { echo "FAIL DEFAULT changed ('$pre_default' -> '$d_default')"; fail=1; }
  [[ $d_timeout == "$pre_timeout" ]] || { echo "FAIL TIMEOUT changed ('$pre_timeout' -> '$d_timeout')"; fail=1; }
  ((${#lab_names[@]} == pre_count)) || { echo "FAIL base labels changed"; fail=1; }
  # parse the whole file (block included) the way L4TLauncher sees it
  local save=("${base_lines[@]}")
  base_lines=("${lines[@]}"); parse
  for i in "${!lab_names[@]}"; do [[ ${lab_names[i]} == "$LABEL_NAME" ]] && found=$i; done
  ((found >= 0)) || { echo "FAIL label $LABEL_NAME missing after write"; fail=1; }
  if ((found >= 0)); then
    [[ ${lab_append[found]} == *"root=PARTUUID=$PARTUUID"* ]] && root_ok=1
    ((root_ok)) || { echo "FAIL $LABEL_NAME APPEND has no root=PARTUUID=$PARTUUID"; fail=1; }
    [[ ${lab_append[found]} != *"$CANARY"* ]] || { echo "FAIL $LABEL_NAME APPEND carries the canary"; fail=1; }
    case $TARGET in
      usb) [[ ${lab_append[found]} == *'${cbootargs}'* ]] || { echo "FAIL $LABEL_NAME APPEND lacks \${cbootargs}"; fail=1; } ;;
      mainline-l1 | mainline-l2 | mainline-l3 | mainline-l4 | mainline-l4-dla | mainline-l5 | mainline-l4-prev)
        [[ ${lab_linux[found]} == "$KDIR/Image-$KREL" ]] || { echo "FAIL $LABEL_NAME LINUX is '${lab_linux[found]}'"; fail=1; }
        [[ ${lab_fdt[found]} == "$KDIR/$FDT_NAME" ]] || { echo "FAIL $LABEL_NAME FDT is '${lab_fdt[found]}'"; fail=1; }
        [[ -z ${lab_initrd[found]} ]] || { echo "FAIL $LABEL_NAME has an INITRD"; fail=1; }
        [[ ${lab_append[found]} == *"console=ttyTCU0,115200n8"* ]] || { echo "FAIL $LABEL_NAME APPEND lacks the serial console"; fail=1; }
        if [[ $TARGET == mainline-l2 && $EXTRA_ARGS != *tegra_drm* && ${lab_append[found]} == *tegra_drm* ]]; then
          echo "FAIL $LABEL_NAME APPEND blacklists tegra_drm (E2 is the display rung)"; fail=1
        fi
        if [[ $TARGET == mainline-l3 && ${lab_append[found]} != *modprobe.blacklist=*nvgpu* ]]; then
          echo "FAIL $LABEL_NAME APPEND does not hold back the GPU stack (modprobe.blacklist=...nvgpu...)"; fail=1
        fi
        if [[ ( $TARGET == mainline-l4 || $TARGET == mainline-l4-dla || $TARGET == mainline-l5 || $TARGET == mainline-l4-prev ) && ( ${lab_append[found]} != *modprobe.blacklist=*nvgpu* || ${lab_append[found]} != *modprobe.blacklist=*tegra_drm* ) ]]; then
          echo "FAIL $LABEL_NAME APPEND does not hold back the GPU stack and tegra_drm (modprobe.blacklist=...nvgpu...tegra_drm...)"; fail=1
        fi
        ;;
    esac
  fi
  ((${#lab_names[@]} <= MAX_LABELS)) || { echo "FAIL more than $MAX_LABELS labels: L4TLauncher ignores the rest"; fail=1; }
  base_lines=("${save[@]}"); parse
  return $fail
}

verify_remove() {
  load; parse
  [[ $d_default == "$pre_default" && $d_timeout == "$pre_timeout" ]] || { echo "FAIL DEFAULT/TIMEOUT changed"; return 1; }
  ((block_present == 0)) || { echo "FAIL block still present"; return 1; }
  return 0
}

verify_canary() {
  load; parse
  [[ $d_default == "$pre_default" && $d_timeout == "$pre_timeout" ]] || { echo "FAIL DEFAULT/TIMEOUT changed"; return 1; }
  [[ ${lab_names[*]} == "$pre_labels" ]] || { echo "FAIL labels changed"; return 1; }
  return 0
}

NEW=$(mktemp)
trap 'rm -f "$NEW"' EXIT

# --- commands ----------------------------------------------------------------------------------------
cmd_status() {
  load; parse
  local i own_present=$block_present
  echo "file:      $EXTLINUX"
  echo "DEFAULT:   $d_default"
  echo "TIMEOUT:   $d_timeout (x 0.1 s)"
  echo "target:    $TARGET (label $LABEL_NAME, block: $([[ $own_present = 1 ]] && echo present || echo absent))"
  for i in "${!lab_names[@]}"; do
    if [[ ${lab_append[i]} == *"$CANARY"* ]]; then echo "canary:    present on label ${lab_names[i]}"; fi
  done
  if ((own_present)); then
    echo "--- block"; local in=0 line
    for line in "${lines[@]}"; do
      [[ $line == "$BEGIN_PREFIX"* ]] && in=1
      ((!in)) || echo "$line"
      [[ $line == "$END_PREFIX"* ]] && in=0
    done
  fi
  # every label as L4TLauncher numbers it (0-based digit on the serial console, "Press 0-N within 3.0 s")
  base_lines=("${lines[@]}"); parse
  echo "--- menu (digit = label, every block included)"
  for i in "${!lab_names[@]}"; do
    echo "  $i = ${lab_names[i]}$([[ ${lab_names[i]} == "$d_default" ]] && echo '  [DEFAULT]')"
  done
}

cmd_render() { load; parse; [[ -n $PARTUUID ]] || die "render needs --partuuid"; render_block; }

cmd_add() {
  [[ -n $PARTUUID ]] || die "add needs --partuuid UUID (lowercase; printed by prepare_usb.sh)"
  if ((DEVCHECK)) && [[ ! -e /dev/disk/by-partuuid/$PARTUUID ]]; then
    die "/dev/disk/by-partuuid/$PARTUUID does not exist: the key is not plugged in or has another PARTUUID (--no-device-check overrides)"
  fi
  if [[ $TARGET == mainline-l* ]] && ((!CUSTOM)); then check_mainline_files; fi
  snapshot_pre
  local i
  for i in "${!lab_names[@]}"; do
    [[ ${lab_names[i]} != "$LABEL_NAME" ]] || die "label $LABEL_NAME already exists outside the managed block (hand-edited?): not adding a duplicate"
  done
  ((${#lab_names[@]} < MAX_LABELS)) || die "already $MAX_LABELS labels"
  local block content line in=0
  block=$(render_block)
  if ((block_present)); then
    # an existing managed block is replaced where it stands: re-appending moved it behind the other managed blocks on every run, so `add` was
    # idempotent only for the last block (found by the Ansible container test, ADR 0012)
    : >"$NEW"
    for line in "${lines[@]}"; do
      if [[ $line == "$BEGIN_PREFIX"* ]]; then printf '%s\n' "$block" >>"$NEW"; in=1; continue; fi
      if ((in)); then [[ $line == "$END_PREFIX"* ]] && in=0; continue; fi
      printf '%s\n' "$line" >>"$NEW"
    done
  else
    content=$(printf '%s\n' "${base_lines[@]}")   # command substitution drops trailing blank lines
    printf '%s\n\n%s\n' "$content" "$block" >"$NEW"
  fi
  commit "$NEW" verify_add
}

cmd_remove() {
  snapshot_pre
  if ((!block_present)); then say "no $LABEL_NAME block in $EXTLINUX: nothing to do"; return 0; fi
  ((${#lab_names[@]} >= 1)) || die "removing the block would leave no LABEL: refusing"
  local content
  content=$(printf '%s\n' "${base_lines[@]}")
  printf '%s\n' "$content" >"$NEW"
  commit "$NEW" verify_remove
}

cmd_canary() {
  snapshot_pre
  local di n line out base_i=0 in=0
  di=$(default_index)
  n=${lab_append_line[di]:-}
  [[ -n $n ]] || die "the DEFAULT label has no APPEND line"
  line=${base_lines[n]}
  if ((REMOVE)); then
    out=${line// $CANARY/}
  elif [[ " $line " == *" $CANARY "* ]]; then
    out=$line
  else
    out="$line $CANARY"
  fi
  # rebuild the full file: replace that one base line, keep a foreign/our block where it is
  : >"$NEW"
  for line in "${lines[@]}"; do
    if [[ $line == "$BEGIN_PREFIX"* ]]; then in=1; fi
    if ((in)); then
      printf '%s\n' "$line" >>"$NEW"
      if [[ $line == "$END_PREFIX"* ]]; then in=0; fi
      continue
    fi
    if ((base_i == n)); then printf '%s\n' "$out" >>"$NEW"; else printf '%s\n' "$line" >>"$NEW"; fi
    base_i=$((base_i + 1))
  done
  commit "$NEW" verify_canary
}

case $cmd in
  status) cmd_status ;;
  render) cmd_render ;;
  add) cmd_add ;;
  remove) cmd_remove ;;
  canary) cmd_canary ;;
  *) die "unknown command '$cmd' (status|render|add|remove|canary)" ;;
esac
