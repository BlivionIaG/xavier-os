#!/usr/bin/env bash
# xavier-power-profile - Inspect and manage Jetson AGX Xavier GPU/EMC/CPU/power-gating profiles.
#
# Strict 15W safety:
#   - 15w-stock : MODE_15W_DESKTOP defaults (GPU 318.75..675.75 MHz nvhost_podgov, EMC 1331.2 MHz,
#                 railgate/elpg/aelpg enabled, CPU schedutil)
#   - 15w-perf  : Strict 15W latency-free mode (GPU pinned at 675.75 MHz via performance governor,
#                 EMC 1331.2 MHz, railgate/elpg/aelpg disabled, CPU performance)
#   - 25w-perf  : Requires --allow-over-15w (GPU 828.75 MHz performance, EMC 2133 MHz, fan active, CPU performance)
#   - maxn-perf : Requires --allow-over-15w (GPU 1377.0 MHz performance, EMC 2133 MHz, gating off, fan PWM=255, CPU performance).
#                 Draws 35W+ and may trip PMIC/power limits or OOM under sustained long-context + DSpark workloads;
#                 volatile sysfs-only (resets to 15w-stock on reboot); prefer 25w-perf for sustained unattended runs.
#   - 30w / maxn: Refused (exit 2) unless explicit --allow-over-15w is passed.
set -euo pipefail

GPU_DEV=/sys/devices/platform/17000000.gpu
GPU_DF=/sys/class/devfreq/17000000.gpu
GPU_DBG=/sys/kernel/debug/gpu.0
EMC_DBG=/sys/kernel/debug/emc
EMC_CLK=/sys/kernel/debug/clk/emc
CPU_SYS=/sys/devices/system/cpu
FAN_PWM=/sys/class/hwmon/hwmon1/pwm1
FAN_EN=/sys/class/hwmon/hwmon1/pwm1_enable

DRY_RUN=0
ALLOW_OVER_15W=0

usage() {
  cat <<'EOF'
Usage: xavier-power-profile <status|15w-stock|15w-perf|25w-perf|maxn-perf|30w|maxn> [--dry-run] [--allow-over-15w]

Subcommands:
  status      Read-only dump of GPU devfreq, nvgpu gating, EMC, CPU, thermals, fan, and INA3221 rails
  15w-stock   Restore stock MODE_15W_DESKTOP (GPU <= 675.75 MHz podgov, EMC 1331.2 MHz, gating on, CPU schedutil, auto fan)
  15w-perf    Strict 15W low-latency mode (GPU <= 675.75 MHz performance, EMC 1331.2 MHz, railgate/elpg off, CPU performance)
  25w-perf    Requires --allow-over-15w (GPU 828.75 MHz performance, EMC 2133 MHz, railgate/elpg off, CPU performance, active fan)
  maxn-perf   Requires --allow-over-15w (GPU 1377.0 MHz performance, EMC 2133 MHz, railgate/elpg off, CPU performance, fan PWM=255)
  30w         Requires --allow-over-15w (GPU 905.25 MHz, EMC 2133 MHz)
  maxn        Requires --allow-over-15w (GPU 1377.0 MHz, EMC 2133 MHz)
EOF
}

wr_sysfs() {
  local path="$1" val="$2" cur
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] echo '$val' > $path"
    return 0
  fi
  cur=$(rd_val "$path")
  if [ "$cur" = "$val" ]; then
    return 0
  fi
  if [ -w "$path" ]; then
    if ! printf '%s\n' "$val" > "$path" 2>/dev/null; then
      sleep 0.2
      printf '%s\n' "$val" > "$path"
    fi
  else
    echo "WARN: cannot write $path" >&2
  fi
}

rd_val() {
  local path="$1"
  if [ -r "$path" ]; then
    tr -d '\n' < "$path"
  else
    echo "N/A"
  fi
}

