# shellcheck shell=bash
# 60-storage.sh - STOR group: NVMe link and health, filesystem state, free space, models, trim, root mount, USB key, block-layer errors.

chk_STOR_01() {
  local m sp w want d=/sys/bus/pci/devices/0000:01:00.0
  m=$(rv /sys/class/nvme/nvme0/model) || { bad "no /sys/class/nvme/nvme0 (NVMe not enumerated)"; return 0; }
  if want=$(blr nvme.model_contains); then [[ $m == *"$want"* ]] && ok "NVMe model '$m'" || bad "NVMe model '$m' does not contain $want"; else ok "NVMe enumerated"; fi
  sp=$(rv $d/current_link_speed) || sp=
  w=$(rv $d/current_link_width) || w=
  [[ $sp == "$(bl nvme.link_speed)" ]] && ok "PCIe link speed $sp" || bad "PCIe link speed '$sp' != $(bl nvme.link_speed) (Gen3 expected)"
  [[ $w == "$(bl nvme.link_width)" ]] && ok "PCIe link width x$w" || bad "PCIe link width x$w != x$(bl nvme.link_width)"
}

chk_STOR_02() {
  local o cw me sp st pu t seen
  need_root || return 0
  XV_ERR=0 xrun o nvme smart-log /dev/nvme0 || { na "nvme-cli missing or smart-log failed"; return 0; }
  v() { printf '%s\n' "$o" | awk -F: -v k="$1" '$1 ~ k {gsub(/[ %C]|\(.*/,"",$2); print $2; exit}'; }
  cw=$(v '^critical_warning'); me=$(v '^media_errors'); sp=$(v '^available_spare[ \t]*$'); st=$(v '^available_spare_threshold')
  pu=$(v '^percentage_used'); t=$(v '^temperature'); seen=$(v '^unsafe_shutdowns')
  [[ $cw == 0 ]] && ok "critical_warning 0" || bad "critical_warning '$cw'"
  [[ $me == 0 ]] && ok "media_errors 0" || bad "media_errors '$me'"
  if [[ -n $sp && -n $st ]] && ge "$sp" "$st"; then ok "available_spare ${sp}% >= threshold ${st}%"; else bad "available_spare '$sp' vs threshold '$st'"; fi
  [[ -n $pu ]] && lt "$pu" "$(bl nvme.pct_used_warn)" && ok "percentage_used ${pu}%" || bad "percentage_used '$pu' >= $(bl nvme.pct_used_warn)"
  [[ -n $t ]] && lt "$t" "$(bl thermal.idle_max_c)" && ok "NVMe temperature ${t} C" || bad "NVMe temperature '$t' >= $(bl thermal.idle_max_c) C"
  [[ -z $seen ]] || info "unsafe_shutdowns $seen$(s=$(bl nvme.unsafe_shutdowns_seen) && echo " (recorded baseline $s: the board was hard powered off before)")"
}

chk_STOR_03() {
  local o
  need_root || return 0
  XV_ERR=0 xrun o smartctl -H /dev/nvme0
  case $? in
    127) na "smartmontools not installed" ;;
    *) [[ $o == *"result: PASSED"* ]] && ok "smartctl: PASSED" || bad "smartctl -H: $(printf '%s' "$o" | tail -2 | tr '\n' ' ')" ;;
  esac
}

chk_STOR_04() {
  local D st
  _app_dump D || return 0
  st=$(printf '%s\n' "$D" | awk -F: '/^Filesystem state:/{gsub(/^[ \t]+/,"",$2); print $2; exit}')
  [[ $st == clean ]] && ok "filesystem state clean" || bad "filesystem state '$st' (not clean: fsck from the rescue key)"
  ! printf '%s\n' "$D" | grep -q '^FS Error count:' || bad "the filesystem recorded errors ($(printf '%s\n' "$D" | grep -E '^(FS Error count|First error time|Last error time)' | tr '\n' ' '))"
}

chk_STOR_05() {
  local o avail warn_g fail_g gib
  XV_ERR=0 xrun o df -P -k / || { na "df not available"; return 0; }
  avail=$(printf '%s\n' "$o" | awk 'NR==2{print $4}')
  warn_g=$(blr storage.root_min_free_gib_warn) || return 0
  fail_g=$(blr storage.root_min_free_gib_fail) || return 0
  gib=$(awk -v k="$avail" 'BEGIN{printf "%.1f", k/1048576}')
  if lt "$gib" "$fail_g"; then bad "only ${gib} GiB free on / (< $fail_g GiB)"
  elif lt "$gib" "$warn_g"; then warn "${gib} GiB free on / (< $warn_g GiB)"
  else ok "${gib} GiB free on /"; fi
}

chk_STOR_06() {
  local d n
  d=$(blr storage.models_dir) || return 0
  [[ -d $R$d ]] || { bad "$d missing (LLM models were kept in place by the migration)"; return 0; }
  n=$(find "$R$d" -maxdepth 2 -name '*.gguf' 2>/dev/null | wc -l)
  ((n > 0)) && ok "$d holds $n .gguf file(s)" || bad "$d has no .gguf"
}

chk_STOR_07() {
  local o
  XV_ERR=0 xrun o systemctl is-enabled fstrim.timer
  case $? in
    127) na "systemctl not available" ;;
    *) [[ $o == enabled ]] && ok "fstrim.timer enabled" || bad "fstrim.timer is '$o' (no periodic TRIM for the NVMe)" ;;
  esac
}

chk_STOR_08() {
  root_info
  [[ -n ${ROOT_SRC:-} ]] || { na "no root entry in mountinfo"; return 0; }
  [[ $ROOT_FSTYPE == ext4 ]] && ok "/ is ext4" || bad "/ is '$ROOT_FSTYPE'"
  [[ ,$ROOT_OPTS, == *,rw,* ]] && ok "/ mounted rw ($ROOT_OPTS)" || bad "/ is not read-write ($ROOT_OPTS): errors=remount-ro triggered?"
}

chk_STOR_09() {
  local d id found=0 want
  want=$(blr usb.key_id) || return 0
  for d in "$R"/sys/bus/usb/devices/*; do
    [[ -r $d/idVendor && -r $d/idProduct ]] || continue
    id=$(<"$d/idVendor"):$(<"$d/idProduct")
    [[ $id == "$want" ]] && found=1
  done
  ((found)) && ok "USB key $want enumerated" || bad "USB key $want not enumerated"
  [[ -e $R/dev/disk/by-label/$(bl usb.key_label) || -L $R/dev/disk/by-label/$(bl usb.key_label) ]] && ok "label $(bl usb.key_label) present" || bad "no /dev/disk/by-label/$(bl usb.key_label)"
}

chk_STOR_10() {
  local d n
  need_root || return 0
  xcache d dmesg || { na "dmesg unreadable"; return 0; }
  n=$(count_matches "$d" 'EXT4-fs (error|warning)|I/O error|blk_update_request|Buffer I/O error|nvme[0-9n]*: .*(I/O .*timeout|timeout, (aborting|reset)|controller is down|reset controller|Device not ready)')
  ((n == 0)) && ok "no ext4/block/NVMe errors in dmesg" || bad "$n storage error lines: $(printf '%s\n' "$d" | grep -E 'EXT4-fs (error|warning)|I/O error|blk_update_request|nvme[0-9n]*: .*(I/O .*timeout|timeout, (aborting|reset)|controller is down|reset controller|Device not ready)' | head -2 | tr '\n' ' ')"
}
