#!/usr/bin/env bash
# selftest.sh - off-board tests of soak.sh's kernel-log classification (cuda-extended grace window) and of `summarize --adjudicate`.
# Why: the 12 h soak logged ERROR events for the nvgpu `sm err state` line of cuda-extended's planted OOB kernel (CUDX-14) because the line reaches the kernel log
#   after the cudx step ended; soak.sh now keeps a grace window and can re-judge a finished run without changing it (report 31). No board, no root, no network.
# Usage: bash xavier_os/validate/soak/tests/selftest.sh      Exit 0 = every assertion held.
# Owner: Soak24.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SOAK=$HERE/../soak.sh
W=$(mktemp -d "${TMPDIR:-/tmp}/soak-selftest.XXXXXX")
trap 'rm -rf "$W"' EXIT
pass=0 fail=0
check() { # DESCRIPTION EXPECTED ACTUAL
  if [[ $2 == "$3" ]]; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $1: expected '$2', got '$3'" >&2; fi
}
SM='[ 5666.529975] nvgpu: 17000000.gpu gv11b_gr_intr_record_sm_error_state:1949 [ERR]  sm err state gpc_id(0), tpc_id(0), offset(0), sm_id(6), hww_global_esr 32'
OTHER='[ 5700.100000] nvgpu: 17000000.gpu gk20a_fifo_handle_pbdma_intr:2321 [ERR]  channel 504 timeout'
FATAL='[ 5700.100000] Internal error: Oops: 96000005 [#1] SMP'
cls() { SOAK_RUN_DIR=$1 SOAK_LINE=$2 bash "$SOAK" _classify; } # RUNDIR LINE

# --- classification --------------------------------------------------------------------------------------------------------------------------
R=$W/run1; mkdir -p "$R"
check "sm err state with no cudx step at all"             ERROR "$(cls "$R" "$SM")"
touch "$R/.cudx-active"
check "sm err state while a cudx step runs"               NOTE  "$(cls "$R" "$SM")"
check "other nvgpu error while a cudx step runs"          ERROR "$(cls "$R" "$OTHER")"
check "fatal line while a cudx step runs"                 FATAL "$(cls "$R" "$FATAL")"
rm -f "$R/.cudx-active"
echo $(($(date +%s) - 10)) >"$R/.cudx-end"
check "sm err state 10 s after the step end"              NOTE  "$(cls "$R" "$SM")"
check "other nvgpu error 10 s after the step end"         ERROR "$(cls "$R" "$OTHER")"
echo $(($(date +%s) - 300)) >"$R/.cudx-end"
check "sm err state 5 min after the step end"             ERROR "$(cls "$R" "$SM")"
check "other nvgpu error 5 min after the step end"        ERROR "$(cls "$R" "$OTHER")"
echo $(($(date +%s) - 10)) >"$R/.cudx-end"
check "grace 5 s: sm err state 10 s after the end"        ERROR "$(SOAK_CUDX_GRACE_S=5 cls "$R" "$SM")"
check "eqosw line stays NOTE"                             NOTE  "$(cls "$R" '[ 1.0] tegra-mc 2c00000.memory-controller: eqosw: EMEM address decode error')"

# --- adjudication ----------------------------------------------------------------------------------------------------------------------------
mkrun() { # DIR: samples (600 s), run.env, steps.tsv with a cudx step ending at +300 s that ran 100 s, no events yet
  mkdir -p "$1"
  printf 'ts\tepoch\telapsed_s\tphase\tstep\n2026-01-01T00:00:00Z\t1000\t0\tidle\t-\n2026-01-01T00:10:00Z\t1600\t600\tidle\t-\n' >"$1/samples.tsv"
  printf 'PLAN_S=600\nKERNEL=test\n' >"$1/run.env"
  printf '2026-01-01T00:05:00Z\t300\tload-cuda\tcudx\t0\t100\tRESULT cuda-extended exit 0\n' >"$1/steps.tsv"
  : >"$1/events.tsv"
}
ev() { printf '2026-01-01T00:00:00Z\t%s\t%s\t%s\t%s\n' "$2" "$3" "$4" "$5" >>"$1/events.tsv"; } # DIR ELAPSED CLASS SOURCE TEXT
adj() { bash "$SOAK" summarize "$1" --adjudicate; }

