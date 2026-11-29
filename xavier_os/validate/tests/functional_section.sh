# shellcheck shell=bash
# shellcheck disable=SC2319,SC2153 # `[[ cond ]]; assert "msg" $?` is the house style of run_tests.sh; PROFILES comes from run_tests.sh
# functional_section.sh - section 6 of run_tests.sh (tier 2, functional): SOURCED by run_tests.sh, uses its helpers (assert, t_ok, t_bad, st_of, detail_of,
# OUT, VAL, PROFILES, ONLY_ID) and fixtures_func.sh (mk_golden_func, mutate_func, ff_sweep_with, FF_LAN_URL, FF_TAB).
# Purpose: prove every functional test passes on a healthy golden tree and goes FAIL/WARN when its one fixture answer is broken, and that the tier 2 runner
#   mechanics (watchdog timeout, cleanup after a kill, flaky downgrade, --deep gate, --dry-run, --cleanup) behave. Fast: no sleeps on a fixture tree.
# Owner: ReplayTests.

echo "== functional tier (tier 2)"
FCAT=$VAL/functional/catalogue.tsv
awk -F'\t' '/^#/ || $1 == "id" { next } {
    if (NF != 10) { print $1 ": " NF " fields"; bad = 1 }
    if (seen[$1]++) { print "duplicate id " $1; bad = 1 }
    if ($4 != "blocker" && $4 != "warn") { print $1 ": severity " $4; bad = 1 }
    if ($5 !~ /^(func|mut|reboot|manual|planned)$/) { print $1 ": kind " $5; bad = 1 }
    if ($9 !~ /^[0-9]+$/) { print $1 ": timeout " $9; bad = 1 }
    if (($5 == "func" || $5 == "mut") && $9 + 0 < 10) { print $1 ": timeout " $9 " too small"; bad = 1 }
    if ($3 == "" || $10 == "") { print $1 ": empty profiles/flags"; bad = 1 }
  } END { exit bad }' "$FCAT" >"$OUT/fcat.err" 2>&1
