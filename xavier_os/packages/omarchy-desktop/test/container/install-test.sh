#!/bin/bash
# Runs as root inside xavier-omarchy-clean (a clean Arch Linux ARM rootfs under qemu-user):
#   /out      the built packages (read-only): omarchy-desktop plus the omarchy layer's
#             omarchy-jetson-platform, mise-bin and the l4t test doubles
#   /pkgs     packages/ (read-only)
# The repositories are the Jetson's own (default/pacman/aarch64-jetson): Arch Linux ARM
# first, Omarchy's aarch64 repository last. The keyring is bootstrapped as the ISO does.
set -uo pipefail
passes=0 failures=0
pass() { passes=$((passes + 1)); echo "PASS $1"; }
fail() { failures=$((failures + 1)); echo "FAIL $1"; [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/     /'; }
t() { local d=$1; shift; local o; if o=$("$@" 2>&1); then pass "$d"; else fail "$d" "$o"; fi; }
tn() { local d=$1; shift; local o; if o=$("$@" 2>&1); then fail "$d" "$o"; else pass "$d"; fi; }
as_tester() { runuser -u tester -- bash -lc "$*"; }

echo "=== image: $(date -u +%FT%TZ)"
head -3 /etc/os-release; uname -m; pacman --version | sed -n 2p

echo "=== repositories (Arch Linux ARM first, Omarchy last)"
printf '\n[omarchy]\nServer = https://pkgs.omarchy.org/stable/$arch\n' >>/etc/pacman.conf
grep -n '^\[' /etc/pacman.conf
pacman -Sy --noconfirm >/dev/null 2>&1
curl -fsSL -o /tmp/keyring.pkg "$(pacman -Sp omarchy-keyring 2>/dev/null | tail -1)"
sed 's/^SigLevel.*/SigLevel = Optional TrustAll/' /etc/pacman.conf >/tmp/boot.conf
pacman --config /tmp/boot.conf -U --noconfirm --needed /tmp/keyring.pkg 2>&1 | tail -2
pacman-key --populate omarchy 2>&1 | tail -2
pacman -Syu --noconfirm >/tmp/syu.log 2>&1; tail -2 /tmp/syu.log

echo "=== pacman -U: omarchy-desktop and the Jetson layer, dependencies from the repositories"
time pacman -U --noconfirm /out/l4t-init-*.pkg.tar.* /out/l4t-tools-*.pkg.tar.* /out/mise-bin-*.pkg.tar.* \
  /out/omarchy-jetson-platform-*.pkg.tar.* /out/omarchy-desktop-*.pkg.tar.* 2>&1 | tail -60
t "omarchy-desktop installed" pacman -Q omarchy-desktop
t "omarchy-jetson-platform installed" pacman -Q omarchy-jetson-platform
pacman -Qi omarchy-desktop | grep -E '^(Name|Version|Installed Size|Provides|Conflicts With)'
pacman -Q hyprland aquamarine quickshell mesa wayvnc sddm uwsm xdg-desktop-portal-hyprland hyprland-guiutils hyprtoolkit 2>&1
t "hyprland is 0.57 or newer (Arch Linux ARM's, not Omarchy's 0.56.2)" bash -c '[[ $(vercmp "$(pacman -Q hyprland | cut -d" " -f2)" 0.57.0) -ge 0 ]]'
t "quickshell is Omarchy's master build (>= 0.3.2.r7)" bash -c '[[ $(vercmp "$(pacman -Q quickshell | cut -d" " -f2)" 0.3.2.r7) -ge 0 ]]'
t "vercmp: Arch Linux ARM's quickshell 0.3.2-1 does not satisfy 0.3.2.r7" bash -c '[[ $(vercmp 0.3.2-1 0.3.2.r7) -lt 0 ]]'
t "pacman -Qkk omarchy-desktop: no altered files" bash -c 'pacman -Qkk omarchy-desktop 2>&1 | tail -3 | grep -q "0 altered files"'
t "the omarchy and omarchy-settings names are provided" bash -c 'pacman -Qi omarchy-desktop | grep -E "^Provides" | grep -q "omarchy=4.5.0.*omarchy-settings=4.5.0"'

echo "=== file layout"
t "/etc/omarchy-edition is desktop" bash -c '[[ $(cat /etc/omarchy-edition) == desktop ]]'
t "/etc/os-release is Omarchy's (scriptlet)" grep -q '^ID=omarchy' /etc/os-release
t "NetworkManager-wait-online is masked (scriptlet)" bash -c '[[ $(readlink /etc/systemd/system/NetworkManager-wait-online.service) == /dev/null ]]'
t "/etc/skel/.bashrc is Omarchy's (scriptlet)" grep -q omarchy /etc/skel/.bashrc
t "every bin/ command is a root 755 file" bash -c 'for f in /usr/bin/omarchy-*; do [[ -f $f && $(stat -Lc "%U:%a" "$f") == root:755 ]] || { echo "bad $f"; exit 1; }; done; ls /usr/bin/omarchy-* | wc -l'
t "the shell, themes and default tree are installed" bash -c 'for d in shell themes default/hypr default/sddm install migrations; do [[ -d /usr/share/omarchy/$d ]] || { echo "missing $d"; exit 1; }; done'
t "SDDM theme, greeter config and session file" bash -c '[[ -f /usr/share/sddm/themes/omarchy/Main.qml && -f /usr/share/sddm/hyprland.lua && -f /usr/share/wayland-sessions/omarchy.desktop ]]'
t "hicolor icons were generated" bash -c 'ls /usr/share/icons/hicolor/*/apps/ | head -3 && [[ $(ls /usr/share/icons/hicolor/48x48/apps | wc -l) -gt 3 ]]'
t "no theme intro videos in the package" bash -c '! find /usr/share/omarchy/themes -path "*/intros/*" | grep -q .'
tn "no Limine, mkinitcpio or plymouth payload" bash -c 'ls /etc/limine-entry-tool.d /etc/mkinitcpio.conf.d /etc/plymouth /usr/share/plymouth/themes/omarchy 2>&1 | grep -v "No such file"; ls /etc/limine-entry-tool.d /etc/mkinitcpio.conf.d /usr/share/plymouth/themes/omarchy >/dev/null 2>&1'
tn "no x86_64-only or NVIDIA driver package pulled in" bash -c 'pacman -Q nvidia-utils nvidia-open-dkms limine plymouth 2>/dev/null'
for h in 00-omarchy-update-guard 05-omarchy-passwordless-revoke 10-omarchy-hyprland-reload-pause 90-omarchy-hyprland-reload-resume; do
  t "libalpm hook $h names this package, not omarchy-settings" bash -c "! grep -q 'omarchy-settings\|^Depends = omarchy\$' /usr/share/libalpm/hooks/$h.hook"
done
t "the update guard blocks a direct system upgrade" bash -c '! OMARCHY_PACMAN_CMDLINE="pacman -Syu" /usr/bin/omarchy-update-pacman-guard 2>/dev/null'
t "the update guard lets an install through" bash -c 'OMARCHY_PACMAN_CMDLINE="pacman -S foo" /usr/bin/omarchy-update-pacman-guard'

echo "=== systemd: units, presets"
t "systemd-analyze verify omarchy-remote-vnc.service" systemd-analyze verify /usr/lib/systemd/user/omarchy-remote-vnc.service
for u in omarchy-sleep-lock omarchy-migrate-notify omarchy-tailscale-receive omarchy-crash-watch; do
  [[ -f /usr/lib/systemd/user/$u.service ]] && t "systemd-analyze verify $u.service" systemd-analyze verify "/usr/lib/systemd/user/$u.service"
done
t "systemctl preset-all applies 80-omarchy-desktop.preset" bash -c 'systemctl --root=/ preset-all >/dev/null 2>&1; for s in NetworkManager sddm systemd-resolved; do systemctl --root=/ is-enabled $s.service >/dev/null 2>&1 || { echo "$s not enabled"; exit 1; }; done'
tn "power-profiles-daemon is not enabled" systemctl --root=/ is-enabled power-profiles-daemon.service

echo "=== the commands, as a user"
useradd -m -G wheel tester
t "omarchy-version prints this package's version" bash -c 'want=$(pacman -Q omarchy-desktop | cut -d" " -f2); [[ -n $want && $(runuser -u tester -- bash -lc omarchy-version) == "$want" ]]'
t "omarchy-edition is desktop" bash -c '[[ $(runuser -u tester -- omarchy-edition) == desktop ]]'
t "omarchy-hw-aarch64-jetson reads the device tree (absent in a container: false)" bash -c '! runuser -u tester -- omarchy-hw-aarch64-jetson'

echo "=== package lists for the Jetson desktop, resolved against the repositories"
as_tester 'OMARCHY_PATH=/usr/share/omarchy /usr/bin/omarchy-pkg-defaults aarch64-jetson' >/tmp/desk.list 2>/tmp/desk.err; echo "pkg-defaults exit $?; $(wc -l </tmp/desk.list) names; stderr: $(head -c 300 /tmp/desk.err)"
t "the excluded names are not in the list" bash -c '! grep -xE "nvim|vi|omarchy-hyprland-titlebars" /tmp/desk.list'
t "neovim and wf-recorder are in the list" bash -c 'grep -qx neovim /tmp/desk.list && grep -qx wf-recorder /tmp/desk.list'
t "every name resolves from the repositories (dry run; names installed from the local files above are skipped)" bash -c 'mapfile -t n < <(grep -vxFf <(pacman -Qq) /tmp/desk.list); pacman -Sp --print-format "%n" "${n[@]}" >/tmp/dry.txt 2>/tmp/dry.err; rc=$?; echo "targets+deps: $(wc -l </tmp/dry.txt)"; cat /tmp/dry.err | head -20; exit $rc'

echo "=== omarchy-remote-vnc, against stand-ins for hyprctl and wayvnc"
stub=/tmp/stub; mkdir -p $stub /run/user/1000 && chown tester /run/user/1000
cat >$stub/hyprctl <<'SH'
#!/bin/bash
echo "hyprctl $*" >>"$STUB_LOG"
case "$*" in
  "-j monitors") if [[ -e $STUB_STATE/created ]]; then echo '[{"name":"VNC-1"}]'; else echo "${STUB_MONITORS:-[]}"; fi ;;
  "output create headless VNC-1") touch "$STUB_STATE/created" ;;
