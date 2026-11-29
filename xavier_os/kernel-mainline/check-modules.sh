#!/usr/bin/env bash
# check-modules.sh <kernel build dir> <oot module root (lib/modules/KREL)> <KREL>
# For every OOT .ko: modinfo license/vermagic/depends, vermagic == KREL, and every undefined symbol must be exported by the
# kernel (vmlinux/Module.symvers of the build dir) or by another OOT module. Plus a depmod dry run.
set -u
B=$1; M=$2; KREL=$3; rc=0
syms=$(mktemp); trap 'rm -f "$syms" "$syms.u"' EXIT
# exported symbols: kernel Module.symvers (col 2) + every module's own exports parsed from its Module.symvers if present
awk '{print $2}' "$B/Module.symvers" > "$syms"
while IFS= read -r ko; do
  if [ -f "$(dirname "$ko")/Module.symvers" ]; then awk '{print $2}' "$(dirname "$ko")/Module.symvers" >> "$syms"; fi
done < <(find "$M" -name '*.ko')
# modules export via __ksymtab; use nm on the module for names exported (__ksymtab_<name>)
while IFS= read -r ko; do aarch64-linux-gnu-nm "$ko" | sed -n 's/.* r __ksymtab_//p;s/.* R __ksymtab_//p' >> "$syms"; done < <(find "$M" -name '*.ko')
sort -u "$syms" -o "$syms"
printf '%-34s %-14s %-26s %s\n' module license vermagic depends
while IFS= read -r ko; do
  n=$(basename "$ko" .ko)
  lic=$(modinfo -F license "$ko" | head -1); vm=$(modinfo -F vermagic "$ko" | cut -d' ' -f1); dep=$(modinfo -F depends "$ko")
  printf '%-34s %-14s %-26s %s\n' "$n" "$lic" "$vm" "$dep"
  [ "$vm" = "$KREL" ] || { echo "  FAIL vermagic $vm != $KREL"; rc=1; }
  aarch64-linux-gnu-nm -u "$ko" | awk '{print $2}' | sort -u > "$syms.u"
  miss=$(comm -23 "$syms.u" "$syms" | grep -v '^_GLOBAL_OFFSET_TABLE_$' || true)
  [ -z "$miss" ] || { echo "  FAIL unresolved symbols in $n:"; echo "$miss" | sed 's/^/    /'; rc=1; }
done < <(find "$M" -name '*.ko' | sort)
# depmod dry run (needs the kernel's own modules for a faithful graph: caller may pass a root with both)
# (the faithful depmod -e -E check against kernel + OOT Module.symvers lives in container-build.sh ootpackage; an OOT-only tree always
# warns about kernel symbols, so no depmod here)
exit $rc