cmd_status() {
  echo "=== GPU DEVFREQ ($GPU_DF) ==="
  for k in governor min_freq max_freq cur_freq polling_interval; do
    printf "  %-18s : %s\n" "$k" "$(rd_val "$GPU_DF/$k")"
  done
  echo "=== NVGPU SYSFS / DEBUGFS ==="
  for k in railgate_enable elpg_enable aelpg_enable railgate_delay enable_3d_scaling load; do
    printf "  %-18s : %s\n" "$k" "$(rd_val "$GPU_DEV/$k")"
  done
  for k in disable_bigpage ltc_enabled; do
    printf "  debugfs/%-10s : %s\n" "$k" "$(rd_val "$GPU_DBG/$k")"
  done
  echo "=== EMC CLOCK ==="
  printf "  clk_rate           : %s Hz\n" "$(rd_val "$EMC_CLK/clk_rate")"
  printf "  debug_min/max      : %s .. %s Hz\n" "$(rd_val "$EMC_DBG/min_rate")" "$(rd_val "$EMC_DBG/max_rate")"
  echo "=== CPU ==="
  printf "  online             : %s\n" "$(rd_val "$CPU_SYS/online")"
  printf "  cpu0 governor      : %s (cur=%s max=%s kHz)\n" \
    "$(rd_val "$CPU_SYS/cpu0/cpufreq/scaling_governor")" \
    "$(rd_val "$CPU_SYS/cpu0/cpufreq/scaling_cur_freq")" \
    "$(rd_val "$CPU_SYS/cpu0/cpufreq/scaling_max_freq")"
  echo "=== THERMALS & FAN ==="
  for z in /sys/class/thermal/thermal_zone*; do
    [ -e "$z/type" ] || continue
    printf "  %-18s : %s mC\n" "$(rd_val "$z/type")" "$(rd_val "$z/temp")"
  done
  printf "  pwm1 / cdev0       : %s / %s\n" \
    "$(rd_val /sys/class/hwmon/hwmon1/pwm1)" \
    "$(rd_val /sys/class/thermal/cooling_device0/cur_state)"
  echo "=== INA3221 POWER ==="
  local total_mw=0 hw idx lbl vin cin pmw
  for hw in /sys/class/hwmon/hwmon2 /sys/class/hwmon/hwmon3; do
    [ "$(rd_val "$hw/name")" = "ina3221" ] || continue
    for idx in 1 2 3; do
      lbl=$(rd_val "$hw/in${idx}_label")
      vin=$(rd_val "$hw/in${idx}_input")
      cin=$(rd_val "$hw/curr${idx}_input")
      if [[ "$vin" =~ ^[0-9]+$ ]] && [[ "$cin" =~ ^[0-9]+$ ]]; then
        pmw=$(( vin * cin / 1000 ))
        total_mw=$(( total_mw + pmw ))
        printf "  %-10s (%s) : %4d mW (%d mV * %d mA)\n" "$lbl" "$(basename "$hw")" "$pmw" "$vin" "$cin"
      fi
    done
  done
  awk -v mw="$total_mw" 'BEGIN { printf "  TOTAL (sum rails)  : %d mW (%.2f W)\n", mw, mw / 1000.0 }'
}

set_cpu_gov() {
  local gov="$1" cpu
  for cpu in "$CPU_SYS"/cpu[0-7]/cpufreq/scaling_governor; do
    [ -e "$cpu" ] && wr_sysfs "$cpu" "$gov"
  done
}

set_emc_mhz() {
  local mhz="$1"
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "[dry-run] xavier-emc-pin set $mhz"
    return 0
  fi
  if command -v xavier-emc-pin >/dev/null 2>&1; then
    xavier-emc-pin set "$mhz" >/dev/null
  fi
}

apply_gpu_range() {
  local gov="$1" min_hz="$2" max_hz="$3" cur_max
  cur_max=$(rd_val "$GPU_DF/max_freq")
  if [[ "$cur_max" =~ ^[0-9]+$ ]] && [ "$min_hz" -gt "$cur_max" ]; then
    wr_sysfs "$GPU_DF/max_freq" "$max_hz"
    wr_sysfs "$GPU_DF/min_freq" "$min_hz"
  else
    wr_sysfs "$GPU_DF/min_freq" "$min_hz"
    wr_sysfs "$GPU_DF/max_freq" "$max_hz"
  fi
  wr_sysfs "$GPU_DF/governor" "$gov"
}

assert_strict_15w() {
  [ "$DRY_RUN" -eq 1 ] && return 0
  local gmax emc
  gmax=$(rd_val "$GPU_DF/max_freq")
  emc=$(rd_val "$EMC_CLK/clk_rate")
  if [ "$gmax" != "675750000" ]; then
    echo "ERROR: GPU max_freq ($gmax) != 675750000 under strict 15W!" >&2
    exit 1
  fi
  if [[ "$emc" =~ ^[0-9]+$ ]] && [ "$emc" -gt 1331200000 ]; then
    echo "ERROR: EMC clk_rate ($emc) > 1331200000 under strict 15W!" >&2
    exit 1
  fi
}

CMD="${1:-}"
[ -n "$CMD" ] || { usage; exit 2; }
shift

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --allow-over-15w) ALLOW_OVER_15W=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown option: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

case "$CMD" in
  25w-perf|maxn-perf|30w|maxn)
    if [ "$ALLOW_OVER_15W" -ne 1 ]; then
      echo "REFUSED: '$CMD' exceeds the strict 15W ceiling; pass --allow-over-15w explicitly." >&2
      exit 2
    fi
    ;;
