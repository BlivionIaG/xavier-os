#!/usr/bin/env bash
# check-config.sh <resolved .config> <fragment>... : every line of every fragment must have landed as requested.
#   CONFIG_X=y      -> must resolve =y
#   CONFIG_X=m      -> =m (or =y: reported as NOTE; Kconfig promoted it)
#   CONFIG_X="str"  -> exact value
#   # CONFIG_X is not set -> must be unset in the result
# Unknown symbols (renamed/removed in this kernel version) resolve as "unset" and FAIL, which is the point.
set -u
cfg=$1; shift; rc=0; notes=0; n=0
for frag in "$@"; do
  while IFS= read -r line; do
    n=$((n+1))
    case $line in
      CONFIG_*=*) sym=${line%%=*}; want=${line#*=} ;;
      "# CONFIG_"*" is not set") sym=${line#\# }; sym=${sym%% *}; want=n ;;
      *) n=$((n-1)); continue ;;
    esac
    got=$(grep -E "^${sym}=" "$cfg" | head -1 | cut -d= -f2-); [ -n "$got" ] || got=n
    if [ "$got" != "$want" ]; then
      if [ "$want" = m ] && [ "$got" = y ]; then echo "NOTE  $sym wanted =m, resolved =y ($(basename "$frag"))"; notes=$((notes+1))
      else echo "FAIL  $sym wanted =$want, resolved =$got ($(basename "$frag"))"; rc=1; fi
    fi
  done < "$frag"
done
inv() { got=$(grep -E "^$1=" "$cfg" | head -1 | cut -d= -f2-); [ -n "$got" ] || got=n
  [ "$got" = "$2" ] || { echo "FAIL  invariant $1 expected =$2, got =$got"; rc=1; }; }
inv CONFIG_IO_STRICT_DEVMEM n   # nvbootctrl / /dev/mem users
inv CONFIG_DEVMEM y
inv CONFIG_EFI_STUB y
inv CONFIG_ARCH_TEGRA_194_SOC y
inv CONFIG_BLK_DEV_NVME y
inv CONFIG_MODULES y
[ $rc -eq 0 ] && echo "check-config: $n requested symbols checked, all landed ($notes promoted m->y)"
exit $rc
