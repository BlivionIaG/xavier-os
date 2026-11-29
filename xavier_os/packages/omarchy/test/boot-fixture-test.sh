#!/bin/bash
# Fixture test for omarchy-jetson-boot: builds a fake rootfs tree around a copy of
# the board's stock extlinux.conf and checks what update/verify/remove do to it.
# Needs no root and no board. Usage: boot-fixture-test.sh [path/to/omarchy-jetson-boot]
set -uo pipefail

here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
tool=${1:-/usr/bin/omarchy-jetson-boot}
pkgdir=${PKGDIR:-$here/../omarchy-jetson-platform}
stock=$here/fixtures/extlinux.conf.stock
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fx=$tmp/root
failures=0 passes=0

pass() { passes=$((passes + 1)); echo "PASS $*"; }
fail() { failures=$((failures + 1)); echo "FAIL $1"; [[ -z ${2:-} ]] || printf '%s\n' "$2" | sed 's/^/     /'; }
check() { # description, command...
  local d=$1
  shift
  if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi
}
check_not() {
  local d=$1
  shift
  if "$@" >/dev/null 2>&1; then fail "$d"; else pass "$d"; fi
}
jb() { "$tool" "$@" --root "$fx"; }

# An arm64 EFI-stub Image: "MZ" at 0, "ARM\x64" at 56.
make_image() { # file, tag
  { printf 'MZ'; head -c 54 /dev/zero; printf '\x41\x52\x4d\x64'; head -c 4096 /dev/zero; printf '%s' "$2"; } >"$1"
}
make_dtb() { { printf '\xd0\x0d\xfe\xed'; head -c 1024 /dev/zero; printf '%s' "$2"; } >"$1"; }

build_fixture() {
  rm -rf "$fx"
  mkdir -p "$fx/usr/lib/modules/5.10.216-tegra" "$fx/boot/extlinux" "$fx/usr/share/dtbs" \
    "$fx/etc/omarchy-jetson" "$fx/etc/systemd/system/multi-user.target.wants" "$fx/run"
  make_image "$fx/usr/lib/modules/5.10.216-tegra/vmlinuz" kernel-1
  echo linux-xavier-l4t >"$fx/usr/lib/modules/5.10.216-tegra/pkgbase"
  echo initramfs-1 >"$fx/boot/initramfs-linux-xavier-l4t.img"
  make_dtb "$fx/usr/share/dtbs/tegra194-p2888-0001-p2822-0000.dtb" dtb-1
  cp "$stock" "$fx/boot/extlinux/extlinux.conf"
  cp "$pkgdir/cmdline" "$fx/etc/omarchy-jetson/cmdline"
  cp "$here/fixtures/nv_boot_control.conf" "$fx/etc/nv_boot_control.conf"
  ln -s /usr/lib/systemd/system/nv-update-verifier.service "$fx/etc/systemd/system/multi-user.target.wants/nv-update-verifier.service"
  printf 'ROOT=/dev/nvme0n1p1\n' >"$fx/etc/omarchy-jetson/boot.conf"
}
ex=$fx/boot/extlinux/extlinux.conf

# --- dry run writes nothing ---------------------------------------------------
build_fixture
before=$(cd "$fx" && find . -type f -o -type l | sort | xargs -I{} sh -c 'echo {}; cat {} 2>/dev/null | md5sum')
out=$(jb update --dry-run 2>&1) || fail "dry run exits 0" "$out"
after=$(cd "$fx" && find . -type f -o -type l | sort | xargs -I{} sh -c 'echo {}; cat {} 2>/dev/null | md5sum')
[[ $before == "$after" ]] && pass "--dry-run changes nothing" || fail "--dry-run changes nothing" "$(diff <(echo "$before") <(echo "$after"))"
grep -q 'LABEL omarchy$' <<<"$out" && pass "--dry-run prints the extlinux.conf it would write" || fail "--dry-run prints the file" "$out"

