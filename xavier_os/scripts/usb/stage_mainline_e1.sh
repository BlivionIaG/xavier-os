#!/usr/bin/env bash
# stage_mainline_e1.sh - put the mainline boot artifacts where L4TLauncher and the Arch key need them (E1) and install the E2 rootfs overlay.
# Runs ON THE BOARD (Ubuntu), as root, with the USB key plugged in. Owner: E1Boot (stage), E2Prep (config). Why: reports 14 (rung E1) and
# 15 (rung E2); the Image and the DTB must live on the extlinux filesystem (NVMe APP), the modules and the overlay in the key's rootfs.
#
#   stage_mainline_e1.sh status                 read only: artifact hashes, staged files, key presence
#   stage_mainline_e1.sh stage  [--dir DIR]     verify sha256 of both tarballs in DIR (default /tmp/e1), then
#                                                 1. APP:   /boot/omarchy/mainline-6.18.63/{Image-6.18.63-xavier1,tegra194-p2972-0000.dtb}
#                                                           (new names; a different existing file is refused, an identical one is kept)
#                                                 2. key:   mount the ARCH-ROOT partition rw, extract lib/modules/6.18.63-xavier1 into
#                                                           <key>/usr/lib/modules/ (never replaces the /lib -> usr/lib symlink), check
#                                                           every module path of modules.dep, umount, fsck -fn the key
#   stage_mainline_e1.sh unstage                remove exactly what `stage` wrote (APP files + directory if empty, key modules dir)
#   stage_mainline_e1.sh config [--mac MAC] [--root DIR]
#                                               E2 overlay into the key's rootfs (mounts the key rw, fsck -fn after; no tarball, no APP, no extlinux):
#                                                 etc/systemd/network/10-eth0.link (+ networkd drop-in): MACAddress=<the board's MAC: --mac or XOS_BOARD_MAC>
#                                                 usr/local/sbin/xavier-emc-pin, xavier-emc-pin.service (enabled), etc/xavier/emc-pin.conf (EMC pin)
#                                                 nvpmodel.service drop-in (skipped on kernels whose release contains "xavier")
#                                               every file carries the marker "managed by stage_mainline_e1.sh config"; a same-named file without it is
#                                               refused; idempotent; --root DIR works on an already mounted tree (fixture tests)
#   stage_mainline_e1.sh unconfig [--root DIR]  remove exactly what `config` wrote
#   stage_mainline_e1.sh print link|networkd|emc-pin|emc-service|emc-conf|nvpmodel      show one payload (no root needed)
# Options: --dir DIR  --replace (overwrite a staged modules dir whose modules.dep differs; refresh emc-pin.conf)  --no-fsck  --keep-mounted
#          --mac MAC  --root DIR  --sums FILE  --partuuid GUID     env: KREL SHA_BOOT SHA_MODS (override), KDIR KEY_PARTUUID XOS_KEY_PARTUUID XOS_BOARD_MAC KEYDEV MNT
#
# The sha256 of the artifacts come from SHA256SUMS.kernel next to the tarballs (the build's own file), see sums_sha below.
# Idempotent: a second `stage` or `config` changes nothing. Never touches extlinux.conf (apply_extlinux_label.sh does) or /boot/Image,
# /boot/initrd, UEFI variables, partitions or filesystem features.
set -euo pipefail

