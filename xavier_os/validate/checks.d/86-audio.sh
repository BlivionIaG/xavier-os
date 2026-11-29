# shellcheck shell=bash
# 86-audio.sh - AUD group: HDA (HDMI audio) and APE (audio processing engine) cards, HDMI ELD, ALSA tools.

chk_AUD_01() {
  local c
  c=$(rf /proc/asound/cards) || { bad "no /proc/asound/cards (no sound subsystem)"; return 0; }
  [[ $c == *tegra-hda* ]] && ok "tegra-hda card" || bad "no tegra-hda card"
  [[ $c == *tegra-ape* ]] && ok "tegra-ape card" || bad "no tegra-ape card"
}

chk_AUD_02() {
  local d s any=0 e
  for d in "$R"/sys/class/drm/card*-HDMI-A-*; do [[ -d $d && $(<"$d/status") == connected ]] && any=1; done
  ((any)) || { na "HDMI not connected: no ELD expected"; return 0; }
  for e in "$R"/proc/asound/card*/eld#*; do
    [[ -r $e ]] || continue
    s=$(awk '$1=="eld_valid"{print $2}' "$e")
    [[ $s == 1 ]] && { ok "valid ELD in ${e#"$R"/proc/asound/}: $(awk '$1=="monitor_name"{$1=""; sub(/^[ \t]+/,""); print}' "$e")"; return 0; }
  done
  bad "HDMI is connected but no ELD has eld_valid 1 (no HDMI audio to this monitor)"
}

chk_AUD_03() {
  local o
  XV_ERR=0 xrun o aplay -l
  case $? in
    127) na "aplay not installed (alsa-utils)" ;;
    *) [[ $o == *"card "* ]] && ok "aplay lists playback devices" || bad "aplay -l lists no card" ;;
  esac
}
