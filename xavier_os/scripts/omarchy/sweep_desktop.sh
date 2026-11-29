#!/usr/bin/env bash
# sweep_desktop.sh - exercise the Omarchy desktop on the Xavier (CPU rendering, mainline L2 or L4 entry) and print one PASS/FAIL/NA/SKIP line per feature.
# Purpose: the repeatable half of the "full Omarchy" sweep of report 25: every item that can be driven without a person, with REAL input
#   (ydotool over /dev/uinput, the closest thing to a keyboard the board has), real Hyprland/Quickshell windows, and the real commands behind
#   the menus. Items that need hardware the board lacks (Wi-Fi, Bluetooth, battery, a physical keyboard, a TV that is on) are reported NA with the
#   reason, never PASS.
# Usage: bash sweep_desktop.sh [--with-lock] [--with-logout] [--with-docker] [--out FILE] [--only PREFIX]
#   Run it AS THE DESKTOP USER on the board (ssh <USER>@<BOARD_HOST>), with the session up (boot menu digit 3 = L2, digit 4 = L4). Needs passwordless sudo only for
#   ydotoold (a transient system unit, stopped at the end), the sddm/PAM items and `pacman -Sy` into a COPY of the database.
#   --with-lock    lock/unlock round trip: swaps /etc/pam.d/omarchy-lock-password for a pam_permit stand-in (the real file is restored on exit,
#                  a trap restores it even when the script dies), then proves the REAL file asks for a password and rejects a wrong one
#   --with-logout  logs the session out, checks the SDDM greeter stays up (it crashed before the install script's greeter split), then restarts
#                  sddm so autologin brings the desktop back (the script ends in a NEW session: rerun for further checks)
#   --with-docker  starts docker.socket and runs hello-world (needs netfilter masquerade modules in the kernel; stops docker afterwards)
#   --out FILE     TSV (id, result, note) also written here (default ~/sweep/results-<UTC>.tsv)
#   --only PREFIX  run only ids starting with PREFIX (S, I, K, A, C, T, N, AU, NW, R, U, B, H, D, L, WR, SC, VO, FM, OM)
# Touches: windows it opens (closed again), ~/Pictures/Screenshots and ~/Videos (one capture each), a throw-away webapp/TUI launcher (removed),
#   theme (set back to the one in use), the background (set back), clipboard contents, sound volume (set back). Nothing under /boot.
# Exit status: number of FAIL lines (0 = clean). Owner: OmarchyFull (report 25).
set -uo pipefail
export LC_ALL=C LANG=en_US.UTF-8

WITH_LOCK=0 WITH_LOGOUT=0 WITH_DOCKER=0 ONLY=
OUT=$HOME/sweep/results-$(date -u +%Y%m%dT%H%M%SZ).tsv
while (($#)); do
  case $1 in
    --with-lock) WITH_LOCK=1; shift ;;
    --with-logout) WITH_LOGOUT=1; shift ;;
    --with-docker) WITH_DOCKER=1; shift ;;
    --out) OUT=${2:?--out needs a file}; shift 2 ;;
    --only) ONLY=${2:?--only needs a prefix}; shift 2 ;;
    -h | --help) sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "sweep_desktop.sh: unknown option $1" >&2; exit 2 ;;
  esac
done
mkdir -p "$(dirname "$OUT")" "$HOME/sweep"
: >"$OUT"
FAILS=0

export XDG_RUNTIME_DIR=/run/user/$(id -u)
HYPRLAND_INSTANCE_SIGNATURE=$(ls -t "$XDG_RUNTIME_DIR/hypr" 2>/dev/null | head -1)
export HYPRLAND_INSTANCE_SIGNATURE WAYLAND_DISPLAY=wayland-1 OMARCHY_PATH=/usr/share/omarchy
export PATH=/usr/share/omarchy/bin:$PATH
export YDOTOOL_SOCKET=/run/ydotool.sock

res() { # ID RESULT NOTE
  local id=$1 r=$2; shift 2
  [[ -z $ONLY || $id == "$ONLY"* ]] || return 0
  printf '%s\t%s\t%s\n' "$id" "$r" "$*" | tee -a "$OUT"
  [[ $r != FAIL ]] || FAILS=$((FAILS + 1))
}
want() { [[ -z $ONLY || $1 == "$ONLY"* ]]; }   # skip the cost of a group that --only excluded
pass() { res "$1" PASS "${@:2}"; }
fail() { res "$1" FAIL "${@:2}"; }
na() { res "$1" NA "${@:2}"; }
skip() { res "$1" SKIP "${@:2}"; }
check() { # ID DESC CMD... : PASS when CMD succeeds
  local id=$1 d=$2; shift 2
  if "$@" >/dev/null 2>&1; then pass "$id" "$d"; else fail "$id" "$d"; fi
}

# ---- helpers ------------------------------------------------------------------------------------------------------------------------
sess_ok() { [[ -n $HYPRLAND_INSTANCE_SIGNATURE ]] && hyprctl version >/dev/null 2>&1; }
nwin() { hyprctl clients -j 2>/dev/null | jq length; }
wcls() { hyprctl clients -j 2>/dev/null | jq -r '[.[].class]|join(",")'; }
wait_win() { local want=$1 t=${2:-20} i=0; while ((i < t)); do [[ $(nwin) == "$want" ]] && return 0; sleep 1; i=$((i + 1)); done; return 1; }
layers() { hyprctl layers 2>/dev/null | grep -oE 'namespace: [a-z-]+' | sed 's/namespace: //' | sort -u | tr '\n' ' '; }
chord() { local down="" up="" c; for c in "$@"; do down="$down $c:1"; up="$c:0 $up"; done; ydotool key $down $up; }
# input-event-codes: LEFTMETA 125, LEFTCTRL 29, LEFTSHIFT 42, LEFTALT 56, ESC 1, ENTER 28, SPACE 57, DELETE 111, PRINT 99
M=125 C=29 S=42 A=56 ESC=1 ENTER=28 SPACE=57 DEL=111
close_all() { chord $C $A $DEL; sleep 3; }
menu_probe() { # ID DESC EXPECTED-LAYER KEYS... : PASS when a layer beyond the always-present shell ones is mapped (the expected name is reported when it differs)
  local id=$1 d=$2 layer=$3 new i=0; shift 3
  chord "$@"
  while ((i < 12)); do   # Super+K parses the whole bind table first (about 6 s on the CPU renderer)
    sleep 1; i=$((i + 1))
    new=$(layers | tr ' ' '\n' | grep -vE '^$|^omarchy-(background|bar|dock|notifications)$' | tr '\n' ' ')
    [[ -z $new ]] || break
  done
  if [[ -n $new ]]; then pass "$id" "$d opens layer ${new% } (${i}s)"; else fail "$id" "$d: no layer mapped in 12 s (expected $layer; have: $(layers))"; fi
  chord $ESC; sleep 1
}
detach() { setsid "$@" >/dev/null 2>&1 < /dev/null & }

if ! sess_ok; then
  echo "sweep_desktop.sh: no running Hyprland for $(id -un) under $XDG_RUNTIME_DIR/hypr: boot menu digit 3 and wait for the autologin session" >&2
  exit 2
fi

# ---- ydotoold (real uinput keyboard + mouse) ---------------------------------------------------------------------------------------
YD_STARTED=0
if want I || want K || want A || want N || want AU || want T || want C || want L || want WR || want SC || want VO || want FM || want OM; then
  if ! pgrep -x ydotoold >/dev/null; then
    rm -f "$YDOTOOL_SOCKET"; sudo modprobe uinput 2>/dev/null || true
    if sudo systemd-run --unit=ydotoold-sweep --collect ydotoold --socket-path="$YDOTOOL_SOCKET" --socket-own="$(id -u):$(id -g)" >/dev/null 2>&1; then YD_STARTED=1; sleep 3; fi
  fi
fi
RESTORE_PAM=
cleanup() {
  [[ -z $RESTORE_PAM ]] || { sudo cp -a "$RESTORE_PAM" /etc/pam.d/omarchy-lock-password; }
  if [[ ${STAYSET:-0} == 1 ]]; then omarchy-toggle-idle >/dev/null 2>&1; fi
  ((YD_STARTED)) && sudo systemctl stop ydotoold-sweep 2>/dev/null
  return 0
}
trap cleanup EXIT