PROG=stage_mainline_e1.sh
# Config reader (this script runs on the board: use the xavier-os lib when it was copied along, else the environment alone).
if [[ -r ${BASH_SOURCE[0]%/*}/../../ship/lib/xos-env.sh ]]; then
  # shellcheck source=/dev/null
  . "${BASH_SOURCE[0]%/*}/../../ship/lib/xos-env.sh"
else
  xos_cfg() { local v=${!1:-}; [[ -n $v ]] && printf %s "$v"; }
  xos_cfg_any() { local k; for k in "$@"; do xos_cfg "$k" && return 0; done; return 1; }
fi
KREL=${KREL:-6.18.63-xavier1}                          # env overrides: another build of the same recipe (e.g. VARIANT=e2 -xavier2)
SHA_BOOT=${SHA_BOOT:-}   # optional override; default: the SHA256SUMS.kernel entry of the tarball
SHA_MODS=${SHA_MODS:-}
SUMS=()
TAR_BOOT=xavier-mainline-boot-boot-$KREL.tar.zst
TAR_MODS=xavier-mainline-boot-modules-$KREL.tar.zst
KDIR=${KDIR:-/boot/omarchy/mainline-6.18.63}          # env overrides exist for loop-device tests only
KEY_PARTUUID=${KEY_PARTUUID:-$(xos_cfg XOS_KEY_PARTUUID || true)}   # the ARCH-ROOT partition of the key (prepare_usb.sh prints it)
MNT=${MNT:-/mnt/arch-key}
DIR=/tmp/e1 REPLACE=0 FSCK=1 KEEP=0 ROOT= PRINT_ARG=

die() { echo "$PROG: $*" >&2; exit 1; }
say() { echo "$PROG: $*"; }

cmd=${1:-}
[[ -n $cmd ]] || { sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift
while (($#)); do
  case $1 in
    --dir) (($# >= 2)) || die "--dir needs a directory"; DIR=${2%/}; shift 2 ;;
    --replace) REPLACE=1; shift ;;
    --root) (($# >= 2)) || die "--root needs a mounted rootfs directory"; ROOT=${2%/}; shift 2 ;;
    --mac) (($# >= 2)) || die "--mac needs xx:xx:xx:xx:xx:xx"; ETH_MAC=${2,,}; shift 2 ;;
    --sums) (($# >= 2)) || die "--sums needs a sha256sum-format file"; SUMS+=("$2"); shift 2 ;;
    --partuuid) (($# >= 2)) || die "--partuuid needs the key's PARTUUID"; KEY_PARTUUID=${2,,}; shift 2 ;;
    link | networkd | emc-pin | emc-service | emc-conf | nvpmodel) PRINT_ARG=$1; shift ;;
    --no-fsck) FSCK=0; shift ;;
    --keep-mounted) KEEP=1; shift ;;
    -h | --help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
((EUID == 0)) || [[ $cmd == status || $cmd == print ]] || die "run as root (sudo)"

KEYDEV=${KEYDEV:-${KEY_PARTUUID:+/dev/disk/by-partuuid/$KEY_PARTUUID}}   # env override for loop-device tests only
WORK= MOUNTED=0
cleanup() {
  if ((MOUNTED && !KEEP)); then sync; umount "$MNT" 2>/dev/null && say "unmounted $MNT"; fi
  [[ -z $WORK ]] || rm -rf "$WORK"
}
trap cleanup EXIT

zstd_dc() { # $1 file -> stdout; Ubuntu 20.04 has no tar --zstd, and may lack zstd: fall back to the key's own (Arch) zstd
  if command -v zstd >/dev/null 2>&1; then zstd -dc "$1"
  elif ((MOUNTED)) && [[ -x $MNT/usr/bin/zstd ]]; then chroot "$MNT" /usr/bin/zstd -dc <"$1"
  else die "no zstd on the board and the key is not mounted yet (use the key's zstd, or send an uncompressed tar)"; fi
}

# sha256 of the artifacts: <DIR>/SHA256SUMS.kernel as written by xavier_os/kernel-mainline/container-build.sh (sha256sum -c format), or the
# files named with --sums FILE (repeatable). Env SHA_BOOT / SHA_MODS override one entry. A missing sums file or entry stops the run.
sums_sha() { # NAME -> its sha256 from the sums files (first hit); rc 1 when there is none
  local f s
  for f in ${SUMS[@]+"${SUMS[@]}"} "$DIR/SHA256SUMS.kernel"; do
    [[ -f $f ]] || continue
    s=$(awk -v n="$1" '{ sub(/^\*/, "", $2); if ($2 == n) { print $1; exit } }' "$f")
    [[ -n $s ]] && { printf '%s' "$s"; return 0; }
  done
  return 1
}
tar_sha() { local v=${!2:-}; [[ -n $v ]] || v=$(sums_sha "$1" || true); printf '%s' "$v"; }   # $1 file name, $2 name of the SHA_* override variable

check_tarballs() {
  local f exp
  for f in "$TAR_BOOT:SHA_BOOT" "$TAR_MODS:SHA_MODS"; do
    exp=$(tar_sha "${f%%:*}" "${f#*:}"); f=${f%%:*}
    [[ -f $DIR/$f ]] || die "$DIR/$f missing (copy it from the build output, next to its SHA256SUMS.kernel)"
    [[ -n $exp ]] || die "no sha256 for $f: put the build's SHA256SUMS.kernel in $DIR or pass --sums FILE (or set SHA_BOOT / SHA_MODS)"
    [[ $(sha256sum "$DIR/$f" | cut -d' ' -f1) == "$exp" ]] || die "$DIR/$f: sha256 mismatch (expected $exp)"
    say "sha256 OK $f"
  done
}

wake_usb() { # a hot-plugged key is not seen until the xHCI root hubs are awake (07 section 9.5)
  local h
  for h in /sys/bus/usb/devices/usb1 /sys/bus/usb/devices/usb2; do
    [[ -w $h/power/control ]] && echo on >"$h/power/control" || true
  done
}

