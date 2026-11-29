# shellcheck shell=bash
# 92-security.sh - SEC group: hardening items of report 12 as WARNs (kernel sysctls, ssh, firewall, device nodes, groups, CVE hooks).
# These are all WARN: a deviation records the current exposure, it does not stop a release. The user declined ssh hardening on 2026-11-11.

_sysctl() { rv "/proc/sys/${1//.//}"; }

chk_SEC_01() {
  local v min
  v=$(_sysctl kernel.kptr_restrict) || { na "no kptr_restrict"; return 0; }
  min=$(bl sec.kptr_restrict_min) || min=1
  ge "$v" "$min" && ok "kptr_restrict=$v" || bad "kptr_restrict=$v (< $min; report 12 6.2 wants 2)"
}

chk_SEC_02() {
  local v
  v=$(_sysctl kernel.dmesg_restrict) || { na "no dmesg_restrict"; return 0; }
  [[ $v == 1 ]] && ok "dmesg_restrict=1" || bad "dmesg_restrict=$v (unprivileged users can read the kernel log)"
}

chk_SEC_03() {
  local v min
  v=$(_sysctl kernel.unprivileged_bpf_disabled) || { na "no unprivileged_bpf_disabled (BPF syscall off)"; return 0; }
  min=$(bl sec.unprivileged_bpf_min) || min=1
  ge "$v" "$min" && ok "unprivileged_bpf_disabled=$v" || bad "unprivileged_bpf_disabled=$v (report 12 wants 2)"
}

chk_SEC_04() {
  local v
  v=$(_sysctl user.max_user_namespaces) || { na "no max_user_namespaces"; return 0; }
  ((v > 0)) && ok "user namespaces enabled ($v): needed by the browser sandbox and podman; restrict per service with RestrictNamespaces=" || bad "user namespaces disabled: breaks browser sandboxing and podman"
}

chk_SEC_05() {
  local o pw root
  need_root || return 0
  XV_ERR=0 xrun o sshd -T
  (($? == 127)) && { na "sshd not installed"; return 0; }
  pw=$(printf '%s\n' "$o" | awk '$1=="passwordauthentication"{print $2; exit}')
  root=$(printf '%s\n' "$o" | awk '$1=="permitrootlogin"{print $2; exit}')
  [[ $pw == no ]] && ok "PasswordAuthentication no" || warn "sshd PasswordAuthentication $pw: accepted known risk (user declined hardening 2026-11-11; plan: report 12 6.4)"
  [[ $root != yes ]] && ok "PermitRootLogin $root" || warn "sshd PermitRootLogin yes"
}

chk_SEC_06() {
  local o rc
  XV_ERR=0 xrun o ufw status
  rc=$?
  if [[ $rc -eq 0 && $o == "Status: active"* ]]; then
    # Omarchy's firewall.sh allows no ssh; enable_ufw.sh adds `ufw allow 22/tcp` (comment xavier-ssh) first. An active ufw without it locks ssh out.
    if printf '%s\n' "$o" | grep -qE '^22(/tcp)?[[:space:]]+ALLOW'; then ok "ufw active, 22/tcp allowed (default deny incoming)"; else bad "ufw is ACTIVE without an allow rule for 22/tcp: ssh is (or will be) locked out; run enable_ufw.sh rollback or 'ufw allow 22/tcp'"; fi
    return 0
  fi
  XV_ERR=0 xrun o nft list ruleset
  rc=$?
  if [[ $rc -eq 0 ]] && printf '%s\n' "$o" | grep -q 'chain'; then ok "nftables ruleset present"; return 0; fi
  warn "no firewall active (ufw inactive, empty nftables): LAN-exposed services are reachable; enable it with xavier_os/scripts/omarchy/enable_ufw.sh apply (ssh stays allowed)"
}

