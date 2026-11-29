# shellcheck shell=bash
# capture_probe.sh - the READ-ONLY half of capture_baseline.sh: runs ON the board (or on a fixture tree in the tests) and prints `key=value` lines.
# Purpose: collect the values that identify THIS board and that the identity checks of xavier-validate compare against (hostname, login, ssh host key
#   fingerprint, machine-id, root/rescue-key PARTUUID, filesystem UUID, MAC, IP, NVMe model, USB key id, hashes of the boot files, the extlinux default,
#   kernel release, module directories, unsafe-shutdown count). Nothing is written anywhere and nothing is changed: only /proc, /sys, /etc, /dev/disk,
#   extlinux.conf, the public host key and sha256 of boot files are read (the NVMe SMART log and unreadable boot files through `sudo -n`, read-only).
# Never captured: serial numbers (the NVMe model only, no `Serial`), passwords, private keys, the serial-console secret.
# How it runs: capture_baseline.sh concatenates a small preamble (CAP_* variables), lib.sh and this file and sends the text over ssh to `bash -c 'eval "$(cat)"'`
#   (stdin is at EOF by the time any command runs, so no tool can swallow the script). SOURCED, never run by hand.
# Output: `key=value` lines, `# note` lines (what could not be captured and why). Owner: BaseValidation.

cap() { printf '%s=%s\n' "$1" "$2"; }
cap_note() { printf '# %s\n' "$*"; }
cap_trim() { local s=$1; s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}; printf '%s' "$s"; }
# fsuuid_of_dev NAME: filesystem UUID whose /dev/disk/by-uuid link points at NAME
fsuuid_of_dev() {
  local l t
  [[ -n ${1:-} ]] || return 1
  for l in "$R"/dev/disk/by-uuid/*; do
    [[ -e $l || -L $l ]] || continue
    t=$(readlink -- "$l"); [[ ${t##*/} == "$1" ]] && { printf '%s' "${l##*/}"; return 0; }   # the link text ends in the device name (BSD readlink has no -m)
  done
  return 1
}
# sha_priv FILE: sha256 of FILE, through `sudo -n` when the login user cannot read it (read-only)
sha_priv() {
  local s
  s=$(sha_of "$1")
  if [[ -z $s ]] && ((!FIXTURE && EUID != 0)) && [[ -e $1 ]]; then s=$(sudo -n sha256sum -- "$1" 2>/dev/null | cut -d' ' -f1); fi
  printf '%s' "$s"
}

PROFILE=${CAP_PROFILE:-auto}
# the profile the board is really running (kernel release + cmdline + key stamp); a requested --profile that disagrees is reported as the real one, so that the
# workstation refuses to write the values of one boot entry into the file of another
DETECTED=$(detect_profile) || DETECTED=
if [[ $PROFILE == auto ]]; then
  PROFILE=$DETECTED
  [[ -n $PROFILE ]] || cap_note "cannot derive the profile from the kernel release: pass --profile"
elif [[ -n $DETECTED && $DETECTED != "$PROFILE" ]]; then
  cap_note "the board runs $DETECTED, not $PROFILE"
  PROFILE=$DETECTED
fi
[[ -n $PROFILE ]] || exit 0
cap capture.profile "$PROFILE"
cap capture.kernel "$(rv /proc/sys/kernel/osrelease || true)"

# ---- identity ---------------------------------------------------------------------------------------------------------------------
h=$(rv /etc/hostname) || h=$(hostname 2>/dev/null || true)
if [[ -n $h ]]; then cap identity.hostname "$h"; else cap_note "no hostname"; fi
u=${CAP_USER:-}
[[ -n $u ]] || u=$(id -un 2>/dev/null || true)
if [[ -n $u ]] && awk -F: -v u="$u" '$1 == u { f = 1 } END { exit !f }' "$R/etc/passwd" 2>/dev/null; then
  cap identity.user "$u"
  cap identity.uid "$(awk -F: -v u="$u" '$1 == u { print $3; exit }' "$R/etc/passwd")"
else
  cap_note "login user '${u:-?}' is not an account of this system: identity.user not captured (give --user)"
fi
XV_ERR=0 xrun o ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub || o=
fp=$(printf '%s\n' "$o" | awk '{print $2; exit}')
if [[ $fp == SHA256:* ]]; then cap identity.hostkey_fp "$fp"; else cap_note "no ed25519 host key fingerprint (ssh-keygen missing or key unreadable)"; fi
m=$(rv /etc/machine-id) || m=
if [[ $m =~ ^[0-9a-f]{32}$ ]]; then cap identity.machine_id "$m"; else cap_note "machine-id missing or not 32 hex characters"; fi

