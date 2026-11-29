#!/usr/bin/env bash
# e1_collect.sh - collect the E1/E2 checklist evidence on the Arch key booted with the mainline kernel (read only unless --verify).
# Runs ON THE BOARD (Arch side, root). Owner: E1Boot. Why: one reproducible, secret-free evidence dump for
# docs/research/state-snapshots/post-e1-20261111.txt (report 14).
#
#   ssh ... 'sudo bash -s' < e1_collect.sh > post-e1.txt                  (read only)
#   ssh ... 'sudo bash -s -- --verify' < e1_collect.sh > post-e1.txt      (also runs `nvbootctrl verify`, the call of nv-update-verifier.service:
#                                                                          it resets the UEFI retry counter; use once, after the read-only run)
# Missing tools are reported as "n/a", never an error. No password, key or token is read.
set -uo pipefail

VERIFY=0
[[ ${1:-} == --verify ]] && VERIFY=1

sec() { printf '\n===== %s =====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
run() { # run CMD...: print the command, its output, rc on failure
  printf '$ %s\n' "$*"
  "$@" 2>&1 || printf '[rc=%s]\n' "$?"
}
sh_() { printf '$ %s\n' "$1"; bash -c "$1" 2>&1 || true; }

sec "identity"
run date -u
run uname -a
sh_ 'cat /proc/cmdline'
sh_ 'tr -d "\0" < /proc/device-tree/model; echo'
sh_ 'tr "\0" " " < /proc/device-tree/compatible; echo'
sh_ 'cat /proc/sys/kernel/tainted'
sh_ 'systemctl --version | head -1'
sh_ 'systemctl is-system-running'
sh_ 'systemd-analyze 2>&1 | head -3'
sh_ 'findmnt -no SOURCE,FSTYPE,OPTIONS /'

sec "device tree as the kernel got it (UEFI FDT hand-over)"
sh_ 'ls /proc/device-tree/chosen'
sh_ 'tr "\0" " " < /proc/device-tree/chosen/bootargs 2>/dev/null; echo'
sh_ 'tr -d "\0" < /proc/device-tree/chosen/stdout-path 2>/dev/null; echo'
sh_ 'for n in /proc/device-tree/bus@0/ethernet@2490000 /proc/device-tree/ethernet@2490000; do [ -d $n ] && { echo $n; ls $n | grep -i mac; xxd -p $n/local-mac-address 2>/dev/null; xxd -p $n/mac-address 2>/dev/null; }; done'

sec "kernel log: errors, warnings"
sh_ 'dmesg -l err,crit,alert,emerg'
sh_ 'dmesg -l warn'
sh_ 'dmesg | grep -ciE "BUG|Oops|Call trace|RIP|WARNING:" '
sh_ 'dmesg | grep -iE "efi|runtime services|esrt" | head -30'
sh_ 'dmesg | grep -iE "firmware|xusb|xhci" | head -30'
sh_ 'dmesg | grep -iE "pcie|nvme" | head -40'
sh_ 'dmesg | grep -iE "eqos|stmmac|dwmac|eth0|PHY|marvell" | head -30'
sh_ 'dmesg | grep -iE "bpmp|emc|icc|cpufreq|thermal|tegra-pmc|watchdog" | head -40'
sh_ 'dmesg | grep -iE "simpledrm|efifb|simple-framebuffer|tegra-dc|tegradc|hdmi|host1x|drm" | head -30'
sh_ 'dmesg | grep -iE "tegra-tcu|ttyTCU|console" | head'

sec "systemd"
sh_ 'systemctl --failed --no-legend --no-pager'
sh_ 'systemctl status nv-update-verifier.service systemd-modules-load.service --no-pager -l 2>&1 | head -40'
sh_ 'journalctl -b -p warning --no-pager 2>&1 | head -120'

sec "modules"
sh_ 'lsmod'

sec "network"
sh_ 'ip -br a'
sh_ 'ip -br link'
sh_ 'readlink -f /sys/class/net/eth0/device/driver'
if have ethtool; then sh_ 'ethtool -i eth0'; sh_ 'ethtool eth0 | grep -E "Speed|Duplex|Link detected"'; else echo "ethtool n/a"; fi
sh_ 'cat /sys/class/net/eth0/address /sys/class/net/eth0/addr_assign_type'
sh_ 'ip -s link show eth0 | head -12'

sec "storage"
sh_ 'lsblk -o NAME,SIZE,MODEL,TRAN,FSTYPE,LABEL,PARTUUID,MOUNTPOINT'
if have nvme; then sh_ 'nvme list'; else echo "nvme-cli n/a"; fi
sh_ 'ls /sys/class/nvme'

sec "PCIe / USB"
if have lspci; then sh_ 'lspci -nn'; sh_ 'lspci -vv 2>/dev/null | grep -E "^[0-9a-f]|LnkSta:|LnkCap:" | head -60'
else sh_ 'for d in /sys/bus/pci/devices/*; do echo "$d $(cat $d/vendor $d/device | tr "\n" " ") $(cat $d/current_link_speed $d/current_link_width 2>/dev/null | tr "\n" " ")"; done'; fi
if have lsusb; then sh_ 'lsusb'; sh_ 'lsusb -t'
else sh_ 'for d in /sys/bus/usb/devices/*; do [ -f $d/product ] && echo "$d $(cat $d/idVendor):$(cat $d/idProduct) $(cat $d/product) speed=$(cat $d/speed)"; done'; fi

sec "clocks, EMC, thermal, cpufreq"
sh_ 'mount | grep -c debugfs; ls /sys/kernel/debug 2>&1 | head -3'
sh_ 'grep -E "emc|nvdec|gpu|gpc|pllx|cpu" /sys/kernel/debug/clk/clk_summary 2>&1 | head -40'
sh_ 'ls /sys/kernel/debug/bpmp/debug/clk/emc 2>&1; for f in rate max_rate min_rate mrq_rate_locked; do echo "emc/$f: $(cat /sys/kernel/debug/bpmp/debug/clk/emc/$f 2>&1)"; done'
sh_ 'for z in /sys/class/thermal/thermal_zone*; do echo "$(cat $z/type) $(cat $z/temp 2>&1)"; done'
sh_ 'for h in /sys/class/hwmon/hwmon*; do echo "$h $(cat $h/name) $(ls $h | tr "\n" " ")"; done'
sh_ 'nproc; cat /sys/devices/system/cpu/online'
sh_ 'for c in /sys/devices/system/cpu/cpu[0-9]*; do echo "$(basename $c) $(cat $c/cpufreq/scaling_cur_freq 2>&1) $(cat $c/cpufreq/scaling_governor 2>&1) max=$(cat $c/cpufreq/scaling_max_freq 2>&1)"; done'
sh_ 'free -m'

sec "display / audio / watchdog / rtc"
sh_ 'ls -l /dev/dri 2>&1; ls /sys/class/drm 2>&1; for s in /sys/class/drm/*/status; do echo "$s $(cat $s)"; done'
sh_ 'ls /dev/fb* 2>&1'
sh_ 'cat /proc/asound/cards 2>&1'
sh_ 'ls -l /dev/watchdog* 2>&1; for w in /sys/class/watchdog/*; do echo "$w $(cat $w/identity 2>&1)"; done'
sh_ 'ls /sys/class/rtc; cat /sys/class/rtc/rtc0/name 2>&1'

sec "UEFI variables and boot counter (nvbootctrl)"
sh_ 'ls /sys/firmware/efi 2>&1'
sh_ 'ls /sys/firmware/efi/efivars 2>&1 | head -5'
sh_ 'xxd /sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9 2>&1'
if have nvbootctrl; then
  sh_ 'nvbootctrl get-current-slot'
  sh_ 'nvbootctrl dump-slots-info'
  sh_ 'nvbootctrl -t rootfs dump-slots-info'
  sh_ 'cat /etc/nv_boot_control.conf'
  if ((VERIFY)); then sec "nvbootctrl verify (--verify)"; sh_ 'nvbootctrl verify; echo "rc=$?"'; sh_ 'nvbootctrl dump-slots-info'; sh_ 'xxd /sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9 2>&1'; fi
else echo "nvbootctrl n/a"; fi
sh_ 'ls -l /dev/mem'
sec "end"
