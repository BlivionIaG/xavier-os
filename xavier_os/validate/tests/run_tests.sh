#!/usr/bin/env bash
# run_tests.sh - fixture test suite for xavier-validate (no hardware needed; runs on a Mac, an Ubuntu or an Arch container).
# Purpose: prove that every check passes on a healthy golden tree of each profile and goes FAIL/WARN when that one thing is broken.
# Why: the board is busy/precious; the suite must be trustworthy before its first run there (report 19 section 4).
# What it does:
#   1. static: bash -n on every script, shellcheck when installed, catalogue consistency (unique IDs, valid fields, every non-planned ID has chk_*)
#   2. golden: for each profile build tests/fixtures.sh:mk_golden and require PASS for every applicable check (SKIP only for planned/GPU-06)
#   3. mutations: for each (profile, ID) with a mutation: copy golden, break one thing, require FAIL or WARN from `--only ID`
#   4. runner behaviour: --list, exit codes 0/1/2, --strict, --only errors, JSON validity+counts, auto profile detection, --skip
#   5. coverage: writes <out>/coverage.tsv (ID, golden-pass profiles, mutation-detected profiles) and lists IDs without a mutation (board-only)
#   6. tier 2 (functional): golden trees of tests/fixtures_func.sh for primary + mainline-l4 (every test PASS, manual/reboot rows SKIP), one mutation per
#      test, catalogue/function consistency, runner mechanics (watchdog timeout, deferred cleanups after a kill, flaky downgrade, --deep gate, --dry-run, --cleanup)
#   7. per-board baselines (tests/baseline_section.sh): identity checks SKIP without a baseline, lookup order, @{ref}, capture_baseline.sh end to end through a stub ssh
#      (whitelist, mode 600, merge, round trip through the checks), scripts that need a board stop when none is configured
# Usage: tests/run_tests.sh [--profiles "primary rescue ..."] [--only-id ID] [--out DIR] [--keep] [--no-static]
# Exit: 0 all green, 1 any failed assertion. Owner: BaseValidation.
# shellcheck disable=SC2034,SC2046  # SC2046: `assert MSG $([[ cond ]] && echo 0 || echo 1)` is the house style; SC2034: P/D are read by the fixture helpers (fx_*)
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VAL=$(cd "$HERE/.." && pwd)
PROFILES="primary rescue mainline-l1 mainline-l2 mainline-l3 mainline-l4 mainline-l5-736"
ONLY_ID='' OUT='' KEEP=0 STATIC=1
while (($#)); do
  case $1 in
    --profiles) PROFILES=$2; shift ;;
    --only-id) ONLY_ID=$2; shift ;;
    --out) OUT=$2; shift ;;
    --keep) KEEP=1 ;;
    --no-static) STATIC=0 ;;
    -h | --help) sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[[ -n $OUT ]] || OUT=$(mktemp -d "${TMPDIR:-/tmp}/xv-test.XXXXXX")
mkdir -p "$OUT"
# shellcheck source=fixtures.sh
source "$HERE/fixtures.sh"
# shellcheck source=fixtures_func.sh
source "$HERE/fixtures_func.sh"

n_ok=0 n_bad=0
t_ok() { n_ok=$((n_ok + 1)); }
t_bad() { n_bad=$((n_bad + 1)); printf 'FAIL-TEST %s\n' "$*"; }
assert() { # assert DESCRIPTION CONDITION-RC
  if (($2 == 0)); then t_ok; else t_bad "$1"; fi
}

run_val() { # run_val PROFILE DIR [args...] ; output in $RUN_OUT, exit code in $RUN_RC (no subshell: the rc must survive)
  local p=$1 d=$2; shift 2
  XAVIER_VALIDATE_ROOT=$d XAVIER_VALIDATE_BASELINE_OVERRIDE=$d.override.json XAVIER_LOCK_DIR=/lock \
    "$VAL/xavier-validate" --profile "$p" --deep "$@" >"$OUT/run.out" 2>"$OUT/stderr.last"
  RUN_RC=$?
  RUN_OUT=$(<"$OUT/run.out")
}
st_of() { awk -v id="$2" '$2 == id { print $1; exit }' <<<"$1"; }
detail_of() { awk -v id="$2" '$2 == id { $1 = ""; $2 = ""; print; exit }' <<<"$1"; }