# --- first update --------------------------------------------------------------
out=$(jb update 2>&1) && pass "update succeeds" || fail "update succeeds" "$out"
payload=$fx/boot/omarchy
check "payload has Image, kernel.dtb, initramfs.img" test -s "$payload/Image" -a -s "$payload/kernel.dtb" -a -s "$payload/initramfs.img"
check_not "no previous generation yet" test -e "$payload/Image.prev"
check "stock extlinux.conf kept as .omarchy-orig, byte for byte" cmp "$ex.omarchy-orig" "$stock"
stock_lines=$(wc -l <"$stock")
check "the stock lines are untouched at the top of the new file" cmp <(head -n "$stock_lines" "$ex") "$stock"
check "DEFAULT is still primary" grep -qx 'DEFAULT primary' "$ex"
check "our entry has the FDT line" grep -qx '      FDT /boot/omarchy/kernel.dtb' "$ex"
check "our entry has the LINUX and INITRD lines" bash -c "grep -qx '      LINUX /boot/omarchy/Image' '$ex' && grep -qx '      INITRD /boot/omarchy/initramfs.img' '$ex'"
check "APPEND keeps \${cbootargs} first and the root device" grep -q '^      APPEND ${cbootargs} root=/dev/nvme0n1p1 rw rootwait' "$ex"
check "markers are present once" bash -c "[[ \$(grep -c '^# BEGIN omarchy-jetson' '$ex') == 1 && \$(grep -c '^# END omarchy-jetson' '$ex') == 1 ]]"
check "verify passes" jb verify

# --- idempotent -----------------------------------------------------------------
sum1=$(find "$fx/boot" -type f -not -name '*.omarchy-last' -exec md5sum {} + | sort)
out=$(jb update 2>&1) || fail "second update succeeds" "$out"
sum2=$(find "$fx/boot" -type f -not -name '*.omarchy-last' -exec md5sum {} + | sort)
[[ $sum1 == "$sum2" ]] && pass "a second update changes nothing" || fail "a second update changes nothing" "$(diff <(echo "$sum1") <(echo "$sum2"))"
check_not "still no previous generation" test -e "$payload/Image.prev"

# --- kernel update keeps the previous one ----------------------------------------
make_image "$fx/usr/lib/modules/5.10.216-tegra/vmlinuz" kernel-2
echo initramfs-2 >"$fx/boot/initramfs-linux-xavier-l4t.img"
out=$(jb update 2>&1) && pass "update after a kernel change succeeds" || fail "update after a kernel change" "$out"
check "the old kernel is kept as Image.prev" bash -c "tail -c 8 '$payload/Image.prev' | grep -q kernel-1"
check "the new kernel is the current one" bash -c "tail -c 8 '$payload/Image' | grep -q kernel-2"
check "the old initramfs is kept" grep -q initramfs-1 "$payload/initramfs.img.prev"
check "an omarchy-prev entry appears with its own FDT" grep -qx '      FDT /boot/omarchy/kernel.dtb.prev' "$ex"
check "the stock lines are still untouched" cmp <(head -n "$stock_lines" "$ex") "$stock"
check "verify passes with two generations" jb verify

# --- a third generation replaces the previous one ----------------------------------
make_image "$fx/usr/lib/modules/5.10.216-tegra/vmlinuz" kernel-3
jb update >/dev/null 2>&1
check "only one previous generation is kept (now kernel-2)" bash -c "tail -c 8 '$payload/Image.prev' | grep -q kernel-2"
check "never more than 3 entries" bash -c "[[ \$(grep -c '^LABEL ' '$ex') == 3 ]]"

# --- newest of several kernels wins ----------------------------------------------
mkdir -p "$fx/usr/lib/modules/5.10.9-old" "$fx/usr/lib/modules/5.10.216-tegra-b"
make_image "$fx/usr/lib/modules/5.10.9-old/vmlinuz" kernel-old
make_image "$fx/usr/lib/modules/5.10.216-tegra-b/vmlinuz" kernel-b
echo linux-xavier-l4t >"$fx/usr/lib/modules/5.10.216-tegra-b/pkgbase"
jb update >/dev/null 2>&1
check "sort -V picks 5.10.216-tegra-b over 5.10.9-old and 5.10.216-tegra" bash -c "tail -c 8 '$payload/Image' | grep -q kernel-b"
rm -rf "$fx/usr/lib/modules/5.10.9-old" "$fx/usr/lib/modules/5.10.216-tegra-b"