D=$W/a; mkrun "$D"
ev "$D" 310 ERROR dmesg "$SM"                       # 10 s after the step end
ev "$D" 320 ERROR dmesg "$SM"                       # 20 s after
sum0=$(cksum <"$D/events.tsv")
out=$(adj "$D"); rc=$?
check "A: only expected sm errors -> exit 0 (PASS)"       0 "$rc"
check "A: raw verdict named FAIL"                         1 "$(grep -c '^RAW .*verdict FAIL' <<<"$out")"
check "A: adjudicated verdict named PASS"                 1 "$(grep -c '^ADJUDICATED .*verdict PASS' <<<"$out")"
check "A: verdict.adjudicated"                            PASS "$(cat "$D/verdict.adjudicated")"
check "A: two events re-classified"                       2 "$(grep -c . "$D/adjudicated.tsv")"
check "A: events.tsv untouched"                           "$sum0" "$(cksum <"$D/events.tsv")"
check "A: no raw verdict/summary written"                 "no" "$([[ -e $D/verdict || -e $D/summary.json || -e $D/summary.tsv ]] && echo yes || echo no)"
check "A: adjudicated.json is valid"                      PASS "$(jq -r .adjudicated.verdict "$D/adjudicated.json" 2>/dev/null)"
check "A: adjudicated.json raw verdict"                   FAIL "$(jq -r .raw.verdict "$D/adjudicated.json" 2>/dev/null)"

D=$W/b; mkrun "$D"
ev "$D" 310 ERROR dmesg "$SM"                       # expected: step end + 10 s
ev "$D" 650 ERROR dmesg "$SM"                       # 350 s after the step end
ev "$D" 315 ERROR dmesg "$OTHER"                    # other nvgpu error right after the step
ev "$D" 320 ERROR step "cudx failed (rc 1): RESULT cuda-extended exit 1"
out=$(adj "$D"); rc=$?
check "B: unexpected ERRORs remain -> exit 1 (FAIL)"      1 "$rc"
check "B: adjudicated verdict FAIL"                       FAIL "$(cat "$D/verdict.adjudicated")"
check "B: only one event re-classified"                   1 "$(grep -c . "$D/adjudicated.tsv")"
check "B: three ERRORs remain in the JSON"                3 "$(jq '.remaining_errors | length' "$D/adjudicated.json" 2>/dev/null)"
check "B: the late sm err state is listed as remaining"   1 "$(jq '[.remaining_errors[] | select(.elapsed_s == 650)] | length' "$D/adjudicated.json" 2>/dev/null)"

D=$W/c; mkrun "$D"; : >"$D/steps.tsv"               # no cudx step recorded at all
ev "$D" 310 ERROR dmesg "$SM"
adj "$D" >/dev/null; rc=$?
check "C: sm err state with no cudx step stays ERROR"     1 "$rc"
check "C: nothing re-classified"                          0 "$(grep -c . "$D/adjudicated.tsv")"

D=$W/d; mkrun "$D"                                  # a FATAL or an abort is never adjudicated away
ev "$D" 310 ERROR dmesg "$SM"
ev "$D" 330 FATAL dmesg "$FATAL"
adj "$D" >/dev/null; rc=$?
check "D: FATAL stays FAIL"                               1 "$rc"

D=$W/e; mkrun "$D"; ev "$D" 250 ERROR dmesg "$SM"   # inside the step (200-300): also fine
adj "$D" >/dev/null; rc=$?
check "E: event inside the step window -> PASS"           0 "$rc"
D=$W/f; mkrun "$D"; ev "$D" 150 NOTE dmesg "$SM"
check "F: no ERROR at all -> PASS"                        0 "$(adj "$D" >/dev/null; echo $?)"

