# shellcheck shell=bash
# 70-power.sh - PWR group: power mode, EMC rate and pin, thermal zones, fan, cpufreq, throttling. No MAXN/nvpmodel changes: read only.

chk_PWR_01() {
  local o mode id want_mode want_id c
  need_root || return 0
  want_mode=$(blr power.nvpmodel_mode) || return 0
  want_id=$(blr power.nvpmodel_id) || return 0
  xrun o nvpmodel -q
  (($? == 127)) && { na "nvpmodel not installed"; return 0; }
  mode=$(printf '%s\n' "$o" | awk -F': ' '/NV Power Mode/{print $2; exit}')
  id=$(printf '%s\n' "$o" | awk '/^[0-9]+$/{print; exit}')
  [[ $mode == "$want_mode" ]] && ok "power mode $mode" || bad "power mode '$mode' != $want_mode"
  [[ $id == "$want_id" ]] && ok "power mode id $id" || bad "power mode id '$id' != $want_id"
  c=$(awk -F= '/^< PM_CONFIG DEFAULT=/{print $2}' "$R/etc/nvpmodel.conf" 2>/dev/null | tr -d ' >')
  [[ -z $c || $c == "$want_id" ]] || bad "/etc/nvpmodel.conf DEFAULT=$c != $want_id (the flashed default is MODE_15W_DESKTOP; we do not change it)"
}

chk_PWR_02() {
  local r want
  need_root || return 0
  want=$(blr emc.rate_hz) || return 0
  r=$(rv /sys/kernel/debug/bpmp/debug/clk/emc/rate) || { na "no BPMP debugfs emc/rate (debugfs not mounted?)"; return 0; }
  word_in "$r" "$want" && ok "EMC rate $r Hz" || bad "EMC rate $r Hz not in '$want'"
}

chk_PWR_03() {
  local o mn mx r pin want
  need_root || return 0
  want=$(blr emc.rate_hz) || return 0
  pin=$(blr emc.pin_mhz) || return 0
  xrun o systemctl is-active xavier-emc-pin.service
  [[ $o == active ]] && ok "xavier-emc-pin.service active" || bad "xavier-emc-pin.service is '$o'"
  grep -q "^EMC_PIN_MHZ=$pin\b" "$R/etc/xavier/emc-pin.conf" 2>/dev/null && ok "EMC_PIN_MHZ=$pin" || bad "/etc/xavier/emc-pin.conf does not set EMC_PIN_MHZ=$pin"
  mn=$(rv /sys/kernel/debug/emc/min_rate) || { na "no /sys/kernel/debug/emc (debugfs not mounted?)"; return 0; }
  mx=$(rv /sys/kernel/debug/emc/max_rate) || mx=
  r=$(rv /sys/kernel/debug/bpmp/debug/clk/emc/rate) || r=
  [[ $mn == "$mx" && $mx == "$r" ]] && word_in "$r" "$want" && ok "EMC pinned: min=max=rate=$r" || bad "EMC not pinned: min=$mn max=$mx rate=$r (want $want)"
}

chk_PWR_04() {
  local z t max n=0 hot=
  max=$(blr thermal.idle_max_c) || return 0
  for z in "$R"/sys/class/thermal/thermal_zone*; do
    [[ -r $z/temp ]] || continue
    n=$((n + 1))
    t=$(<"$z/temp")
    lt "$t" "$((max * 1000))" || hot+="$(<"$z/type" 2>/dev/null)=$((t / 1000))C "
  done
  ((n > 0)) || { bad "no thermal zones"; return 0; }
  [[ -z $hot ]] && ok "$n thermal zones below ${max} C" || bad "zones at or above ${max} C: $hot"
}

chk_PWR_05() {
  local h found=0 o
  for h in "$R"/sys/class/hwmon/hwmon*; do [[ -r $h/name && $(<"$h/name") == pwmfan ]] && found=1; done
  ((found)) && ok "pwmfan hwmon present" || bad "no pwmfan hwmon (fan not controllable)"
  if is_stock; then
    xrun o systemctl is-active nvfancontrol.service
    [[ $o == active ]] && ok "nvfancontrol.service active" || bad "nvfancontrol.service is '$o'"
  else
    # mainline kernels: the in-kernel pwm-fan cooling device runs the fan from the thermal trips, and l4t-nvfancontrol 35.6.5-2 skips the
    # NVIDIA daemon there (ConditionKernelVersion=!*xavier*; on the *-gpu kernels it aborted in __stpcpy_chk, report 25 F9): never "failed"
    local cd cool=0
    for cd in "$R"/sys/class/thermal/cooling_device*; do [[ -r $cd/type && $(<"$cd/type") == pwm-fan ]] && cool=1; done
    ((cool)) && ok "pwm-fan cooling device present (in-kernel fan control)" || bad "no pwm-fan cooling device (nothing drives the fan)"
    xrun o systemctl is-active nvfancontrol.service
    [[ $o != failed ]] && ok "nvfancontrol.service is '${o:-unknown}' (not failed)" || bad "nvfancontrol.service failed (it must be skipped on mainline kernels: l4t-nvfancontrol >= 35.6.5-2)"
  fi
}

chk_PWR_06() {
  local on want g gov c bad_c=
  want=$(blr cpu.online) || return 0
  gov=$(blr cpu.governor) || return 0
  on=$(rv /sys/devices/system/cpu/online) || { na "no cpu/online"; return 0; }
  [[ $on == "$want" ]] && ok "online cores $on" || bad "online cores '$on' != $want"
  for c in "$R"/sys/devices/system/cpu/cpu[0-9]*; do
    [[ -r $c/cpufreq/scaling_governor ]] || continue
    g=$(<"$c/cpufreq/scaling_governor")
    [[ $g == "$gov" ]] || bad_c+="${c##*/}=$g "
  done
  [[ -z $bad_c ]] && ok "governor $gov on every cpufreq core" || bad "governor differs from $gov: $bad_c"
}

chk_PWR_07() {
  local d n
  need_root || return 0
  xcache d dmesg || { na "dmesg unreadable"; return 0; }
  n=$(count_matches "$d" 'thermal shutdown|[Cc]ritical temp|throttl(ed|ing)|OC alarm|over-?current|hot trip|overheat')
  ((n == 0)) && ok "no throttling/over-current/critical-temperature lines" || bad "$n throttling lines: $(printf '%s\n' "$d" | grep -E 'thermal shutdown|[Cc]ritical temp|throttl(ed|ing)|OC alarm|over-?current|hot trip|overheat' | head -2 | tr '\n' ' ')"
}

chk_PWR_08() {
  local o hz want
  need_root || return 0
  want=$(blr gpu.max_hz) || return 0
  xrun o jetson_clocks --show
  (($? == 127)) && { na "jetson_clocks not installed"; return 0; }
  hz=$(printf '%s\n' "$o" | awk '/^GPU /{for(i=1;i<=NF;i++) if($i ~ /^MaxFreq=/){sub(/MaxFreq=/,"",$i); print $i; exit}}')
  [[ $hz == "$want" ]] && ok "GPU MaxFreq $hz" || bad "GPU MaxFreq '$hz' != $want (power mode changed?)"
}