# --- verify catches what would not boot -------------------------------------------
jb update >/dev/null 2>&1
cp "$payload/kernel.dtb" "$tmp/dtb.bak"
rm -f "$payload/kernel.dtb"
check_not "verify fails when the FDT file is gone" jb verify
cp "$tmp/dtb.bak" "$payload/kernel.dtb"
cp "$payload/Image" "$tmp/image.bak"
{ printf 'XX'; tail -c +3 "$tmp/image.bak"; } >"$payload/Image"
check_not "verify fails for an Image without the EFI stub (MZ)" jb verify
cp "$tmp/image.bak" "$payload/Image"
{ head -c 56 "$tmp/image.bak"; printf 'XXXX'; tail -c +61 "$tmp/image.bak"; } >"$payload/Image"
check_not "verify fails for something that is not an arm64 Image" jb verify
cp "$tmp/image.bak" "$payload/Image"
check "verify passes again after restoring" jb verify
# xavier mainline entries (apply_extlinux_label.sh, L1-L4) carry no ${cbootargs}: verify must accept them, and still reject any other entry without it
mkdir -p "$fx/boot/omarchy/mainline-6.18.63-gpu" "$fx/boot/omarchy/other"
make_image "$fx/boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu" ml
make_dtb "$fx/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb" ml
cp "$fx/boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu" "$fx/boot/omarchy/other/Image"
cp "$fx/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb" "$fx/boot/omarchy/other/dtb"
cp "$ex" "$tmp/ex.bak"
printf '\nLABEL arch-mainline-L4\n      LINUX /boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu\n      FDT /boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb\n      APPEND root=PARTUUID=a0000000-0000-4000-8000-000000000001 rw rootwait\n' >>"$ex"
check "verify accepts a mainline entry without \${cbootargs}" jb verify
cp "$tmp/ex.bak" "$ex"
printf '\nLABEL not-mainline\n      LINUX /boot/omarchy/other/Image\n      FDT /boot/omarchy/other/dtb\n      APPEND root=PARTUUID=a0000000-0000-4000-8000-000000000001 rw rootwait\n' >>"$ex"
check_not "verify still rejects another entry without \${cbootargs}" jb verify
cp "$tmp/ex.bak" "$ex"
rm -rf "$fx/boot/omarchy/mainline-6.18.63-gpu" "$fx/boot/omarchy/other"
mv "$fx/etc/nv_boot_control.conf" "$tmp/nbc"
check_not "verify fails without /etc/nv_boot_control.conf" jb verify
mv "$tmp/nbc" "$fx/etc/nv_boot_control.conf"
rm "$fx/etc/systemd/system/multi-user.target.wants/nv-update-verifier.service"
check_not "verify fails when nv-update-verifier is not enabled" jb verify
ln -s /usr/lib/systemd/system/nv-update-verifier.service "$fx/etc/systemd/system/multi-user.target.wants/nv-update-verifier.service"
cp "$ex" "$tmp/ex.bak"
grep -v '^      FDT /boot/omarchy/kernel.dtb$' "$tmp/ex.bak" >"$ex"
check_not "verify fails when the FDT line is missing from an entry" jb verify
cp "$tmp/ex.bak" "$ex"
grep -v '^DEFAULT ' "$tmp/ex.bak" >"$ex"
check_not "verify fails with no DEFAULT line" jb verify
cp "$tmp/ex.bak" "$ex"
mkdir -p "$fx/sys/firmware/efi/efivars"
printf '\x07\x00\x00\x00\x00' >"$fx/sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9"
out=$(jb verify 2>&1) && grep -q 'RootfsStatusSlotA.*status 0x00' <<<"$out" && pass "verify reads the RootfsStatus slot variable read-only" || fail "verify reads the slot variable" "$out"

# --- SET_DEFAULT ----------------------------------------------------------------------
cp "$ex" "$tmp/ex.before-default"
printf 'ROOT=/dev/nvme0n1p1\nSET_DEFAULT=yes\n' >"$fx/etc/omarchy-jetson/boot.conf"
out=$(jb update 2>&1) && pass "update with SET_DEFAULT=yes succeeds" || fail "SET_DEFAULT=yes" "$out"
check "DEFAULT is now omarchy" grep -qx 'DEFAULT omarchy' "$ex"
check "the old DEFAULT line is remembered in the block" grep -qx '# DEFAULT-WAS DEFAULT primary' "$ex"
check "verify passes with omarchy as default" jb verify
printf 'ROOT=/dev/nvme0n1p1\nSET_DEFAULT=no\n' >"$fx/etc/omarchy-jetson/boot.conf"
jb update >/dev/null 2>&1
check "SET_DEFAULT=no restores DEFAULT primary and the whole file as before" cmp "$ex" "$tmp/ex.before-default"

# --- remove -----------------------------------------------------------------------------
out=$(jb remove 2>&1) && pass "remove succeeds" || fail "remove" "$out"
check "remove restores the stock extlinux.conf byte for byte" cmp "$ex" "$stock"
out=$(jb update 2>&1) && pass "update after remove succeeds" || fail "update after remove" "$out"
check "the block is back" grep -qx 'LABEL omarchy' "$ex"

# --- a file we did not write is refused rather than guessed at --------------------------
cp "$ex" "$tmp/ex.good"
grep -v '^# END omarchy-jetson' "$tmp/ex.good" >"$ex"
out=$(jb update 2>&1) && fail "an unterminated block is refused" "$out" || pass "an unterminated block is refused"
cp "$tmp/ex.good" "$ex"