find_key() {
  local i
  [[ -n $KEYDEV ]] || die "no key partition: set XOS_KEY_PARTUUID (the ARCH-ROOT PARTUUID) in the environment or the xavier-os config, or pass --partuuid"
  [[ -e $KEYDEV ]] || wake_usb
  for i in $(seq 1 20); do [[ -e $KEYDEV ]] && break; sleep 1; done
  [[ -e $KEYDEV ]] || die "key $KEYDEV not found (not plugged in? dmesg | tail)"
  [[ $(blkid -o value -s TYPE "$KEYDEV") == ext4 && $(blkid -o value -s LABEL "$KEYDEV") == ARCH-ROOT ]] \
    || die "$KEYDEV is not the ext4 ARCH-ROOT partition"
}

mount_key() {
  local src
  find_key
  src=$(readlink -f "$KEYDEV")
  if findmnt -rn -S "$src" >/dev/null; then die "$src is already mounted: $(findmnt -rn -S "$src" -o TARGET | head -1)"; fi
  mkdir -p "$MNT"
  mount -o rw,noatime "$KEYDEV" "$MNT"
  MOUNTED=1
  [[ -f $MNT/etc/xavier-usb-release && -L $MNT/lib && -d $MNT/usr/lib/modules ]] \
    || die "the key's rootfs does not look like the Phase C Arch tree (no etc/xavier-usb-release, /lib symlink or usr/lib/modules)"
  say "key mounted rw on $MNT; usr/lib/modules: $(ls "$MNT/usr/lib/modules" | tr '\n' ' ')"
}

stage_app() {
  local d=$WORK/boot f src dst
  mkdir -p "$d"
  zstd_dc "$DIR/$TAR_BOOT" | tar -xf - -C "$d" "boot/Image-$KREL" boot/tegra194-p2972-0000.dtb
  mkdir -p "$KDIR"
  for f in "Image-$KREL" tegra194-p2972-0000.dtb; do
    src=$d/boot/$f
    dst=$KDIR/$f
    if [[ -e $dst ]]; then
      cmp -s "$src" "$dst" && { say "keep $dst (identical)"; continue; }
      die "$dst exists and differs: not overwriting"
    fi
    cp -- "$src" "$dst.part"
    sync "$dst.part" 2>/dev/null || sync
    mv -- "$dst.part" "$dst"
  done
  sync
  echo 3 >/proc/sys/vm/drop_caches   # make the read-back below come from the NVMe, not the page cache
  for f in "Image-$KREL" tegra194-p2972-0000.dtb; do
    cmp -s "$d/boot/$f" "$KDIR/$f" || die "read-back of $KDIR/$f differs from the tarball member"
  done
  chmod 0644 "$KDIR/Image-$KREL" "$KDIR/tegra194-p2972-0000.dtb"
  say "APP: $(sha256sum "$KDIR/Image-$KREL" "$KDIR/tegra194-p2972-0000.dtb" | tr '\n' ' ')"
}

stage_key() {
  local dest=$MNT/usr/lib/modules/$KREL new n_tar n_fs f bad=0 want
  ((MOUNTED)) || die "internal: key not mounted"
  zstd_dc "$DIR/$TAR_MODS" | tar -tf - >"$WORK/modules.list"
  want=$(zstd_dc "$DIR/$TAR_MODS" | tar -xOf - "lib/modules/$KREL/modules.dep" | sha256sum | cut -d' ' -f1)
  if [[ -d $dest ]]; then
    if [[ $(sha256sum "$dest/modules.dep" 2>/dev/null | cut -d' ' -f1) == "$want" ]]; then
      say "key already has $dest with the same modules.dep: keeping"
    elif ((REPLACE)); then
      say "--replace: removing $dest"; rm -rf -- "$dest"
    else die "$dest exists with a different modules.dep (--replace to overwrite)"; fi
  fi
  if [[ ! -d $dest ]]; then
    # strip "lib/": extracts into <key>/usr/lib/modules/<krel>; the /lib -> usr/lib symlink is never replaced
    zstd_dc "$DIR/$TAR_MODS" | tar -xpf - -C "$MNT/usr/lib" --strip-components=1 "lib/modules/$KREL"
    sync
  fi
  new=$(grep -vc '/$' "$WORK/modules.list" || true)
  n_tar=$new
  n_fs=$(find "$dest" ! -type d | wc -l)
  [[ $n_tar == "$n_fs" ]] || die "file count differs: tarball $n_tar, key $n_fs"
  while IFS= read -r f; do
    [[ -f $dest/${f%%:*} ]] || { echo "missing: ${f%%:*}"; bad=1; }
  done < <(cut -d: -f1 "$dest/modules.dep")
  ((bad == 0)) || die "modules.dep lists files that are not on the key"
  [[ -L $MNT/lib && $(readlink "$MNT/lib") == usr/lib ]] || die "the key's /lib symlink changed"
  say "key: $dest has $n_fs files, every modules.dep path exists; /lib -> usr/lib intact; other module dirs: $(ls "$MNT/usr/lib/modules" | tr '\n' ' ')"
}

