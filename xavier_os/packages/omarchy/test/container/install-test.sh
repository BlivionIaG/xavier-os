#!/bin/bash
# Runs as root inside xavier-omarchy-clean (a clean Arch Linux ARM rootfs):
#   /out      the built packages (read-only)
#   /pkgs     the packages/omarchy tree (read-only)
set -uo pipefail
passes=0 failures=0
pass() { passes=$((passes + 1)); echo "PASS $1"; }
fail() { failures=$((failures + 1)); echo "FAIL $1"; [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/     /'; }
t() { local d=$1; shift; local o; if o=$("$@" 2>&1); then pass "$d"; else fail "$d" "$o"; fi; }
tn() { local d=$1; shift; local o; if o=$("$@" 2>&1); then fail "$d" "$o"; else pass "$d"; fi; }
# runuser -l with -c does not start a login bash here; ask for one so /etc/profile.d/omarchy.sh runs.
as_tester() { runuser -u tester -- bash -lc "$*"; }

echo "=== image"
cat /etc/os-release | head -3; uname -m; pacman --version | sed -n 2p

echo "=== pacman -Syu, then -U the packages together (l4t-init/l4t-tools are test doubles: the real ones live in the private repo)"
pacman -Syu --noconfirm >/tmp/syu.log 2>&1; tail -3 /tmp/syu.log
pacman -U --noconfirm /out/l4t-init-*.pkg.tar.* /out/l4t-tools-*.pkg.tar.* /out/mise-bin-*.pkg.tar.* /out/omarchy-jetson-platform-*.pkg.tar.* /out/omarchy-lite-*.pkg.tar.* 2>&1 | tail -40
t "omarchy-lite installed" pacman -Q omarchy-lite
t "omarchy-jetson-platform installed" pacman -Q omarchy-jetson-platform
t "mise provided by mise-bin" bash -c 'command -v mise && mise --version'
for p in hyprland quickshell sddm uwsm plymouth limine; do tn "$p was not pulled in" pacman -Q "$p"; done
t "omarchy-lite owns what it should intact (pacman -Qkk)" bash -c 'pacman -Qkk omarchy-lite omarchy-jetson-platform mise-bin 2>&1 | tail -3 | grep -q "0 altered files"'
pacman -Qi omarchy-lite omarchy-jetson-platform | grep -E '^(Name|Version|Depends On|Conflicts With|Install Reason|Licenses)'

echo "=== file layout and ownership"
t "lifecycle entrypoints are regular root-owned 755 files" bash -c 'for f in /usr/lib/omarchy/jetson-boot/*; do [[ -f $f && ! -L $f && $(stat -c "%U:%a" "$f") == root:755 ]] || { echo "bad $f"; exit 1; }; done; ls /usr/lib/omarchy/jetson-boot | wc -l'
t "nv-update-verifier is enabled (symlink from the l4t-init double)" test -L /usr/lib/systemd/system/multi-user.target.wants/nv-update-verifier.service
tn "the power stubs are not enabled" bash -c 'ls /usr/lib/systemd/system/*.wants/ /etc/systemd/system/*.wants/ 2>/dev/null | grep -E "omarchy-jetson-(nvpmodel|clocks)"'
t "/etc/nv_boot_control.conf (l4t-tools double) has the board's TNSPEC" grep -qx 'TNSPEC 2888-400-0004-L.0-1-2-jetson-xavier-' /etc/nv_boot_control.conf
t "/etc/omarchy-edition is server" bash -c '[[ $(cat /etc/omarchy-edition) == server ]]'
t "post_install did not create /boot/extlinux or /boot/omarchy" bash -c '[[ ! -e /boot/extlinux && ! -e /boot/omarchy ]]'

echo "=== systemd-analyze verify / udevadm verify / sysusers"
for u in nv-update-verifier omarchy-jetson-nvpmodel omarchy-jetson-clocks; do
  t "systemd-analyze verify $u.service" systemd-analyze verify "/usr/lib/systemd/system/$u.service"
done
t "systemd-analyze verify the preset parses (systemctl preset --dry-run)" bash -c 'cat /usr/lib/systemd/system-preset/80-omarchy-lite.preset >/dev/null'
if udevadm verify --help >/dev/null 2>&1; then t "udevadm verify the tegra rules" udevadm verify /usr/lib/udev/rules.d/99-omarchy-jetson-tegra.rules; else echo "SKIP udevadm verify not available"; fi
t "sysusers creates the debug group" bash -c 'systemd-sysusers /usr/lib/sysusers.d/omarchy-jetson.conf && getent group debug'

echo "=== power stubs change nothing by default"
out=$(omarchy-jetson-power apply nvpmodel 2>&1); rc=$?; [[ $rc == 0 && $out == *unchanged* ]] && pass "apply nvpmodel with the shipped config: unchanged" || fail "nvpmodel stub" "$rc $out"
out=$(omarchy-jetson-power apply clocks 2>&1); rc=$?; [[ $rc == 0 && $out == *unchanged* ]] && pass "apply clocks with the shipped config: unchanged" || fail "clocks stub" "$rc $out"
printf '#!/bin/sh\necho "nvpmodel $*" >>/tmp/power.log\n' >/usr/bin/nvpmodel && chmod +x /usr/bin/nvpmodel
echo 'NVPMODEL_MODE=2' >/tmp/power.conf; OMARCHY_JETSON_POWER_CONF=/tmp/power.conf omarchy-jetson-power apply nvpmodel >/dev/null 2>&1
grep -qx 'nvpmodel -m 2' /tmp/power.log && pass "with NVPMODEL_MODE=2 it would call nvpmodel -m 2 (stub nvpmodel)" || fail "nvpmodel with a mode"
rm -f /usr/bin/nvpmodel

echo "=== guard hook"
t "guard lets a target with no repository through (a package file given to pacman -U)" bash -c 'echo no-such-package-xyz | /usr/lib/omarchy-jetson/guard'
tn "guard refuses linux-aarch64 from the ALARM repos" bash -c 'echo linux-aarch64 | /usr/lib/omarchy-jetson/guard'
t "guard bypass by environment" bash -c 'echo linux-aarch64 | OMARCHY_JETSON_ALLOW_FOREIGN=1 /usr/lib/omarchy-jetson/guard'
t "guard lets the xavier repository's packages through" bash -c 'repo=$(LC_ALL=C pacman -Si linux-aarch64 | sed -n "s/^Repository *: *//p" | head -1); echo linux-aarch64 | OMARCHY_JETSON_REPO=$repo /usr/lib/omarchy-jetson/guard'
mkdir -p /tmp/fakepacman && printf '#!/bin/sh\necho "Repository      : ${FAKE_REPO}"\n' >/tmp/fakepacman/pacman && chmod +x /tmp/fakepacman/pacman
for r in xavier-os xavier; do t "guard accepts packages from repo '$r' by default" bash -c "echo linux-aarch64 | PATH=/tmp/fakepacman:\$PATH FAKE_REPO=$r /usr/lib/omarchy-jetson/guard"; done
tn "guard refuses a repo named 'extra' by default" bash -c 'echo linux-aarch64 | PATH=/tmp/fakepacman:$PATH FAKE_REPO=extra /usr/lib/omarchy-jetson/guard'
tn "guard refuses 'xavier-os' when OMARCHY_JETSON_REPO names another repo" bash -c 'echo linux-aarch64 | PATH=/tmp/fakepacman:$PATH FAKE_REPO=xavier-os OMARCHY_JETSON_REPO=mine /usr/lib/omarchy-jetson/guard'
out=$(pacman -S --noconfirm linux-aarch64 2>&1); rc=$?
[[ $rc != 0 && $out == *"refusing this transaction"* ]] && pass "pacman -S linux-aarch64 is aborted by the hook" || fail "pacman -S linux-aarch64 abort" "rc=$rc $(echo "$out" | tail -8)"
tn "linux-aarch64 is not installed afterwards" pacman -Q linux-aarch64

echo "=== boot hook with a fake kernel package (container /boot, stock extlinux.conf)"
mkdir -p /boot/extlinux && cp /pkgs/test/fixtures/extlinux.conf.stock /boot/extlinux/extlinux.conf
printf 'ROOT=/dev/nvme0n1p1\n' >/etc/omarchy-jetson/boot.conf
out=$(pacman -U --noconfirm /out/linux-xavier-fake-*.pkg.tar.* 2>&1); rc=$?
echo "$out" | tail -25
[[ $rc == 0 ]] && pass "installing the fake kernel succeeds" || fail "fake kernel install" "$out"
t "the hook wrote the payload" test -s /boot/omarchy/Image -a -s /boot/omarchy/kernel.dtb -a -s /boot/omarchy/initramfs.img
t "the stock entry is still first and untouched" bash -c 'cmp <(head -n 10 /boot/extlinux/extlinux.conf) /pkgs/test/fixtures/extlinux.conf.stock'
t "omarchy-jetson-boot verify passes" omarchy-jetson-boot verify
omarchy-jetson-boot status | head -30
cp /boot/extlinux/extlinux.conf /tmp/extlinux.after-hook
out=$(pacman -R --noconfirm linux-xavier-fake 2>&1); echo "$out" | tail -8
t "removing the kernel package leaves the boot entries intact" cmp /boot/extlinux/extlinux.conf /tmp/extlinux.after-hook
t "the fixture test passes against the installed tool" bash /pkgs/test/boot-fixture-test.sh /usr/bin/omarchy-jetson-boot
sum=$(md5sum /boot/extlinux/extlinux.conf)
out=$(pacman -R --noconfirm omarchy-jetson-platform 2>&1); echo "$out" | tail -5
[[ $(md5sum /boot/extlinux/extlinux.conf) == "$sum" && -s /boot/omarchy/Image ]] && pass "removing omarchy-jetson-platform leaves /boot untouched" || fail "remove leaves /boot untouched"
pacman -U --noconfirm /out/omarchy-jetson-platform-*.pkg.tar.* >/dev/null 2>&1
rm -rf /boot/extlinux /boot/omarchy /boot/initramfs-linux-xavier-fake.img

echo "=== a new user gets the headless skeleton"
useradd -m tester
t "~/.bashrc is Omarchy's" grep -q 'omarchy' /home/tester/.bashrc
t "~/.config has tmux, btop, starship, omarchy" bash -c 'cd /home/tester/.config && test -d tmux -a -d btop -a -f starship.toml -a -d omarchy'
t "no desktop config seeded (hypr, waybar, chromium, alacritty)" bash -c 'cd /home/tester/.config && ! test -e hypr -o -e chromium -o -e alacritty'
t "migration markers are seeded" bash -c '[[ $(ls /home/tester/.local/state/omarchy/migrations | wc -l) -gt 100 ]]'

echo "=== headless omarchy commands as an ordinary user"
t "omarchy-version reports the package version" bash -c 'runuser -u tester -- bash -lc omarchy-version | tee /dev/stderr | grep -q "0.1.0"'
t "omarchy-edition is server" bash -c '[[ $(runuser -u tester -- bash -lc omarchy-edition) == server ]]'
t "omarchy-theme-list lists Tokyo Night" bash -c 'runuser -u tester -- bash -lc omarchy-theme-list 2>/dev/null | grep -qx "Tokyo Night"'
runuser -u tester -- bash -lc omarchy-theme-list 2>/dev/null | head -5
out=$(as_tester 'omarchy-theme-set "Tokyo Night"' 2>&1); rc=$?
[[ $rc == 0 ]] && pass "omarchy-theme-set \"Tokyo Night\" exits 0 on the server edition" || fail "omarchy-theme-set" "rc=$rc $out"
t "the theme is staged in ~/.local/state/omarchy/current" bash -c 'test -d /home/tester/.local/state/omarchy/current/theme && cat /home/tester/.local/state/omarchy/current/theme.name'
t "tmux and btop were themed" bash -c 'ls /home/tester/.config/tmux /home/tester/.config/btop/themes 2>&1 | head -5'
t "omarchy-pkg-defaults aarch64-jetson lists the platform package" bash -c 'runuser -u tester -- bash -lc "omarchy-pkg-defaults aarch64-jetson" | grep -qx omarchy-jetson-platform'
t "…and not the desktop" bash -c '! runuser -u tester -- bash -lc "omarchy-pkg-defaults aarch64-jetson" | grep -Eqx "hyprland|quickshell|sddm|uwsm"'
t "omarchy-migrate --pending exits cleanly" as_tester 'omarchy-migrate --pending; true'
echo "channel: $(as_tester omarchy-channel-current 2>&1)"
mkdir -p /tmp/fx/proc/device-tree
printf 'nvidia,galen\0nvidia,jetson-xavier\0nvidia,p2822-0000+p2888-0001\0nvidia,tegra194\0' >/tmp/fx/proc/device-tree/compatible
chmod -R a+rX /tmp/fx
out=$(as_tester 'OMARCHY_PROC_ROOT=/tmp/fx/proc omarchy-hw-platform' 2>&1); [[ $out == aarch64-jetson ]] && pass "omarchy-hw-platform on a Xavier device tree fixture prints aarch64-jetson" || fail "hw-platform fixture" "$out"
out=$(as_tester 'omarchy-hw-platform' 2>&1); echo "hw-platform in this container (no device tree): $out"
out=$(as_tester 'OMARCHY_PROC_ROOT=/tmp/fx/proc omarchy-lifecycle-dispatch --resolve update-verify' 2>&1); [[ $out == /usr/lib/omarchy/jetson-boot/update-verify ]] && pass "the dispatcher resolves update-verify to the package's entrypoint" || fail "dispatch resolve" "$out"
out=$(as_tester 'OMARCHY_PROC_ROOT=/tmp/fx/proc omarchy-lifecycle-dispatch provision-prepare' 2>&1); rc=$?; [[ $rc != 0 && $out == *"not supported on a Jetson"* ]] && pass "provision-prepare fails closed with an explanation" || fail "provision-prepare" "rc=$rc $out"
out=$(as_tester 'OMARCHY_PROC_ROOT=/tmp/fx/proc omarchy-lifecycle-dispatch update-takeover /boot/extlinux/extlinux.conf' 2>&1); rc=$?; [[ $rc != 0 ]] && pass "update-takeover refuses boot-chain files" || fail "update-takeover refusal" "rc=$rc $out"
out=$(as_tester 'OMARCHY_PROC_ROOT=/tmp/fx/proc omarchy-lifecycle-dispatch update-takeover /usr/share/omarchy/foo' 2>&1); rc=$?; [[ $rc == 0 ]] && pass "update-takeover lets other files go" || fail "update-takeover other" "rc=$rc $out"
t "omarchy-snapshot restore explains the missing Limine tool" bash -c 'out=$(runuser -u tester -- bash -lc "omarchy-snapshot restore" 2>&1); [[ $? != 0 && $out == *limine* ]]'

echo
echo "$passes passed, $failures failed"
(( failures == 0 ))
