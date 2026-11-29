# shellcheck shell=bash disable=SC2046,SC2154,SC2034
# svc_section.sh - tests of the kernel/journal error classification (SVC-03/04) and of DISP-07's log source (SOURCED by run_tests.sh).
# Purpose: prove that (1) the nvgpu GPU-exception line that cuda-extended CUDX-14 (and any CUDA fault) provokes is a counted WARN, never a FAIL and never hidden,
#   (2) every other nvgpu error line and every unrelated kernel/journal error still FAILs (budget 0), (3) the benign hid-generic "no listeners" line is allowlisted
#   (with a cap), (4) DISP-07 finds the fbcon line in the boot journal when dmesg's ring buffer has rotated it out. Owner: BaseValidation.

echo "== error classification (SVC-03/04) and DISP-07 log source"
SVCM=$OUT/mut-svc
SM='[ 5000.1] nvgpu: 17000000.gv11b   gv11b_gr_intr_record_sm_error_state:2033 [ERR]  sm err state: gpc 0 tpc 0 sm 0 hww_global_esr 32'
svc_prep() { # svc_prep : a fresh copy of the mainline-l4 golden tree in $SVCM (then fx_cmd on it, then svc_run)
  local g=$OUT/golden-mainline-l4
  [[ -d $g ]] || mk_golden mainline-l4 "$g"
  rm -rf "$SVCM"
  cp -a "$g" "$SVCM"
  cp "$g.override.json" "$SVCM.override.json"
  P=mainline-l4 D=$SVCM
  PROFILE=mainline-l4
  export PROFILE
  _profile_vars
}
svc_run() { # svc_run ID WANT-STATUS PATTERN DESCRIPTION : status must be WANT, exit 0, and the detail must contain PATTERN
  local id=$1 want=$2 pat=$3 desc=$4 s d
  run_val mainline-l4 "$SVCM" --only "$id"
  s=$(st_of "$RUN_OUT" "$id"); d=$(detail_of "$RUN_OUT" "$id")
  assert "$desc (${s:-none}: $(cut -c1-140 <<<"$d"))" $([[ $s == "$want" && $d == *"$pat"* && $RUN_RC == 0 ]] && echo 0 || echo 1)
}
svc_run_fail() { # svc_run_fail ID PATTERN DESCRIPTION : FAIL, exit 1 (a blocker), the detail contains PATTERN
  local id=$1 pat=$2 desc=$3 s d
  run_val mainline-l4 "$SVCM" --only "$id"
  s=$(st_of "$RUN_OUT" "$id"); d=$(detail_of "$RUN_OUT" "$id")
  assert "$desc (${s:-none}: $(cut -c1-140 <<<"$d"))" $([[ $s == FAIL && $d == *"$pat"* && $RUN_RC == 1 ]] && echo 0 || echo 1)
}

svc_prep; fx_cmd "dmesg -l err,crit,alert,emerg" "$SM
$SM"
svc_run SVC-03 WARN "2 GPU exception line(s)" "SVC-03: the nvgpu sm-err-state line alone is a WARN with its count, exit 0"
svc_prep; fx_cmd "dmesg -l err,crit,alert,emerg" "$SM
[ 5001.0] nvgpu: 17000000.gv11b gk20a_fifo_error: mmu fault on engine 0"
svc_run_fail SVC-03 "mmu fault" "SVC-03: any OTHER nvgpu error line still FAILs next to the sm-err line"
svc_prep; fx_cmd "dmesg -l err,crit,alert,emerg" "[ 9.9] something new: exploded"
svc_run_fail SVC-03 "something new" "SVC-03: an unrelated kernel error FAILs"
svc_prep; fx_cmd "dmesg -l err,crit,alert,emerg" "$SM
[ 9.9] something new: exploded"
svc_run_fail SVC-03 "something new" "SVC-03: an unrelated kernel error FAILs even beside the expected sm-err line"
svc_prep; fx_cmd "journalctl -b -p err --no-pager -q" "Nov 13 10:00:00 xavier-board kernel: $SM"
svc_run SVC-04 WARN "GPU exception line(s)" "SVC-04: the nvgpu sm-err-state line alone is a WARN, exit 0"
svc_prep; fx_cmd "journalctl -b -p err --no-pager -q" "Nov 13 10:00:00 xavier-board kernel: nvgpu: 17000000.gv11b gk20a_fifo_error: mmu fault on engine 0"
svc_run_fail SVC-04 "mmu fault" "SVC-04: another nvgpu error line FAILs"
svc_prep; fx_cmd "journalctl -b -p err --no-pager -q" "Nov 13 10:00:00 xavier-board kernel: hid-generic 0003:046D:C52B.0004: device has no listeners, quitting"
svc_run SVC-04 PASS "0 unknown" "SVC-04: the benign hid-generic 'no listeners' line is allowlisted"
svc_prep; fx_cmd "journalctl -b -p err --no-pager -q" "$(for i in 1 2 3 4 5; do printf 'Nov 13 10:00:0%s xavier-board kernel: hid-generic 0003:046D:C52B.000%s: device has no listeners, quitting\n' "$i" "$i"; done)"
svc_run_fail SVC-04 "unknown line" "SVC-04: the hid-generic allowance is capped (5 lines exceed it)"
svc_prep; fx_cmd "journalctl -b -p err --no-pager -q" "Nov 13 10:00:00 xavier-board kernel: $SM
Nov 13 10:00:01 xavier-board foo[1]: a brand new error nobody has seen"
svc_run_fail SVC-04 "brand new error" "SVC-04: an unrelated journal error FAILs beside the sm-err line"

# DISP-07: the dmesg ring buffer rotates the boot-time fbcon line out after hours; the boot journal keeps it
FB='[    3.823041] Console: switching to colour frame buffer device 240x67'
svc_prep; fx_cmd "dmesg" "[ 20000.0] nvgpu: lots of newer lines"; fx_cmd "journalctl -k -b --no-pager -q" "Nov 13 09:00:00 xavier-board kernel: $FB"
svc_run DISP-07 PASS "boot journal" "DISP-07: fbcon line rotated out of dmesg but present in the boot journal: PASS"
svc_prep; fx_cmd "dmesg" "$FB"
svc_run DISP-07 PASS "fbcon took" "DISP-07: no journal access, the line is in dmesg: PASS"
svc_prep; fx_cmd "dmesg" "[ 20000.0] nvgpu: lots of newer lines"; fx_cmd "journalctl -k -b --no-pager -q" "Nov 13 09:00:00 xavier-board kernel: unrelated"
svc_run_fail DISP-07 "journalctl -k -b" "DISP-07: the line in neither the journal nor dmesg: FAIL"
rm -rf "$SVCM" "$SVCM.override.json"
