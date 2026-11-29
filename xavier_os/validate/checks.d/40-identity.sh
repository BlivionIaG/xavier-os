# shellcheck shell=bash
# 40-identity.sh - IDENT group: who this machine is (hostname, user, host key, machine-id, sshd, time, locale, no default accounts).
# The user declined ssh hardening (2026-11-11): password auth is a WARN in SEC-05, never a failure here.

chk_IDENT_01() {
  local want f r
  want=$(blr identity.hostname) || return 0
  f=$(rv /etc/hostname) || f=
  r=$(rv /proc/sys/kernel/hostname) || r=
  [[ $f == "$want" ]] && ok "/etc/hostname $f" || bad "/etc/hostname '$f' != $want"
  [[ -z $r || $r == "$want" ]] || bad "running hostname '$r' != $want"
}

chk_IDENT_02() {
  local id like ids
  ids=$(blr identity.os_id) || return 0
  id=$(awk -F= '$1=="ID"{gsub(/"/,"",$2); print $2}' "$R/etc/os-release" 2>/dev/null)
  like=$(awk -F= '$1=="ID_LIKE"{gsub(/"/,"",$2); print $2}' "$R/etc/os-release" 2>/dev/null)
  if word_in "$id" "$ids"; then ok "os-release ID=$id"
  elif word_in arch "$like"; then ok "os-release ID=$id ID_LIKE=$like (an Arch derivative: Omarchy rewrites os-release, report 18 finding 10)"
  else bad "os-release ID='$id' ID_LIKE='$like': not Arch (expected ID in [$ids] or ID_LIKE containing arch)"; fi
  if [[ -e $R/etc/debian_version ]]; then bad "/etc/debian_version exists"; fi
}

chk_IDENT_03() {
  local u uid home
  u=$(blr identity.user) || return 0
  uid=$(awk -F: -v u="$u" '$1==u{print $3}' "$R/etc/passwd" 2>/dev/null)
  home=$(awk -F: -v u="$u" '$1==u{print $6}' "$R/etc/passwd" 2>/dev/null)
  [[ $uid == "$(bl identity.uid)" ]] && ok "user $u uid $uid" || bad "user $u uid '${uid:-missing}' != $(bl identity.uid)"
  [[ -s $R${home:-/home/$u}/.ssh/authorized_keys ]] && ok "authorized_keys present" || bad "$u has no authorized_keys (ssh key login impossible)"
  if grep -rlE "^[[:space:]]*${u}[[:space:]]" "$R"/etc/sudoers.d/ >/dev/null 2>&1 || grep -qE "^[[:space:]]*${u}[[:space:]]" "$R/etc/sudoers" 2>/dev/null; then ok "sudo rule for $u present"
  else bad "no sudoers rule for $u"; fi
  :
}

chk_IDENT_04() {
  local o fp want
  want=$(blr identity.hostkey_fp) || return 0
  XV_ERR=0 xrun o ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub || { na "ssh-keygen not available or key unreadable"; return 0; }
  fp=$(printf '%s\n' "$o" | awk '{print $2; exit}')
  [[ $fp == "$want" ]] && ok "host key $fp" || bad "host key '$fp' != $want (clients will see a changed-host-key warning)"
}

chk_IDENT_05() {
  local m want
  m=$(rv /etc/machine-id) || m=
  [[ $m =~ ^[0-9a-f]{32}$ ]] || { bad "machine-id '$m' is not 32 hex characters (uninitialised?)"; return 0; }
  want=$(bl identity.machine_id) || want=
  if [[ -n $want && $m != "$want" ]]; then warn "machine-id changed: $m != recorded $want (journal and DHCP identity follow it)"; else ok "machine-id $m"; fi
}

chk_IDENT_06() {
  local o l
  xrun o systemctl is-active sshd.service || { [[ $o == "" ]] && na "systemctl not available" || bad "sshd.service is '$o'"; return 0; }
  ok "sshd.service active"
  XV_ERR=0 xrun l ss -H -ltn || { na "ss not available"; return 0; }
  printf '%s\n' "$l" | awk '{n=split($4,a,":"); if (a[n]=="22") f=1} END{exit !f}' && ok "listening on port 22" || bad "no listener on port 22"
}

chk_IDENT_07() {
  local o now floor
  XV_ERR=0 xrun o timedatectl show -p NTPSynchronized || { na "timedatectl not available"; return 0; }
  [[ $(kv_get "$o" NTPSynchronized) == yes ]] && ok "NTP synchronised" || bad "NTPSynchronized=$(kv_get "$o" NTPSynchronized) (clock may be wrong early in the boot, AGENTS.md 0.0.1)"
  XV_ERR=0 xrun now date -u +%s || return 0
  floor=$(bl identity.clock_floor_epoch) || floor=0
  ge "$now" "$floor" && ok "clock sane ($now)" || bad "clock $now is before the floor $floor (RTC/NTP not set)"
}

chk_IDENT_08() {
  local lang norm out
  lang=$(awk -F= '$1=="LANG"{print $2}' "$R/etc/locale.conf" 2>/dev/null)
  [[ -n $lang ]] || { bad "no LANG in /etc/locale.conf"; return 0; }
  norm=${lang,,}; norm=${norm//-/}
  XV_ERR=0 xrun out locale -a
  if [[ -n $out ]]; then
    printf '%s\n' "${out,,}" | sed 's/-//g' | grep -qxF "$norm" && ok "locale $lang generated" || bad "LANG=$lang is not in 'locale -a'"
  else
    na "locale -a not available"
  fi
  [[ -e $R/etc/localtime || -L $R/etc/localtime ]] && ok "timezone link present" || bad "no /etc/localtime"
}

chk_IDENT_09() {
  local rootpw
  ! awk -F: '$1=="alarm"{f=1} END{exit !f}' "$R/etc/passwd" 2>/dev/null || bad "default account 'alarm' exists"
  if [[ -r $R/etc/shadow ]]; then
    rootpw=$(awk -F: '$1=="root"{print $2}' "$R/etc/shadow")
    case $rootpw in
      '' | '!'* | '*'*) ok "root has no usable password" ;;
      *) bad "root has a password hash (rootfs builder removes ALARM's default passwords)" ;;
    esac
  else
    na "/etc/shadow unreadable (needs root)"
  fi
}
