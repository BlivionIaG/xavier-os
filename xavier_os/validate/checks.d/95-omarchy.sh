# shellcheck shell=bash
# 95-omarchy.sh - OMA group: the Omarchy desktop on top of the base (omarchy-desktop package, report 10, packages/omarchy-desktop/README.md).
# Every check SKIPs while Omarchy is not installed (no /etc/omarchy-edition): the base checks above stand on their own.

_oma_installed() { have_path /etc/omarchy-edition || { na "Omarchy is not installed (no /etc/omarchy-edition)"; return 1; }; }
# _pkgver NAME: version of an installed package from the cached `pacman -Q`
_pkgver() { local l; _pkg_list l || return 1; printf '%s\n' "$l" | awk -v p="$1" '$1==p{print $2; exit}'; }
# _runas_user CMD...: run as the login user with a user-manager environment
_runas_user() {
  local u uid
  u=$(bl identity.user) uid=$(bl identity.uid)
  runuser -u "$u" -- env "HOME=/home/$u" "XDG_RUNTIME_DIR=/run/user/$uid" "$@"
}

chk_OMA_01() {
  local o v ed
  _oma_installed || return 0
  ed=$(rv /etc/omarchy-edition)
  [[ $ed == "$(bl omarchy.edition)" ]] && ok "edition $ed" || bad "edition '$ed' != $(bl omarchy.edition)"
  v=$(_pkgver omarchy-desktop) || return 0
  [[ -n $v ]] && ok "omarchy-desktop $v installed" || bad "package omarchy-desktop not installed"
  XV_ERR=0 xrun o omarchy-version
  case $? in
    127) bad "omarchy-version not found" ;;
    0) [[ -n $o ]] && ok "omarchy-version: $o" || bad "omarchy-version printed nothing" ;;
    *) bad "omarchy-version failed: $o" ;;
  esac
}

