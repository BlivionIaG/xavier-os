# shellcheck shell=bash
# 85-display.sh - DISP group (mainline L2/L3): tegra-drm bound, DRM nodes by-path, HDMI connector, modes, EDID, fbcon (report 15 section 14).
# The card index is not fixed (card0 on a bare driver, card1 in the E2a run): everything goes through by-path and /sys/class/drm globs.

_hdmi_dirs() { local d; for d in "$R"/sys/class/drm/card*-HDMI-A-*; do [[ -d $d ]] && printf '%s\n' "$d"; done; }

chk_DISP_01() {
  local m
  for m in tegra_drm host1x; do awk -v m="$m" '$1==m{f=1} END{exit !f}' "$R/proc/modules" 2>/dev/null && ok "$m loaded" || bad "$m not loaded"; done
  ! cmdline_has modprobe.blacklist=tegra_drm,host1x || bad "display modules are blacklisted on the cmdline (that is the L1 entry)"
}

chk_DISP_02() {
  local l c=0 r=0
  for l in "$R"/dev/dri/by-path/*; do
    [[ -e $l || -L $l ]] || continue
    case ${l##*/} in *-card) c=1 ;; *-render) r=1 ;; esac
  done
  ((c)) && ok "by-path card link present" || bad "no /dev/dri/by-path/*-card"
  ((r)) && ok "by-path render link present" || bad "no /dev/dri/by-path/*-render"
  compgen -G "$R/dev/dri/card*" >/dev/null && ok "card node exists" || bad "no /dev/dri/card*"
  compgen -G "$R/dev/dri/renderD*" >/dev/null && ok "render node exists" || bad "no /dev/dri/renderD*"
}

chk_DISP_03() {
  local d s any=0
  for d in $(_hdmi_dirs); do s=$(rv "${d#"$R"}/status"); [[ $s == connected ]] && any=1; done
  ((any)) && ok "an HDMI connector is connected" || bad "no HDMI connector connected (monitor off or HPD missing: the connector reads 'disconnected' without a display)"
}

chk_DISP_04() {
  local d m first fm any=0
  for d in $(_hdmi_dirs); do
    [[ $(rv "${d#"$R"}/status") == connected ]] || continue
    m=$(rv "${d#"$R"}/modes") || m=
    [[ $m =~ ^[0-9]+x[0-9]+ ]] || { bad "${d##*/}: no mode list"; continue; }
    any=1; first=${m%%$'\n'*}
    fm=$(bl display.first_mode) || fm=$first
    [[ $first == "$fm" ]] && ok "${d##*/} first mode $first" || { ok "${d##*/} first mode $first"; info "first mode differs from the recorded $fm (another monitor?)"; }
  done
  ((any)) || na "no connected HDMI connector to list modes for"
}

chk_DISP_05() {
  local o
  XV_ERR=0 xrun o modetest -M tegra -c
  case $? in
    127) na "modetest not installed (libdrm utils)" ;;
    *) printf '%s\n' "$o" | grep -Eq '[[:space:]]connected[[:space:]]' && printf '%s\n' "$o" | grep -Eq '#0 [0-9]+x[0-9]+' && ok "modetest: a connected connector with modes" || bad "modetest lists no connected connector with modes" ;;
  esac
}

chk_DISP_06() {
  local d e sz hdr any=0
  for d in $(_hdmi_dirs); do
    [[ $(rv "${d#"$R"}/status") == connected ]] || continue
    any=1
    e=$d/edid
    sz=$(wc -c <"$e" 2>/dev/null || echo 0)
    hdr=$(od -An -v -tx1 -N8 "$e" 2>/dev/null | tr -d ' \n')
    if ((sz >= 128)) && [[ $hdr == 00ffffffffffff00 ]]; then ok "${d##*/} EDID $sz bytes"
    elif ((sz == 0)) && cmdline_has "video=${d##*/card[0-9]-}:e"; then   # the L4 label forces the connector on while no TV is attached: "connected" is the force, not a monitor
      warn "${d##*/} EDID empty: the connector is forced on by video=${d##*/card[0-9]-}:e and no monitor answers DDC (TV off or unplugged): the kernel offers its default modes (report 25 section 9)"
    else bad "${d##*/} EDID invalid (size $sz, header '$hdr')"; fi
  done
  ((any)) || na "no connected HDMI connector"
}

chk_DISP_07() {
  local n d
  have_path /dev/fb0 && ok "/dev/fb0" || bad "no /dev/fb0"
  n=$(rv /sys/class/graphics/fb0/name) || n=
  [[ $n == tegradrmfb ]] && ok "fb0 is tegradrmfb" || bad "fb0 name '$n' != tegradrmfb"
  need_root || return 0
  # dmesg is a ring buffer: after hours of uptime with chatty drivers the boot-time fbcon line has rotated out, the persistent boot journal still has it
  local j fb='Console: switching to colour frame buffer device'
  XV_ERR=0 xcache j journalctl -k -b --no-pager -q || j=
  xcache d dmesg || d=
  if [[ $j == *"$fb"* ]]; then ok "fbcon took the framebuffer (boot journal)"
  elif [[ $d == *"$fb"* ]]; then ok "fbcon took the framebuffer (dmesg)"
  elif [[ -z $j && -z $d ]]; then na "neither the kernel boot journal nor dmesg is readable"
  else bad "no '$fb' in the boot journal (journalctl -k -b) or in dmesg"; fi
}

chk_DISP_08() {
  local d n
  need_root || return 0
  xcache d dmesg || { na "dmesg unreadable"; return 0; }
  n=$(count_matches "$d" 'tegradc.*(error|fail)|tegra-dc.*(timeout|error)|\[drm.*(ERROR|error)|host1x.*(failed|error)|arm-smmu.*([Ff]ault|Unhandled)|SMMU.*fault')
  ((n == 0)) && ok "no display/SMMU errors in dmesg" || bad "$n display/SMMU error lines: $(printf '%s\n' "$d" | grep -E 'tegradc|tegra-dc|drm|host1x|smmu|SMMU' | head -2 | tr '\n' ' ')"
}
