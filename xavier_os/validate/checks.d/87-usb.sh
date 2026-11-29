# shellcheck shell=bash
# 87-usb.sh - USB group: xHCI root hubs, HID presence, device mode (UDC), enumeration errors.

chk_USB_01() {
  local h v p s
  for h in usb1 usb2; do
    v=$(rv /sys/bus/usb/devices/$h/idVendor) || { bad "no /sys/bus/usb/devices/$h (xHCI root hub missing)"; continue; }
    p=$(rv /sys/bus/usb/devices/$h/product) || p=
    s=$(rv /sys/bus/usb/devices/$h/speed) || s=0
    [[ $v == 1d6b && $p == *xHCI* ]] || bad "$h is '$v $p', expected a Linux Foundation xHCI Host Controller"
    case $h in
      usb1) [[ $s == 480 ]] || bad "usb1 speed $s != 480" ;;
      usb2) ge "$s" 5000 || bad "usb2 speed $s < 5000" ;;
    esac
  done
  settle "xHCI root hubs usb1 (480) and usb2 (SuperSpeed)"
}

chk_USB_02() {
  local i kb mo
  i=$(rf /proc/bus/input/devices) || { bad "no /proc/bus/input/devices"; return 0; }
  kb=$(printf '%s\n' "$i" | grep -c '^H: Handlers=.*kbd' || true)
  mo=$(printf '%s\n' "$i" | grep -c '^H: Handlers=.*mouse' || true)
  ((kb > 0)) && ok "keyboard handler present" || bad "no keyboard (kbd handler)"
  ((mo > 0)) && ok "mouse handler present" || bad "no mouse"
}

chk_USB_03() {
  local u
  u=$(find "$R/sys/class/udc" -mindepth 1 -maxdepth 1 2>/dev/null | head -n1)
  [[ -n $u ]] && ok "UDC ${u##*/} registered (USB device mode possible)" || bad "no UDC in /sys/class/udc (tegra-xudc not bound: USB device mode / recovery gadget unavailable)"
}

chk_USB_04() {
  local d n
  need_root || return 0
  xcache d dmesg || { na "dmesg unreadable"; return 0; }
  n=$(count_matches "$d" 'unable to enumerate|device descriptor read.*error|Cannot enable|xhci.*(died|dead|error)|disabled by hub')
  ((n == 0)) && ok "no USB enumeration errors in dmesg" || bad "$n USB error lines: $(printf '%s\n' "$d" | grep -E 'unable to enumerate|descriptor read|xhci' | head -2 | tr '\n' ' ')"
}