chk_OMA_02() {
  local v min
  _oma_installed || return 0
  min=$(blr omarchy.min_hyprland) || return 0
  v=$(_pkgver hyprland) || return 0
  [[ -n $v ]] || { bad "hyprland not installed"; return 0; }
  v=${v%%-*}; v=${v#*:}
  [[ $(printf '%s\n%s\n' "$min" "$v" | sort -V | head -n1) == "$min" ]] && ok "hyprland $v >= $min" || bad "hyprland $v < $min (0.56.x does not classify the tegra DRM driver as software rendering)"
}

# OMA-03 runs `Hyprland --verify-config`. On Hyprland 0.57.2 (aarch64 and x86_64 alike, hyprwm/Hyprland#16591) that binary loads the config and then SIGSEGVs (rc 139)
# at teardown: --verify-config never creates the event loop and ~CConfigManager -> cleanTimers() calls removeTimer() on it for every hl.timer the config made (report 25
# F5, packages/omarchy-desktop/upstream/hyprland-verify-config-timer-segv.md). Every run leaves systemd-coredump lines in the journal (which SVC-04/05 would then
# report), so it is opt-in: `xavier-validate --deep`. HYPRLAND_INSTANCE_SIGNATURE is set because Omarchy's startup-cursor.lua passes it to hl.env
# and reports a bogus "second argument must be a string" Lua error without it (outside a session it is unset).
chk_OMA_03() {
  local o rc
  _oma_installed || return 0
  ((${XV_DEEP:-0})) || { na "opt-in (--deep): Hyprland --verify-config segfaults at teardown on 0.57.2 when the config uses hl.timer (null event loop, hyprwm/Hyprland#16591) and leaves coredump lines in the journal"; return 0; }
  need_root || return 0
  blr identity.user >/dev/null || return 0
  XV_TIMEOUT=60 xrun o _runas_user env HYPRLAND_INSTANCE_SIGNATURE=xavier-validate Hyprland --verify-config
  rc=$?
  if ((rc == 127)); then na "Hyprland not installed"; return 0; fi
  if printf '%s\n' "$o" | grep -qE 'Lua error|[Cc]onfig error|ERR \]: \[Config'; then
    bad "Hyprland --verify-config reports: $(printf '%s\n' "$o" | grep -E 'Lua error|[Cc]onfig error|ERR \]: \[Config' | head -2 | tr '\n' ' ')"
  elif [[ $o == *"Regular config at"* ]]; then
    ok "Hyprland loaded its config without Lua errors (rc $rc)"
    ((rc == 0)) || info "Hyprland --verify-config exit status $rc after the config loaded (0.57.2: cleanTimers() on the null event loop, rc 139 = SIGSEGV, not a config fault)"
  else
    bad "Hyprland --verify-config did not report loading a config (rc $rc): $(printf '%s' "$o" | tail -3 | tr '\n' ' ')"
  fi
}

chk_OMA_04() {
  local l p u o missing='' off='' units
  _oma_installed || return 0
  _pkg_list l || return 0
  for p in $(blr omarchy.packages); do printf '%s\n' "$l" | awk -v p="$p" '$1==p{f=1} END{exit !f}' || missing+="$p "; done
  [[ -z $missing ]] && ok "required Omarchy packages installed" || bad "missing packages: $missing"
  units=$(blr omarchy.units_enabled) || return 0
  for u in $units; do
    XV_ERR=0 xrun o systemctl is-enabled "$u"
    (($? == 127)) && { na "systemctl not available"; return 0; }
    [[ $o == enabled* ]] || off+="$u($o) "
  done
  [[ -z $off ]] && ok "required units enabled" || bad "units not enabled: $off"
}

chk_OMA_05() {
  _oma_installed || return 0
  [[ -x $R/usr/bin/omarchy-remote-vnc ]] && ok "omarchy-remote-vnc executable" || bad "/usr/bin/omarchy-remote-vnc missing or not executable"
  have_path /usr/lib/systemd/user/omarchy-remote-vnc.service && ok "omarchy-remote-vnc.service user unit" || bad "/usr/lib/systemd/user/omarchy-remote-vnc.service missing"
  local l
  _pkg_list l && { printf '%s\n' "$l" | awk '$1=="wayvnc"{f=1} END{exit !f}' && ok "wayvnc installed" || bad "wayvnc not installed"; }
}

chk_OMA_06() {
  local o
  _oma_installed || return 0
  need_root || return 0
  u=$(blr identity.user) || return 0
  [[ -d $R/run/user/$(bl identity.uid) ]] || { na "no user manager running for $u (not logged in)"; return 0; }
  XV_ERR=0 xrun o _runas_user systemctl --user --failed --no-legend --plain
  (($? == 127)) && { na "runuser not available"; return 0; }
  [[ -z $o ]] && ok "no failed user units" || bad "failed user units: $(printf '%s' "$o" | awk '{print $1}' | tr '\n' ' ')"
}

chk_OMA_07() {
  local t home miss=
  _oma_installed || return 0
  home=/home/$(blr identity.user) || return 0
  for t in $(bl omarchy.toggles); do have_path "$home/.local/state/omarchy/toggles/$t" || miss+="$t "; done
  [[ -z $miss ]] && ok "Jetson software-rendering toggles set" || bad "toggles missing: $miss(patch 0007 sets them at install time)"
}

chk_OMA_08() {
  local order r i=0 pos_o=0 pos_arm=0
  _oma_installed || return 0
  order=$(awk '/^\[/{gsub(/[][]/,""); if ($0 != "options") printf "%s ", $0}' "$R/etc/pacman.conf" 2>/dev/null)
  [[ $order == *xavier-os* ]] || bad "no [xavier-os] repository"
  for r in $order; do
    i=$((i + 1))
    case $r in
      core | extra | alarm | aur) pos_arm=$i ;;
      omarchy) pos_o=$i ;;
    esac
  done
  ((pos_arm > 0)) || bad "no Arch Linux ARM repository (core/extra/alarm/aur) in pacman.conf"
  [[ ${order%% *} == core || ${order%% *} == alarm ]] || bad "first repository is '${order%% *}', expected an Arch Linux ARM one (patch 0009)"
  ((pos_o == 0 || pos_o > pos_arm)) || bad "[omarchy] comes before an Arch Linux ARM repository (patch 0009: Omarchy last)"
  settle "repository order: $order"
}