assert "functional/catalogue.tsv well-formed: $(tr '\n' ' ' <"$OUT/fcat.err")" $?
miss=''
while IFS=$'\t' read -r id _ _ _ kind _; do
  [[ $id == id || $id == \#* ]] && continue
  [[ $kind == func || $kind == mut ]] || continue
  grep -qE "^ft_${id//-/_}\(\)" "$VAL"/functional/tests.d/*.sh || miss+="$id "
done <"$FCAT"
rc=0; [[ -z $miss ]] || rc=1; assert "every func/mut functional ID has an ft_ function (missing: $miss)" $rc
extra=''
while read -r fn; do
  id=${fn#ft_}; id="${id%%_*}-${id#*_}"
  grep -q "^$id	" "$FCAT" || extra+="$id "
done < <(grep -hoE '^ft_[A-Z]+_[0-9]+' "$VAL"/functional/tests.d/*.sh)
rc=0; [[ -z $extra ]] || rc=1; assert "no ft_ function without a functional catalogue row (extra: $extra)" $rc

run_valf() { # run_valf PROFILE DIR [args...]: tier 2 on a fixture tree (--deep so the opt-in tests run too; output in $RUN_OUT, exit code in $RUN_RC)
  local p=$1 d=$2; shift 2
  XAVIER_VALIDATE_ROOT=$d XAVIER_VALIDATE_BASELINE_OVERRIDE=$d.override.json XAVIER_LOCK_DIR=/lock \
    "$VAL/xavier-validate" --tier functional --profile "$p" --deep --with-modesets --lan-url "$FF_LAN_URL" "$@" >"$OUT/run.out" 2>"$OUT/stderr.last"
  RUN_RC=$?
  RUN_OUT=$(<"$OUT/run.out")
}
FPROFILES=''
for p in primary mainline-l4; do word_in "$p" "$PROFILES" && FPROFILES+="$p "; done
declare -A FMUT_OK
f_unmut=''
for p in $FPROFILES; do
  echo "== functional golden $p"
  g=$OUT/fgolden-$p
  mk_golden_func "$p" "$g"
  run_valf "$p" "$g"; out=$RUN_OUT
  assert "$p functional golden: exit code 0 (got $RUN_RC)" "$RUN_RC"
  applicable=''
  while read -r st id _; do
    [[ $st =~ ^(PASS|FAIL|WARN|SKIP|ERROR)$ ]] || continue
    applicable+="$id "
    kind=$(awk -F'\t' -v i="$id" '$1 == i { print $5 }' "$FCAT")
    if [[ $st == PASS ]]; then t_ok
    elif [[ $st == SKIP && $kind =~ ^(manual|reboot)$ ]]; then t_ok
    else t_bad "$p functional golden: $id is $st: $(detail_of "$out" "$id")"; fi
  done <<<"$out"
  echo "   $(tail -n1 <<<"$out")"
  echo "== functional mutations $p"
  for id in $applicable; do
    [[ -z $ONLY_ID || $ONLY_ID == "$id" ]] || continue
    m=$OUT/fmut-$p
    rm -rf "$m" "$m.override.json"; cp -a "$g" "$m"; cp "$g.override.json" "$m.override.json"
    mutate_func "$id" "$p" "$m"; mrc=$?
    if ((mrc == 3)); then
      kind=$(awk -F'\t' -v i="$id" '$1 == i { print $5 }' "$FCAT")
      [[ $kind =~ ^(manual|reboot)$ ]] || f_unmut+="$p/$id "
      continue
    fi
    ((mrc == 0)) || { t_bad "$p/$id functional mutation function failed rc=$mrc"; continue; }
    only=$id; [[ $id == CMA-02 ]] && only=CMA-01,CMA-02 # CMA-02 compares with the start value recorded by CMA-01
    run_valf "$p" "$m" --only "$only"; mout=$RUN_OUT
    s=$(st_of "$mout" "$id")
    if [[ $s == FAIL || $s == WARN ]]; then t_ok; FMUT_OK[$id]+="$p "
    else t_bad "$p/$id functional mutation not detected: status '${s:-none}' $(detail_of "$mout" "$id")"; fi
  done
done
echo "== functional coverage: tests without a failing fixture (should be none): ${f_unmut:-none}"
rc=0; [[ -z $f_unmut ]] || rc=1; assert "every functional test has a mutation (missing: $f_unmut)" $rc

# ---- runner behaviour of tier 2 -------------------------------------------------------------------------------------------------
echo "== functional runner behaviour"
fp=${FPROFILES%% *}
word_in mainline-l4 "$FPROFILES" && fp=mainline-l4
if [[ -n $fp ]]; then
  g=$OUT/fgolden-$fp
  "$VAL/xavier-validate" --tier functional --list --profile all >"$OUT/flist.out" 2>&1; assert "--tier functional --list exits 0" $?
  [[ $(wc -l <"$OUT/flist.out") -ge 60 ]]; assert "--tier functional --list prints the functional catalogue ($(wc -l <"$OUT/flist.out") lines)" $?
  "$VAL/xavier-validate" --tier functional --list --md --profile all >"$OUT/flist.md" 2>&1; grep -q '^| ID | Profiles | Sev | Kind | Timeout' "$OUT/flist.md"; assert "--tier functional --list --md prints the tier 2 table" $?
  "$VAL/xavier-validate" --tier bogus >/dev/null 2>&1; assert "unknown tier exits 2 (got $?)" $(($? == 2 ? 0 : 1))
  "$VAL/xavier-validate" --profile "$fp" --cleanup >/dev/null 2>&1; assert "--cleanup on tier 1 exits 2 (got $?)" $(($? == 2 ? 0 : 1))
  # --dry-run: lists and executes nothing (no JSON is written either)
  rm -f "$OUT/dry.json"
  XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json "$VAL/xavier-validate" --tier functional --profile "$fp" --dry-run --json "$OUT/dry.json" >"$OUT/dry.out" 2>&1
  rc=$?; assert "--dry-run exits 0 (got $rc)" "$rc"
  grep -q '^RUN   BST-01 ' "$OUT/dry.out" && grep -q '^SKIP  MAN-01 .*manual' "$OUT/dry.out" && grep -q '^SKIP  DSK-09 .*--deep' "$OUT/dry.out" && grep -q '^SKIP  REB-01 .*with-reboots' "$OUT/dry.out"
  assert "--dry-run lists runnable tests and the manual/deep/reboot gates" $?
  [[ ! -e $OUT/dry.json ]]; assert "--dry-run writes no JSON" $?
  # the --deep gate, --only by group, JSON with tier and durations
  XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json XAVIER_LOCK_DIR=/lock "$VAL/xavier-validate" --tier functional --profile "$fp" --only DSK-09,DSK-01 >"$OUT/nodeep.out" 2>&1
  nd=$(<"$OUT/nodeep.out")
  [[ $(st_of "$nd" DSK-09) == SKIP && $(st_of "$nd" DSK-01) == PASS ]]; assert "DSK-09 is SKIP without --deep, DSK-01 still PASS" $?
  run_valf "$fp" "$g" --only BST --json "$OUT/f.json"
  if command -v jq >/dev/null; then
    jq -e '.tier == 2 and .summary.fail == 0 and (.results | length) == 4 and (.results[0] | has("duration_s") and has("flags")) and (.artifacts | length) > 0' "$OUT/f.json" >/dev/null; assert "tier 2 JSON: tier 2, 4 BST results with duration_s/flags, artifacts dir" $?
  fi
  # a flaky desktop id is a WARN, never a FAIL (golden K group + a FAIL on K11)
  m=$OUT/fmut-flaky; rm -rf "$m" "$m.override.json"; cp -a "$g" "$m"; cp "$g.override.json" "$m.override.json"
  D=$m ff_sweep_with K "K11${FF_TAB}FAIL${FF_TAB}layer omarchy-menu not mapped"
  run_valf "$fp" "$m" --only DSK-02
  [[ $(st_of "$RUN_OUT" DSK-02) == WARN && $RUN_RC == 0 && $(detail_of "$RUN_OUT" DSK-02) == *K11* ]]; assert "a flaky sweep id (K11) FAIL is a WARN naming the id, exit 0 (rc $RUN_RC)" $?
  # the modeset tests are opt-in; with CMA exhausted before the step the test refuses to attempt it, a leak after the cycle fails it
  XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json "$VAL/xavier-validate" --tier functional --profile "$fp" --only DSP-04 >"$OUT/nomodeset.out" 2>&1
  [[ $(st_of "$(<"$OUT/nomodeset.out")" DSP-04) == SKIP || $fp == primary ]]; assert "DSP-04 is SKIP without --with-modesets" $?
  if [[ $fp == mainline-l4 || -d $OUT/fgolden-mainline-l4 ]]; then
    g4=$OUT/fgolden-mainline-l4
    m=$OUT/fmut-cma; rm -rf "$m" "$m.override.json"; cp -a "$g4" "$m"; cp "$g4.override.json" "$m.override.json"
    D=$m ff_set "dsp_cma before-3840x2160@30" "20"
    run_valf mainline-l4 "$m" --only DSP-04
    [[ $(st_of "$RUN_OUT" DSP-04) == FAIL && $(detail_of "$RUN_OUT" DSP-04) == *"not attempted"* ]]; assert "DSP-04 refuses to modeset when CmaFree < display.cma_min_mib: $(detail_of "$RUN_OUT" DSP-04)" $?
    rm -rf "$m"; cp -a "$g4" "$m"
    D=$m ff_set "dsp_cma after-3840x2160@60" "50"
    run_valf mainline-l4 "$m" --only DSP-05
    [[ $(st_of "$RUN_OUT" DSP-05) == FAIL && $(detail_of "$RUN_OUT" DSP-05) == *"CMA fell below"* ]]; assert "DSP-05 stops and restores when CMA falls below the minimum with the mode active: $(detail_of "$RUN_OUT" DSP-05)" $?
    rm -rf "$m"; cp -a "$g4" "$m"
    D=$m ff_set "dsp_cma restored-1920x1080@60" "200"
    run_valf mainline-l4 "$m" --only DSP-03
    [[ $(st_of "$RUN_OUT" DSP-03) == FAIL && $(detail_of "$RUN_OUT" DSP-03) == *"CMA leak"* ]]; assert "DSP-03 detects a CMA leak after the cycle: $(detail_of "$RUN_OUT" DSP-03)" $?
    rm -rf "$m" "$m.override.json"
  fi

  # mechanics with injected tests: watchdog, cleanup after a kill, order of cleanups, failing cleanup, flaky flag, --deep gate, --cleanup hooks
  tmpv=$OUT/val-func-copy; rm -rf "$tmpv"; cp -a "$VAL" "$tmpv"; rm -rf "$tmpv/tests" "$tmpv"/functional/tests.d/[0-9]*.sh
  MECH_DIR=$OUT/mech; export MECH_DIR; rm -rf "$MECH_DIR"; mkdir -p "$MECH_DIR"
  cat >"$tmpv/functional/tests.d/99-mech.sh" <<'EOF'
ft_MECH_01() { defer "touch $MECH_DIR/m1"; sleep 30; ok "unreachable"; }
ft_MECH_02() { defer "echo A >>$MECH_DIR/order"; defer "echo B >>$MECH_DIR/order"; ok "done"; }
ft_MECH_03() { bad "boom"; }
ft_MECH_04() { ok "deep ran"; }
ft_MECH_05() { sleep 30; ok "unreachable"; }
ft_MECH_06() { defer "false"; ok "fine"; }
cln_MECH() { touch "$MECH_DIR/cln"; }
EOF
  printf 'id\tgroup\tprofiles\tseverity\tkind\tdescription\thow\tpass\ttimeout_s\tflags\n' >"$tmpv/mech.tsv"
  printf 'MECH-01\tMECH\tall\tblocker\tfunc\thang\th\tp\t2\t-\nMECH-02\tMECH\tall\tblocker\tmut\torder\th\tp\t20\t-\nMECH-03\tMECH\tall\tblocker\tfunc\tflaky\th\tp\t20\tflaky\n' >>"$tmpv/mech.tsv"
  printf 'MECH-04\tMECH\tall\tblocker\tfunc\tdeep\th\tp\t20\tdeep\nMECH-05\tMECH\tall\twarn\tfunc\twarnhang\th\tp\t2\t-\nMECH-06\tMECH\tall\tblocker\tmut\tbadcleanup\th\tp\t20\t-\n' >>"$tmpv/mech.tsv"
  mech() { XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json XAVIER_VALIDATE_CATALOGUE=$tmpv/mech.tsv XV_DEFER_REAL=1 "$tmpv/xavier-validate" --tier functional --profile "$fp" "$@" 2>&1; }
  t0=$SECONDS
  mo=$(mech --json "$OUT/mech.json"; echo "rc=$?")
  mrc=${mo##*rc=}
  el=$((SECONDS - t0))
  [[ $(st_of "$mo" MECH-01) == FAIL && $(detail_of "$mo" MECH-01) == *"timeout after 2 s"* ]]; assert "a hanging blocker test is a FAIL after its 2 s timeout: $(detail_of "$mo" MECH-01)" $?
  [[ -e $MECH_DIR/m1 ]]; assert "the cleanup of the killed test ran" $?
  ((el < 25)); assert "the watchdog killed the hanging tests promptly ($el s)" $?
  [[ $(st_of "$mo" MECH-05) == WARN && $(detail_of "$mo" MECH-05) == *"timeout"* ]]; assert "a hanging warn test is a WARN" $?
  [[ $(st_of "$mo" MECH-02) == PASS && "$(tr '\n' ' ' <"$MECH_DIR/order")" == "B A " ]]; assert "cleanups run newest first and the test passes ($(tr '\n' ' ' <"$MECH_DIR/order" 2>/dev/null))" $?
  [[ $(st_of "$mo" MECH-03) == WARN && $(detail_of "$mo" MECH-03) == *"flaky test: boom"* ]]; assert "a flaky-flagged FAIL is a WARN" $?
  [[ $(st_of "$mo" MECH-04) == SKIP ]]; assert "a deep test is SKIP without --deep" $?
  [[ $(st_of "$mo" MECH-06) == WARN && $(detail_of "$mo" MECH-06) == *"cleanup failed"* ]]; assert "a failing cleanup is reported as WARN" $?
  [[ $mrc == 1 ]]; assert "the run exits 1 (the hanging blocker), got $mrc" $?
  if command -v jq >/dev/null; then jq -e '[.results[] | select(.id == "MECH-01") | .duration_s] | .[0] >= 2' "$OUT/mech.json" >/dev/null; assert "JSON duration_s of the hanging test is >= 2" $?; fi
  mo=$(mech --deep --only MECH-04); [[ $(st_of "$mo" MECH-04) == PASS ]]; assert "a deep test runs with --deep" $?
  rm -f "$MECH_DIR/m1"
  mo=$(mech --dry-run); [[ ! -e $MECH_DIR/m1 ]] && grep -q '^RUN   MECH-01 ' <<<"$mo"; assert "--dry-run runs nothing (no cleanup marker, listing present)" $?
  mo=$(mech --cleanup); [[ -e $MECH_DIR/cln && $mo == *cln_MECH*ok* ]]; assert "--cleanup runs the cln_ hooks" $?
  rm -rf "$tmpv"
fi