# ---- 1. static ----------------------------------------------------------------------------------------------------------------
if ((STATIC)); then
  echo "== static"
  for f in "$VAL/xavier-validate" "$VAL/lib.sh" "$VAL"/checks.d/*.sh "$VAL/functional/lib-func.sh" "$VAL"/functional/tests.d/*.sh "$VAL/run_on_board.sh" "$VAL/capture_baseline.sh" "$VAL/capture_probe.sh" "$HERE"/*.sh; do
    [[ -f $f ]] || continue
    bash -n "$f" 2>"$OUT/bashn.err"; assert "bash -n $f: $(cat "$OUT/bashn.err")" $?
  done
  if command -v shellcheck >/dev/null; then
    shellcheck -x -s bash "$VAL/xavier-validate" "$VAL/lib.sh" "$VAL"/checks.d/*.sh "$VAL/functional/lib-func.sh" "$VAL"/functional/tests.d/*.sh "$VAL/run_on_board.sh" "$VAL/capture_baseline.sh" "$VAL/capture_probe.sh" "$HERE"/*.sh >"$OUT/shellcheck.out" 2>&1
    rc=$?; assert "shellcheck clean (see $OUT/shellcheck.out)" $rc
    ((rc == 0)) || head -40 "$OUT/shellcheck.out"
  else
    echo "note: shellcheck not installed, skipped"
  fi
  # catalogue consistency
  cat_rc=0
  awk -F'\t' '/^#/ || $1 == "id" { next } { if (NF != 8) { print "row " NR ": " NF " fields"; bad = 1 } if (seen[$1]++) { print "duplicate id " $1; bad = 1 }
    if ($4 != "blocker" && $4 != "warn" && $4 != "info") { print $1 ": severity " $4; bad = 1 }
    if ($5 != "file" && $5 != "cmd" && $5 != "bench" && $5 != "planned") { print $1 ": kind " $5; bad = 1 }
    if ($3 == "") { print $1 ": no profiles"; bad = 1 } }
    END { exit bad }' "$VAL/catalogue.tsv" >"$OUT/catalogue.err" 2>&1 || cat_rc=1
  assert "catalogue.tsv well-formed: $(tr '\n' ' ' <"$OUT/catalogue.err")" $cat_rc
  miss=''
  while IFS=$'\t' read -r id _ _ _ kind _; do
    [[ $id == id || $id == \#* || $kind == planned ]] && continue
    grep -qE "^chk_${id//-/_}\(\)" "$VAL"/checks.d/*.sh || miss+="$id "
  done <"$VAL/catalogue.tsv"
  rc=0; [[ -z $miss ]] || rc=1; assert "every non-planned catalogue ID has a chk_ function (missing: $miss)" $rc
  extra=''
  while read -r fn; do
    id=${fn#chk_}; id="${id%%_*}-${id#*_}"
    grep -q "^$id	" "$VAL/catalogue.tsv" || extra+="$id "
  done < <(grep -hoE '^chk_[A-Z]+_[0-9]+' "$VAL"/checks.d/*.sh)
  rc=0; [[ -z $extra ]] || rc=1; assert "no chk_ function without a catalogue row (extra: $extra)" $rc
fi

# ---- 2/3. golden + mutations ---------------------------------------------------------------------------------------------------
declare -A GOLD_PASS MUT_OK
printf 'id\tgolden_profiles\tmutation_profiles\n' >"$OUT/coverage.tsv"
for p in $PROFILES; do
  echo "== golden $p"
  g=$OUT/golden-$p
  mk_golden "$p" "$g"
  run_val "$p" "$g"; out=$RUN_OUT
  grc=$RUN_RC
  assert "$p golden: exit code 0 (got $grc)" "$grc"
  [[ -z $ONLY_ID ]] || true
  applicable=''
  while read -r st id _; do
    [[ $st =~ ^(PASS|FAIL|WARN|SKIP|ERROR)$ ]] || continue
    applicable+="$id "
    if [[ $st == PASS ]]; then GOLD_PASS[$id]+="$p "; t_ok
    elif [[ $st == SKIP ]] && grep -qE "^$id	.*	planned	" "$VAL/catalogue.tsv"; then t_ok
    elif [[ $st == SKIP && $id == GPU-06 ]]; then t_ok
    else t_bad "$p golden: $id is $st: $(detail_of "$out" "$id")"; fi
  done <<<"$out"
  echo "   $(printf '%s\n' "$out" | tail -n1)"
  echo "== mutations $p"
  for id in $applicable; do
    [[ -z $ONLY_ID || $ONLY_ID == "$id" ]] || continue
    m=$OUT/mut-$p
    rm -rf "$m" "$m.override.json"; cp -a "$g" "$m"; cp "$g.override.json" "$m.override.json"
    mutate "$id" "$p" "$m"; mrc=$?
    ((mrc == 3)) && continue
    ((mrc == 0)) || { t_bad "$p/$id mutation function failed rc=$mrc"; continue; }
    run_val "$p" "$m" --only "$id"; mout=$RUN_OUT
    s=$(st_of "$mout" "$id")
    if [[ $s == FAIL || $s == WARN ]]; then t_ok; MUT_OK[$id]+="$p "
    else t_bad "$p/$id mutation not detected: status '${s:-none}' $(detail_of "$mout" "$id")"; fi
  done
done
tot=0
while IFS=$'\t' read -r id _; do
  [[ $id == id || $id == \#* ]] && continue
  tot=$((tot + 1))
  printf '%s\t%s\t%s\n' "$id" "${GOLD_PASS[$id]:-}" "${MUT_OK[$id]:-}" >>"$OUT/coverage.tsv"
done <"$VAL/catalogue.tsv"
unmut=$(awk -F'\t' 'NR > 1 && $3 == "" { printf "%s ", $1 }' "$OUT/coverage.tsv")
echo "== coverage: $tot catalogue IDs; without a failing fixture (board-only or planned): ${unmut:-none}"

# ---- 4. runner behaviour -------------------------------------------------------------------------------------------------------
echo "== runner behaviour"
p=${PROFILES%% *}
g=$OUT/golden-$p
[[ -d $g ]] || mk_golden "$p" "$g"
"$VAL/xavier-validate" --list --profile all >"$OUT/list.out" 2>&1; assert "--list exits 0" $?
[[ $(wc -l <"$OUT/list.out") -ge 100 ]]; assert "--list prints the whole catalogue ($(wc -l <"$OUT/list.out") lines)" $?
"$VAL/xavier-validate" --list --md --profile all >"$OUT/list.md" 2>&1; grep -q '^| ' "$OUT/list.md"; assert "--list --md prints a markdown table" $?
run_val "$p" "$g" --only NOSUCH-99 >/dev/null; assert "--only with an unknown ID exits 2 (got $RUN_RC)" $((RUN_RC == 2 ? 0 : 1))
"$VAL/xavier-validate" --profile bogus >/dev/null 2>&1; assert "unknown profile exits 2 (got $?)" $(($? == 2 ? 0 : 1))
"$VAL/xavier-validate" --nonsense >/dev/null 2>&1; assert "unknown option exits 2 (got $?)" $(($? == 2 ? 0 : 1))
run_val "$p" "$g" --only SEC >/dev/null; assert "golden group SEC exits 0 (got $RUN_RC)" "$RUN_RC"
# exit 1 on a blocker FAIL
m=$OUT/mut-exit; rm -rf "$m"; cp -a "$g" "$m"; cp "$g.override.json" "$m.override.json"; mutate BOOT-04 "$p" "$m"
run_val "$p" "$m" --only BOOT-04 >/dev/null; assert "blocker FAIL exits 1 (got $RUN_RC)" $((RUN_RC == 1 ? 0 : 1))
# a warn-only deviation: exit 0, exit 1 with --strict
rm -rf "$m"; cp -a "$g" "$m"; cp "$g.override.json" "$m.override.json"; mutate SEC-05 "$p" "$m"
run_val "$p" "$m" --only SEC-05 >/dev/null; assert "WARN exits 0 (got $RUN_RC)" "$RUN_RC"
run_val "$p" "$m" --only SEC-05 --strict >/dev/null; assert "WARN with --strict exits 1 (got $RUN_RC)" $((RUN_RC == 1 ? 0 : 1))
# ufw ACTIVE without an ssh allow rule (what Omarchy's firewall.sh alone leaves behind): SEC-06 must flag it (WARN under the catalogue's warn severity), never PASS
rm -rf "$m"; cp -a "$g" "$m"; cp "$g.override.json" "$m.override.json"; P=$p D=$m
fx_cmd "ufw status" "Status: active

To                         Action      From
53317/udp                  ALLOW IN    Anywhere
53317/tcp                  ALLOW IN    Anywhere"
run_val "$p" "$m" --only SEC-06 >/dev/null; s=$(st_of "$RUN_OUT" SEC-06)
assert "SEC-06 flags an active ufw without a 22/tcp allow rule (status ${s:-none})" $([[ $s == WARN || $s == FAIL ]] && echo 0 || echo 1)
# --skip
run_val "$p" "$g" --skip SEC; sk=$RUN_OUT; echo "$sk" | grep -q ' SEC-01 '; assert "--skip SEC removes the group" $((1 - $?))
# a check that crashes must be ERROR (exit 2), not silently pass: inject a failing check through a temp checks dir copy
tmpv=$OUT/val-copy; rm -rf "$tmpv"; cp -a "$VAL" "$tmpv"; rm -rf "$tmpv/tests"
printf 'chk_BOOT_01() { exit 7; }\n' >"$tmpv/checks.d/99-crash.sh"
XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json "$tmpv/xavier-validate" --profile "$p" --only BOOT-01 >"$OUT/crash.out" 2>&1
crc=$?; assert "a crashing check is ERROR and exits 2 (rc $crc)" $((crc == 2 && $(grep -c '^ERROR' "$OUT/crash.out") == 1 ? 0 : 1))
printf 'chk_BOOT_01() { :; }\n' >"$tmpv/checks.d/99-crash.sh"
XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json "$tmpv/xavier-validate" --profile "$p" --only BOOT-01 >"$OUT/crash.out" 2>&1
assert "a check that records nothing is ERROR (rc $?)" $(($? == 2 ? 0 : 1))
# JSON
run_val "$p" "$g" --json "$OUT/golden.json" >/dev/null
if command -v jq >/dev/null; then
  jq -e '.schema == 1 and (.results | length) > 100 and .summary.fail == 0' "$OUT/golden.json" >/dev/null; assert "JSON validates with jq and summary.fail == 0" $?
  jq -e '[.results[] | .status] | all(. == "PASS" or . == "SKIP")' "$OUT/golden.json" >/dev/null; assert "JSON statuses are PASS/SKIP on the golden tree" $?
  jq -e '.summary.pass == ([.results[] | select(.status == "PASS")] | length)' "$OUT/golden.json" >/dev/null; assert "JSON summary matches the results" $?
elif command -v python3 >/dev/null; then
  python3 - "$OUT/golden.json" <<'PY'; assert "JSON validates with python3" $?
import json, sys
d = json.load(open(sys.argv[1]))
assert d["schema"] == 1 and len(d["results"]) > 100 and d["summary"]["fail"] == 0
assert d["summary"]["pass"] == sum(1 for r in d["results"] if r["status"] == "PASS")
PY
else
  echo "note: neither jq nor python3: JSON validity not tested"
fi
# auto profile detection from the fixture (osrelease + cmdline)
for q in $PROFILES; do
  gq=$OUT/golden-$q
  [[ -d $gq ]] || continue
  a=$(XAVIER_VALIDATE_ROOT=$gq XAVIER_VALIDATE_BASELINE_OVERRIDE=$gq.override.json XAVIER_LOCK_DIR=/lock "$VAL/xavier-validate" --profile auto --only IDENT-01 2>&1 | head -n1)
  rc=0; [[ $a == *"profile=$q (auto"* ]] || rc=1; assert "auto-detects $q (header: $a)" $rc
done
# baseline override and allowlist
printf '{\n  "identity.hostname": "other-host"\n}\n' >"$OUT/ov.json"
bo=$(XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$OUT/ov.json "$VAL/xavier-validate" --profile "$p" --only IDENT-01); echo "$bo" | grep -q '^FAIL'; assert "baseline override changes the expectation (IDENT-01 FAIL)" $?

# OMA-03 (Hyprland --verify-config) is opt-in: without --deep it must SKIP, never run the binary
od=$(XAVIER_VALIDATE_ROOT=$g XAVIER_VALIDATE_BASELINE_OVERRIDE=$g.override.json XAVIER_LOCK_DIR=/lock "$VAL/xavier-validate" --profile "$p" --only OMA-03); rc=0; [[ $(st_of "$od" OMA-03) == SKIP ]] || rc=1; assert "OMA-03 without --deep is SKIP: $(detail_of "$od" OMA-03)" $rc
# GPU-06 (llama-bench) is opt-in: with --bench the fixture answers; a slow result must FAIL; without Omarchy every OMA check is SKIP
gp=$OUT/golden-primary
if [[ -d $gp ]]; then
  run_val primary "$gp" --only GPU-06 --bench /m.gguf; rc=0; [[ $(st_of "$RUN_OUT" GPU-06) == PASS ]] || rc=1; assert "GPU-06 PASS with --bench on the golden llama-bench output: $(detail_of "$RUN_OUT" GPU-06)" $rc
  m=$OUT/mut-bench; rm -rf "$m"; cp -a "$gp" "$m"; cp "$gp.override.json" "$m.override.json"
  D=$m fx_cmd "llama_bench_run" "| qwen3 8B Q4_K_M | 4.68 GiB | 8.19 B | CUDA | 99 | 1 | pp512 | 100.00 ± 0.09 |
| qwen3 8B Q4_K_M | 4.68 GiB | 8.19 B | CUDA | 99 | 1 | tg128 | 9.07 ± 0.01 |"
  run_val primary "$m" --only GPU-06 --bench /m.gguf; rc=0; [[ $(st_of "$RUN_OUT" GPU-06) == FAIL ]] || rc=1; assert "GPU-06 FAIL on a 34% slower pp512: $(detail_of "$RUN_OUT" GPU-06)" $rc
  run_val primary "$gp" --only GPU --no-gpu; rc=0; [[ $(grep -c '^SKIP *GPU-0[3-6]' <<<"$RUN_OUT") == 4 ]] || rc=1; assert "--no-gpu SKIPs GPU-03..06" $rc
  m=$OUT/mut-noomarchy; rm -rf "$m"; cp -a "$gp" "$m"; cp "$gp.override.json" "$m.override.json"; rm -f "$m/etc/omarchy-edition"
  run_val primary "$m" --only OMA; rc=0; [[ $(grep -c '^SKIP *OMA-' <<<"$RUN_OUT") == 15 && $RUN_RC == 0 ]] || rc=1; assert "no Omarchy installed: all 15 OMA checks of primary SKIP, exit 0 ($(grep -c '^SKIP' <<<"$RUN_OUT") skipped)" $rc
fi
# ---- 6. per-board baselines and capture_baseline.sh (tests/baseline_section.sh) --------------------------------------------------
# shellcheck source=baseline_section.sh
source "$HERE/baseline_section.sh"
# ---- 6b. kernel/journal error classification, DISP-07 log source (tests/svc_section.sh) --------------------------------------------
# shellcheck source=svc_section.sh
source "$HERE/svc_section.sh"
# ---- 7. tier 2: functional tests (tests/functional_section.sh) --------------------------------------------------------------------
# shellcheck source=functional_section.sh
source "$HERE/functional_section.sh"

echo "== result: $n_ok assertions passed, $n_bad failed (artifacts: $OUT)"
((KEEP)) || { [[ $n_bad -ne 0 ]] || { rm -rf "$OUT"/golden-* "$OUT"/mut-* "$OUT"/val-copy; }; }
rm -rf "$XV_WORK"
((n_bad == 0))
