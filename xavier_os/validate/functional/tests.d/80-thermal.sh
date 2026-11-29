# shellcheck shell=bash
# 80-thermal.sh - THM group (tier 2): temperatures at idle and under a short all-core load, the fan, the GPU clock cap while a CUDA program runs, the
# EMC pin under load, the power rails. No nvpmodel/jetson_clocks change and no MAXN: the load is a busy loop of `sh` per CPU (killed by timeout -s KILL
# and by a deferred pkill) and the stock CUDA sanity program of tier 1 (data/cuda_sanity.cu).

# "name=C name=C ..." of every thermal zone
thm_temps() {
  local z
  for z in /sys/class/thermal/thermal_zone*; do
    [[ -r $z/temp ]] && printf '%s=%s ' "$(cat "$z/type" 2>/dev/null || basename "$z")" "$(awk '{ printf "%.1f", $1 / 1000 }' "$z/temp")"
  done
  echo
}
_hwmon() { local h; for h in /sys/class/hwmon/hwmon*; do [[ $(cat "$h/name" 2>/dev/null) == "$1" ]] && { echo "$h"; return 0; }; done; return 1; }
# the fan as "pwm=N enable=M" (pwmfan hwmon) plus the cooling device state when there is one
thm_fan() {
  local h
  h=$(_hwmon pwmfan) || { echo "no-pwmfan"; return 1; }
  echo "pwm=$(cat "$h/pwm1" 2>/dev/null) enable=$(cat "$h/pwm1_enable" 2>/dev/null)"
}
# all-core load for $2 seconds; prints "max_c=.. pwm_before=.. pwm_after=.. freq_khz=.."
thm_burn() {
  local secs=$2 n i t max=0 end h pb pa fq
  n=$(nproc)
  h=$(_hwmon pwmfan) || h=
  pb=$([[ -n $h ]] && cat "$h/pwm1" || echo -)
  for ((i = 0; i < n; i++)); do timeout -s KILL "$secs" sh -c 'while :; do :; done' & done
  end=$((SECONDS + secs))
  while ((SECONDS < end)); do
    sleep 2
    for t in /sys/class/thermal/thermal_zone*/temp; do
      t=$(cat "$t" 2>/dev/null) && ((t > max)) && max=$t
    done
  done
  fq=$(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_cur_freq 2>/dev/null || echo -)
  pa=$([[ -n $h ]] && cat "$h/pwm1" || echo -)
  wait
  echo "max_c=$(awk -v m="$max" 'BEGIN { printf "%.1f", m / 1000 }') pwm_before=$pb pwm_after=$pa freq_khz=$fq"
}
thm_emc() { cat /sys/kernel/debug/bpmp/debug/clk/emc/rate 2>&1; }
# the CUDA sanity program with the GPU clock sampled while it runs, then the cap status: "peak_hz=.. min_hz=.. max_hz=.. cap=in effect|... sanity=PASS|FAIL"
thm_gpu() {
  local dev f peak=0 v pid sp out st
  dev=/sys/class/devfreq/17000000.gpu
  ( while :; do v=$(cat $dev/cur_freq 2>/dev/null) && echo "$v"; sleep 0.2; done ) >"$XV_WORK/gpu-freq.log" &
  sp=$!
  out=$(XV_TIMEOUT=300 cuda_sanity 2>&1); st=$?
  kill "$sp" 2>/dev/null; wait "$sp" 2>/dev/null
  f=$(sort -n "$XV_WORK/gpu-freq.log" | tail -n1); peak=${f:-0}
  pid=$(xavier-gpu-cap status 2>&1)
  echo "peak_hz=$peak min_hz=$(awk '$1 == "min_freq" { print $3 }' <<<"$pid") max_hz=$(awk '$1 == "max_freq" { print $3 }' <<<"$pid") cap=$(awk -F': ' '$1 ~ /^cap/ { print $2 }' <<<"$pid") sanity=$([[ $out == *"SGEMM PASS"* && $st == 0 ]] && echo PASS || echo FAIL)"
}
# power rails of the ina3221 monitors: "label=mV/mA ..."
thm_power() {
  local h n
  for h in /sys/class/hwmon/hwmon*; do
    [[ $(cat "$h/name" 2>/dev/null) == ina3221 ]] || continue
    for n in 1 2 3; do
      [[ -r $h/in${n}_label ]] || continue
      printf '%s=%smV/%smA ' "$(cat "$h/in${n}_label")" "$(cat "$h/in${n}_input" 2>/dev/null)" "$(cat "$h/curr${n}_input" 2>/dev/null)"
    done
  done
  echo
}