esac

if [ "$CMD" != "status" ] && [ "$DRY_RUN" -eq 0 ] && [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: '$CMD' must be run as root (use sudo)" >&2
  exit 1
fi

case "$CMD" in
  status)
    cmd_status
    ;;
  15w-stock)
    set_emc_mhz 1331
    apply_gpu_range "nvhost_podgov" 318750000 675750000
    wr_sysfs "$GPU_DEV/elpg_enable" 1
    wr_sysfs "$GPU_DEV/aelpg_enable" 1
    wr_sysfs "$GPU_DEV/railgate_enable" 1
    set_cpu_gov "schedutil"
    [ -e "$FAN_EN" ] && wr_sysfs "$FAN_EN" 2
    assert_strict_15w
    echo "Applied profile: 15w-stock (GPU <= 675.75 MHz podgov, EMC 1331.2 MHz, gating ON, CPU schedutil, auto fan)"
    ;;
  15w-perf)
    set_emc_mhz 1331
    apply_gpu_range "performance" 318750000 675750000
    wr_sysfs "$GPU_DEV/railgate_enable" 0
    wr_sysfs "$GPU_DEV/elpg_enable" 0
    wr_sysfs "$GPU_DEV/aelpg_enable" 0
    set_cpu_gov "performance"
    assert_strict_15w
    echo "Applied profile: 15w-perf (GPU 675.75 MHz performance, EMC 1331.2 MHz, railgate/elpg OFF, CPU performance)"
    ;;
  25w-perf)
    if [ "$ALLOW_OVER_15W" -ne 1 ]; then
      echo "REFUSED: '25w-perf' exceeds the strict 15W ceiling; pass --allow-over-15w explicitly." >&2
      exit 2
    fi
    set_emc_mhz 2133
    apply_gpu_range "performance" 318750000 828750000
    wr_sysfs "$GPU_DEV/railgate_enable" 0
    wr_sysfs "$GPU_DEV/elpg_enable" 0
    wr_sysfs "$GPU_DEV/aelpg_enable" 0
    set_cpu_gov "performance"
    [ -e "$FAN_EN" ] && wr_sysfs "$FAN_EN" 1
    [ -e "$FAN_PWM" ] && wr_sysfs "$FAN_PWM" 160
    echo "Applied profile: 25w-perf (--allow-over-15w: GPU 828.75 MHz performance, EMC 2133 MHz, railgate/elpg OFF, CPU performance, fan PWM=160)"
    ;;
  maxn-perf)
    if [ "$ALLOW_OVER_15W" -ne 1 ]; then
      echo "REFUSED: 'maxn-perf' exceeds the strict 15W ceiling; pass --allow-over-15w explicitly." >&2
      exit 2
    fi
    set_emc_mhz 2133
    apply_gpu_range "performance" 318750000 1377000000
    wr_sysfs "$GPU_DEV/railgate_enable" 0
    wr_sysfs "$GPU_DEV/elpg_enable" 0
    wr_sysfs "$GPU_DEV/aelpg_enable" 0
    set_cpu_gov "performance"
    [ -e "$FAN_EN" ] && wr_sysfs "$FAN_EN" 1
    [ -e "$FAN_PWM" ] && wr_sysfs "$FAN_PWM" 255
    echo "Applied profile: maxn-perf (--allow-over-15w: GPU 1377.0 MHz performance, EMC 2133 MHz, railgate/elpg OFF, CPU performance, fan PWM=255)"
    ;;
  30w)
    if [ "$ALLOW_OVER_15W" -ne 1 ]; then
      echo "REFUSED: '30w' exceeds the strict 15W ceiling; pass --allow-over-15w explicitly." >&2
      exit 2
    fi
    set_emc_mhz 2133
    apply_gpu_range "nvhost_podgov" 318750000 905250000
    set_cpu_gov "schedutil"
    echo "Applied profile: 30w (--allow-over-15w)"
    ;;
  maxn)
    if [ "$ALLOW_OVER_15W" -ne 1 ]; then
      echo "REFUSED: 'maxn' exceeds the strict 15W ceiling; pass --allow-over-15w explicitly." >&2
      exit 2
    fi
    set_emc_mhz max
    apply_gpu_range "performance" 318750000 1377000000
    wr_sysfs "$GPU_DEV/railgate_enable" 0
    wr_sysfs "$GPU_DEV/elpg_enable" 0
    wr_sysfs "$GPU_DEV/aelpg_enable" 0
    set_cpu_gov "performance"
    echo "Applied profile: maxn (--allow-over-15w)"
    ;;
  -h|--help)
    usage
    ;;
  *)
    echo "Unknown subcommand: $CMD" >&2
    usage
    exit 2
    ;;
esac
