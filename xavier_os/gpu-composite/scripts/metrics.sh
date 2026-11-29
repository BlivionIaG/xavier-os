# shellcheck shell=bash
# Board-side metrics for every GPU-compositing experiment (PHASE 2). Source me. Read-only: /proc, /sys, journalctl, grim, hyprctl.
# Per experiment: m_begin <label>  ...experiment...  m_end <label>   -> $GPUC_OUT/<label>.metrics.txt
# Recorded: CmaFree before/after, SoC temperatures, kernel log since the start (errors filtered), CPU% of the whole machine and of the
# compositor, GPU load when the kernel exposes it, a grim screenshot of the real output with its colour count.

GPUC_OUT=${GPUC_OUT:-$HOME/gpuc-runs/$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$GPUC_OUT"

# CmaFree is read AFTER dropping the clean page cache (the cache lands in the CMA pool and hides the real figure; report 33 §8)
m_cached() { awk '/^Cached:/ { printf "%d", $2 / 1024 }' /proc/meminfo; }
m_cma() {
  declare -F gpuc_drop_caches >/dev/null && gpuc_drop_caches
  awk '/^CmaFree:/ { printf "%d", $2 / 1024 }' /proc/meminfo
}

m_temps() {
  local z
  for z in /sys/class/thermal/thermal_zone*; do
    [[ -r $z/temp ]] && printf '%s=%s ' "$(cat "$z/type" 2>/dev/null || basename "$z")" "$(($(cat "$z/temp") / 1000))C"
  done
  echo
}

# the GV11B load as exposed by the kernel (nvgpu/OOT), 0..1000 = 0..100 %; "n/a" when absent
m_gpu_load() {
  local f
  for f in /sys/devices/platform/17000000.gpu/load /sys/devices/platform/17000000.gv11b/load /sys/devices/gpu.0/load /sys/class/devfreq/17000000.gpu/load; do
    [[ -r $f ]] && { cat "$f"; return; }
  done
  echo n/a
}

m_cpu_jiffies() { awk '/^cpu / { idle = $5 + $6; tot = 0; for (i = 2; i <= NF; i++) tot += $i; print tot, idle }' /proc/stat; }

m_proc_jiffies() { # utime+stime of a pid
  [[ -r /proc/$1/stat ]] && awk '{ print $14 + $15 }' "/proc/$1/stat" || echo 0
}

m_begin() {
  local label=$1
  M_LABEL=$label
  M_T0=$(date +%s.%N)
  M_CACHED0=$(m_cached)
  M_CMA0=$(m_cma)
  M_J0=$(m_cpu_jiffies)
  M_CURSOR=$(journalctl -k -n 0 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p')
  M_HPID=$(pgrep -x Hyprland | head -1 || true)
  M_HJ0=$(m_proc_jiffies "${M_HPID:-0}")
  {
    echo "== $label begin $(date -u +%FT%TZ)"
    echo "kernel $(uname -r)"
    echo "CmaFree_before_MiB $M_CMA0 (after drop_caches; Cached before the drop ${M_CACHED0} MiB)"
    echo "temps_before $(m_temps)"
    echo "gpu_load_before $(m_gpu_load)"
  } | tee "$GPUC_OUT/$label.metrics.txt"
  ((M_CMA0 >= 256)) || echo "WARNING: CmaFree $M_CMA0 MiB is below the 256 MiB guard (ADR 0013): do not start display experiments" | tee -a "$GPUC_OUT/$label.metrics.txt"
}

m_end() {
  local label=${1:-$M_LABEL} t1 j1 cma1 dtot didle hj1 hz
  t1=$(date +%s.%N)
  cma1=$(m_cma)
  j1=$(m_cpu_jiffies)
  hj1=$(m_proc_jiffies "${M_HPID:-0}")
  read -r tot0 idle0 <<<"$M_J0"
  read -r tot1 idle1 <<<"$j1"
  dtot=$((tot1 - tot0))
  didle=$((idle1 - idle0))
  hz=$(getconf CLK_TCK)
  {
    echo "CmaFree_after_MiB $cma1 (delta $((cma1 - M_CMA0)))"
    echo "temps_after $(m_temps)"
    echo "gpu_load_after $(m_gpu_load)"
    ((dtot > 0)) && echo "cpu_busy_percent_all_cores $(((dtot - didle) * 100 / dtot))"
    if [[ -n ${M_HPID:-} ]]; then
      echo "hyprland_pid $M_HPID cpu_percent_of_one_core $(awk -v j="$((hj1 - M_HJ0))" -v hz="$hz" -v t0="$M_T0" -v t1="$t1" 'BEGIN { printf "%.0f", 100 * j / hz / (t1 - t0) }')"
    fi
    echo "-- kernel log since the start, matching nvgpu|nvmap|host1x|tegra|drm|BUG|WARN|Oops|SError|fault|smmu|CMA:"
    if [[ -n $M_CURSOR ]]; then
      journalctl -k --after-cursor "$M_CURSOR" --no-pager 2>/dev/null | grep -Ei 'nvgpu|nvmap|host1x|tegra|drm|BUG|WARN|Oops|SError|fault|smmu|cma' || echo "(none)"
    else
      dmesg --since "@$(printf '%.0f' "$M_T0")" 2>/dev/null | grep -Ei 'nvgpu|nvmap|host1x|tegra|drm|BUG|WARN|Oops|SError|fault|smmu|cma' || echo "(none)"
    fi
    echo "== $label end $(date -u +%FT%TZ)"
  } | tee -a "$GPUC_OUT/$label.metrics.txt"
  ((cma1 >= 256)) || echo "FAIL: CmaFree $cma1 MiB after the experiment, below 256 MiB" | tee -a "$GPUC_OUT/$label.metrics.txt"
}

# grim screenshot of the real output + colour count (a black or single-colour screen shows up as < 100 colours)
m_screenshot() {
  local label=$1 out=${2:-} png
  png=$GPUC_OUT/$label.png
  export XDG_RUNTIME_DIR=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
  if [[ -z ${WAYLAND_DISPLAY:-} ]]; then
    WAYLAND_DISPLAY=$(cd "$XDG_RUNTIME_DIR" && ls wayland-[0-9]* 2>/dev/null | grep -v lock | head -1)
    export WAYLAND_DISPLAY
  fi
  if [[ -n $out ]]; then grim -o "$out" "$png"; else grim "$png"; fi || { echo "grim failed" | tee -a "$GPUC_OUT/$label.metrics.txt"; return 1; }
  local colours
  colours=$(magick identify -format '%k' "$png" 2>/dev/null || convert "$png" -format '%k' info: 2>/dev/null || echo "?")
  M_COLOURS=$colours
  echo "screenshot $png colours $colours size $(stat -c %s "$png") bytes" | tee -a "$GPUC_OUT/$label.metrics.txt"
}