# OMA-09: the install script's managed 1080p block in ~/.config/hypr/monitors.lua (4K on the CPU renderer pegs every core, report 18)
chk_OMA_09() {
  local f want eff
  _oma_installed || return 0
  f=/home/$(blr identity.user) || return 0
  f=$f/.config/hypr/monitors.lua
  have_path "$f" || { bad "$f missing"; return 0; }
  want=$(blr omarchy.monitor_mode) || return 0
  # the effective rule counts: Omarchy's Super+/ scaler persists 'hl.monitor({ output = "HDMI-A-1", mode = "preferred" ... })', and a rule naming the output beats a wildcard one
  # (this silently undid the 1080p block on the board, 2026-11-12), so the block must also name the connector and be the last word
  eff=$(awk -v want="$want" '
    /^-- BEGIN xavier-omarchy monitor/ { b = 1; next }
    /^-- END xavier-omarchy monitor/ { if (b && k) blk = 1; b = 0; next }
    /^[ \t]*--/ { next }
    /hl\.monitor\(/ { out = ""; mode = ""
      if (match($0, /output = "[^"]*"/)) out = substr($0, RSTART + 10, RLENGTH - 11)
      if (match($0, /mode = "[^"]*"/)) mode = substr($0, RSTART + 8, RLENGTH - 9)
      last[out] = mode; if (b && mode == want) k = 1 }
    END { e = ("HDMI-A-1" in last) ? last["HDMI-A-1"] : last[""]; print (blk ? "block" : "noblock") " " e }' "$R$f")
  if [[ $eff == "block $want" ]]; then
    ok "monitors.lua has the managed xavier-omarchy block and the effective HDMI-A-1 mode is $want"
  else
    bad "monitors.lua: '$eff' (block/noblock, effective mode of HDMI-A-1) != block $want in $f (4K@60 on llvmpipe uses ~96% of all cores; --monitor-mode preferred removes the block on purpose; a later or output-specific hl.monitor rule such as the Super+/ scaler's overrides the block)"
  fi
}

# OMA-10: Mesa must not pick the 'tegra' gallium driver (it has no GPU): kms_swrast for the session (uwsm env.d) and the SDDM greeter, on *xavier* kernels only
chk_OMA_10() {
  local f=/etc/xdg/uwsm/env.d/50-xavier-jetson g=/etc/sddm.conf.d/20-xavier-greeter.conf hits
  _oma_installed || return 0
  if have_path "$f" && grep -q 'MESA_LOADER_DRIVER_OVERRIDE=kms_swrast' "$R$f" && grep -q '\*xavier\*)' "$R$f"; then
    ok "$f exports MESA_LOADER_DRIVER_OVERRIDE=kms_swrast on *xavier* kernels"
  else
    bad "$f missing or without MESA_LOADER_DRIVER_OVERRIDE=kms_swrast under a *xavier* case (Hyprland aborts with 'DRI2: failed to create screen')"
  fi
  if have_path "$g" && grep -q '^GreeterEnvironment=LIBGL_ALWAYS_SOFTWARE=1' "$R$g" && grep -q '^CompositorCommand=env -u LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE=kms_swrast ' "$R$g"; then ok "$g splits the greeter: LIBGL_ALWAYS_SOFTWARE for the Qt greeter, the Mesa override for its compositor only"
  else bad "$g missing or without the greeter split (GreeterEnvironment=LIBGL_ALWAYS_SOFTWARE=1 + CompositorCommand=env -u LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE=kms_swrast ...): sddm-greeter-qt6 crashes after a logout (report 25 F4)"; fi
  # LIBGL_ALWAYS_SOFTWARE must NOT be a session-wide variable: Hyprland itself then finds no EGL device with a DRM node (patch 0011 adds it for its children only)
  hits=$(grep -rlE '^[[:space:]]*(export[[:space:]]+)?LIBGL_ALWAYS_SOFTWARE=' "$R/etc/xdg/uwsm" "$R/etc/environment" "$R/etc/profile.d" "$R/etc/sddm.conf.d" "$R/home/$(bl identity.user || echo _)/.config/uwsm" 2>/dev/null | tr '\n' ' ')
  [[ -z $hits ]] && ok "LIBGL_ALWAYS_SOFTWARE is not exported session-wide" || bad "LIBGL_ALWAYS_SOFTWARE exported in ${hits}(breaks Hyprland's own renderer, report 18 finding 5)"
}

# OMA-11: the display manager runs only on the mainline kernel (ConditionKernelVersion=*xavier*): inactive on stock by design, active on L2/L3 with autologin
chk_OMA_11() {
  local d=/etc/systemd/system/sddm.service.d/10-xavier-mainline.conf a=/etc/sddm.conf.d/20-xavier-autologin.conf o rc u
  _oma_installed || return 0
  u=$(blr identity.user) || return 0
  if have_path "$d" && grep -q '^ConditionKernelVersion=\*xavier\*' "$R$d"; then ok "sddm.service has ConditionKernelVersion=*xavier* ($d)"
  else bad "$d missing or without ConditionKernelVersion=*xavier* (SDDM would start on the stock kernel, which has no tegra-drm)"; fi
  if have_path "$a" && grep -q "^User=$u" "$R$a" && grep -q '^Session=omarchy' "$R$a"; then ok "autologin $u into the omarchy session ($a)"
  else bad "$a missing or not User=$u Session=omarchy (L2 autostart, report 18)"; fi
  XV_ERR=0 xrun o systemctl is-active sddm.service
  rc=$?
  ((rc == 127)) && { na "systemctl not available"; return 0; }
  case $PROFILE in
    primary | rescue) [[ $o == inactive ]] && ok "sddm inactive on the stock kernel (headless server, by design)" || bad "sddm is '$o' on the stock kernel: the display manager must stay off here" ;;
    mainline-l2 | mainline-l3 | mainline-l4 | mainline-l5-736) [[ $o == active ]] && ok "sddm active (autologin session)" || bad "sddm is '$o' on the mainline display entry" ;;
    *) info "sddm is '$o' on $PROFILE (not judged: L1 blacklists tegra_drm, there is no display)" ;;
  esac
}

# OMA-12: patch 0011 - LIBGL_ALWAYS_SOFTWARE=1 is added for what Hyprland starts (hyprland.start), only on aarch64-jetson
chk_OMA_12() {
  local f=/usr/share/omarchy/default/hypr/jetson-session.lua o
  _oma_installed || return 0
  if have_path "$f" && grep -q 'hl.on("hyprland.start"' "$R$f" && grep -q 'hl.env("LIBGL_ALWAYS_SOFTWARE", "1")' "$R$f" && grep -q '"aarch64-jetson"' "$R$f"; then
    ok "$f sets LIBGL_ALWAYS_SOFTWARE=1 for Hyprland's children on aarch64-jetson (patch 0011)"
  else
    bad "$f missing or without the hyprland.start LIBGL_ALWAYS_SOFTWARE handler (omarchy-desktop older than 0.1.0-3: Quickshell crash-loops, report 18 finding 5)"
  fi
  XV_ERR=0 xrun o /usr/share/omarchy/bin/omarchy-hw-platform
  case $? in
    127) na "omarchy-hw-platform not available" ;;
    *) [[ $o == aarch64-jetson ]] && ok "omarchy-hw-platform: aarch64-jetson" || bad "omarchy-hw-platform says '$o', expected aarch64-jetson (the Jetson defaults are not selected)" ;;
  esac
}

