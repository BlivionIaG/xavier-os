# shellcheck shell=bash
# 10-boot.sh - BOOT group: L4TLauncher/extlinux entries, boot files, ext4 features, PARTUUIDs, fstab, stale references (ADR 0003, 0006, 0007, 0009).
# Sourced by xavier-validate; every chk_BOOT_nn records ok/bad/warn/na through lib.sh. See catalogue.tsv for the criteria.

chk_BOOT_01() {
  local B f lab k v n dflt nd
  need_boot B || return 0
  f=$B/boot/extlinux/extlinux.conf
  [[ -s $f ]] || { bad "$f missing or empty"; return 0; }
  mapfile -t _l < <(ext_labels "$f")
  n=${#_l[@]}
  dflt=$(ext_default "$f")
  nd=$(grep -c '^[[:space:]]*DEFAULT[[:space:]]' "$f" || true)
  ((n >= 1 && n <= 10)) || bad "$n labels (L4TLauncher honours 1..10)"
  [[ -z $(printf '%s\n' "${_l[@]}" | sort | uniq -d) ]] || bad "duplicate LABEL names"
  ((nd == 1)) || bad "$nd DEFAULT lines (exactly one required)"
  printf '%s\n' "${_l[@]}" | grep -qxF -- "$dflt" || bad "DEFAULT '$dflt' matches no label"
  while IFS=$'\t' read -r lab k v; do
    [[ -f $B$v ]] || bad "label $lab: $k $v not found on the APP"
  done < <(awk '/^[ \t]*LABEL[ \t]/{lab=$2} /^[ \t]*(LINUX|INITRD|FDT)[ \t]/{v=$0; sub(/^[ \t]*[A-Z]+[ \t]+/,"",v); sub(/[ \t]+$/,"",v); print lab "\t" $1 "\t" v}' "$f")
  for lab in "${_l[@]}"; do
    [[ -n $(ext_get "$f" "$lab" LINUX) ]] || bad "label $lab has no LINUX line"
  done
  settle "extlinux.conf valid: DEFAULT=$dflt, $n labels (${_l[*]})"
}

chk_BOOT_02() {
  local B want
  need_boot B || return 0
  want=$(blr boot.default) || return 0
  eq "extlinux DEFAULT" "$(ext_default "$B/boot/extlinux/extlinux.conf")" "$want"
}

chk_BOOT_03() {
  local B f want l missing=0 last=0 idx pos extra=
  need_boot B || return 0
  f=$B/boot/extlinux/extlinux.conf
  want=$(blr boot.labels) || return 0
  mapfile -t _l < <(ext_labels "$f")
  for l in $want; do
    pos=-1
    for idx in "${!_l[@]}"; do [[ ${_l[idx]} == "$l" ]] && pos=$idx; done
    if ((pos < 0)); then
      bad "label $l missing"
      missing=1
    elif ((pos < last)); then
      bad "label $l is out of menu order (the serial menu digits would change)"
    else
      last=$pos
    fi
  done
  for l in "${_l[@]}"; do word_in "$l" "$want" || extra+="$l "; done
  [[ -z $extra ]] || info "additional labels: $extra"
  ((missing)) || settle "labels in menu order: ${_l[*]}"
}

chk_BOOT_04() {
  local B s want
  need_boot B || return 0
  want=$(blr boot.stock_image_sha256) || return 0
  s=$(sha_of "$B/boot/Image")
  [[ $s == "$want" ]] && ok "/boot/Image sha256 ${s:0:8}.. stable" || bad "/boot/Image sha256 '${s:-missing}' != ${want:0:8}.."
  want=$(blr boot.stock_initrd_sha256) || return 0
  s=$(sha_of "$B/boot/initrd")
  [[ $s == "$want" ]] && ok "/boot/initrd sha256 ${s:0:8}.. stable" || bad "/boot/initrd sha256 '${s:-missing}' != ${want:0:8}.."
}

chk_BOOT_05() {
  local B s want p k
  need_boot B || return 0
  for k in image dtb; do
    p=$(blr "boot.mainline_$k") || return 0
    want=$(blr "boot.mainline_${k}_sha256") || return 0
    s=$(sha_of "$B$p")
    [[ $s == "$want" ]] && ok "$p sha256 ${s:0:8}.. stable" || bad "$p sha256 '${s:-missing}' != ${want:0:8}.."
  done
}

chk_BOOT_06() {
  local B f l a
  need_boot B || return 0
  f=$B/boot/extlinux/extlinux.conf
  for l in $(ext_labels "$f"); do
    a=$(ext_get "$f" "$l" APPEND)
    [[ " $a " == *" rootwait "* && " $a " == *" rw "* ]] || bad "$l: APPEND lacks rw/rootwait"
    [[ " $a " == *" net.ifnames=0 "* ]] || bad "$l: APPEND lacks net.ifnames=0 (eth0 name, MAC pin)"
    case $l in
      primary | arch-usb)
        [[ -n $(ext_get "$f" "$l" INITRD) ]] || bad "$l: no INITRD (xusb.bin lives only in the stock initrd)"
        [[ -z $(ext_get "$f" "$l" FDT) ]] || bad "$l: has an FDT (stock labels use UEFI's DT)"
        [[ $(ext_get "$f" "$l" LINUX) == /boot/Image ]] || bad "$l: LINUX is not /boot/Image"
        [[ $a == *console=ttyTCU0* ]] || bad "$l: no serial console ttyTCU0"
        ;;
      arch-mainline-L*)
        [[ -n $(ext_get "$f" "$l" FDT) ]] || bad "$l: no FDT"
        [[ -z $(ext_get "$f" "$l" INITRD) ]] || bad "$l: has an INITRD (mainline Image has xusb.bin built in, ADR 0009)"
        [[ " $a " == *" efi=noruntime "* ]] || bad "$l: no efi=noruntime"
        [[ $a == *console=ttyTCU0* ]] || bad "$l: no serial console ttyTCU0"
        case $l in
          arch-mainline-L1) [[ $a == *modprobe.blacklist=tegra_drm,host1x* ]] || bad "$l: display blacklist missing (L1 is boot-only)" ;;
          arch-mainline-L2)
            [[ $a != *modprobe.blacklist=* ]] || bad "$l: carries a module blacklist (L2 is the display rung)"
            [[ " $a " == *" cma=256M "* ]] || bad "$l: cma=256M missing"
            ;;
        esac
        ;;
    esac
  done
  settle "per-label features correct (stock: INITRD, no FDT; mainline: FDT, no INITRD, efi=noruntime, L1 blacklist, L2 cma=256M)"
}