finish_key() { # umount, then a read-only fsck of the key
  ((KEEP)) && return 0
  sync; umount "$MNT"; MOUNTED=0
  if ((FSCK)); then
    say "e2fsck -fn $KEYDEV (read only)"
    timeout 600 e2fsck -fn "$KEYDEV" || die "e2fsck reported problems on the key"
  fi
}

cmd_status() {
  local f exp v
  echo "artifacts in $DIR:"
  for f in "$TAR_BOOT:SHA_BOOT" "$TAR_MODS:SHA_MODS"; do
    if [[ -f $DIR/${f%%:*} ]]; then
      exp=$(tar_sha "${f%%:*}" "${f#*:}")
      if [[ -z $exp ]]; then v="UNKNOWN (no SHA256SUMS.kernel entry; --sums FILE)"
      elif [[ $(sha256sum "$DIR/${f%%:*}" | cut -d' ' -f1) == "$exp" ]]; then v=OK; else v=MISMATCH; fi
      echo "  ${f%%:*} sha256 $v"
    else echo "  ${f%%:*} absent"; fi
  done
  echo "APP $KDIR:"; ls -l "$KDIR" 2>/dev/null || echo "  absent"
  echo "key ${KEYDEV:-<unset: XOS_KEY_PARTUUID or --partuuid>}: $([[ -n $KEYDEV && -e $KEYDEV ]] && echo present || echo absent)"
  echo "extlinux filesystem: $(findmnt -no SOURCE,FSTYPE / )"
}

cmd_stage() {
  check_tarballs
  WORK=$(mktemp -d /tmp/stage-e1.XXXXXX)
  mount_key        # first: a missing key must stop everything before APP changes; the key's zstd is the fallback decompressor
  stage_key
  stage_app
  finish_key
  say "done. Next: apply_extlinux_label.sh add --target mainline-l1 --partuuid $KEY_PARTUUID --dry-run, then without --dry-run"
}

cmd_unstage() {
  local f
  for f in "Image-$KREL" tegra194-p2972-0000.dtb; do rm -f -- "$KDIR/$f" "$KDIR/$f.part"; done
  rmdir "$KDIR" 2>/dev/null && say "removed $KDIR" || true
  mount_key
  rm -rf -- "${MNT:?}/usr/lib/modules/$KREL"
  sync
  say "removed $MNT/usr/lib/modules/$KREL; remaining: $(ls "$MNT/usr/lib/modules" | tr '\n' ' ')"
}

# ---------------------------------------------------------------------------------------------------------------------
# E2 overlay (report 15): files written into the key's rootfs by `config`. Every file carries MARK, so `unconfig` and a
# re-run of `config` only ever touch what this script wrote; a file of the same name without MARK is never replaced.
MARK='managed by stage_mainline_e1.sh config'
ETH_MAC=${ETH_MAC:-$(xos_cfg_any ETH_MAC EXPECT_MAC XOS_BOARD_MAC || true)}   # the board's own MAC (UEFI /chosen/nvidia,ether-mac); no built-in value
need_mac() { [[ -n $ETH_MAC ]] || die "no MAC for the eth0 link file: pass --mac MAC or set XOS_BOARD_MAC (the board's own MAC) in the environment or in the xavier-os config"; }
# ROOT (--root DIR, an already mounted rootfs tree) is set by the option parser; mount_key sets it to $MNT.

gen_link() {
  cat <<EOF
# $MARK (E2, report 15); remove with: stage_mainline_e1.sh unconfig
# Mainline stmmac ignores UEFI's /chosen/nvidia,ether-mac and invents a random MAC (report 14 section 7.3). Pin the board's own
# MAC so the DHCP lease survives. Matched by the platform path of the EQOS (udev ID_PATH), not by Driver=:
# udev's Driver= compares the ethtool driver name (st_gmac), not the platform driver name dwc-eth-dwmac.
[Match]
Path=platform-2490000.ethernet

[Link]
MACAddress=$ETH_MAC
EOF
}