# OMA-13: quickshell must come from the omarchy repo (Arch Linux ARM's 0.3.2-1 cannot satisfy omarchy-desktop's quickshell>=0.3.2.r7)
chk_OMA_13() {
  local o v min pk
  _oma_installed || return 0
  min=$(blr omarchy.min_quickshell) || return 0
  XV_ERR=0 xrun o pacman -Qi quickshell
  case $? in
    127) na "pacman not available"; return 0 ;;
    0) ;;
    *) bad "quickshell is not installed"; return 0 ;;
  esac
  v=$(printf '%s\n' "$o" | awk -F': *' '$1 ~ /^Version/{print $2; exit}'); v=${v%%-*}
  pk=$(printf '%s\n' "$o" | awk -F': *' '$1 ~ /^Packager/{print $2; exit}')
  [[ $(printf '%s\n%s\n' "$min" "$v" | sort -V | head -n1) == "$min" ]] && ok "quickshell $v >= $min" || bad "quickshell $v < $min (the ALARM 0.3.2-1 build: pin omarchy/quickshell)"
  [[ $pk == *[Oo]marchy* ]] && ok "quickshell packager '$pk'" || bad "quickshell packager '$pk' is not Omarchy's (wrong repository won the transaction)"
}

# OMA-14: linux-modules-cleanup.service deletes /usr/lib/modules/<kernel> trees the running kernel does not own, i.e. the OTHER kernel's modules
chk_OMA_14() {
  local o p=/etc/systemd/system-preset/00-xavier-omarchy.preset
  _oma_installed || return 0
  XV_ERR=0 xrun o systemctl is-enabled linux-modules-cleanup.service
  case $? in
    127) na "systemctl not available" ;;
    *) case $o in
      masked*) ok "linux-modules-cleanup.service masked" ;;
      *"not-found"* | "") ok "linux-modules-cleanup.service is not installed (nothing to delete the other kernel's modules)" ;;
      *) bad "linux-modules-cleanup.service is '$o': it will delete the other boot entries' /usr/lib/modules tree (mask it: report 18 finding 7)" ;;
    esac ;;
  esac
  have_path "$p" && grep -q '^disable linux-modules-cleanup.service' "$R$p" && ok "preset keeps it off ($p)" || bad "$p missing or without 'disable linux-modules-cleanup.service' (a preset-all would enable it)"
}