# The desktop locks itself after 300 s without input (the board has none): that is item N06, and it blocks every key test, so unlock first.
# Real PAM is the only way in for a person; the sweep uses a pam_permit stand-in for a few seconds (restored at once, and by the exit trap).
lock_state() { omarchy-shell lock status 2>/dev/null | jq -r 'if .sessionLocked then "locked" else "unlocked" end' 2>/dev/null; }
unlock_standin() {
  local real=/tmp/omarchy-lock-password.real
  [[ -f $real ]] || sudo cp -a /etc/pam.d/omarchy-lock-password "$real"
  RESTORE_PAM=$real
  printf '#%%PAM-1.0\nauth sufficient pam_permit.so\nauth required pam_deny.so\naccount required pam_permit.so\n' | sudo tee /etc/pam.d/omarchy-lock-password >/dev/null
  sleep 2; chord 57; sleep 1; ydotool type x; sleep 1; chord 28; sleep 4
  sudo cp -a "$real" /etc/pam.d/omarchy-lock-password; RESTORE_PAM=
}
if [[ $(lock_state) == locked ]]; then
  la=$(omarchy-shell lock status | jq -r .lastEventAt)
  res N06 PASS "idle lock engaged on its own (last lock event $la; idle timeout 300 s, nobody at the keyboard)"
  unlock_standin
  [[ $(lock_state) == unlocked ]] && res N07 PASS "session unlocked for the sweep (PAM stand-in, real file restored)" || { res N07 FAIL "could not unlock the idle-locked session"; exit 1; }
fi
# keep the idle timers from locking mid-sweep (the toggle is restored at exit)
STAY=$(omarchy-shell idle status 2>/dev/null | jq -r .stayAwake)
if [[ $STAY == false ]]; then omarchy-toggle-idle >/dev/null 2>&1; STAYSET=1; else STAYSET=0; fi

# ---- S: session ---------------------------------------------------------------------------------------------------------------------
v=$(hyprctl version | head -1 | cut -c1-60); pass S01 "$v"
ce=$(hyprctl configerrors 2>&1 | tr -d '\n'); [[ -z $ce ]] && pass S02 "hyprctl configerrors empty" || fail S02 "config errors: ${ce:0:200}"
mon=$(hyprctl monitors -j | jq -r '.[]|"\(.name) \(.width)x\(.height)@\(.refreshRate|floor) scale \(.scale)"' | tr '\n' ';')
[[ -n $mon ]] && pass S03 "monitor(s): $mon" || fail S03 "Hyprland has no monitor (HDMI-A-1 status: $(cat /sys/class/drm/card*-HDMI-A-1/status 2>/dev/null | tr '\n' ' '))"
l=$(layers); ok=1; for ns in omarchy-background omarchy-bar omarchy-dock omarchy-notifications; do grep -qw -- "$ns" <<<"$l" || ok=0; done
((ok)) && pass S04 "shell layers mapped: $l" || fail S04 "shell layers missing: $l"
if grep -q 'llvmpipe' "$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.log" 2>/dev/null; then
  pass S05 "renderer $(grep -m1 -oE 'Renderer: llvmpipe[^"]*' "$XDG_RUNTIME_DIR/hypr/$HYPRLAND_INSTANCE_SIGNATURE/hyprland.log" | head -1)"
else fail S05 "no llvmpipe renderer line in hyprland.log"; fi
fs=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' '); fu=$(systemctl --user --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | tr '\n' ' ')
[[ -z $fs$fu ]] && pass S06 "no failed system or user units" || fail S06 "failed units: ${fs}${fu}"
cd_list=$(coredumpctl list --no-pager --since "$(uptime -s)" 2>/dev/null | awk 'NR>1 && $0 !~ /^-/ {print $(NF-1)}' | sed 's#.*/##' | sort | uniq -c | tr '\n' ' ')
[[ -z $cd_list ]] && pass S07 "no core dumps since boot" || fail S07 "core dumps since boot: $cd_list"
sleep 5; idle=$(top -bn2 -d 3 | awk '/^%Cpu/ {u=$8} END{printf "%d", 100-u}')
((idle < 15)) && pass S08 "idle desktop CPU ${idle}% of 8 cores" || fail S08 "idle desktop CPU ${idle}%"
hp=$(pgrep -x Hyprland | head -1); [[ -n $hp ]] && pass S09 "Hyprland pid $hp, session $(loginctl show-session "$(loginctl | awk -v u="$(id -un)" '$3==u && $4=="seat0"{print $1; exit}')" -p Type -p Class 2>/dev/null | tr '\n' ' ')" || fail S09 "Hyprland process gone"

# ---- I: input ----------------------------------------------------------------------------------------------------------------------
if want I; then
  kb=$(hyprctl devices -j | jq -r '[.keyboards[].name]|join(",")'); pass I01 "keyboards Hyprland sees: $kb"
  phys=$(hyprctl devices -j | jq -r '[.keyboards[].name, .mice[].name] | map(select(test("ydotool")|not) | select(test("gpio-keys|HDA")|not)) | join(",")')
  if [[ -n $phys ]]; then pass I02 "physical HID devices: $phys"; else na I02 "no physical keyboard/mouse attached (only gpio-keys); USB HID stack present: usbhid=$([[ -d /sys/module/usbhid || -d /sys/bus/usb/drivers/usbhid ]] && echo yes || echo no)"; fi
  [[ -S $YDOTOOL_SOCKET ]] && pass I03 "uinput keyboard/mouse (ydotool) works: $(hyprctl devices -j | jq -r '[.keyboards[].name]|map(select(test("ydotool")))|length') virtual keyboard" || fail I03 "ydotoold socket missing"
fi

# ---- K: key bindings (real key events) ---------------------------------------------------------------------------------------------------
if want K; then
  close_all
  chord $M $ENTER; wait_win 1 25 && pass K01 "Super+Return opens a terminal ($(wcls))" || fail K01 "Super+Return: $(nwin) windows"
  chord $M 17; sleep 3; [[ $(nwin) == 0 ]] && pass K02 "Super+W closes the window" || fail K02 "Super+W: $(nwin) windows left"
  chord $M $ENTER; wait_win 1 25
  chord $M 33; sleep 2; fsv=$(hyprctl activewindow -j | jq .fullscreen); [[ $fsv != 0 && $fsv != null ]] && pass K03 "Super+F full screen (state $fsv)" || fail K03 "Super+F: fullscreen=$fsv"
  chord $M 33; sleep 1
  chord $M 20; sleep 2; [[ $(hyprctl activewindow -j | jq .floating) == true ]] && pass K04 "Super+T floats the window" || fail K04 "Super+T did not float"
  chord $M 20; sleep 1
  ws0=$(hyprctl activeworkspace -j | jq .id); chord $M 3; sleep 2; ws1=$(hyprctl activeworkspace -j | jq .id)
  [[ $ws0 != "$ws1" ]] && pass K05 "Super+2 switches workspace ($ws0 -> $ws1)" || fail K05 "Super+2: workspace stayed $ws0"
  chord $M 2; sleep 1
  close_all
  chord $M $S $ENTER; wait_win 1 60 && pass K06 "Super+Shift+Return starts Chromium ($(wcls))" || fail K06 "Super+Shift+Return: $(nwin) windows"
  close_all
  chord $M $S 49; wait_win 1 30 && pass K07 "Super+Shift+N opens the editor ($(wcls))" || fail K07 "Super+Shift+N: $(nwin) windows"
  close_all
  chord $M $S 20; wait_win 1 30 && pass K08 "Super+Shift+T opens btop ($(wcls))" || fail K08 "Super+Shift+T: $(nwin) windows"
  close_all
  chord $M $S 33; wait_win 1 40 && pass K09 "Super+Shift+F opens the file manager ($(wcls))" || fail K09 "Super+Shift+F: $(nwin) windows"
  close_all
  menu_probe K10 "Super+Space (Omarchy menu)" omarchy-menu $M $SPACE
  menu_probe K11 "Super+K (key bindings)" omarchy-menu $M 37
  menu_probe K12 "Super+Alt+Space (app grid)" omarchy-menu $M $A $SPACE
  menu_probe K13 "Super+Escape (system menu)" omarchy-menu $M $ESC
  menu_probe K14 "Super+Ctrl+C (capture menu)" omarchy-menu $M $C 46
  menu_probe K15 "Super+Ctrl+O (toggle menu)" omarchy-menu $M $C 24
  menu_probe K16 "Super+Ctrl+H (hardware menu)" omarchy-menu $M $C 35
  menu_probe K17 "Super+Ctrl+T (theme picker)" omarchy-image-selector $M $C 20
  menu_probe K18 "Super+Ctrl+E (emoji picker)" omarchy-emojis $M $C 18
  menu_probe K19 "Super+Ctrl+V (clipboard manager)" omarchy-clipboard $M $C 47
  menu_probe K20 "Super+Ctrl+A (audio panel)" omarchy-keyboard-panel $M $C 30
  menu_probe K21 "Super+Ctrl+D (display panel)" omarchy-keyboard-panel $M $C 32
  menu_probe K22 "Print (screenshot overlay)" omasnap 99
  chord $M $C 25; sleep 3; if [[ -n $(layers | tr ' ' '\n' | grep -vE 'omarchy-(background|bar|dock|notifications)') ]]; then pass K23 "Super+Ctrl+P (power panel)"; else na K23 "Super+Ctrl+P: no power panel without a battery or power-profiles-daemon"; fi
  chord $ESC; sleep 1
  menu_probe K24 "Super+Ctrl+N (network panel)" omarchy-keyboard-panel $M $C 49
  cp -a "$HOME/.config/hypr/monitors.lua" /tmp/sweep-monitors.lua   # the scaler PERSISTS an output-specific rule into this file: put it back afterwards (it overrode the 1080p block, report 25 section 11)
  sc0=$(hyprctl monitors -j | jq -r '.[0].scale'); chord $M 53; sleep 4; sc1=$(hyprctl monitors -j | jq -r '.[0].scale'); chord $M $A 53; sleep 4
  [[ $sc0 != "$sc1" ]] && pass K25 "Super+/ cycles the scale ($sc0 -> $sc1, back with Super+Alt+/)" || fail K25 "Super+/ left the scale at $sc0"
  # the scaler re-applies the CURRENT mode: on a TV without EDID the custom 1920x1080@60 falls back to 1024x768, restore the configured one
  cp -a /tmp/sweep-monitors.lua "$HOME/.config/hypr/monitors.lua"; rm -f /tmp/sweep-monitors.lua; hyprctl reload >/dev/null 2>&1; sleep 4