gen_networkd_dropin() {
  cat <<EOF
# $MARK (E2, report 15)
# Fallback for 10-eth0.link: if udev's ID_PATH did not match, networkd sets the same MAC before it configures eth0
# (the kernel name is eth0 because of net.ifnames=0 on every label).
[Link]
MACAddress=$ETH_MAC
EOF
}

gen_emc_service() {
  cat <<'EOF'
# managed by stage_mainline_e1.sh config (E2, report 15)
[Unit]
Description=Pin the Xavier EMC (DRAM) clock on the mainline kernel (/etc/xavier/emc-pin.conf)
Documentation=file:///etc/xavier/emc-pin.conf
ConditionKernelVersion=*xavier*
ConditionPathExists=/etc/xavier/emc-pin.conf
Wants=sys-kernel-debug.mount
After=sys-kernel-debug.mount local-fs.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/xavier-emc-pin apply
ExecStop=/usr/local/sbin/xavier-emc-pin off
TimeoutStartSec=90

[Install]
WantedBy=multi-user.target
EOF
}

gen_emc_conf() {
  cat <<'EOF'
# managed by stage_mainline_e1.sh config (E2, report 15); user-editable: `config` creates it once and never refreshes it
# EMC (DRAM) rate applied by xavier-emc-pin.service on the mainline kernel (no governor exists there: the rate stays where
# BPMP booted it, 1600 MHz on the E1 boot, unless something writes /sys/kernel/debug/emc/{min,max}_rate).
#   1331 = the cap of the stock nvpmodel MODE_15W_DESKTOP (nvpmodel_t194.conf ID 7: EMC MAX_FREQ 1331200000); the benchmark
#          baseline of the Ubuntu runs (docs/research/benchmarks/llama-cpp-cuda122-20261111.md) ran at this rate
#   1600 = the rate BPMP/UEFI leave on mainline (E1 observation)
#   max  = 2133 MHz (MAXN-equivalent). NOT approved for comparisons: power and thermals are not characterised on mainline
#   off  = do not pin
# Any other number is matched to the nearest entry of /sys/kernel/debug/emc/available_rates (within 1.5 %).
EMC_PIN_MHZ=1331
# 1 = if /sys/kernel/debug/emc is missing (BPMP without MRQ_EMC_DVFS_LATENCY), fall back to the BPMP debugfs route of the stock
# jetson_clocks (mrq_rate_locked + rate). Off by default: the lock makes the kernel's own clk_set_min_rate() (interconnect
# bandwidth requests of display/ethernet) fail.
EMC_FALLBACK_BPMP=0
EOF
}

gen_nvpmodel_dropin() {
  cat <<'EOF'
# managed by stage_mainline_e1.sh config (E2, report 15)
# nvpmodel needs the NVIDIA 5.10 kernel interfaces; on the mainline kernels (release contains "xavier") it fails (report 14
# section 7.3). The stock-kernel label arch-usb is unaffected.
[Unit]
ConditionKernelVersion=!*xavier*
EOF
}

gen_emc_pin() {
  cat <<'EOF'
#!/usr/bin/env bash
# xavier-emc-pin - pin or release the Tegra194 EMC (DRAM) clock on the mainline kernel.
# managed by stage_mainline_e1.sh config (E2, report docs/research/omarchy-port/15-e2-prep.md); MAXN/nvpmodel are NOT touched.
#   xavier-emc-pin [apply]    EMC_PIN_MHZ from /etc/xavier/emc-pin.conf: pin, then read back (exit 1 if the rate is not reached)
#   xavier-emc-pin set N|max  pin N MHz (nearest available rate within 1.5 %) or the maximum
#   xavier-emc-pin off        release: min/max range back to the full table (the rate itself stays where it is)
#   xavier-emc-pin status     rates, range, table (never fails)
# Mechanism: drivers/memory/tegra/tegra186-emc.c exposes /sys/kernel/debug/emc/{available_rates,min_rate,max_rate} (Hz); a write
# is clk_set_min_rate()/clk_set_max_rate() on the BPMP "emc" clock, so min=max=R pins R and the interconnect floors of the
# drivers (cybrix-0009) stay valid inside that window. Env for tests: XAVIER_DEBUGFS XAVIER_EMC_CONF XAVIER_EMC_WAIT.
set -euo pipefail

DBG=${XAVIER_DEBUGFS:-/sys/kernel/debug}
CONF=${XAVIER_EMC_CONF:-/etc/xavier/emc-pin.conf}
WAIT=${XAVIER_EMC_WAIT:-45}
EMC=$DBG/emc
BPMP=$DBG/bpmp/debug/clk/emc

say() { echo "xavier-emc-pin: $*"; }
die() { say "$*" >&2; exit 1; }

want= fallback=0 TABLE=() MODE=
read_conf() {
  local k v
  [[ -r $CONF ]] || return 0
  while IFS='=' read -r k v; do
    v=${v%%#*}; v=${v//[[:space:]]/}
    case $k in
      EMC_PIN_MHZ) want=$v ;;
      EMC_FALLBACK_BPMP) fallback=$v ;;
    esac
  done < <(grep -E '^(EMC_PIN_MHZ|EMC_FALLBACK_BPMP)=' "$CONF" || true)
}