chk_BOOT_07() {
  local B f l a key app r rc=0 t
  need_boot B || return 0
  f=$B/boot/extlinux/extlinux.conf
  key=$(blr boot.key_partuuid) || return 0
  app=$(blr boot.app_partuuid) || return 0
  for l in $(ext_labels "$f"); do
    a=$(ext_get "$f" "$l" APPEND)
    r=
    for t in $a; do [[ $t == root=* ]] && r=${t#root=}; done
    case $l in
      arch-usb) [[ $r == "PARTUUID=$key" ]] || { bad "$l: root=$r, expected PARTUUID=$key (the key)"; rc=1; } ;;
      primary) [[ $r == "PARTUUID=$app" || $r == "$(bl boot.app_dev)" ]] || { bad "$l: root=$r, expected $(bl boot.app_dev) or PARTUUID=$app"; rc=1; } ;;
      arch-mainline-L*) [[ $r == "PARTUUID=$app" ]] || { bad "$l: root=$r, expected PARTUUID=$app (the NVMe APP)"; rc=1; } ;;
    esac
  done
  ((rc)) || ok "label roots: arch-usb -> key, primary and mainline -> NVMe APP"
}

chk_BOOT_08() {
  local want_dev want_uuid dev uuid cl
  want_dev=$(blr boot.root_dev) || return 0
  want_uuid=$(blr boot.root_partuuid) || return 0
  root_info
  [[ -n ${ROOT_SRC:-} ]] || { na "no root entry in /proc/self/mountinfo"; return 0; }
  dev=${ROOT_SRC##*/}
  [[ $dev == "$want_dev" ]] && ok "root device $ROOT_SRC" || bad "root is $ROOT_SRC, expected /dev/$want_dev"
  cl=$(cmdline_val root) || cl=
  if [[ $cl == PARTUUID=* ]]; then uuid=${cl#PARTUUID=}; else uuid=$(partuuid_of_dev "$dev") || uuid=; fi
  if [[ -z $uuid ]]; then
    na "cannot resolve the PARTUUID of $dev (no /dev/disk/by-partuuid)"
  elif [[ $uuid == "$want_uuid" ]]; then
    ok "root PARTUUID $uuid"
  else
    bad "root PARTUUID $uuid != $want_uuid"
  fi
}

# the dumpe2fs output of the APP is shared by BOOT-09 and STOR-04
_app_dump() { # _app_dump VAR
  local dev
  dev=$(bl boot.app_dev) || dev=/dev/nvme0n1p1
  need_root || return 1
  xcache "$1" dumpe2fs -h "$dev" || { na "dumpe2fs -h $dev failed or is not installed (e2fsprogs)"; return 1; }
}

chk_BOOT_09() {
  local D feats f forb
  _app_dump D || return 0
  feats=$(printf '%s\n' "$D" | awk -F: '/^Filesystem features:/{sub(/^[^:]*:[ \t]*/,""); print; exit}')
  [[ -n $feats ]] || { bad "no 'Filesystem features' line in dumpe2fs output"; return 0; }
  forb=$(blr boot.forbidden_ext4_features) || return 0
  for f in $forb; do word_in "$f" "$feats" && bad "forbidden ext4 feature $f is set (UEFI's Ext4Dxe cannot read the filesystem, ADR 0007)"; done
  ! word_in orphan_file "$feats" || info "orphan_file is set (compat feature UEFI ignores; stock e2fsck 1.45 refuses it, use e2fsprogs >= 1.47)"
  info "ext4 features: $feats"
  settle "no UEFI-hostile ext4 feature"
}

chk_BOOT_10() {
  local uuid src fst
  [[ -r $R/etc/fstab ]] || { bad "/etc/fstab unreadable"; return 0; }
  read -r src _ fst < <(awk '!/^[ \t]*#/ && $2=="/"{print $1, $2, $3; exit}' "$R/etc/fstab")
  uuid=$(blr boot.fs_uuid) || return 0
  [[ -n ${src:-} ]] || { bad "no / entry in /etc/fstab"; return 0; }
  [[ $src == "UUID=$uuid" ]] && ok "fstab / is $src" || bad "fstab / source '$src' != UUID=$uuid"
  [[ ${fst:-} == ext4 ]] || bad "fstab / type '${fst:-}' is not ext4"
  ! grep -Eiq 'mmcblk0p1|ubuntu' "$R/etc/fstab" || bad "fstab mentions mmcblk0p1 or ubuntu (stale Ubuntu entry)"
}

chk_BOOT_11() {
  local B f l known s k v n=0
  need_boot B || return 0
  f=$B/boot/extlinux/extlinux.conf
  known=$(blr boot.known_labels) || return 0
  for l in $(ext_labels "$f"); do word_in "$l" "$known" || bad "unknown label $l (stale entry?)"; done
  ! grep -Eqi 'root=LABEL=|/dev/mmcblk|ubuntu' "$f" || bad "extlinux.conf references root=LABEL=, /dev/mmcblk or ubuntu"
  while read -r s; do
    [[ -n $s ]] || continue
    case $s in
      UUID=*) k=by-uuid v=${s#UUID=} ;;
      LABEL=*) k=by-label v=${s#LABEL=} ;;
      PARTUUID=*) k=by-partuuid v=${s#PARTUUID=} ;;
      PARTLABEL=*) k=by-partlabel v=${s#PARTLABEL=} ;;
      *) continue ;;
    esac
    n=$((n + 1))
    [[ -e $R/dev/disk/$k/$v || -L $R/dev/disk/$k/$v ]] || bad "fstab source $s does not resolve (no /dev/disk/$k/$v)"
  done < <(awk '!/^[ \t]*#/ && NF>=2{print $1}' "$R/etc/fstab" 2>/dev/null)
  settle "no stale labels; $n fstab sources resolve"
}

chk_BOOT_12() {
  local key
  key=$(blr boot.key_partuuid) || return 0
  if [[ -e $R/dev/disk/by-partuuid/$key || -L $R/dev/disk/by-partuuid/$key ]]; then
    ok "rescue key present (PARTUUID $key)"
  else
    bad "rescue key (PARTUUID $key) is not plugged in: arch-usb cannot boot; DEFAULT primary is unaffected"
  fi
}

chk_BOOT_13() {
  local f rem=() p want
  want=$(blr boot.fs_uuid) || return 0
  if [[ $PROFILE == rescue ]]; then
    [[ -s $R/etc/xavier-usb-release ]] && ok "key stamp /etc/xavier-usb-release present" || bad "no /etc/xavier-usb-release on the rescue key"
  else
    f=$R/etc/xavier-nvme-release
    if [[ ! -s $f ]]; then
      bad "no /etc/xavier-nvme-release (migration fixup did not run)"
    elif [[ $(awk -F= '$1=="FS_UUID"{print $2}' "$f") != "$want" ]]; then
      bad "stamp FS_UUID != $want"
    else
      ok "migration stamp present, FS_UUID $want"
    fi
    [[ ! -e $R/etc/xavier-usb-release ]] || bad "leftover key stamp /etc/xavier-usb-release on the NVMe"
  fi
  for p in etc/apt var/lib/dpkg etc/debian_version usr/bin/apt usr/bin/dpkg etc/lsb-release; do [[ -e $R/$p ]] && rem+=("/$p"); done
  if ((${#rem[@]} == 0)); then ok "no Ubuntu remnants"; else bad "Ubuntu remnants: ${rem[*]}"; fi
}

chk_BOOT_14() {
  local B f want t
  need_boot B || return 0
  f=$B/boot/extlinux/extlinux.conf
  want=$(blr boot.timeout) || return 0
  t=$(awk '/^[ \t]*TIMEOUT[ \t]/{print $2; exit}' "$f")
  [[ $t == "$want" ]] && ok "TIMEOUT $t (3 s menu window)" || bad "TIMEOUT '$t' != $want (the serial menu key must land inside the window)"
  grep -q '^[[:space:]]*MENU TITLE' "$f" || bad "no MENU TITLE"
}

chk_BOOT_15() {
  local d dirs
  dirs=$(blr kernel.modules_dirs) || return 0
  for d in $dirs; do
    [[ -s $R/usr/lib/modules/$d/modules.dep ]] && ok "modules/$d" || bad "no /usr/lib/modules/$d/modules.dep (that boot entry would run without modules)"
  done
}