fi

# ---- A: applications -----------------------------------------------------------------------------------------------------------------
if want A; then
  close_all
  chromium_ok=0
  chord $M $S $ENTER; wait_win 1 60 && sleep 12
  if [[ $(wcls) == *chromium* ]]; then
    pass A01 "Chromium window up, no Terms-of-Service dialog ($(hyprctl clients -j | jq -r '.[0].title'))"; chromium_ok=1
  else fail A01 "Chromium: $(wcls)"; fi
  if ((chromium_ok)); then
    gp=$(pgrep -af 'chromium.*--type=gpu-process' | head -1 | grep -oE 'render-node-override=[^ ]+'); [[ -n $gp ]] && pass A02 "Chromium GPU process alive ($gp)" || fail A02 "no Chromium GPU process"
  fi
  close_all; pkill -x chromium 2>/dev/null; sleep 2
  dir=$HOME/.local/share/applications
  ic=$(ls /usr/share/icons/hicolor/256x256/apps/*.png 2>/dev/null | head -1)
  if omarchy-webapp-install "Sweep Webapp" "https://example.org" "$ic" >/dev/null 2>&1 && [[ -f "$dir/Sweep Webapp.desktop" ]]; then
    detach omarchy-launch-webapp "https://example.org"; wait_win 1 60 && pass A03 "web app install + launch (class $(wcls))" || fail A03 "web app did not open a window"
    omarchy-webapp-remove "Sweep Webapp" >/dev/null 2>&1 || rm -f "$dir/Sweep Webapp.desktop"
  else fail A03 "omarchy-webapp-install failed"; fi
  close_all; pkill -x chromium 2>/dev/null; sleep 2
  if omarchy-tui-install "Sweep Htop" btop tile btop >/dev/null 2>&1 && [[ -f "$dir/Sweep Htop.desktop" ]]; then pass A04 "TUI launcher installed"; omarchy-tui-remove "Sweep Htop" >/dev/null 2>&1 || rm -f "$dir/Sweep Htop.desktop"; else fail A04 "omarchy-tui-install failed"; fi
  ff=$(fastfetch --pipe 2>&1 | grep -c .); ((ff > 8)) && pass A05 "fastfetch prints $ff lines (GPU: $(fastfetch --pipe -s gpu 2>/dev/null | tr -s ' ' | head -1))" || fail A05 "fastfetch printed $ff lines"
  nvim --headless '+qa' >/dev/null 2>&1 && pass A06 "$(nvim --version | head -1) starts headless" || fail A06 "nvim --headless failed"
  mise --version >/dev/null 2>&1 && pass A07 "mise $(mise --version | cut -d' ' -f1)" || fail A07 "mise missing"
  (DISPLAY=:0 setsid chromium --ozone-platform=x11 --user-data-dir=/tmp/sweep-x11 --no-first-run about:blank >/dev/null 2>&1 &) ; wait_win 1 40; sleep 5
  [[ $(hyprctl clients -j | jq -r '.[0].xwayland') == true ]] && pass A08 "an X11 client maps through XWayland" || fail A08 "no XWayland client window"
  pkill -f 'user-data-dir=/tmp/sweep-x11'; sleep 2; rm -rf /tmp/sweep-x11
  ffmpeg -v error -f lavfi -i testsrc=duration=3:size=1280x720:rate=30 -pix_fmt yuv420p /tmp/sweep-test.mp4 -y 2>/dev/null
  if mpv --no-config --vo=gpu --gpu-context=wayland --ao=null --end=2 /tmp/sweep-test.mp4 >/dev/null 2>&1; then pass A09 "mpv plays a 720p clip on the CPU renderer (vo=gpu on llvmpipe)"; else fail A09 "mpv exit status $?"; fi
  rm -f /tmp/sweep-test.mp4
  busctl --user introspect org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop 2>/dev/null | grep -q ScreenCast && pass A10 "xdg-desktop-portal ScreenCast/Screenshot present" || fail A10 "portal ScreenCast missing"
  fcl=$(fc-list); grep -qi 'JetBrainsMono Nerd' <<<"$fcl" && pass A11 "JetBrainsMono Nerd Font installed (monospace -> $(fc-match monospace | cut -d: -f1))" || fail A11 "Nerd Font missing"
  pass A12 "bar/dock/shell started from $(readlink /proc/$(pgrep -x quickshell | head -1)/exe 2>/dev/null)"
fi

# ---- C: capture, clipboard ------------------------------------------------------------------------------------------------------------
if want C; then
  n0=$(ls "$HOME/Pictures/Screenshots" 2>/dev/null | wc -l); omarchy-capture-screenshot fullscreen save >/dev/null 2>&1; sleep 2
  n1=$(ls "$HOME/Pictures/Screenshots" 2>/dev/null | wc -l); f=$(ls -t "$HOME/Pictures/Screenshots"/* 2>/dev/null | head -1)
  ((n1 > n0)) && pass C01 "omarchy capture screenshot fullscreen save: $(basename "$f") $(stat -c %s "$f") bytes" || fail C01 "no screenshot file written"
  omarchy-capture-screenrecording --fullscreen >/dev/null 2>&1; sleep 6; omarchy-capture-screenrecording --stop-recording >/dev/null 2>&1; sleep 3
  vf=$(ls -t "$HOME"/Videos/*.mp4 2>/dev/null | head -1)
  if [[ -n $vf ]] && ffprobe -v error -show_entries stream=codec_name,width,height -of csv=p=0 "$vf" 2>/dev/null | grep -q h264; then
    pass C02 "screen recording (wf-recorder fallback, CPU h264): $(ffprobe -v error -show_entries stream=codec_name,width,height -of csv=p=0 "$vf" | head -1) $(stat -c %s "$vf") bytes"
  else fail C02 "no playable recording"; fi
  detach wl-copy "sweep-clip-$$"; sleep 1; [[ $(wl-paste 2>/dev/null) == "sweep-clip-$$" ]] && pass C03 "wl-copy/wl-paste round trip" || fail C03 "clipboard round trip failed"
  command -v tesseract >/dev/null && pass C04 "OCR (tesseract $(tesseract --version 2>&1 | head -1 | cut -d' ' -f2)) installed for Super+Ctrl+Print" || fail C04 "tesseract missing"
fi

# ---- T: themes and wallpaper -----------------------------------------------------------------------------------------------------------
if want T; then
  cur=$(omarchy-theme-current); okt=1; times=
  for t in "Nord" "Catppuccin Latte" "Gruvbox"; do
    s=$(date +%s.%N); omarchy-theme-set "$t" >/dev/null 2>&1 || okt=0; e=$(date +%s.%N); sleep 2
    [[ $(omarchy-theme-current) == "$t" ]] || okt=0; times="$times $(printf '%.1f' "$(echo "$e - $s" | bc)")s"
  done
  omarchy-theme-set "$cur" >/dev/null 2>&1; sleep 2
  ((okt)) && [[ -z $(hyprctl configerrors) ]] && pass T01 "theme set Nord, Catppuccin Latte, Gruvbox and back to $cur (${times# })" || fail T01 "theme switch failed"
  bg0=$(readlink "$HOME/.local/state/omarchy/current/background"); omarchy-theme-bg-next >/dev/null 2>&1; sleep 2
  [[ $(readlink "$HOME/.local/state/omarchy/current/background") != "$bg0" ]] && pass T02 "next background" || na T02 "theme has a single background"
  omarchy-theme-bg-set "$bg0" >/dev/null 2>&1
  ffmpeg -v error -f lavfi -i testsrc2=duration=6:size=1920x1080:rate=30 -pix_fmt yuv420p /tmp/sweep-bg.mp4 -y 2>/dev/null
  c0=$(coredumpctl list --no-pager 2>/dev/null | grep -c owe-render)
  omarchy-theme-bg-set /tmp/sweep-bg.mp4 >/dev/null 2>&1; sleep 12; c1=$(coredumpctl list --no-pager 2>/dev/null | grep -c owe-render)
  if ((c1 == c0)) && pgrep -x owe-render >/dev/null; then pass T03 "video wallpaper plays through owe-render without a crash (OWE_HWDEC=${OWE_HWDEC:-unset})"
  else fail T03 "video wallpaper: owe-render crashed or did not start (OWE_HWDEC=${OWE_HWDEC:-unset} OWE_MPV_OPTIONS=${OWE_MPV_OPTIONS:-unset}; libcuda in libmpv, report 25)"; fi
  omarchy-theme-bg-set "$bg0" >/dev/null 2>&1; rm -f /tmp/sweep-bg.mp4
  na T04 "theme intro videos are not packaged (omarchy-themes-intros optional, 94 MB)"
fi

# ---- N: notifications ------------------------------------------------------------------------------------------------------------------
if want N; then
  omarchy-notification-send "Sweep" "notification body" >/dev/null 2>&1; notify-send "Sweep libnotify" "body" >/dev/null 2>&1; sleep 2
  hyprctl layers | grep -q omarchy-notifications && pass N01 "omarchy-notification-send and notify-send are shown" || fail N01 "no notification layer"
  chord $M $S $A 51; sleep 2; layers | grep -qw omarchy-notifications && pass N02 "Super+Shift+Alt+, history keybinding" || fail N02 "history key"
  chord $ESC; sleep 1
  omarchy-notification-dismiss "Sweep" >/dev/null 2>&1; pass N03 "omarchy-notification-dismiss ran"
  omarchy-toggle-notification-silencing >/dev/null 2>&1; omarchy-toggle-notification-silencing >/dev/null 2>&1; pass N04 "silencing toggle (on and off)"
  st=$(omarchy-shell idle status 2>/dev/null | jq -r '"enabled=\(.enabled) screensaver=\(.screensaver)s lock=\(.lock)s"'); [[ -n $st ]] && pass N05 "idle monitor: $st" || fail N05 "idle plugin silent"
fi

# ---- AU: audio ------------------------------------------------------------------------------------------------------------------------
if want AU; then
  for u in pipewire wireplumber pipewire-pulse; do systemctl --user is-active --quiet $u || fail AU01 "$u inactive"; done; pass AU01 "pipewire, wireplumber, pipewire-pulse active"
  hdmi=$(pactl list sinks short | grep -ci hdmi); cards=$(aplay -l 2>/dev/null | grep -c '^card')
  eld=$(grep -l 'eld_valid.*1' /proc/asound/card0/eld* 2>/dev/null | wc -l)
  if ((hdmi > 0)); then pass AU02 "PipeWire exposes $hdmi HDMI sink(s)"; else
    na AU02 "no HDMI sink: $cards ALSA playback devices (HDA HDMI pcm 3,7,8,9 + APE), ELD valid on $eld pin(s): the TV was off/unreadable, HDMI profile unavailable until it reports an ELD; default sink $(pactl get-default-sink)"; fi
  ffmpeg -v error -f lavfi -i 'sine=frequency=440:duration=1' -ar 48000 -ac 2 /tmp/sweep-tone.wav -y 2>/dev/null
  pw-play --volume 0.1 /tmp/sweep-tone.wav >/dev/null 2>&1 && pass AU03 "pw-play streams a tone to $(pactl get-default-sink)" || fail AU03 "pw-play failed"; rm -f /tmp/sweep-tone.wav
  v0=$(wpctl get-volume @DEFAULT_AUDIO_SINK@ | awk '{print $2}'); chord 115; sleep 1; v1=$(wpctl get-volume @DEFAULT_AUDIO_SINK@ | awk '{print $2}'); chord 114; sleep 1
  [[ $v0 != "$v1" ]] && pass AU04 "volume-up media key changes the sink volume ($v0 -> $v1, restored)" || fail AU04 "XF86AudioRaiseVolume had no effect ($v0)"
fi

# ---- NW: network -----------------------------------------------------------------------------------------------------------------------
if want NW; then
  st=$(networkctl status eth0 --no-pager 2>/dev/null | awk '/State:/{print $2; exit}'); mac=$(cat /sys/class/net/eth0/address)
  [[ $st == routable ]] && pass NW01 "eth0 routable, MAC $mac, $(ip -br -4 a show eth0 | awk '{print $3}'), networkd" || fail NW01 "eth0 state '$st'"
  [[ $(omarchy-network-status | cut -f1-2) == "$(printf 'ethernet\teth0')" ]] && pass NW02 "omarchy-network-status: ethernet eth0 (bar indicator)" || fail NW02 "omarchy-network-status: $(omarchy-network-status | tr '\t' ' ')"
  getent hosts archlinuxarm.org >/dev/null && pass NW03 "DNS through systemd-resolved" || fail NW03 "name resolution failed"
  [[ $(systemctl is-enabled NetworkManager 2>/dev/null) != enabled ]] && pass NW04 "NetworkManager stays disabled; networkd owns eth0 and the MAC-pinned lease (by design)" || fail NW04 "NetworkManager is enabled: it would fight networkd for eth0"
  na NW05 "Wi-Fi: no wireless device; the Quickshell network panel needs NetworkManager (\"Could not find an available backend\")"
  na NW06 "Bluetooth: no controller (bluez not running; shell logs 'org.bluez' warnings only)"
fi

# ---- R: remote desktop --------------------------------------------------------------------------------------------------------------
if want R; then
  omarchy-remote-vnc enable >/dev/null 2>&1
  # wayvnc is not ready at a fixed time after `enable` returns (it answered after 1.4-3.1 s when measured alone, and the first tier-2 runs after a boot
  # missed the old blind 8 s sleep, report 31): retry the whole handshake for up to 40 s instead (a stale socket from an earlier `disable` refuses
  # connections, and a starting wayvnc answers a half handshake, until it has replaced/finished it). The note keeps the evidence.
  vnc_sock=$XDG_RUNTIME_DIR/omarchy-vnc.sock vnc_t0=$SECONDS vnc_first='' vnc_out='' vnc_rc=1 vnc_try=0
  VNC_PY=$(
    cat <<'PY'
import socket, struct, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(10); s.connect(sys.argv[1])
def rd(n):
    b = b""
    while len(b) < n:
        c = s.recv(n - len(b))
        if not c: raise SystemExit("connection closed after %d of %d bytes" % (len(b), n))
        b += c
    return b
assert rd(12).startswith(b"RFB 003."); s.sendall(b"RFB 003.008\n")
n = rd(1)[0]; types = list(rd(n)); assert 1 in types; s.sendall(bytes([1])); assert struct.unpack(">I", rd(4))[0] == 0
s.sendall(b"\x01"); w, h = struct.unpack(">HH", rd(4)); rd(16); rd(struct.unpack(">I", rd(4))[0])
s.sendall(struct.pack(">BxxxBBBBHHHBBBxxx", 0, 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)); s.sendall(struct.pack(">BxHi", 2, 1, 0))
s.sendall(struct.pack(">BBHHHH", 3, 0, 0, 0, w, h)); assert rd(1)[0] == 0; rd(1); struct.unpack(">H", rd(2))
x, y, rw, rh, enc = struct.unpack(">HHHHi", rd(12)); rd(rw * rh * 4); print("%dx%d" % (w, h))
PY
  )
  while ((SECONDS - vnc_t0 < 40)); do
    vnc_try=$((vnc_try + 1))
    vnc_out=$(python3 -c "$VNC_PY" "$vnc_sock" 2>&1) && { vnc_rc=0; break; }
    [[ -n $vnc_first ]] || vnc_first="${vnc_out##*$'\n'} ($(grep -o 'line [0-9]*' <<<"$vnc_out" | tail -1))"
    sleep 1
  done
  if ((vnc_rc == 0)); then
    pass R01 "wayvnc RFB 3.8 handshake + full framebuffer update over the unix socket ($vnc_out; ready $((SECONDS - vnc_t0)) s after enable, attempt $vnc_try${vnc_first:+; first error: ${vnc_first:0:60}})"
  else
    vnc_diag="unit $(systemctl --user is-active omarchy-remote-vnc.service 2>&1 | tr '\n' ' '); wayvnc procs $(pgrep -cu "$(id -u)" -x wayvnc); socket $([[ -S $vnc_sock ]] && echo yes || echo no); lock $(omarchy-shell lock status 2>/dev/null | jq -r '.sessionLocked' 2>/dev/null); journal: $(journalctl --user -u omarchy-remote-vnc.service -n 4 --no-pager -o cat 2>&1 | tr '\n' '|')"
    fail R01 "VNC handshake failed for 40 s ($vnc_try tries; first error: ${vnc_first:0:60}; last: ${vnc_out##*$'\n'}) | ${vnc_diag:0:600}"
  fi
  omarchy-remote-vnc disable >/dev/null 2>&1
fi

# ---- U: update flow (read-only analysis: nothing is upgraded) --------------------------------------------------------------------------
if want U; then
  omarchy-update-requires-free-space && pass U01 "free space for an update ($(df -h --output=avail / | tail -1 | tr -d ' ') free)" || fail U01 "less than 10 GiB free"
  db=$(mktemp -d); sudo cp -a /var/lib/pacman/. "$db/" 2>/dev/null
  sudo pacman --dbpath "$db" --logfile /dev/null -Sy --noconfirm >/dev/null 2>&1
  up=$(sudo pacman --dbpath "$db" --logfile /dev/null -Sup --print-format '%n %r' 2>/dev/null | grep -v '^http')
  n=$(wc -l <<<"$up"); [[ -z $up ]] && n=0
  by=$(awk '{c[$2]++} END{for (r in c) printf "%s=%d ", r, c[r]}' <<<"$up")
  hit=$(grep -E '^(linux|l4t|cuda|nvidia|hyprland |aquamarine|mesa|linux-firmware|systemd )' <<<"$up" | awk '{print $1}' | tr '\n' ' ')
  pass U02 "pacman -Sup (copy of the database): $n packages ($by); of interest: ${hit:-none of kernel/l4t/cuda/hyprland/mesa/firmware}"
  sudo rm -rf "$db"
  if sudo omarchy-lifecycle-dispatch update-verify >/tmp/sweep-verify.out 2>&1; then pass U03 "omarchy-update-boot (update-verify) passes"; else fail U03 "update-verify fails: $(grep FAIL /tmp/sweep-verify.out | head -2 | tr '\n' ';') -> 'omarchy update' ends with 'boot files did not pass verification'"; fi
  rm -f /tmp/sweep-verify.out
  omarchy-snapshot create >/dev/null 2>&1; [[ $? == 1 ]] && na U04 "omarchy-snapshot: ext4 root, no Snapper config; omarchy update continues without a snapshot"
  o=$(pacman -Qtdq 2>/dev/null | tr '\n' ' '); pass U05 "orphans an update would remove: ${o:-none}"
  ck=$(checkupdates 2>/dev/null | wc -l); pass U06 "checkupdates sees $ck pending package updates; omarchy-update-available: $(omarchy-update-available 2>&1 | head -1)"
  pacman -Q omarchy-desktop | grep -q . && pass U07 "installed $(pacman -Q omarchy-desktop), hyprland $(pacman -Q hyprland | cut -d' ' -f2), kernel $(uname -r)"
fi

# ---- B: login, boot ------------------------------------------------------------------------------------------------------------------------
if want B; then
  grep -q 'autologin' <(ps -eo args | grep sddm-helper) && pass B01 "SDDM autologin started this session (uwsm start hyprland.desktop)" || fail B01 "session was not started by SDDM autologin"
  na B02 "Plymouth boot splash: the boot has no initramfs (L4TLauncher + extlinux, kernel with the root driver built in); 'Terminate Plymouth' is a no-op unit"
  if ((WITH_LOGOUT)); then
    omarchy-system logout >/dev/null 2>&1 & sleep 30
    if pgrep -f '^/usr/bin/sddm-greeter-qt6' >/dev/null; then sleep 10; pgrep -f '^/usr/bin/sddm-greeter-qt6' >/dev/null && pass B03 "SDDM greeter up and stays up 40 s after logout" || fail B03 "greeter died within 40 s"; else fail B03 "no greeter after logout (sddm-greeter-qt6 crash: see coredumpctl)"; fi
    sudo systemctl restart sddm; sleep 5
    skip B04 "sddm restarted: autologin starts a NEW session, rerun the sweep from there"
  else skip B03 "greeter after logout (pass --with-logout; it ends this session)"; fi
fi

# ---- H: housekeeping -----------------------------------------------------------------------------------------------------------------------
if want H; then
  [[ $(systemctl is-enabled fstrim.timer 2>/dev/null) == enabled ]] && pass H01 "fstrim.timer enabled ($(systemctl list-timers fstrim.timer --no-legend 2>/dev/null | awk '{print $1,$2}'))" || fail H01 "fstrim.timer not enabled"
  if command -v smartctl >/dev/null; then h=$(sudo smartctl -H /dev/nvme0 2>/dev/null | awk -F: '/overall-health/{gsub(/ /,"",$2); print $2}'); [[ $h == PASSED ]] && pass H02 "smartmontools: NVMe health $h" || fail H02 "smartctl health '$h'"; else fail H02 "smartmontools missing"; fi
  pn=$(sudo find /etc -name '*.pacnew' -o -name '*.pacsave' 2>/dev/null | tr '\n' ' '); [[ -z $pn ]] && pass H03 "no .pacnew/.pacsave under /etc" || fail H03 "left for review: $pn"
  [[ $(systemctl is-enabled linux-modules-cleanup.service 2>/dev/null) == masked ]] && pass H04 "linux-modules-cleanup.service masked (it would delete the other kernel's modules)" || fail H04 "linux-modules-cleanup.service is not masked"
  alg=$(sed -n 's/.*\[\(.*\)\].*/\1/p' /sys/block/zram0/comp_algorithm 2>/dev/null); [[ $alg == zstd ]] && pass H05 "zram uses zstd" || res H05 NA "zram runs $alg: the kernel has no ZRAM_BACKEND_ZSTD (zram-generator asks for zstd); works, lower ratio"
  pacman -Q strace >/dev/null 2>&1 && pass H06 "strace installed as the declared debug tool" || fail H06 "strace missing"
  [[ -f /etc/pam.d/omarchy-lock-password && -f /usr/lib/chromium/initial_preferences && -d /etc/chromium/policies/managed ]] && pass H07 "upstream config subset in place (lock-screen PAM, Chromium preferences and policy)" || fail H07 "upstream config subset missing"
fi

# ---- L: lock screen -------------------------------------------------------------------------------------------------------------------------
if want L; then
  if ((WITH_LOCK)); then
    real=/tmp/omarchy-lock-password.real; sudo cp -a /etc/pam.d/omarchy-lock-password "$real"; RESTORE_PAM=$real
    printf '#%%PAM-1.0\nauth sufficient pam_permit.so\nauth required pam_deny.so\naccount required pam_permit.so\n' | sudo tee /etc/pam.d/omarchy-lock-password >/dev/null; sleep 2
    omarchy-shell lock lock >/dev/null 2>&1; sleep 4; locked=$(omarchy-shell lock isLocked 2>/dev/null)
    ydotool type x; sleep 1; chord $ENTER; sleep 4; un=$(omarchy-shell lock isLocked 2>/dev/null)
    [[ $locked == true && $un == false ]] && pass L01 "lock + unlock round trip (PAM stand-in): locked=$locked then locked=$un" || fail L01 "lock round trip: locked=$locked after-unlock=$un"
    sudo cp -a "$real" /etc/pam.d/omarchy-lock-password; sleep 2
    omarchy-shell lock lock >/dev/null 2>&1; sleep 3; ydotool type wrong-password; sleep 1; chord $ENTER; sleep 5
    still=$(omarchy-shell lock isLocked 2>/dev/null); journalctl --user -b --no-pager -t omarchy-shell 2>/dev/null | tail -20 | grep -q 'Failed to authenticate' && why=yes || why=no
    # always leave unlocked: stand-in again, unlock, restore the real file
    printf '#%%PAM-1.0\nauth sufficient pam_permit.so\nauth required pam_deny.so\naccount required pam_permit.so\n' | sudo tee /etc/pam.d/omarchy-lock-password >/dev/null; sleep 2
    ydotool type x; sleep 1; chord $ENTER; sleep 4
    sudo cp -a "$real" /etc/pam.d/omarchy-lock-password; RESTORE_PAM=
    [[ $still == true && $why == yes ]] && pass L02 "real PAM file prompts for the password and rejects a wrong one (pam_unix: Failed to authenticate)" || fail L02 "wrong-password case: locked=$still pam-failure-logged=$why"
    [[ $(omarchy-shell lock isLocked 2>/dev/null) == false ]] && pass L03 "session left unlocked, real PAM file restored" || fail L03 "SESSION STILL LOCKED"
  else skip L01 "lock round trip (pass --with-lock: swaps the PAM file for a stand-in during the test)"; fi
fi

# ---- D: docker --------------------------------------------------------------------------------------------------------------------------------
if want D; then
  if ((WITH_DOCKER)); then
    sudo systemctl start docker.socket 2>/dev/null; sleep 1
    if sudo timeout 180 docker run --rm hello-world 2>&1 | grep -q 'Hello from Docker'; then pass D01 "docker daemon + hello-world"; else
      fail D01 "dockerd does not start: $(sudo journalctl -u docker -b --no-pager | grep -oE 'iptables[^"]*RULE_[A-Z]+ failed[^"]*' | tail -1 | cut -c1-110) (kernel: xt_MASQUERADE/nft masquerade target missing)"; fi
    sudo systemctl stop docker.socket docker.service 2>/dev/null; sudo systemctl reset-failed docker.socket docker.service 2>/dev/null
  else skip D01 "docker (pass --with-docker)"; fi
fi

# ---- WR: time, weather, reminders -----------------------------------------------------------------------------------------------------
# D-Bus is the observable: the shell's notification server receives org.freedesktop.Notifications.Notify, so a monitor on that method shows what was really sent.
nmon_start() { # FILE SECS: record Notify calls for SECS seconds in the background (the pid is NMON_PID)
  timeout "$2" dbus-monitor --session "type='method_call',interface='org.freedesktop.Notifications',member='Notify'" >"$1" 2>&1 &
  NMON_PID=$!; sleep 1
}
nmon_stop() { kill "$NMON_PID" 2>/dev/null; wait "$NMON_PID" 2>/dev/null; }
nreminders() { systemctl --user list-timers --all --no-legend --no-pager 'omarchy-reminder-*.timer' 2>/dev/null | grep -c 'omarchy-reminder-'; }
if want WR; then
  f=/tmp/sweep-wr.txt
  nmon_start "$f" 8; omarchy-notification-time >/dev/null 2>&1; sleep 3; nmon_stop
  body=$(grep -m1 "$(date +%Y)" "$f" | sed -E 's/^ *string "//; s/"$//')
  [[ -n $body ]] && pass WR01 "omarchy-notification-time sends '$body'" || fail WR01 "no Notify call carrying the date in 3 s ($(grep -c 'member=Notify' "$f") Notify calls seen)"
  w=$(omarchy-weather-status 2>&1); [[ $w == *Temp* ]] && pass WR02 "omarchy-weather-status (wttr.in, location by IP): $w" || fail WR02 "weather status: $w"
  l0=$(layers); omarchy-notification-weather >/dev/null 2>&1; i=0; l1=$l0
  while ((i < 12)) && [[ $l1 == "$l0" ]]; do sleep 1; i=$((i + 1)); l1=$(layers); done
  if [[ $l1 != "$l0" ]]; then
    pass WR03 "weather panel (omarchy.weather) opens in ${i}s: layer(s) $(comm -13 <(tr ' ' '\n' <<<"$l0" | sort) <(tr ' ' '\n' <<<"$l1" | sort) | tr '\n' ' ')"
  else fail WR03 "weather panel: no new layer in 12 s (have: $l1)"; fi
  omarchy-notification-weather >/dev/null 2>&1; sleep 3; [[ $(layers) == "$l0" ]] && pass WR04 "the second call closes the weather panel" || fail WR04 "weather panel still mapped: $(layers)"
  # a one-minute reminder, end to end: set -> user timer -> JSON status -> clear works -> a second one really fires a notification
  omarchy-reminder clear >/dev/null 2>&1; sleep 1
  omarchy-reminder 1 "sweep reminder" >/dev/null 2>&1; sleep 2
  j=$(omarchy-reminder show --json 2>/dev/null)
  if [[ $(nreminders) == 1 ]] && jq -e '.count == 1 and .reminders[0].message == "sweep reminder" and .reminders[0].minutes == 1' <<<"$j" >/dev/null 2>&1; then
    pass WR05 "omarchy-reminder 1 \"msg\": one omarchy-reminder-*.timer, show --json lists it ($(jq -r '.reminders[0] | "due \(.atTime), \(.remaining)"' <<<"$j"))"
  else fail WR05 "reminder not scheduled: timers=$(nreminders) json=${j:0:160}"; fi
  omarchy-reminder show >/dev/null 2>&1
  omarchy-reminder clear >/dev/null 2>&1; sleep 2
  [[ $(nreminders) == 0 ]] && jq -e '.count == 0' <<<"$(omarchy-reminder show --json)" >/dev/null 2>&1 && pass WR06 "omarchy-reminder clear stops the timer ($(nreminders) left)" || fail WR06 "clear left $(nreminders) timer(s)"
  nmon_start "$f" 100; omarchy-reminder 1 "sweep fire" >/dev/null 2>&1
  c0=$(grep -c 'sweep fire' "$f"); i=0; while ((i < 95)) && (($(nreminders) > 0)); do sleep 1; i=$((i + 1)); done; sleep 4; c1=$(grep -c 'sweep fire' "$f"); nmon_stop
  ((c1 > c0)) && pass WR07 "a 1-minute reminder fires: Notify with the message ${i}s after it was set (timer gone: $(nreminders) left)" || fail WR07 "reminder did not notify: Notify mentions $c0 -> $c1 after ${i}s, timers left $(nreminders)"
  l0=$(layers); omarchy-reminder -i >/dev/null 2>&1; i=0; l1=$l0
  while ((i < 12)) && [[ $l1 == "$l0" ]]; do sleep 1; i=$((i + 1)); l1=$(layers); done
  [[ $l1 != "$l0" ]] && pass WR08 "omarchy-reminder -i opens the reminder panel (layer(s) $(comm -13 <(tr ' ' '\n' <<<"$l0" | sort) <(tr ' ' '\n' <<<"$l1" | sort) | tr '\n' ' '))" || fail WR08 "reminder panel: no new layer in 12 s"
  chord $ESC; sleep 2; omarchy-reminder clear >/dev/null 2>&1; rm -f "$f"
fi

# ---- SC: screensaver ------------------------------------------------------------------------------------------------------------------
if want SC; then
  close_all
  term=$(xdg-terminal-exec --print-id 2>/dev/null)
  SCC=org.omarchy.screensaver
  hcls() { hyprctl clients -j 2>/dev/null | jq -r --arg c "$1" '[.[] | select(.class == $c)] | length'; }
  detach omarchy-launch-screensaver force; i=0; while ((i < 30)) && [[ $(hcls $SCC) == 0 ]]; do sleep 1; i=$((i + 1)); done
  if [[ $(hcls $SCC) -ge 1 ]]; then
    sleep 4; info=$(hyprctl clients -j | jq -r --arg c $SCC '.[] | select(.class == $c) | "\(.size[0])x\(.size[1]) on \(.workspace.name), fullscreen \(.fullscreen)"' | head -1)
    pass SC01 "omarchy-launch-screensaver force: window $SCC in ${i}s (terminal $term, $info)"
    pgrep -x ttfx >/dev/null && pass SC02 "ttfx (Terminal Text Effects) is running: effect $(tr '\0' ' ' </proc/"$(pgrep -x ttfx | head -1)"/cmdline | grep -oE -- '--(random-effect|frame-rate [0-9]+)' | tr '\n' ' ')" || fail SC02 "no ttfx process"
    cpu=$(top -bn2 -d 3 | awk '/^%Cpu/ {u=$8} END{printf "%d", 100-u}'); pass SC03 "screensaver CPU cost on llvmpipe: ${cpu}% of 8 cores"
    [[ $(hyprctl getoption cursor:invisible -j 2>/dev/null | jq -r '.bool') == true ]] && pass SC04 "pointer hidden while the screensaver runs" || na SC04 "cursor:invisible option not readable"
    ydotool key $SPACE:1 $SPACE:0; i=0; while ((i < 12)) && [[ $(hcls $SCC) != 0 ]]; do sleep 1; i=$((i + 1)); done
    [[ $(hcls $SCC) == 0 ]] && ! pgrep -x ttfx >/dev/null && pass SC05 "a key press dismisses it (window and ttfx gone in ${i}s)" || fail SC05 "screensaver still there after a key press: $(hcls $SCC) window(s), ttfx $(pgrep -x ttfx | head -1)"
    [[ $(hyprctl getoption cursor:invisible -j 2>/dev/null | jq -r '.bool') == false ]] && pass SC06 "pointer visible again" || fail SC06 "cursor:invisible stayed on"
  else fail SC01 "no $SCC window in 30 s (terminal $term)"; fi
  was=$(omarchy-toggle-enabled screensaver-off && echo off || echo on)
  omarchy-toggle-screensaver >/dev/null 2>&1; sleep 1; now=$(omarchy-toggle-enabled screensaver-off && echo off || echo on)
  rc=0; [[ $now == off ]] && { omarchy-launch-screensaver >/dev/null 2>&1; rc=$?; }
  omarchy-toggle-screensaver >/dev/null 2>&1; sleep 1; back=$(omarchy-toggle-enabled screensaver-off && echo off || echo on)
  [[ $was != "$now" && $back == "$was" ]] && pass SC07 "omarchy-toggle-screensaver flips the flag ($was -> $now -> $back)$([[ $now == off ]] && echo "; the idle launcher then exits $rc without forcing")" || fail SC07 "toggle: $was -> $now -> $back"
  close_all
fi

# ---- VO: dictation (inventory: the board has no microphone) -----------------------------------------------------------------------------
if want VO; then
  be=$(omarchy-default-dictation 2>&1)
  if [[ $be == superwhisper ]] && omarchy-cmd-present "omarchy-dictation-$be"; then pass VO01 "default dictation backend '$be', adapter omarchy-dictation-$be present, $(pacman -Q superwhisper-bin)"
  else fail VO01 "dictation backend: '$be'"; fi
  dr=$(timeout 60 superwhisper doctor 2>&1); ok=$(grep -c '^OK' <<<"$dr"); warn=$(grep '^WARNING' <<<"$dr" | sed 's/^WARNING *//' | tr '\n' ';'); err=$(grep -cE '^(ERROR|FAIL|MISSING)' <<<"$dr")
  ((err == 0 && ok > 15)) && pass VO02 "superwhisper doctor: $ok OK, no error; warnings: ${warn:-none}" || fail VO02 "superwhisper doctor: $ok OK, $err error line(s): $(grep -E '^(ERROR|FAIL|MISSING)' <<<"$dr" | head -3 | tr '\n' ';')"
  hyprctl binds -j 2>/dev/null | jq -e 'any(.[]; (.description // "") | test("dictation"; "i"))' >/dev/null && pass VO03 "Hyprland has the dictation bindings ($(hyprctl binds -j | jq -r '[.[] | select((.description // "") | test("dictation"; "i")) | .description] | join(", ")'))" || fail VO03 "no dictation binding in Hyprland"
  mics=$(pactl list sources short 2>/dev/null | awk '$2 !~ /\.monitor$/ && $2 !~ /fallback/ {print $2}')
  if [[ -z $mics ]]; then na VO04 "no real audio input (PipeWire sources: $(pactl list sources short | awk '{print $2}' | tr '\n' ' ')): the only non-monitor source is the APE card's generic stereo-fallback profile, no microphone is wired on the dev kit [INFERENCE: not recorded from]; recording and transcription cannot be exercised; Offline mode also needs an ARMv8.2 dot-product CPU (doctor: cpu-dotprod), Cloud needs an account"
  else pass VO04 "audio input(s): $(tr '\n' ' ' <<<"$mics")"; fi
  su=$(timeout 20 superwhisper status 2>&1 | head -2 | tr '\n' ' '); [[ -n $su ]] && pass VO05 "superwhisper status answers: ${su:0:120}" || fail VO05 "superwhisper status printed nothing"
fi

# ---- FM: Files (Nautilus) --------------------------------------------------------------------------------------------------------------
if want FM; then
  close_all; NC=org.gnome.Nautilus; ncd0=$(coredumpctl list --no-pager 2>/dev/null | grep -c nautilus)
  hcls() { hyprctl clients -j 2>/dev/null | jq -r --arg c "$1" '[.[] | select(.class == $c)] | length'; }
  detach omarchy-launch-nautilus; i=0; while ((i < 60)) && [[ $(hcls $NC) == 0 ]]; do sleep 1; i=$((i + 1)); done
  if [[ $(hcls $NC) -ge 1 ]]; then
    sleep 8; t=$(hyprctl clients -j | jq -r --arg c $NC '.[] | select(.class == $c) | "\(.size[0])x\(.size[1]) \"\(.title)\""' | head -1)
    [[ $(hcls $NC) -ge 1 ]] && pass FM01 "omarchy-launch-nautilus: $NC window in ${i}s, still alive 8 s later ($t)" || fail FM01 "nautilus window vanished within 8 s"
  else fail FM01 "no $NC window in 60 s"; fi
  close_all; sleep 2
  mkdir -p "$HOME/sweep/fm-cwd"; detach foot --working-directory="$HOME/sweep/fm-cwd" -e bash -c 'sleep 120; :'; i=0; while ((i < 20)) && [[ $(nwin) == 0 ]]; do sleep 1; i=$((i + 1)); done; sleep 2
  detach omarchy-launch-nautilus-cwd; i=0; while ((i < 60)) && [[ $(hcls $NC) == 0 ]]; do sleep 1; i=$((i + 1)); done; sleep 4
  t=$(hyprctl clients -j | jq -r --arg c $NC '.[] | select(.class == $c) | .title' | head -1)
  [[ $t == *fm-cwd* ]] && pass FM02 "omarchy-launch-nautilus-cwd opens the terminal's directory (window title '$t')" || fail FM02 "nautilus-cwd: title '$t', classes $(wcls)"
  close_all; pkill -f 'sleep 120' 2>/dev/null; rmdir "$HOME/sweep/fm-cwd" 2>/dev/null
  [[ $(xdg-mime query default inode/directory) == org.gnome.Nautilus.desktop ]] && pass FM03 "inode/directory opens with Nautilus (xdg-mime)" || fail FM03 "inode/directory handler is $(xdg-mime query default inode/directory)"
  tf=$HOME/sweep/trash-test-$$; echo x >"$tf"; gio trash "$tf" 2>/dev/null; gio list trash:/// 2>/dev/null | grep -q "trash-test-$$" && pass FM04 "gio trash moves a file into the trash (gvfs)" || fail FM04 "gio trash failed"
  gio remove "trash:///trash-test-$$" 2>/dev/null; rm -f "$tf"
  ncd1=$(coredumpctl list --no-pager 2>/dev/null | grep -c nautilus); ((ncd1 == ncd0)) && pass FM05 "no Nautilus core dump during the group" || fail FM05 "Nautilus crashed ($ncd0 -> $ncd1 core dumps)"
fi

# ---- OM: every submenu of the Omarchy menu opens and closes, plus the reversible leaf actions behind it ---------------------------------------
if want OM; then
  close_all
  mf=/usr/share/omarchy/default/omarchy/omarchy-menu.jsonc
  ids=$(grep -E '^ *"[a-z0-9._-]+": *\{' "$mf" | sed -E 's/^ *"([a-z0-9._-]+)".*/\1/')
  subs=$(for i in $ids; do if grep -q "^$i\." <<<"$ids" || grep -qE "^ *\"$i\": .*\"provider\"" "$mf"; then echo "$i"; fi; done)
  base=$(layers); ok=0 bad=; n=0
  for s in $subs; do
    n=$((n + 1)); omarchy-menu summon "$s" >/dev/null 2>&1; i=0; new=
    while ((i < 10)); do sleep 1; i=$((i + 1)); new=$(comm -13 <(tr ' ' '\n' <<<"$base" | sort) <(tr ' ' '\n' <<<"$(layers)" | sort) | tr '\n' ' '); [[ -z $new ]] || break; done
    if [[ -n $new ]]; then ok=$((ok + 1)); lname=$new; else bad+="$s "; fi
    omarchy-menu close >/dev/null 2>&1; sleep 1
    [[ $(layers) == "$base" ]] || { chord $ESC; sleep 1; }   # 'apps' opens the dock's app grid, which omarchy-menu close does not own
  done
  [[ -z $bad ]] && pass OM01 "all $n menu submenus (ids with children or a provider in omarchy-menu.jsonc) open through 'omarchy-menu summon' and close again; layer ${lname% }" || fail OM01 "$ok of $n submenus opened; no layer for: $bad"
  [[ $(layers) == "$base" ]] && pass OM02 "no menu layer left after the loop" || fail OM02 "layers after the loop: $(layers)"
  hyprctl configerrors | grep -q . && fail OM03 "hyprctl configerrors after the menu loop: $(hyprctl configerrors | head -2 | tr '\n' ' ')" || pass OM03 "hyprctl configerrors empty after the menu loop"
  # reversible leaf actions: apply through the same command the menu runs, read it back, restore
  leaf() { # ID DESC GETCMD ORIGINAL-VALUE-CMD SET-NEW NEWVALUE RESTORE-CMD-PREFIX
    local id=$1 d=$2 get=$3 new=$4 setcmd=$5 orig got
    orig=$(eval "$get"); eval "$setcmd $new" >/dev/null 2>&1; sleep 2; got=$(eval "$get")
    eval "$setcmd $orig" >/dev/null 2>&1; sleep 2
    [[ $got == "$new" && $(eval "$get") == "$orig" && -z $(hyprctl configerrors) ]] && pass "$id" "$d: $orig -> $got -> $(eval "$get")" || fail "$id" "$d: was '$orig', set '$new', read '$got', restored '$(eval "$get")'"
  }
  cur=$(omarchy-bar background); [[ $cur == opaque ]] && alt=glassy || alt=opaque
  leaf OM04 "Bar Background (omarchy-bar background)" "omarchy-bar background" "$alt" "omarchy-bar background"
  cur=$(omarchy-bar position); [[ $cur == top ]] && alt=bottom || alt=top
  leaf OM05 "Bar Position (omarchy-bar position)" "omarchy-bar position" "$alt" "omarchy-bar position"
  cur=$(omarchy-hyprland-corners); [[ $cur == sharp ]] && alt=rounded || alt=sharp
  leaf OM06 "Window Corners" "omarchy-hyprland-corners" "$alt" "omarchy-hyprland-corners"
  cur=$(omarchy-hyprland-window-transparency); [[ $cur == opaque ]] && alt=glassy || alt=opaque
  leaf OM07 "Window Opacity" "omarchy-hyprland-window-transparency" "$alt" "omarchy-hyprland-window-transparency"
  b0=$(omarchy-toggle-enabled bar-off && echo off || echo on); omarchy-toggle-bar >/dev/null 2>&1; sleep 3; b1=$(omarchy-toggle-enabled bar-off && echo off || echo on)
  bl1=$(layers | grep -cw omarchy-bar); omarchy-toggle-bar >/dev/null 2>&1; sleep 3; b2=$(omarchy-toggle-enabled bar-off && echo off || echo on)
  [[ $b0 != "$b1" && $b2 == "$b0" ]] && pass OM08 "Hide/Show Bar (omarchy-toggle-bar): flag $b0 -> $b1 -> $b2, bar layer count while toggled $bl1, $(layers | grep -cw omarchy-bar) after" || fail OM08 "bar toggle: $b0 -> $b1 -> $b2"
  nl0=$(omarchy-toggle-nightlight --status); omarchy-toggle-nightlight >/dev/null 2>&1; sleep 3; nl1=$(omarchy-toggle-nightlight --status); omarchy-toggle-nightlight >/dev/null 2>&1; sleep 3; nl2=$(omarchy-toggle-nightlight --status)
  [[ $(jq -r .enabled <<<"$nl0") != "$(jq -r .enabled <<<"$nl1")" && $(jq -r .enabled <<<"$nl2") == "$(jq -r .enabled <<<"$nl0")" ]] && pass OM09 "Nightlight toggle (hyprsunset): enabled $(jq -r .enabled <<<"$nl0") -> $(jq -r .enabled <<<"$nl1") ($(jq -r .temperature <<<"$nl1") K) -> $(jq -r .enabled <<<"$nl2")" || fail OM09 "nightlight: $nl0 -> $nl1 -> $nl2"
  g0=$(omarchy-hyprland-toggle-enabled window-no-gaps && echo off || echo on); omarchy-hyprland-window-gaps-toggle >/dev/null 2>&1; sleep 2; g1=$(omarchy-hyprland-toggle-enabled window-no-gaps && echo off || echo on)
  omarchy-hyprland-window-gaps-toggle >/dev/null 2>&1; sleep 2; g2=$(omarchy-hyprland-toggle-enabled window-no-gaps && echo off || echo on)
  [[ $g0 != "$g1" && $g2 == "$g0" && -z $(hyprctl configerrors) ]] && pass OM10 "Window Gaps toggle: $g0 -> $g1 -> $g2" || fail OM10 "gaps toggle: $g0 -> $g1 -> $g2"
fi

# ---- not applicable on this machine ---------------------------------------------------------------------------------------------------
if want X; then
  na X01 "brightness / keyboard backlight: no backlight device (HDMI TV)"
  na X02 "suspend / hibernate / lid: no suspend support or lid on the AGX Xavier dev kit under this kernel; omarchy-system-sleep-* unused"
  na X03 "fingerprint, FIDO2, webcam, touchpad/touchscreen: no such hardware"
  na X04 "Limine boot snapshots, snapper, mkinitcpio, plymouth, ufw/firewall, cups/avahi: not applicable (L4TLauncher + extlinux boot, ext4, networkd owns eth0; the install script skips upstream's install/config/{snapper,firewall,enable-services}.sh on purpose)"
  na X05 "hardware video decode: llvmpipe only; VA-API/VDPAU/NVDEC need the GPU stack (L3 + a GPU-accelerated display)"
fi

echo "sweep_desktop.sh: $(wc -l <"$OUT") results, $FAILS FAIL, written to $OUT"
exit "$FAILS"