chk_SEC_07() {
  local rules=$ALLOW_DIR/world-writable-dev.allow n p cls re risk='' unk='' f
  local findexpr=(-not -type d -not -type l -not -type s -perm -0002)
  ((FIXTURE)) || findexpr=(-type c -perm -0002)
  while IFS= read -r n; do
    [[ -n $n ]] || continue
    n=${n#"$R"}
    cls=unknown
    while IFS=$'\t' read -r p c re _; do
      [[ -z $p || $p == \#* ]] && continue
      prof_match "$p" "$PROFILE" || continue
      if [[ $n =~ $re ]]; then cls=$c; break; fi
    done <"$rules"
    case $cls in ok) ;; risk) risk+="$n " ;; *) unk+="$n " ;; esac
  done < <(find "$R/dev" -xdev "${findexpr[@]}" 2>/dev/null | sort)
  f=
  [[ -z $risk ]] || f+="accepted-risk nodes (report 12 6.1): $risk"
  [[ -z $unk ]] || f+="unknown world-writable nodes: $unk"
  [[ -z $f ]] && ok "only standard world-writable pseudo devices" || warn "$f"
}

chk_SEC_08() {
  local o u g
  u=$(blr identity.user) || return 0
  XV_ERR=0 xrun o id -nG "$u" || { na "id failed for $u"; return 0; }
  word_in video "$o" && ok "$u in video (DRM/GPU access)" || bad "$u is not in group video"
  word_in docker "$o" && bad "$u is in group docker (root equivalent)"
  g=$o
  info "groups of $u: $g"
}

chk_SEC_09() {
  local f found=
  for f in /usr/bin/arch-audit /etc/systemd/system/xavier-security-update.timer /usr/lib/systemd/system/xavier-security-update.timer /usr/local/bin/xavier-cve-watch; do have_path "$f" && found+="$f "; done
  compgen -G "$R/etc/pacman.d/hooks/*cve*" >/dev/null && found+="pacman-hook "
  [[ -n $found ]] && ok "CVE-watch present: $found" || bad "no CVE-watch hook installed (report 12 6.5/6.6: arch-audit, xavier-security-update.timer: not implemented yet)"
}

chk_SEC_10() {
  local v
  v=$(_sysctl kernel.yama.ptrace_scope) && { ge "$v" "$(bl sec.ptrace_scope_min)" && ok "ptrace_scope=$v" || bad "ptrace_scope=$v"; } || bad "no yama ptrace_scope (YAMA not built/enabled)"
  v=$(_sysctl kernel.sysrq) && { [[ $v != 1 ]] && ok "sysrq=$v" || bad "sysrq=1 (L4T default: every SysRq function is open; report 12 wants 176)"; }
  v=$(_sysctl kernel.perf_event_paranoid) && { ge "$v" "$(bl sec.perf_event_paranoid_min)" && ok "perf_event_paranoid=$v" || bad "perf_event_paranoid=$v (< $(bl sec.perf_event_paranoid_min))"; }
  v=$(_sysctl fs.protected_symlinks) && { [[ $v == 1 ]] && ok "protected_symlinks=1" || bad "protected_symlinks=$v"; }
  v=$(_sysctl fs.protected_hardlinks) && { [[ $v == 1 ]] && ok "protected_hardlinks=1" || bad "protected_hardlinks=$v"; }
  have_path /etc/sysctl.d/90-xavier-hardening.conf && ok "/etc/sysctl.d/90-xavier-hardening.conf installed" || bad "/etc/sysctl.d/90-xavier-hardening.conf not installed (report 12 6.2 is not applied)"
}

chk_SEC_11() {
  local u
  u=$(blr identity.user) || return 0
  if grep -rqE "^[[:space:]]*${u}[[:space:]].*NOPASSWD" "$R"/etc/sudoers.d/ "$R/etc/sudoers" 2>/dev/null; then
    warn "NOPASSWD sudo for $u: accepted known risk (user grant 2026-08-05, needed for unattended agent work)"
  else
    ok "no NOPASSWD sudo for $u"
  fi
}