cur_rate() { # Hz as the BPMP reports it, else the clk framework's view, else 0
  local r
  r=$(cat "$BPMP/rate" 2>/dev/null || true)
  [[ $r =~ ^[0-9]+$ ]] || r=$(awk '$1 == "emc" { print $5; exit }' "$DBG/clk/clk_summary" 2>/dev/null || true)
  [[ $r =~ ^[0-9]+$ ]] && echo "$r" || echo 0
}

find_interface() { # sets MODE=emc|bpmp, loads TABLE; returns 1 if neither exists
  local i r
  if [[ -z ${XAVIER_DEBUGFS:-} ]] && ! mountpoint -q "$DBG"; then mount -t debugfs none "$DBG" 2>/dev/null || true; fi
  for ((i = 0; i < WAIT; i++)); do
    [[ -r $EMC/available_rates ]] && break
    sleep 1
  done
  if [[ -r $EMC/available_rates ]]; then
    MODE=emc; TABLE=()
    for r in $(tr ' ' '\n' <"$EMC/available_rates" | sort -n); do [[ $r =~ ^[0-9]+$ ]] && TABLE+=("$r"); done
    ((${#TABLE[@]})) || die "$EMC/available_rates is empty"
    return 0
  fi
  [[ -d $BPMP ]] && MODE=bpmp
  return 1
}

pick() { # $1 = max | MHz  ->  Hz of the table entry (MODE=emc)
  local w=$1 r best= bd= d t
  if [[ $w == max ]]; then echo "${TABLE[-1]}"; return 0; fi
  [[ $w =~ ^[0-9]+([.][0-9]+)?$ ]] || die "bad EMC rate '$w' (number of MHz, max or off)"
  t=$(awk -v m="$w" 'BEGIN { printf "%d", m * 1000000 }')
  for r in "${TABLE[@]}"; do
    d=$((r > t ? r - t : t - r))
    if [[ -z $bd ]] || ((d < bd)); then bd=$d; best=$r; fi
  done
  ((bd * 1000 <= t * 15)) || die "no EMC rate within 1.5% of $w MHz; available (Hz): ${TABLE[*]}"
  echo "$best"
}

wr() { printf '%s\n' "$2" >"$EMC/$1" || die "writing $2 to $EMC/$1 failed"; }

verify() { # $1 expected Hz
  local i r=0
  for i in 1 2 3 4 5 6 7 8 9 10; do
    r=$(cur_rate)
    if [[ $r == "$1" ]]; then
      say "EMC pinned at $r Hz (range min=$(cat "$EMC/min_rate" 2>/dev/null || echo ?) max=$(cat "$EMC/max_rate" 2>/dev/null || echo ?))"
      return 0
    fi
    sleep 0.2
  done
  die "EMC reads $r Hz, wanted $1"
}

pin_emc() { # $1 Hz
  local t=$1 cur
  cur=$(cur_rate)
  wr min_rate "${TABLE[0]}"; wr max_rate "${TABLE[-1]}"      # widen first: an older pin can never leave min > max
  if ((t < cur)); then wr max_rate "$t"; wr min_rate "$t"    # going down: ceiling first, then the floor
  else wr min_rate "$t"; wr max_rate "$t"; fi                # going up (or equal): floor first
  verify "$t"
}

pin_bpmp() { # $1 max | MHz ; the route of the stock jetson_clocks on T194 (opt-in)
  local w=$1 t r
  [[ -w $BPMP/rate && -w $BPMP/mrq_rate_locked ]] || die "$BPMP/rate or mrq_rate_locked is not writable"
  if [[ $w == max ]]; then t=$(cat "$BPMP/max_rate"); else t=$(awk -v m="$w" 'BEGIN { printf "%d", m * 1000000 }'); fi
  echo 1 >"$BPMP/mrq_rate_locked"
  echo "$t" >"$BPMP/rate"
  sleep 0.3; r=$(cur_rate)
  ((r * 1000 >= t * 985 && r * 1000 <= t * 1015)) || die "BPMP route: EMC reads $r Hz, wanted ~$t"
  say "EMC at $r Hz through the BPMP debugfs (mrq_rate_locked=1: release with 'off')"
}

release() {
  if [[ $MODE == emc ]]; then
    wr min_rate "${TABLE[0]}"; wr max_rate "${TABLE[-1]}"
    say "range released [${TABLE[0]}, ${TABLE[-1]}] Hz; EMC reads $(cur_rate) Hz"
  elif [[ $MODE == bpmp && -w $BPMP/mrq_rate_locked ]]; then
    echo 0 >"$BPMP/mrq_rate_locked"; say "mrq_rate_locked=0; EMC reads $(cur_rate) Hz"
  fi
}

status() {
  local f
  say "EMC reads $(cur_rate) Hz"
  for f in min_rate max_rate available_rates; do [[ -r $EMC/$f ]] && say "$EMC/$f: $(cat "$EMC/$f")"; done
  for f in min_rate max_rate mrq_rate_locked; do [[ -r $BPMP/$f ]] && say "$BPMP/$f: $(cat "$BPMP/$f")"; done
  return 0
}

cmd=${1:-apply}
case $cmd in
  status) WAIT=0; find_interface || true; status ;;
  off) read_conf; WAIT=3; find_interface || [[ $MODE == bpmp ]] || die "no EMC interface"; release ;;
  set | apply)
    read_conf
    if [[ $cmd == set ]]; then want=${2:?usage: xavier-emc-pin set N|max}; fi
    [[ -n $want ]] || want=1331
    [[ $want != off ]] || { say "EMC_PIN_MHZ=off: nothing to do"; exit 0; }
    if find_interface; then hz=$(pick "$want"); pin_emc "$hz"
    elif ((fallback == 1)) && [[ $MODE == bpmp ]]; then pin_bpmp "$want"
    else die "$EMC did not appear within ${WAIT}s (BPMP without MRQ_EMC_DVFS_LATENCY?): not pinning; EMC reads $(cur_rate) Hz (EMC_FALLBACK_BPMP=1 allows the stock jetson_clocks route)"; fi ;;
  *) die "usage: xavier-emc-pin [apply|set N|max|off|status]" ;;