# OMA-15: the Omarchy install is locked in xavier_os/lock/omarchy-desktop-pkglist.txt (name version repo, then sha256 of the files the install placed)
chk_OMA_15() {
  local l lock miss vmis extra n sums='' h p f
  _oma_installed || return 0
  _pkg_list l || return 0
  lock=$(_find_lock 'omarchy-desktop-pkglist.txt') || { na "omarchy-desktop-pkglist.txt not found (xavier_os/lock; run_on_board.sh ships it)"; return 0; }
  miss=$(awk 'NR==FNR{ if (NF==3 && $1 !~ /^#/) want[$1]=$2; next } { have[$1]=$2 } END{ for (p in want) if (!(p in have)) printf "%s ", p }' "$lock" <(printf '%s\n' "$l"))
  vmis=$(awk 'NR==FNR{ if (NF==3 && $1 !~ /^#/) want[$1]=$2; next } { if (($1 in want) && want[$1]!=$2) printf "%s(%s!=%s) ", $1, $2, want[$1] }' "$lock" <(printf '%s\n' "$l"))
  extra=$(awk 'NR==FNR{ if (NF==3 && $1 !~ /^#/) want[$1]=1; next } { if (!($1 in want)) printf "%s ", $1 }' "$lock" <(printf '%s\n' "$l"))
  n=$(printf '%s\n' "$l" | grep -c . || true)
  if [[ -z $miss && -z $vmis && -z $extra ]]; then ok "$n installed packages equal ${lock##*/}"
  else bad "installed set differs from ${lock##*/}: missing [${miss:0:200}] version [${vmis:0:300}] not in lock [${extra:0:200}]"; fi
  # config files the install scripts placed: digest must be the locked one (a drifting /etc/pacman.conf or sddm drop-in is a finding)
  while read -r h p; do
    [[ $h =~ ^[0-9a-f]{64}$ && $p == /* ]] || continue
    f=$R$p
    [[ -f $f ]] || { sums+="$p(missing) "; continue; }
    [[ $(sha_of "$f") == "$h" ]] || sums+="$p "
  done <"$lock"
  [[ -z $sums ]] && ok "install-placed config files match their locked sha256" || bad "config files changed since the lock: $sums"
}

# OMA-16: on the mainline display entries the Omarchy session is actually up (autologin finished)
chk_OMA_16() {
  local o
  _oma_installed || return 0
  XV_ERR=0 xrun o pgrep -x Hyprland
  case $? in
    127) na "pgrep not available" ;;
    0) ok "Hyprland is running (pid $(printf '%s' "$o" | head -n1))" ;;
    *) bad "no Hyprland process (SDDM autologin has not produced a session yet; allow ~1 min after the kernel starts, or the session crashed: journalctl -b -u sddm)" ;;
  esac
}
