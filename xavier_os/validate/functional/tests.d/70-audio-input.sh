# shellcheck shell=bash
# 70-audio-input.sh - SND and INP groups (tier 2).
# SND (mainline-l4): HDMI audio to the TV end to end up to PipeWire: the ELD the TV published, the PipeWire sink named after it, and a stream that
#   goes RUNNING while a short tone plays. AUDIBILITY IS MANUAL (SND-04, docs/status/REPLAY.md): the board cannot hear itself and the TV may be on a
#   different input; the tone is quiet (per-stream volume 12 %, no sink or default-sink change) and 3 s long.
# INP: synthetic input through /dev/uinput (the sweep's I group: ydotoold + Hyprland receive real key events) and a presence check for a physical
#   USB keyboard and mouse, which WARNs when absent (the board often runs headless-ish with none).

# first valid HDMI ELD: "card<N>/eld#P.D<TAB>monitor name"
snd_eld() {
  local e s
  for e in /proc/asound/card*/eld#*; do
    [[ -r $e ]] || continue
    s=$(awk '$1 == "eld_valid" { print $2 }' "$e")
    [[ $s == 1 ]] && { printf '%s\t%s\n' "${e#/proc/asound/}" "$(awk '$1 == "monitor_name" { $1 = ""; sub(/^[ \t]+/, ""); print }' "$e")"; return 0; }
  done
  return 1
}
snd_sinks() { as_user pactl list sinks 2>&1; }
snd_wpctl() { as_user wpctl status 2>&1; }
# play a quiet tone to sink $2 and report the sink state while it plays: "state=RUNNING inputs=N rc=0 after=IDLE"
snd_play() {
  local sink=$2 wav=/var/tmp/xvf-tone.wav st n rc after pid
  ffmpeg -loglevel error -y -f lavfi -i "sine=frequency=440:duration=3" -ar 48000 -ac 2 "$wav" 2>&1 || { echo "ffmpeg tone generation failed"; return 1; }
  chmod 644 "$wav"
  XV_TIMEOUT=15 as_user paplay --device="$sink" --volume=8000 "$wav" &
  pid=$!
  sleep 1.5
  st=$(as_user pactl list short sinks | awk -v s="$sink" '$2 == s { print $NF }')
  n=$(as_user pactl list short sink-inputs | grep -c . || true)
  wait "$pid"; rc=$?
  rm -f "$wav"; sleep 1
  after=$(as_user pactl list short sinks | awk -v s="$sink" '$2 == s { print $NF }')
  echo "state=$st inputs=$n rc=$rc after=$after"
}
cln_SND() { rm -f /var/tmp/xvf-tone.wav; pkill -f 'paplay --device=.*xvf-tone' 2>/dev/null; return 0; }

# SND-01: the TV published a valid ELD (HDMI audio capabilities) with a name
ft_SND_01() {
  local o card name sad m
  xrun o snd_eld
  if [[ -z $o ]]; then bad "no HDMI ELD with eld_valid 1 (TV off, no audio capability, or HDA codec not bound)"; return 0; fi
  card=${o%%$'\t'*}; name=${o#*$'\t'}
  ok "valid ELD ${card}: monitor '${name}'"
  sad=$(awk '$1 == "sad_count" { print $2 }' "$R/proc/asound/$card" 2>/dev/null)
  [[ -z $sad || $sad -gt 0 ]] && ok "ELD lists ${sad:-?} short audio descriptor(s)" || bad "ELD has no short audio descriptors"
  if m=$(bl audio.monitor_contains) && [[ -n $m ]]; then [[ $name == *"$m"* ]] && ok "monitor name matches '$m'" || info "monitor '$name' is not the recorded '$m' (another TV?)"; fi
}

# SND-02: PipeWire has a sink for that HDMI output
ft_SND_02() {
  local o w name sink
  need_root || return 0
  have_session || return 0
  xrun o snd_eld
  name=${o#*$'\t'}
  xrun w snd_wpctl
  [[ $w == *"Sinks:"* ]] && ok "WirePlumber/PipeWire answers (wpctl status)" || { bad "wpctl status unusable: ${w:0:100}"; return 0; }
  xrun o snd_sinks
  sink=$(awk -v n="$name" '/^[[:space:]]*Name:/ { nm = $2 } /^[[:space:]]*Description:/ && index($0, n) { print nm; exit }' <<<"$o")
  if [[ -n $sink ]]; then ok "PipeWire sink for '$name': $sink"; else bad "no PipeWire sink described with the monitor name '$name' (HDMI sink missing)"; fi
}

# SND-03: a stream to that sink goes RUNNING while a tone plays, and the player exits 0
ft_SND_03() {
  local o name sink r st n rc
  need_root || return 0
  have_session || return 0
  xrun o snd_eld
  name=${o#*$'\t'}
  [[ -n $name ]] || { bad "no valid ELD: no HDMI sink to play to"; return 0; }
  xrun o snd_sinks
  sink=$(awk -v n="$name" '/^[[:space:]]*Name:/ { nm = $2 } /^[[:space:]]*Description:/ && index($0, n) { print nm; exit }' <<<"$o")
  [[ -n $sink ]] || { bad "no PipeWire sink for '$name'"; return 0; }
  XV_TIMEOUT=30 xrun r snd_play tone "$sink"
  st=$(stat_field "$r" state); n=$(stat_field "$r" inputs); rc=$(stat_field "$r" rc)
  [[ $st == RUNNING ]] && ok "sink $sink was RUNNING during the tone (inputs $n)" || bad "sink $sink state '$st' during the tone (not RUNNING): ${r:0:120}"
  [[ $rc == 0 ]] && ok "paplay exited 0" || bad "paplay rc $rc"
  info "after the tone the sink is $(stat_field "$r" after)"
}

# INP-01: synthetic input: the sweep's I group (uinput keyboard + mouse through ydotoold reach Hyprland)
ft_INP_01() { _dsk_group input I; }

# INP-02: a physical USB keyboard and mouse are present (WARN when absent)
ft_INP_02() {
  local d kb=0 ms=0 names=''
  d=$(rf /proc/bus/input/devices) || { na "no /proc/bus/input/devices"; return 0; }
  # blocks separated by empty lines; a physical USB device has Phys=usb-... (virtual ones: uinput has no Phys or py-evdev)
  kb=$(awk -v RS= '/Phys=usb-/ && /Handlers=[^\n]*kbd/ { c++ } END { print c + 0 }' <<<"$d")
  ms=$(awk -v RS= '/Phys=usb-/ && /Handlers=[^\n]*mouse/ { c++ } END { print c + 0 }' <<<"$d")
  names=$(awk -v RS= '/Phys=usb-/ { for (i = 1; i <= NF; i++) if ($i ~ /^Name=/) { s = $0; sub(/.*Name="/, "", s); sub(/".*/, "", s); printf "%s; ", s } }' <<<"$d" | cut -c1-200)
  ((kb > 0)) && ok "USB keyboard present ($kb)" || warn "no physical USB keyboard (only gpio-keys/virtual): plug one in for the manual typing check MAN-05"
  ((ms > 0)) && ok "USB mouse present ($ms)" || warn "no physical USB mouse"
  [[ -z $names ]] || info "USB input devices: $names"
}