esac
EOF
}

# mode:path-relative-to-root:generator
OVERLAY=(
  "644:etc/systemd/network/10-eth0.link:gen_link"
  "644:etc/systemd/network/20-wired.network.d/10-xavier-mac.conf:gen_networkd_dropin"
  "755:usr/local/sbin/xavier-emc-pin:gen_emc_pin"
  "644:etc/systemd/system/xavier-emc-pin.service:gen_emc_service"
  "644:etc/xavier/emc-pin.conf:gen_emc_conf"
  "644:etc/systemd/system/nvpmodel.service.d/10-xavier-mainline.conf:gen_nvpmodel_dropin"
)
WANTS=etc/systemd/system/multi-user.target.wants/xavier-emc-pin.service
WANTS_TARGET=/etc/systemd/system/xavier-emc-pin.service

valid_mac() { [[ $1 =~ ^[0-9a-f]{2}(:[0-9a-f]{2}){5}$ && $1 != 00:00:00:00:00:00 && $((16#${1:0:2} & 1)) -eq 0 ]]; }

put() { # $1 mode, $2 path relative to $ROOT, $3 generator; atomic, idempotent, refuses a foreign file
  local mode=$1 rel=$2 gen=$3 dest tmp
  dest=$ROOT/$rel
  mkdir -p "$(dirname "$dest")"
  if [[ -e $dest || -L $dest ]]; then
    grep -q "$MARK" "$dest" 2>/dev/null || die "$rel exists and is not managed by this script: not overwriting"
    if [[ $rel == etc/xavier/emc-pin.conf && $REPLACE != 1 ]]; then say "keep $rel (user-editable; --replace refreshes it)"; return 0; fi
  fi
  tmp=$(mktemp "$dest.tmp.XXXXXX")
  "$gen" >"$tmp"
  chmod "$mode" "$tmp"
  if [[ -f $dest ]] && cmp -s "$tmp" "$dest" && [[ $(stat -c %a "$dest") == "$mode" ]]; then
    rm -f "$tmp"; say "keep $rel (identical)"; return 0
  fi
  sync "$tmp" 2>/dev/null || true
  mv -f -- "$tmp" "$dest"
  say "wrote $rel"
}

overlay_apply() {
  local e mode rel gen link
  need_mac
  valid_mac "$ETH_MAC" || die "--mac '$ETH_MAC' is not a unicast xx:xx:xx:xx:xx:xx lower-case MAC"
  for e in "${OVERLAY[@]}"; do
    mode=${e%%:*}; e=${e#*:}; rel=${e%%:*}; gen=${e#*:}
    if [[ $rel == *nvpmodel.service.d/* && ! -e $ROOT/usr/lib/systemd/system/nvpmodel.service && ! -e $ROOT/etc/systemd/system/nvpmodel.service ]]; then
      say "skip $rel (no nvpmodel.service in this rootfs)"; continue
    fi
    put "$mode" "$rel" "$gen"
  done
  link=$ROOT/$WANTS
  if [[ -L $link && $(readlink "$link") == "$WANTS_TARGET" ]]; then say "keep $WANTS (identical)"
  elif [[ -e $link || -L $link ]]; then die "$WANTS exists and is not our symlink"
  else mkdir -p "$(dirname "$link")"; ln -s "$WANTS_TARGET" "$link"; say "wrote $WANTS -> $WANTS_TARGET"; fi
}

overlay_verify() { # every managed file is exactly what the generator prints; the script parses; the MAC is in both places
  local e mode rel gen bad=0
  for e in "${OVERLAY[@]}"; do
    mode=${e%%:*}; e=${e#*:}; rel=${e%%:*}; gen=${e#*:}
    if [[ $rel == *nvpmodel.service.d/* && ! -e $ROOT/$rel ]]; then continue; fi
    if [[ $rel == etc/xavier/emc-pin.conf ]]; then [[ -f $ROOT/$rel ]] || { echo "missing: $rel"; bad=1; }; continue; fi
    "$gen" | cmp -s - "$ROOT/$rel" || { echo "differs: $rel"; bad=1; }
  done
  bash -n "$ROOT/usr/local/sbin/xavier-emc-pin" || bad=1
  [[ -L $ROOT/$WANTS && $(readlink "$ROOT/$WANTS") == "$WANTS_TARGET" ]] || { echo "missing: $WANTS"; bad=1; }
  grep -q "^MACAddress=$ETH_MAC\$" "$ROOT/etc/systemd/network/10-eth0.link" "$ROOT/etc/systemd/network/20-wired.network.d/10-xavier-mac.conf" || bad=1
  ((bad == 0)) || die "overlay verification FAILED"
  say "overlay verified: $((${#OVERLAY[@]})) managed files + enable symlink, MAC $ETH_MAC"
}

cmd_config() {
  if [[ -n $ROOT ]]; then
    [[ -d $ROOT/etc && -d $ROOT/usr ]] || die "--root $ROOT does not look like a rootfs"
    overlay_apply; overlay_verify
    return 0
  fi
  mount_key
  ROOT=$MNT
  overlay_apply
  overlay_verify
  finish_key
  say "done. The overlay takes effect at the next boot of a mainline label; nothing on APP/extlinux changed."
}

cmd_unconfig() {
  local e rel link
  if [[ -z $ROOT ]]; then mount_key; ROOT=$MNT; fi
  link=$ROOT/$WANTS
  if [[ -L $link && $(readlink "$link") == "$WANTS_TARGET" ]]; then rm -f -- "$link"; say "removed $WANTS"; fi
  for e in "${OVERLAY[@]}"; do
    e=${e#*:}; rel=${e%%:*}
    [[ -e $ROOT/$rel ]] || continue
    if grep -q "$MARK" "$ROOT/$rel" 2>/dev/null; then rm -f -- "$ROOT/$rel"; say "removed $rel"
    else say "keep $rel (not managed by this script)"; fi
    case ${rel%/*} in *.d | etc/xavier) rmdir "$ROOT/${rel%/*}" 2>/dev/null || true ;; esac   # only directories this script owns
  done
  sync
  [[ $ROOT != "$MNT" ]] || finish_key
}

cmd_print() { # print NAME: the payload as it would be written (link | networkd | emc-pin | emc-service | emc-conf | nvpmodel)
  case ${PRINT_ARG:-} in
    link) need_mac; gen_link ;; networkd) need_mac; gen_networkd_dropin ;; emc-pin) gen_emc_pin ;; emc-service) gen_emc_service ;;
    emc-conf) gen_emc_conf ;; nvpmodel) gen_nvpmodel_dropin ;;
    *) die "print needs one of: link networkd emc-pin emc-service emc-conf nvpmodel" ;;
  esac
}

case $cmd in
  status) cmd_status ;;
  stage) cmd_stage ;;
  unstage) cmd_unstage ;;
  config) cmd_config ;;
  unconfig) cmd_unconfig ;;
  print) cmd_print ;;
  *) die "unknown command '$cmd' (status|stage|unstage|config|unconfig|print)" ;;
esac