# --- fresh Arch root without any extlinux.conf ---------------------------------------------
rm -f "$ex" "$ex".omarchy-*
out=$(jb update 2>&1) && pass "update creates extlinux.conf when there is none" || fail "update without extlinux.conf" "$out"
check "a fresh file has MENU TITLE, DEFAULT omarchy and our entry" bash -c "grep -qx 'MENU TITLE L4T boot options' '$ex' && grep -qx 'DEFAULT omarchy' '$ex' && grep -qx 'LABEL omarchy' '$ex'"
check "and verifies" jb verify
check_not "remove refuses to leave a file with no boot entry" jb remove

# --- failures that must not touch extlinux.conf --------------------------------------------
cp "$ex" "$tmp/ex.good"
mv "$fx/boot/initramfs-linux-xavier-l4t.img" "$tmp/initramfs"
out=$(jb update 2>&1) && fail "update without an initramfs fails by hand" "$out" || pass "update without an initramfs fails by hand"
out=$(jb update --hook 2>&1) && grep -q 'NOT updated' <<<"$out" && pass "the same problem in hook mode warns and exits 0" || fail "hook mode warns and exits 0" "$out"
check "extlinux.conf unchanged by both" cmp "$ex" "$tmp/ex.good"
mv "$tmp/initramfs" "$fx/boot/initramfs-linux-xavier-l4t.img"
mv "$fx/usr/share/dtbs/tegra194-p2888-0001-p2822-0000.dtb" "$tmp/dtb"
out=$(jb update 2>&1) && fail "update without a device tree fails" "$out" || { grep -q 'FDT' <<<"$out" && pass "update without a device tree fails and names the FDT"; } || fail "names the FDT" "$out"
mv "$tmp/dtb" "$fx/usr/share/dtbs/tegra194-p2888-0001-p2822-0000.dtb"
printf 'ROOT=auto\n' >"$fx/etc/omarchy-jetson/boot.conf"
out=$(jb update 2>&1) && fail "ROOT=auto in a mounted tree is refused" "$out" || pass "ROOT=auto in a mounted tree is refused (no root to ask)"
printf 'ROOT=/dev/nvme0n1p1\nPAYLOAD_DIR=/boot/efi/omarchy\n' >"$fx/etc/omarchy-jetson/boot.conf"
out=$(jb update 2>&1) && fail "a payload under /boot/efi is refused" "$out" || { grep -q 'EFI system partition' <<<"$out" && pass "a payload under /boot/efi is refused"; } || fail "refusal explains" "$out"
printf 'ROOT=/dev/nvme0n1p1\nBOGUS=1\n' >"$fx/etc/omarchy-jetson/boot.conf"
out=$(jb update 2>&1) && fail "an unknown setting is refused" "$out" || pass "an unknown setting is refused"
printf 'ROOT=/dev/nvme0n1p1\n' >"$fx/etc/omarchy-jetson/boot.conf"
printf '%s\n' '${cbootargs} root=@ROOT@ rw # comment' >"$fx/etc/omarchy-jetson/cmdline"
out=$(jb update 2>&1) && check "a comment in cmdline is dropped, not passed on" bash -c "! grep -q 'comment' '$ex'" || fail "comment in cmdline" "$out"
printf '%s\n' 'root=@ROOT@ rw' >"$fx/etc/omarchy-jetson/cmdline"
out=$(jb update 2>&1) && fail "a cmdline without \${cbootargs} is refused" "$out" || pass "a cmdline without \${cbootargs} is refused"
cp "$pkgdir/cmdline" "$fx/etc/omarchy-jetson/cmdline"

# --- gzip-compressed kernel is unpacked -------------------------------------------------------
make_image "$tmp/raw-image" kernel-gz
gzip -c "$tmp/raw-image" >"$fx/usr/lib/modules/5.10.216-tegra/vmlinuz"
out=$(jb update 2>&1) && check "a gzip kernel is stored unpacked" bash -c "cmp '$payload/Image' '$tmp/raw-image'" || fail "gzip kernel" "$out"

# --- nothing outside /boot and /run is written -----------------------------------------------------------
make_image "$fx/usr/lib/modules/5.10.216-tegra/vmlinuz" kernel-final
touch "$tmp/marker"
sleep 1
jb update >/dev/null 2>&1
jb remove >/dev/null 2>&1
jb update >/dev/null 2>&1
check "update and remove wrote nothing outside /boot and /run" bash -c "[[ -z \$(find '$fx' -newer '$tmp/marker' -type f -not -path '$fx/boot/*' -not -path '$fx/run/*') ]]"

echo
echo "$passes passed, $failures failed"
(( failures == 0 ))