cln_THM() { pkill -KILL -f 'while :; do :; done' 2>/dev/null; return 0; }

# THM-01: idle temperatures below the budget, the fan is controllable
ft_THM_01() {
  local o z max f
  xrun o thm_temps
  [[ -n ${o// /} ]] || { bad "no thermal zones readable"; return 0; }
  max=$(bl thermal.idle_max_c) || max=70
  for z in $o; do
    ge "$max" "${z#*=}" || { bad "zone ${z%%=*} at ${z#*=} C > idle budget $max C"; return 0; }
  done
  ok "idle temperatures ($o) within $max C"
  xrun f thm_fan
  [[ $f == pwm=* ]] && ok "fan controllable: $f" || warn "no pwm-fan hwmon ($f)"
}

# THM-02: temperatures under 20 s of all-core load stay below the load budget; the fan reacts when it gets hot
ft_THM_02() {
  local o max mx pb pa
  need_root || return 0
  defer "pkill -KILL -f 'while :; do :; done' || true"
  max=$(bl thermal.load_max_c) || max=85
  XV_TIMEOUT=60 xrun o thm_burn load 20
  mx=$(stat_field "$o" max_c); pb=$(stat_field "$o" pwm_before); pa=$(stat_field "$o" pwm_after)
  [[ -n $mx ]] || { bad "load test produced no reading: ${o:0:100}"; return 0; }
  ge "$max" "$mx" && ok "peak $mx C under all-core load (<= $max C), cpu0 at $(stat_field "$o" freq_khz) kHz" || bad "peak $mx C under load > $max C: throttling territory, check the fan"
  if [[ $pb =~ ^[0-9]+$ && $pa =~ ^[0-9]+$ ]]; then
    if ge "$mx" 55 && ((pa <= pb && pa == 0)); then warn "fan stayed at pwm $pa while the SoC reached $mx C"; else ok "fan pwm $pb -> $pa at peak $mx C"; fi
  fi
}

# THM-03: with a CUDA program running the GPU clock never exceeds the 15 W cap (MODE_15W_DESKTOP) and the cap is in effect
ft_THM_03() {
  local o peak mn mx cap capmax capmin
  need_root || return 0
  capmax=$(bl gpu.cap_max_hz) || capmax=675750000
  capmin=$(bl gpu.cap_min_hz) || capmin=318750000
  XV_TIMEOUT=300 xrun o thm_gpu
  [[ $(stat_field "$o" sanity) == PASS ]] && ok "CUDA sanity program ran (VECADD/SGEMM) while sampling the GPU clock" || bad "CUDA sanity failed: ${o:0:120}"
  peak=$(stat_field "$o" peak_hz); mn=$(stat_field "$o" min_hz); mx=$(stat_field "$o" max_hz)
  cap=$(sed -n 's/.*cap=\(.*\) sanity=.*/\1/p' <<<"$o")
  [[ $cap == "in effect" ]] && ok "xavier-gpu-cap: cap in effect (min $mn max $mx)" || bad "GPU cap not in effect: '$cap'"
  [[ $mx == "$capmax" && $mn == "$capmin" ]] && ok "limits $mn..$mx Hz equal the MODE_15W_DESKTOP caps" || bad "devfreq limits $mn..$mx Hz != $capmin..$capmax"
  [[ ${peak:-0} -le $capmax ]] && ok "peak sampled GPU clock $peak Hz <= $capmax" || bad "GPU clock reached $peak Hz above the cap $capmax (MAXN is not approved)"
}

# THM-04: the EMC (DRAM) clock is pinned at the baseline rate, before and after a load
ft_THM_04() {
  local want r1 r2 o
  need_root || return 0
  want=$(blr emc.rate_hz) || return 0
  xrun r1 thm_emc before
  [[ $r1 == "$want" ]] || { bad "EMC rate $r1 != pinned $want before the load"; return 0; }
  defer "pkill -KILL -f 'while :; do :; done' || true"
  XV_TIMEOUT=40 xrun o thm_burn emc 8
  xrun r2 thm_emc after
  [[ $r2 == "$want" ]] && ok "EMC pinned at $want Hz before and after an all-core load" || bad "EMC moved: $r1 -> $r2 (pin $want)"
}

# THM-05: the INA3221 power monitors answer with plausible values
ft_THM_05() {
  local o
  xrun o thm_power
  [[ $o == *mV* ]] && ok "power rails readable: ${o:0:160}" || warn "no INA3221 rail labels readable (${o:0:80})"
}