# ---- boot tree, root, rescue key -----------------------------------------------------------------------------------------------------
B=$R
[[ $PROFILE != rescue ]] || B=$R${XAVIER_APP_ROOT:-/mnt/xavier-nvme-app}
appdev=${CAP_APPDEV:-/dev/nvme0n1p1}; appdev=${appdev#/dev/}
root_info
rdev=${ROOT_SRC##*/}
if [[ $PROFILE == rescue ]]; then
  kd=${rdev:-}
  [[ -z $kd ]] || { cap boot.root_dev "$kd"; k=$(partuuid_of_dev "$kd") && cap boot.key_partuuid "$k"; }
  adev=$appdev
else
  [[ -z ${rdev:-} ]] || cap boot.root_dev "$rdev"
  adev=${rdev:-$appdev}
  kl=$R/dev/disk/by-label/${CAP_KEYLABEL:-ARCH-ROOT}
  if [[ -e $kl || -L $kl ]]; then
    kd=$(readlink -- "$kl"); kd=${kd##*/}
    k=$(partuuid_of_dev "$kd") && cap boot.key_partuuid "$k"
  else
    cap_note "the rescue key (label ${CAP_KEYLABEL:-ARCH-ROOT}) is not plugged in: boot.key_partuuid and usb.key_id not captured"
  fi
fi
cap boot.app_dev "/dev/$adev"
cl=$(cmdline_val root) || cl=
if [[ $PROFILE != rescue && $cl == PARTUUID=* ]]; then ap=${cl#PARTUUID=}; else ap=$(partuuid_of_dev "$adev") || ap=; fi
if [[ -n $ap ]]; then cap boot.app_partuuid "$ap"; else cap_note "no PARTUUID for /dev/$adev (no /dev/disk/by-partuuid link): boot.app_partuuid not captured"; fi
fu=$(fsuuid_of_dev "$adev") || fu=
if [[ -n $fu ]]; then cap boot.fs_uuid "$fu"; else cap_note "no filesystem UUID for /dev/$adev (no /dev/disk/by-uuid link)"; fi

# ---- boot files, extlinux, kernel -------------------------------------------------------------------------------------------------------
if [[ -f $B/boot/extlinux/extlinux.conf ]]; then
  d=$(ext_default "$B/boot/extlinux/extlinux.conf") || d=
  [[ -z $d ]] || cap boot.default "$d"
  known=${CAP_KNOWN:-}
  for l in $(ext_labels "$B/boot/extlinux/extlinux.conf"); do word_in "$l" "$known" || known+=" $l"; done
  known=$(cap_trim "$known")
  [[ -z $known ]] || cap boot.known_labels "$known"
else
  cap_note "no $B/boot/extlinux/extlinux.conf (on the rescue key mount the NVMe APP read-only at ${XAVIER_APP_ROOT:-/mnt/xavier-nvme-app})"
fi
s=$(sha_priv "$B/boot/Image"); [[ -z $s ]] || cap boot.stock_image_sha256 "$s"
s=$(sha_priv "$B/boot/initrd"); [[ -z $s ]] || cap boot.stock_initrd_sha256 "$s"
if [[ -n ${CAP_MLIMG:-} ]]; then s=$(sha_priv "$B$CAP_MLIMG"); [[ -z $s ]] || cap boot.mainline_image_sha256 "$s"; fi
if [[ -n ${CAP_MLDTB:-} ]]; then s=$(sha_priv "$B$CAP_MLDTB"); [[ -z $s ]] || cap boot.mainline_dtb_sha256 "$s"; fi
kr=$(rv /proc/sys/kernel/osrelease) || kr=
[[ -z $kr ]] || cap kernel.release "$kr"
mods=
for d in "$R"/usr/lib/modules/*/; do [[ -d $d ]] && { d=${d%/}; mods+="${d##*/} "; }; done
mods=$(cap_trim "$mods")
[[ -z $mods ]] || cap kernel.modules_dirs "$mods"

# ---- network, storage, USB key ------------------------------------------------------------------------------------------------------------
ifc=${CAP_IFACE:-eth0}
a=$(rv "/sys/class/net/$ifc/address") || a=
if [[ -n $a ]]; then cap net.mac "$a"; else cap_note "no /sys/class/net/$ifc/address"; fi
XV_ERR=0 xrun o ip -4 -o addr show dev "$ifc" || o=
ip=$(printf '%s\n' "$o" | awk '{for (i = 1; i <= NF; i++) if ($i == "inet") { sub(/\/.*/, "", $(i + 1)); print $(i + 1); exit }}')
if [[ -n $ip ]]; then cap net.ip "$ip"; else cap_note "no IPv4 address on $ifc"; fi
nm=$(rv /sys/class/nvme/nvme0/model) || nm=
nm=$(cap_trim "$nm")
if [[ -n $nm ]]; then cap nvme.model_contains "$nm"; else cap_note "no NVMe model (/sys/class/nvme/nvme0)"; fi
if ((FIXTURE || EUID == 0)); then smart=(nvme smart-log /dev/nvme0); else smart=(sudo -n nvme smart-log /dev/nvme0); fi
if XV_ERR=0 xrun o "${smart[@]}"; then
  us=$(printf '%s\n' "$o" | awk -F: '$1 ~ /^unsafe_shutdowns/ { gsub(/[^0-9]/, "", $2); print $2; exit }')
  [[ -z $us ]] || cap nvme.unsafe_shutdowns_seen "$us"
else
  cap_note "NVMe SMART log not readable (needs nvme-cli and root): nvme.unsafe_shutdowns_seen not captured"
fi
if [[ -n ${kd:-} && -e $R/sys/class/block/$kd ]]; then
  p=$(readlink -f -- "$R/sys/class/block/$kd")
  while [[ -n $p && $p != / ]]; do
    if [[ -r $p/idVendor && -r $p/idProduct ]]; then cap usb.key_id "$(<"$p/idVendor"):$(<"$p/idProduct")"; break; fi
    p=${p%/*}
  done
fi
exit 0
