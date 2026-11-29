# shellcheck shell=bash
# 20-uefi.sh - UEFI/RETRY group: the RootfsStatus retry counter that once locked the board out (ADR 0003) and how it behaves per entry.
# Nothing here writes: `nvbootctrl verify` is NOT run (on stock it would write the UEFI variable); the unit that runs it at boot is judged by its result.

_EFI_ROOTFS_STATUS=/sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9

chk_UEFI_01() {
  local o st res ex
  xrun o systemctl show -p ActiveState,SubState,Result,ExecMainStatus nv-update-verifier.service || { na "systemctl not available"; return 0; }
  st=$(kv_get "$o" ActiveState); res=$(kv_get "$o" Result); ex=$(kv_get "$o" ExecMainStatus)
  if [[ $st == active && $res == success && $ex == 0 ]]; then
    ok "nv-update-verifier ran this boot: ActiveState=$st Result=$res ExecMainStatus=$ex"
  else
    bad "nv-update-verifier did not complete: ActiveState='$st' Result='$res' ExecMainStatus='$ex' (the UEFI retry counter is NOT being reset: three such boots lock the board out, ADR 0003)"
  fi
}

chk_UEFI_02() {
  local hex
  need_root || return 0
  if [[ ! -r $R$_EFI_ROOTFS_STATUS ]]; then bad "RootfsStatusSlotA efivar unreadable (efivarfs not mounted or efi=noruntime on a stock entry?)"; return 0; fi
  hex=$(od -An -v -tx1 "$R$_EFI_ROOTFS_STATUS" | tr -d ' \n')
  [[ $hex == 0700000000000000 ]] && ok "RootfsStatusSlotA = 00000000 (efivar $hex)" || bad "RootfsStatusSlotA efivar is '$hex', expected 0700000000000000 (0xFF = unbootable: forces the recovery boot)"
}

chk_UEFI_03() {
  local o rc
  need_root || return 0
  xrun o nvbootctrl dump-slots-info
  rc=$?
  ((rc == 127)) && { na "nvbootctrl not available"; return 0; }
  ((rc == 0)) || bad "nvbootctrl dump-slots-info exit $rc"
  [[ $o == *"Current bootloader slot: A"* ]] || bad "current bootloader slot is not A"
  printf '%s\n' "$o" | grep -Eq 'slot: 0,[[:space:]]+status: normal' || bad "slot 0 is not 'normal'"
  settle "nvbootctrl: slot A current, slot 0 normal"
}

chk_UEFI_04() {
  local o rc n
  need_root || return 0
  cmdline_has efi=noruntime && ok "efi=noruntime on the cmdline" || bad "efi=noruntime missing from the cmdline of a mainline entry (runtime services would be enabled: ADR 0009)"
  n=$(find "$R/sys/firmware/efi/efivars" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
  ((n == 0)) && ok "efivars empty, as expected under efi=noruntime" || bad "efivars has $n entries under efi=noruntime"
  xrun o nvbootctrl dump-slots-info
  rc=$?
  # nvbootctrl prints "read variable BootChainFwCurrent failed" and still exits 0 (measured on L4, 2026-11-12): the output decides, not the exit code
  if ((rc == 127)); then na "nvbootctrl not available"
  elif ((rc != 0)) || grep -Eq 'read variable [A-Za-z]+ failed' <<<"$o"; then ok "nvbootctrl dump-slots-info reads no slot state (exit $rc, no EFI variables under efi=noruntime, report 14 7.3)"
  else bad "nvbootctrl dump-slots-info reads slot state: runtime services unexpectedly reachable"; fi
}

chk_UEFI_05() {
  local o
  [[ -s $R/etc/nv_boot_control.conf ]] || { bad "/etc/nv_boot_control.conf missing"; return 0; }
  grep -q '^TNSPEC' "$R/etc/nv_boot_control.conf" || bad "no TNSPEC in /etc/nv_boot_control.conf"
  xrun o systemctl is-enabled nv-update-verifier.service
  [[ $o == enabled ]] && ok "nv-update-verifier.service enabled, nv_boot_control.conf present" || bad "nv-update-verifier.service is '${o:-?}' (must be enabled on every OS, ADR 0003)"
}

chk_UEFI_06() {
  local o n
  xrun o systemctl show -p NRestarts nv-update-verifier.service || { na "systemctl not available"; return 0; }
  n=$(kv_get "$o" NRestarts)
  [[ $n == 0 ]] && ok "no verifier restarts" || bad "nv-update-verifier restarted ${n:-?} times (nvbootctrl failed before it succeeded)"
}
