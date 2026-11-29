#!/bin/bash
# Runs inside xavier-omarchy-clean (ALARM aarch64 under qemu-user), as root.
#   /tree   the patched Omarchy tree (v4.5.0 + patches 0001-0009), read-only
# Hyprland's own parser (`Hyprland --verify-config`) on Omarchy's Lua config with Hyprland 0.57.2
# from Arch Linux ARM: plain, with the Jetson session toggles, and with the marker that
# omarchy-hyprland-software-rendering writes. Set SKIP_INSTALL=1 in a container that has it already.
set -uo pipefail
echo "date: $(date -u +%FT%TZ)  arch: $(uname -m)"
if [[ ${SKIP_INSTALL:-} != 1 ]]; then
  pacman -Sy --noconfirm --needed hyprland mesa python jq gum 2>&1 | tail -2
  useradd -m tester
  cp -a /tree /home/tester/omarchy-tree && chown -R tester /home/tester
  install -d -o tester -m700 /run/user/1000
fi
pacman -Q hyprland aquamarine mesa
OMA=/home/tester/omarchy-tree
cd /home/tester || exit 1
rm -rf .config .local/state /run/user/1000/hypr
install -d -o tester .config .local/state/omarchy/toggles/hypr
cp -a "$OMA/config/." .config/
cp "$OMA/default/hypr/toggles/flags.lua" .local/state/omarchy/toggles/hypr/
chown -R tester .config .local

run() { # <config file> ; prints Hyprland's own verdict
  timeout 120 runuser -u tester -- env HOME=/home/tester XDG_RUNTIME_DIR=/run/user/1000 OMARCHY_PATH=$OMA \
    PATH=$OMA/bin:/usr/bin HYPRLAND_INSTANCE_SIGNATURE=fake Hyprland --verify-config -c "$1" 2>&1 |
    grep -v 'Socket2\|^$\|DEBUG'
  return "${PIPESTATUS[0]}"
}
check() { # <label> <file>
  local out rc
  out=$(run "$2"); rc=$?
  echo "-- $1: exit $rc: $(tr '\n' ' ' <<<"$out" | cut -c1-260)"
}

# The whole config chain Omarchy's hyprland.lua loads, one stage at a time.
# autostart is the one module --verify-config cannot load: loading it segfaults
# the verifier, while a minimal config and every other module load fine under
# the same qemu. [INFERENCE: it is startup-cursor's hl.get_monitors() call, which
# needs a live compositor; not bisected further.]
stage() {
  cat >t.lua <<L
dofile(os.getenv("OMARCHY_PATH") .. "/default/hypr/bootstrap.lua")
package.loaded["default.hypr.autostart"] = true
$1
L
  chown tester t.lua
}
printf 'hl.config({ general = { gaps_in = 5 } })\n' >min.lua; chown tester min.lua
check "a minimal good config" /home/tester/min.lua
printf 'hl.config({ nonexistent_section = { x = 1 } })\nthis is not lua\n' >bad.lua; chown tester bad.lua
check "a deliberately broken config (must fail)" /home/tester/bad.lua
stage 'require("default.hypr.omarchy")'
check "Omarchy defaults (default.hypr.omarchy: helpers, bindings, envs, looknfeel, qconsole, input, windows, pop, software-rendering)" /home/tester/t.lua
stage 'require("default.hypr.omarchy") require("hypr.monitors") require("hypr.input") require("hypr.bindings") require("hypr.looknfeel") require("hypr.autostart") require("default.hypr.toggles")'
check "defaults + the user layer in ~/.config/hypr + toggles" /home/tester/t.lua
cp "$OMA/default/hypr/toggles/no-animations.lua" "$OMA/default/hypr/toggles/window-opaque.lua" .local/state/omarchy/toggles/hypr/; chown -R tester .local
check "same, with the Jetson toggles (no-animations, window-opaque)" /home/tester/t.lua
install -d -o tester /run/user/1000/hypr/fake; touch /run/user/1000/hypr/fake/omarchy-software-rendering; chown -R tester /run/user/1000
check "same, in a session flagged software-rendering" /home/tester/t.lua
echo "-- the real hyprland.lua, as a Wayland session would load it (expected: crashes in autostart under verify-config)"
run /home/tester/.config/hypr/hyprland.lua | tail -3; echo "exit ${PIPESTATUS[0]}"
