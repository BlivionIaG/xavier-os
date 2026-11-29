# shellcheck shell=bash
# 90-services.sh - SVC group: failed units, system state, kernel/journal error budgets with allowlists/journal.allow, required units, core dumps.

# failed_units VAR: failed system units minus the profile's allowed ones (baseline services.failed_allowed)
_failed_units() {
  local o allowed u out=
  XV_ERR=0 xrun o systemctl --failed --no-legend --plain || { (($? == 127)) && return 127; }
  allowed=$(bl services.failed_allowed) || allowed=
  while read -r u _; do
    [[ -n $u ]] || continue
    word_in "$u" "$allowed" || out+="$u "
  done <<<"$o"
  printf -v "$1" '%s' "$out"
}

chk_SVC_01() {
  local f
  _failed_units f || { na "systemctl not available"; return 0; }
  [[ -z $f ]] && ok "no failed units (allowed on this entry: $(bl services.failed_allowed || echo none))" || bad "failed units: $f"
}

chk_SVC_02() {
  local s f
  XV_ERR=0 xrun s systemctl is-system-running
  (($? == 127)) && { na "systemctl not available"; return 0; }
  _failed_units f || f=
  case $s in
    running) ok "system is running" ;;
    degraded) [[ -z $f ]] && ok "system degraded only by allowlisted units" || bad "system is degraded; unexplained failed units: $f" ;;
    *) bad "system state '$s'" ;;
  esac
}

# nvgpu logs every GPU exception at [ERR]: the planted out-of-bounds kernel of cuda-extended CUDX-14 (compute-sanitizer) and any user CUDA fault produce
# `gv11b_gr_intr_record_sm_error_state ... sm err state ... hww_global_esr N`. That is EXPECTED after such runs, so it is a counted WARN, not a FAIL and not
# silently ignored. Every OTHER nvgpu error line stays an unknown line (budget 0).
_GPU_EXC_RE='gv11b_gr_intr_record_sm_error_state'
# _budget NAME TEXT MAXUNKNOWN: filter TEXT through the journal allowlist; record ok/bad (and a WARN for the expected nvgpu GPU-exception lines)
_budget() {
  local unk n max=$3 text g
  text=$(printf '%s\n' "$2" | grep -v '^[[:space:]]*$' | grep -v '^-- ' || true)
  g=$(printf '%s\n' "$text" | grep -c -E "$_GPU_EXC_RE" || true)
  text=$(printf '%s\n' "$text" | grep -v -E "$_GPU_EXC_RE" || true)
  unk=$(printf '%s\n' "$text" | grep -v '^$' | allow_filter "$ALLOW_DIR/journal.allow")
  n=$(printf '%s\n' "$unk" | grep -c . || true)
  if ((n <= max)); then ok "$1: $n unknown line(s) (budget $max), allowlisted known messages ignored"
  else bad "$1: $n unknown line(s) (budget $max): $(printf '%s\n' "$unk" | head -3 | cut -c1-200 | tr '\n' '|')"; fi
  ((g == 0)) || warn "$1: $g GPU exception line(s) logged by nvgpu (sm err state): expected after sanitizer/CUDA faults; check it is not from an application you care about"
}

chk_SVC_03() {
  local d
  need_root || return 0
  XV_ERR=0 xcache d dmesg -l err,crit,alert,emerg || { na "dmesg unreadable"; return 0; }
  _budget "kernel err" "$d" 0
}

chk_SVC_04() {
  local j
  need_root || return 0
  XV_ERR=0 xcache j journalctl -b -p err --no-pager -q || { na "journalctl unreadable"; return 0; }
  _budget "journal err" "$j" "$(bl journal.max_unknown_err || echo 0)"
}

chk_SVC_05() {
  local j
  need_root || return 0
  XV_ERR=0 xcache j journalctl -b -p warning --no-pager -q || { na "journalctl unreadable"; return 0; }
  _budget "journal warning" "$j" "$(bl journal.max_unknown_warn || echo 0)"
}

chk_SVC_06() {
  local u alt a o ok_alt units
  units="$(bl services.base) $(bl services.extra || true)"
  for u in $units; do
    ok_alt=0
    local IFS='|'
    for a in $u; do
      IFS=$' \t\n'
      XV_ERR=0 xrun o systemctl is-active "$a"
      (($? == 127)) && { na "systemctl not available"; return 0; }
      [[ $o == active ]] && { ok_alt=1; alt=$a; break; }
      IFS='|'
    done
    IFS=$' \t\n'
    ((ok_alt)) && ok "$alt active" || bad "none of [$u] is active"
  done
}

chk_SVC_07() {
  local o rc up now bstr n
  XV_ERR=0 xrun o coredumpctl list --no-pager
  rc=$?
  case $rc in
    127) na "coredumpctl not installed"; return 0 ;;
    1) ok "no core dumps (coredumpctl: none found)"; return 0 ;;
    0) ;;
    *) bad "coredumpctl failed (rc $rc): $o"; return 0 ;;
  esac
  # coredumpctl has no -b here: the list is all-time, rows start with "Day YYYY-MM-DD HH:MM:SS TZ"; keep the rows of this boot (all rows in a fixture)
  o=$(printf '%s\n' "$o" | awk '$2 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/')
  up=$(rv /proc/uptime) || up=
  if ((!FIXTURE)) && [[ -n $up ]]; then
    now=$(date +%s)
    bstr=$(date -d "@$((now - ${up%%.*}))" '+%F %T' 2>/dev/null) || bstr=
    [[ -z $bstr ]] || o=$(printf '%s\n' "$o" | awk -v b="$bstr" '($2 " " $3) >= b')
  fi
  n=$(printf '%s\n' "$o" | grep -c . || true)
  ((n == 0)) && ok "no core dumps this boot" || bad "$n core dump(s) this boot: $(printf '%s\n' "$o" | tail -2 | awk '{print $2, $3, $(NF-1), $NF}' | tr '\n' ';')"
}
