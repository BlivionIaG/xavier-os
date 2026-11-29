#!/bin/bash
# Runs inside xavier-omarchy-clean (ALARM aarch64 under qemu-user), as root.
#   /work/desk.list   package names to resolve and install (one per line)
# Records (1) repository database queries, (2) a dry resolution, (3) a real install.
set -uo pipefail
LIST=${LIST:-/work/desk.list}
echo "date: $(date -u +%FT%TZ)  arch: $(uname -m)"

# ORDER=first: the Omarchy aarch64 repository first, as default/pacman/aarch64/pacman-stable.conf has it.
# ORDER=last : after Arch Linux ARM's repositories, as default/pacman/aarch64-jetson (patch 0009) has it.
# The keyring is bootstrapped from the repository itself; SigLevel stays at the default.
ORDER=${ORDER:-first}
echo "repository order: omarchy $ORDER"
cp /etc/pacman.conf /etc/pacman.conf.orig
if [[ $ORDER == first ]]; then
  sed -i '0,/^\[core\]/s//[omarchy]\nServer = https:\/\/pkgs.omarchy.org\/stable\/$arch\n\n[core]/' /etc/pacman.conf
else
  printf '\n[omarchy]\nServer = https://pkgs.omarchy.org/stable/$arch\n' >>/etc/pacman.conf
fi
grep -n '^\[' /etc/pacman.conf
pacman -Sy --noconfirm >/dev/null 2>&1 || pacman -Sy --noconfirm
echo "== omarchy-keyring bootstrap"
pkg=$(pacman -Sp omarchy-keyring 2>/dev/null | tail -1)
echo "keyring url: $pkg"
curl -fsSL -o /tmp/keyring.pkg "$pkg"
# Bootstrap trust as the ISO does: install the keyring package unverified, populate, keep Required afterwards.
sed 's/^SigLevel.*/SigLevel = Optional TrustAll/' /etc/pacman.conf > /tmp/boot.conf
pacman --config /tmp/boot.conf -U --noconfirm --needed /tmp/keyring.pkg 2>&1 | tail -3
pacman-key --populate omarchy 2>&1 | tail -3

echo "== presence per package (repo/version)"
while read -r n; do
  [[ -z $n ]] && continue
  v=$(pacman -Si "$n" 2>/dev/null | sed -n 's/^Repository *: *//p;s/^Version *: *//p' | paste -sd/ | head -1)
  echo "PKG $n ${v:-MISSING}"
done <"$LIST"

echo "== hyprland resolution (order: omarchy $ORDER)"
pacman -Si hyprland 2>/dev/null | grep -E '^(Repository|Version)'
echo "-- hyprland>=0.57.0 alone:"
pacman -Sp --print-format '%r/%n-%v' 'hyprland>=0.57.0' 2>&1 | tail -8
echo "-- hyprland alone:"
pacman -Sp --print-format '%r/%n-%v' hyprland 2>&1 | tail -8
echo "-- hyprland + its portal and guiutils:"
pacman -Sp --print-format '%r/%n-%v' hyprland hyprland-guiutils xdg-desktop-portal-hyprland 2>&1 | tail -8
echo "-- quickshell>=0.3.2.r7:"
pacman -Sp --print-format '%r/%n-%v' 'quickshell>=0.3.2.r7' 2>&1 | tail -3
[[ ${BASELINE_ONLY:-} == 1 ]] && exit 0

echo "== dry run"
mapfile -t pk <"$LIST"
pacman -Sp --print-format '%r/%n %v %s' "${pk[@]}" 2>&1 | tee /tmp/dry.txt | tail -5
awk '{n++; s+=$3} END{printf "targets+deps: %d, download bytes: %d (%.2f GiB)\n", n, s, s/1073741824}' /tmp/dry.txt

echo "== real install"
time pacman -S --noconfirm --needed "${pk[@]}" 2>&1 | tail -40
echo "install exit: ${PIPESTATUS[0]}"
pacman -Q | wc -l
du -sh /usr 2>/dev/null
