# shellcheck shell=bash
# 10-boot.sh - BST group (tier 2): boot and retry-counter state after a boot, plus the warm-reboot replay row (REB-01, driven by run_on_board.sh).
# The retry counter is read through retry_counter_read.sh ("Option R", report 26: the UNMODIFIED nvbootctrl over synthetic efivars in a private mount
# namespace; no /dev/mem access of ours). Nothing here writes: `nvbootctrl verify` is NOT run.

# retry counter of slot A as one line RETRY_COUNT_A=N (+ the verbatim nvbootctrl output)
bst_retry_read() { bash "$(xv_script retry_counter_read.sh)" --label functional 2>&1; }
# the recent log: kernel ring buffer (cached text; the wrapper exists so a fixture can answer it)
bst_dmesg() { dmesg 2>&1; }
bst_coredumps() { coredumpctl list --no-pager --since "$(uptime -s)" 2>&1; }

# BST-01: the UEFI retry counter is back at its reset value (the last boot was verified)
ft_BST_01() {
  local o rc cnt want
  need_root || return 0
  want=$(bl func.retry_counter_expect) || want=3
  xrun o bst_retry_read; rc=$?
  cnt=$(sed -n 's/^RETRY_COUNT_A=//p' <<<"$o")
  if ((rc != 0)) || [[ -z $cnt ]]; then bad "retry_counter_read.sh failed (rc $rc): ${o:0:200}"; return 0; fi
  info "$(grep -m1 'retry_count' <<<"$o" | tr -s ' ' | cut -c1-160)"
  if [[ $cnt == "$want" ]]; then ok "UEFI retry counter = $cnt (register invalid after nvbootctrl verify = Max: the last boot was verified)"
  else bad "UEFI retry counter = $cnt, expected $want: the last boot was NOT verified; do not reboot (every unverified start spends one of 3; ADR 0003/0013)"; fi
}

# BST-02: nv-update-verifier ran at this boot and succeeded (the unit that resets the counter)
ft_BST_02() {
  local o st res ex nr
  xrun o systemctl show -p ActiveState,SubState,Result,ExecMainStatus,NRestarts nv-update-verifier.service || { na "systemctl not available"; return 0; }
  st=$(kv_get "$o" ActiveState); res=$(kv_get "$o" Result); ex=$(kv_get "$o" ExecMainStatus); nr=$(kv_get "$o" NRestarts)
  [[ $st == active && $res == success && $ex == 0 ]] && ok "nv-update-verifier: ActiveState=$st Result=$res ExecMainStatus=$ex" ||
    bad "nv-update-verifier did not complete: ActiveState='$st' Result='$res' ExecMainStatus='$ex'"
  [[ ${nr:-0} == 0 ]] && ok "no restarts" || bad "nv-update-verifier restarted ${nr}x"
}

# BST-03: the system reached a clean steady state: is-system-running, failed units (known ones allowed), boot time within budget
ft_BST_03() {
  local st failed allowed u un='' fin max
  xrun st systemctl is-system-running
  xrun failed systemctl --failed --no-legend --plain
  allowed=$(bl services.failed_allowed) || allowed=
  # shellcheck disable=SC2013 # unit names have no spaces
  for u in $(awk '{print $1}' <<<"$failed"); do word_in "$u" "$allowed" || un+="$u "; done
  if [[ -z $un ]]; then ok "no unexpected failed unit (is-system-running: ${st:-?}${allowed:+, allowed: $allowed})"; else bad "failed units: $un(is-system-running: ${st:-?})"; fi
  [[ $st == running || $st == degraded ]] || bad "is-system-running is '$st' (starting/stopping/maintenance: the boot did not settle)"
  XV_ERR=0 xrun fin systemctl show -p FinishTimestampMonotonic --value
  max=$(bl kernel.startup_max_s) || max=90
  if [[ $fin =~ ^[0-9]+$ && $fin -gt 0 ]]; then
    awk -v f="$fin" -v m="$max" 'BEGIN { exit !(f / 1000000 <= m) }' && ok "boot finished $(awk -v f="$fin" 'BEGIN { printf "%.1f", f / 1000000 }') s after kernel start (budget $max s)" ||
      bad "boot finished $(awk -v f="$fin" 'BEGIN { printf "%.1f", f / 1000000 }') s after kernel start (budget $max s)"
  else na "no FinishTimestampMonotonic (systemd still starting?)"; fi
}

