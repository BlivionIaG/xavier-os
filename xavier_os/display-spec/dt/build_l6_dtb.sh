#!/usr/bin/env bash
# build_l6_dtb.sh - derive the L6 test DTB from the L4 DTB: enable the Tegra194 ISO SMMU for the display controllers (DT-only; report 28).
# Why: on 6.18 the display has no IOMMU (iommu@10000000 is "disabled", the display@1520xxxx nodes have no iommus), so tegra-drm scanout
#      buffers are physically contiguous dma_alloc_wc() chunks from the CMA pool (a 4K XRGB8888 buffer = 33.4 MB; stock R35 used scatter-gather
#      through this SMMU). Linux 7.3 enables it in tegra194.dtsi (smmu_iso label, status okay, iommus = <&smmu_iso TEGRA194_SID_NVDISPLAY> x4);
#      patches/0404-*.patch is that change for a 6.18 tree, this script is the same change applied to a finished DTB (no kernel rebuild).
# Needs: dtc, fdtget, fdtput (workstation: brew install dtc; board: pacman -S dtc, not installed by default). Writes only OUT.
#
#   build_l6_dtb.sh IN.dtb OUT.dtb [--dp-hpd]
#     IN   the DTB of the L4 label (default board path /boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb)
#     OUT  the new DTB, padded to 64 KiB like the shipped one (the EFI stub rejects a DTB without free capacity, kernel-mainline/README.md)
#     --dp-hpd  ALSO give sor0/sor1 (the two DP connectors) the NVIDIA HPD GPIOs PM.00/PM.01 (stock R35 tegra194-hdmi.dtsi). A SECOND, separate
#               experiment: build it into its own DTB, never together with the SMMU change when the first boot of a variant is not known good.
set -euo pipefail
IN=${1:-}; OUT=${2:-}; DP_HPD=0
[ -n "$IN" ] && [ -n "$OUT" ] || { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
shift 2
for a in "$@"; do case "$a" in --dp-hpd) DP_HPD=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
for t in dtc fdtget fdtput; do command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }; done
[ -r "$IN" ] || { echo "cannot read $IN" >&2; exit 2; }

ISO=/bus@0/iommu@10000000
HUB=/bus@0/host1x@13e00000/display-hub@15200000
SID_NVDISPLAY=9                                     # TEGRA194_SID_NVDISPLAY (0x09), include/dt-bindings/memory/tegra194-mc.h
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
cp "$IN" "$tmp/w.dtb"

st=$(fdtget "$tmp/w.dtb" "$ISO" status)
[ "$st" = disabled ] || { echo "$ISO status is '$st', not 'disabled': this DTB already has the change (or is not the L4 DTB)" >&2; exit 1; }
for n in 15200000 15210000 15220000 15230000; do
  fdtget "$tmp/w.dtb" "$HUB/display@$n" compatible >/dev/null || { echo "missing $HUB/display@$n" >&2; exit 1; }
  if fdtget "$tmp/w.dtb" "$HUB/display@$n" iommus >/dev/null 2>&1; then echo "display@$n already has iommus" >&2; exit 1; fi
done

# a phandle for the ISO SMMU node (it has none in 6.18: nothing references it): max existing + 1
maxph=0
while read -r ph; do v=$((ph)); [ "$v" -gt "$maxph" ] && maxph=$v; done < <(dtc -I dtb -O dts "$tmp/w.dtb" 2>/dev/null | grep -o 'phandle = <0x[0-9a-f]*>' | grep -o '0x[0-9a-f]*')
newph=$((maxph + 1))
echo "ISO SMMU phandle: $newph (max existing $maxph)"

fdtput -t u "$tmp/w.dtb" "$ISO" phandle "$newph"
fdtput -t s "$tmp/w.dtb" "$ISO" status okay
for n in 15200000 15210000 15220000 15230000; do
  fdtput -t u "$tmp/w.dtb" "$HUB/display@$n" iommus "$newph" "$SID_NVDISPLAY"
done

if [ "$DP_HPD" = 1 ]; then
  gpio=$(fdtget "$tmp/w.dtb" /bus@0/gpio@2200000 phandle)          # tegra_main_gpio; the HDMI hpd-gpio of sor2 is <&gpio 0x62 GPIO_ACTIVE_LOW> = PM.02
  fdtput -t u "$tmp/w.dtb" /bus@0/host1x@13e00000/sor@15b00000 nvidia,hpd-gpio "$gpio" 96 0   # PM.00 (main GPIO 0x60), GPIO_ACTIVE_HIGH (stock sor0)
  fdtput -t u "$tmp/w.dtb" /bus@0/host1x@13e00000/sor@15b40000 nvidia,hpd-gpio "$gpio" 97 0   # PM.01 (main GPIO 0x61), GPIO_ACTIVE_HIGH (stock sor1)
fi

dtc -I dtb -O dtb -p 65536 -o "$OUT" "$tmp/w.dtb" 2>/dev/null
# self check on the OUTPUT: the only differences to IN (sorted dts) are the intended ones: phandle + status of the ISO SMMU, 4 iommus (+ 2 hpd-gpio)
dtc -I dtb -O dts -s "$IN" 2>/dev/null > "$tmp/in.dts"
dtc -I dtb -O dts -s "$OUT" 2>/dev/null > "$tmp/out.dts"
echo "differences to $IN (sorted dts):"
diff "$tmp/in.dts" "$tmp/out.dts" | grep '^[<>]' | sed 's/^/  /' || true
[ "$(fdtget "$OUT" "$ISO" status)" = okay ] && [ "$(fdtget "$OUT" "$HUB/display@15200000" iommus)" = "$newph $SID_NVDISPLAY" ] \
  || { echo "self check failed" >&2; exit 1; }
echo "wrote $OUT ($(wc -c < "$OUT") bytes, sha256 $( (sha256sum "$OUT" 2>/dev/null || shasum -a 256 "$OUT") | cut -d' ' -f1))"
