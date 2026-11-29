#!/bin/bash
# Board-side, inside a running Hyprland session: repeated workspace switches (every switch plays the slide animation and a full repaint),
# while sampling the compositor's CPU, the whole machine's CPU and the GV11B load. Same script for the software and the GPU session.
#   anim_bench.sh [seconds=30] [label=run]
# Output: one summary line, also appended to ~/gpuc-runs/anim_bench.txt.
set -u
secs=${1:-30} label=${2:-run}
export XDG_RUNTIME_DIR=/run/user/$(id -u)
sig=$(ls -t "$XDG_RUNTIME_DIR/hypr" | head -1)
export HYPRLAND_INSTANCE_SIGNATURE=$sig
pid=$(pgrep -u "$(id -u)" -x Hyprland | head -1)
[[ -n $pid ]] || { echo "no Hyprland"; exit 1; }
hz=$(getconf CLK_TCK)
gpu=/sys/devices/platform/17000000.gpu/load
jt() { awk '/^cpu / { t = 0; for (i = 2; i <= NF; i++) t += $i; print t, $5 + $6 }' /proc/stat; }
pj() { awk '{ print $14 + $15 }' "/proc/$pid/stat"; }
read -r t0 i0 <<<"$(jt)"; p0=$(pj); w0=$(date +%s.%N)
n=0 sum=0 max=0 ws=2
end=$((SECONDS + secs))
while ((SECONDS < end)); do
  hyprctl eval "hl.dispatch(hl.dsp.focus({ workspace = \"$ws\" }))" >/dev/null 2>&1  # Hyprland 0.57 Lua API (hyprctl dispatch is the old syntax)
  ws=$((3 - ws))
  for _ in 1 2 3; do
    sleep 0.17
    l=$(cat "$gpu" 2>/dev/null || echo 0)
    sum=$((sum + l)); n=$((n + 1)); ((l > max)) && max=$l
  done
done
hyprctl eval 'hl.dispatch(hl.dsp.focus({ workspace = "1" }))' >/dev/null 2>&1
read -r t1 i1 <<<"$(jt)"; p1=$(pj); w1=$(date +%s.%N)
line=$(awk -v label="$label" -v secs="$secs" -v dt="$((t1 - t0))" -v di="$((i1 - i0))" -v dp="$((p1 - p0))" -v hz="$hz" -v w0="$w0" -v w1="$w1" -v n="$n" -v s="$sum" -v m="$max" \
  'BEGIN { wall = w1 - w0; printf "%s: %ds, hyprland %.0f%% of one core, machine %.0f%% of all cores, gpu load avg %.1f%% max %.1f%% (%d samples)", label, secs, 100 * dp / hz / wall, 100 * (dt - di) / dt, s / n / 10, m / 10, n }')
echo "$line"
mkdir -p "$HOME/gpuc-runs" && echo "$(date -u +%FT%TZ) $(uname -r) $line" >>"$HOME/gpuc-runs/anim_bench.txt"