esac
SH
cat >$stub/wayvnc <<'SH'
#!/bin/bash
echo "wayvnc $*" >>"$STUB_LOG"
SH
chmod +x $stub/*
vnc() { rm -rf /tmp/stubstate /tmp/stub.log; mkdir -p /tmp/stubstate; : >/tmp/stub.log; chown -R tester /tmp/stubstate /tmp/stub.log
  runuser -u tester -- env PATH="$stub:/usr/bin" HOME=/home/tester XDG_RUNTIME_DIR=/run/user/1000 HYPRLAND_INSTANCE_SIGNATURE=fake STUB_LOG=/tmp/stub.log STUB_STATE=/tmp/stubstate "$@"; }
vnc env STUB_MONITORS='[]' omarchy-remote-vnc run; echo "exit $?"; cat /tmp/stub.log
t "no monitor: creates the headless output, sets its mode, captures it on a private unix socket" bash -c 'grep -q "^hyprctl output create headless VNC-1" /tmp/stub.log && grep -q "^hyprctl eval hl.monitor.*VNC-1.*1920x1080@30" /tmp/stub.log && grep -q "^wayvnc -o VNC-1 -f 30 --render-cursor unix:/run/user/1000/omarchy-vnc.sock" /tmp/stub.log'
vnc env STUB_MONITORS='[{"name":"HDMI-A-1"}]' omarchy-remote-vnc run --fps 15 >/dev/null 2>&1; cat /tmp/stub.log
t "a monitor attached: captures it, creates nothing" bash -c '! grep -q "output create" /tmp/stub.log && grep -q "^wayvnc -o HDMI-A-1 -f 15 " /tmp/stub.log'
vnc omarchy-remote-vnc run --listen 127.0.0.1:5900 2>&1 | tail -2
tn "a TCP listener without setup-tcp is refused" vnc omarchy-remote-vnc run --listen 127.0.0.1:5900
t "setup-tcp writes a private config and certificate" bash -c 'runuser -u tester -- env HOME=/home/tester omarchy-remote-vnc setup-tcp >/tmp/setup.out && [[ $(stat -c %a /home/tester/.config/wayvnc/config) == 600 && -s /home/tester/.config/wayvnc/cert.pem ]] && grep -q "^enable_auth=true" /home/tester/.config/wayvnc/config'
vnc omarchy-remote-vnc run --listen 127.0.0.1:5900 >/dev/null 2>&1; tail -1 /tmp/stub.log
t "with setup-tcp done, a TCP listener passes -C" grep -q -- "-C /home/tester/.config/wayvnc/config 127.0.0.1:5900" /tmp/stub.log
tn "without a Hyprland session it says so and fails" runuser -u tester -- env PATH="$stub:/usr/bin" XDG_RUNTIME_DIR=/run/user/1000 omarchy-remote-vnc run

echo "=== summary: $passes passed, $failures failed"
exit $((failures > 0))