# --- page-cache aware CmaFree abort rule (report 31) ------------------------------------------------------------------------------------------
# meminfo fixture: raw CmaFree 28 MiB filled by 9000 MiB of clean cache; the drop command either gives the pool back (402 MiB) or does nothing
mem() { printf 'MemTotal: 31867088 kB\nCmaTotal: 524288 kB\nCmaFree: %d kB\nCached: %d kB\n' "$(($2 * 1024))" "$(($3 * 1024))" >"$1"; } # FILE CMA_MIB CACHED_MIB
guard() { SOAK_RUN_DIR=$1 SOAK_MEMINFO=$2 SOAK_DROP_WAIT=0 SOAK_DROP_CMD=$3 bash "$SOAK" _guard >/dev/null 2>&1; } # RUNDIR MEMINFO DROPCMD
M=$W/meminfo; GR=$W/g1
mem "$M" 28 9000
guard "$GR" "$M" "printf 'CmaTotal: 524288 kB\nCmaFree: %d kB\nCached: 1024 kB\n' $((402 * 1024)) >\"\$SOAK_MEMINFO\""
check "G1: low CmaFree that drop_caches gives back: no abort"          "no" "$([[ -e $GR/abort.reason ]] && echo yes || echo no)"
check "G1: NOTE event names the cache size and both readings"          1 "$(grep -c 'NOTE.*CmaFree low but recovered after drop_caches (cache 9000 MiB): 28 -> 402 MiB' "$GR/events.tsv")"
GR=$W/g2; mem "$M" 28 9000
guard "$GR" "$M" true
check "G2: still low after the drop: abort"                            "yes" "$([[ -e $GR/abort.reason ]] && echo yes || echo no)"
check "G2: abort reason names raw, post-drop value and cache"          1 "$(grep -c 'CmaFree 28 MiB < 128 MiB, still 28 MiB after sync + drop_caches (page cache 9000 MiB)' "$GR/abort.reason")"
GR=$W/g3; mem "$M" 402 300
guard "$GR" "$M" "echo drop-must-not-run >\"$W/dropped\""
check "G3: healthy CmaFree: no abort, no event, no drop"               "no no no" "$([[ -e $GR/abort.reason ]] && echo yes || echo no) $([[ -s $GR/events.tsv ]] && echo yes || echo no) $([[ -e $W/dropped ]] && echo yes || echo no)"

# summary: the new samples columns give the post-drop CmaFree trend; old columns are untouched
D=$W/s; mkdir -p "$D"
printf 'ts\tepoch\telapsed_s\tphase\tstep\tcma_free_mib\tcached_mib\tcma_free_after_drop_mib\n' >"$D/samples.tsv"
for r in "0 idle 400 100 400" "600 idle 380 2000 401" "1200 load-cuda 30 9000 -" "1800 idle 120 5000 402"; do
  set -- $r; printf 'x\t%s\t%s\t%s\t-\t%s\t%s\t%s\n' "$((1000 + $1))" "$1" "$2" "$3" "$4" "$5" >>"$D/samples.tsv"
done
printf 'PLAN_S=1800\n' >"$D/run.env"; : >"$D/events.tsv"; : >"$D/steps.tsv"
bash "$SOAK" summarize "$D" >/dev/null 2>&1
check "S: summary.tsv keeps the raw CMA first/last (cache-polluted)"   "400 120" "$(awk -F'\t' '$1=="cma_first_last_mib"{print $2}' "$D/summary.tsv")"
check "S: summary.tsv has the post-drop first/last"                    "400 402" "$(awk -F'\t' '$1=="cma_after_drop_first_last_mib"{print $2}' "$D/summary.tsv")"
check "S: summary.json post-drop last"                                 402 "$(jq -r .cma.after_drop_last_mib "$D/summary.json" 2>/dev/null)"
check "S: cached_mib is a summarized metric"                           9000 "$(jq -r .metrics.cached_mib.max "$D/summary.json" 2>/dev/null)"
check "S: post-drop samples count only the numeric rows (n=3)"         3 "$(jq -r .metrics.cma_free_after_drop_mib.n "$D/summary.json" 2>/dev/null)"

echo "soak selftest: $pass passed, $fail failed"
((fail == 0))