# BST-04: the logs of this boot are clean: no oops/BUG/call trace/EXT4 or NVMe errors in dmesg, no core dump
ft_BST_04() {
  local d n cd rc hits ere='oops|BUG:|Call trace|kernel panic|Unable to handle|EXT4-fs \((error|warning)|I/O error|nvme[0-9n]*: (I/O .*timeout|controller is down)|nvgpu: .*(fail|error)|tegra-drm.*(fail|error)|drm drm: failed to allocate buffer'
  xrun d bst_dmesg
  # an application-induced GPU exception (a CUDA program that faults on purpose, e.g. the sanitizer negative control of cuda-extended) is logged by nvgpu as
  # gv11b_gr_intr_record_sm_error_state: not a driver failure, so it is not counted here (the CUDA tests judge the program itself)
  hits=$(grep -iE "$ere" <<<"$d" | grep -v 'gv11b_gr_intr_record_sm_error_state' || true)
  n=$(grep -c . <<<"$hits" || true)
  if [[ ${n:-0} == 0 ]]; then ok "dmesg: no oops/BUG/call trace/EXT4 error/NVMe timeout/nvgpu or tegra-drm error"; else bad "dmesg has $n suspicious line(s): $(head -n 3 <<<"$hits" | cut -c1-160 | tr '\n' '|')"; fi
  xrun cd bst_coredumps; rc=$?
  if grep -q 'No coredumps found' <<<"$cd"; then ok "no core dump this boot"
  elif ((rc == 0)) && [[ -n $cd ]]; then bad "core dumps this boot: $(awk 'NR > 1 { print $(NF - 1) }' <<<"$cd" | sed 's#.*/##' | sort | uniq -c | tr -s ' \n' ' ' | cut -c1-160)"
  else na "coredumpctl not available"; fi
}

# REB-01 (kind reboot) has no function here: run_on_board.sh drives N guarded warm reboots from the workstation (l4_cycle.sh) and writes its own JSON.

# cma_free LABEL: CmaFree in MiB (LABEL only names the phase for fixture answers); read after `sync; drop_caches 1`: clean page cache in the CMA pool counts as used (report 31)
cma_free() { sync; echo 1 >/proc/sys/vm/drop_caches 2>/dev/null || true; awk '/^CmaFree:/ { printf "%d\n", $2 / 1024 }' /proc/meminfo; }

# CMA-01 (first test of the run): record CmaFree at session start; the CMA pool must have room for the display (display.cma_min_mib)
ft_CMA_01() {
  local c min
  need_root || return 0
  min=$(bl display.cma_min_mib) || min=128
  xrun c cma_free start
  [[ $c =~ ^[0-9]+$ ]] || { bad "cannot read CmaFree: '$c'"; return 0; }
  printf '%s\n' "$c" >"$(art cma.start)"
  info "CmaFree at session start: $c MiB"
  ((c >= min)) && ok "CmaFree $c MiB at session start (>= $min MiB), recorded for CMA-02" || bad "CmaFree $c MiB at session start < $min MiB: the CMA pool is already exhausted (display allocations fail, see DSP-11); reboot to recover"
}

# CMA-02 (last test of the run): CmaFree has not drifted down since CMA-01 (display modesets, CUDA and containers must give the pool back)
ft_CMA_02() {
  local s c max drift
  need_root || return 0
  max=$(bl display.cma_leak_max_mib) || max=64
  [[ -r $(art cma.start) ]] || { na "no session-start record (CMA-01 did not run in this session)"; return 0; }
  s=$(<"$(art cma.start)")
  xrun c cma_free end
  [[ $c =~ ^[0-9]+$ ]] || { bad "cannot read CmaFree: '$c'"; return 0; }
  drift=$((s - c))
  info "CmaFree $s MiB at start, $c MiB at the end (drift $drift MiB)"
  ((drift <= max)) && ok "no CMA drift: $s -> $c MiB (<= $max MiB lost)" || bad "CMA drift: CmaFree $s -> $c MiB ($drift MiB lost, > $max): something in this session did not give CMA back (check the last tests with the per-test CmaFree in the artifacts)"
}
