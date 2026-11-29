#!/usr/bin/env bash
# Purpose: board half of the same-GPU multi-rank NCCL validation (run by run_nccl_multirank_board.sh, or by hand on the board).
# Why: the Xavier NCCL 2.30.7 patch was only tested with ONE rank. Xavier has a single CUDA device, so real multi-GPU NCCL cannot run
#   here. NCCL 2.30 documents an experimental switch, NCCL_MULTI_RANK_GPU_ENABLE=1, that lets several ranks share one GPU; this script
#   drives nccl_multirank_samegpu.cu (N ranks on CUDA device 0, as N communicators in one process or as N processes) against the
#   patched libnccl built by scripts/llm/build_nccl230_cuda126.sh, with bit-exact numerical checks. Same-GPU ranks are NOT
#   multi-device or multi-node evidence: no NVLink/PCIe peer, no inter-board, no GPUDirect RDMA, no performance claim.
# Cases (name: topology, transport, suite). Transport is forced only through documented NCCL variables; the logs must show it:
#   gate-*       NCCL_MULTI_RANK_GPU_ENABLE unset: NCCL must REJECT duplicate-GPU ranks with ncclInvalidUsage (negative control).
#   *-auto-*     NCCL chooses; the transports it chose (P2P / SHM / NET) are recorded, not assumed.
#   *-shm-*      NCCL_P2P_DISABLE=1: logs must show SHM channels and no P2P or NET channels.
#   *-net-*      NCCL_P2P_DISABLE=1 NCCL_SHM_DISABLE=1 NCCL_NET=Socket on loopback: logs must show NET/Socket and no P2P or SHM.
#   suites       core (AllReduce in/out-of-place, Broadcast, Reduce, AllGather, ReduceScatter, Send/Recv all-to-all, repeated and
#                queued collectives), dtypes (10 datatypes x Sum/Prod/Max/Min/Avg), graph (multi-rank CUDA graph capture + replay).
#   controls     selfcheck-*: one received element is corrupted on the host and the verifier must report exactly one mismatch.
#                fault-*: the last rank exits (status 77) without joining a collective; every surviving rank must fail BY ITSELF
#                (NCCL error or its wait deadline, exit 1 or 3), never hang. These prove the numeric and failure paths can fire;
#                their PASS verdict means the failure was caught as designed. Every process's exit status and RESULT line is
#                checked. The launcher gives survivors 20 s after the first failure (90 s for fault-*, allowing
#                NCCL's default 34 connection retries to finish) before stopping them, so no failure is masked.
# Usage (on the board): bash nccl_multirank_board.sh --work DIR [--nccl-build DIR] [--matrix quick|full] [--cases a,b,c] [--nranks N]
#          [--max-ctas N] [--wait-seconds S] [--case-timeout S] [--max-count-inproc N] [--max-count-multiproc N]
#        bash nccl_multirank_board.sh --list [--matrix quick|full]
#   --work DIR             existing private directory holding nccl_multirank_samegpu.cu, nccl-2.30.7-xavier.patch and
#                          guard_pytorch_build.sh (run_nccl_multirank_board.sh stages them); results go to DIR/results.
#   --nccl-build DIR       default /var/tmp/xavier-cuda126-stage/nccl230-candidate (or an nccl230-clean.XXXXXXXX directory).
#   --matrix full          default. quick = the three gates, one in-process and one multi-process core run, and the two controls.
#   --nranks N             default 2 (the documented per-GPU limit); 3 or 4 is exploratory and may exhaust the 8-SM GPU.
#   --max-ctas N           NCCL_MAX_CTAS for every case but *-defaultctas (default 2; NCCL recommends capping CTAs when ranks share
#                          a GPU, and Xavier has 8 SMs). The *-defaultctas case runs without the cap to show the default behaviour.
# Exit codes: 0 every selected case passed | 1 a case failed, timed out or a precondition of its evidence failed |
#   2 usage, missing prerequisite or untrusted NCCL tree | 4 board busy (the PyTorch build/validation lock is held; nothing was started).
# Board effects: a private work directory, one test binary, per-case logs; loopback sockets and /dev/shm segments NCCL creates.
#   Newly observed segments are reported but never removed: the shared lock cannot establish ownership of unrelated processes' segments.
#   The shared build lock is held exclusively for the whole run and every case runs under guard_pytorch_build.sh (thermal/RAM abort).
set -euo pipefail
export LC_ALL=C
SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")

readonly NCCL_REV=73cf112295c33aee2b895f329f592f2a9b4b0f97
readonly STAGE=/var/tmp/xavier-cuda126-stage
readonly LOCK=$STAGE/.pytorch-source-build.lock

# name|topology|transport|suite|init|ctas   (init: inproc only; ctas: cap = apply --max-ctas, default = leave NCCL_MAX_CTAS unset)
CASES_QUICK=(
  'gate-inproc-all|inproc|auto|gate|all|cap'
  'gate-inproc-group|inproc|auto|gate|group|cap'
  'gate-multiproc|multiproc|auto|gate|-|cap'
  'inproc-auto-core|inproc|auto|core|all|cap'
  'multiproc-auto-core|multiproc|auto|core|-|cap'
  'selfcheck-inproc|inproc|auto|selfcheck|all|cap'
  'fault-multiproc|multiproc|auto|fault|-|cap'
)
CASES_FULL_EXTRA=(
  'inproc-auto-dtypes|inproc|auto|dtypes|all|cap'
  'inproc-group-auto-core|inproc|auto|core|group|cap'
  'inproc-shm-core|inproc|shm|core|all|cap'
  'inproc-net-core|inproc|net|core|all|cap'
  'inproc-net-dtypes|inproc|net|dtypes|all|cap'
  'multiproc-auto-dtypes|multiproc|auto|dtypes|-|cap'
  'multiproc-auto-graph|multiproc|auto|graph|-|cap'
  'multiproc-shm-core|multiproc|shm|core|-|cap'
  'multiproc-net-core|multiproc|net|core|-|cap'
  'multiproc-net-graph|multiproc|net|graph|-|cap'
  'inproc-auto-core-defaultctas|inproc|auto|core|all|default'
)

usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d; s/^# \{0,1\}//' >&2; exit 2; }
is_uint() { [[ ${1:-} =~ ^[0-9]+$ ]]; }

# ---------------------------------------------------------------------------------------------------------------
# Case worker: launches the rank process(es) of ONE case, propagates the first failure and enforces the deadline. It runs under
# guard_pytorch_build.sh and xavier-cuda-12.6-env, with the case's NCCL_* environment already exported by the driver.
case_worker() {
  local cdir=$1 topo=$2 n=$3 suite=$4 init=$5 wait_s=$6 limit=$7 maxc=$8
  local -a pids=() rcs=() notes=()
  local common=(--suite "$suite" --nranks "$n" --wait-seconds "$wait_s" --total-seconds "$((limit + 30))" --max-count "$maxc")
  local nproc=1 i
  if [[ $topo == inproc ]]; then
    "$XNR_BIN" --topology inproc --init "$init" "${common[@]}" >"$cdir/proc0.out" 2>&1 &
    pids[0]=$!
  else
    nproc=$n
    for ((i = 0; i < n; i++)); do
      "$XNR_BIN" --topology rank --rank "$i" --id-file "$cdir/unique-id" "${common[@]}" >"$cdir/proc$i.out" 2>&1 &
      pids[i]=$!
    done
  fi
  for ((i = 0; i < nproc; i++)); do rcs[i]=; notes[i]=; done
  local alive=$nproc deadline=$((SECONDS + limit)) grace_end=0 stopped=0 why='' grace_period=20
  [[ $suite != fault ]] || grace_period=90
  while ((alive > 0)); do
    for ((i = 0; i < nproc; i++)); do
      [[ -n ${pids[i]} ]] || continue
      if kill -0 "${pids[i]}" 2>/dev/null; then continue; fi
      wait "${pids[i]}" && rcs[i]=0 || rcs[i]=$?
      pids[i]=
      alive=$((alive - 1))
      if ((rcs[i] != 0 && grace_end == 0)); then grace_end=$((SECONDS + grace_period)); fi
    done
    ((alive > 0)) || break
    if ((stopped == 0)); then
      if ((SECONDS >= deadline)); then why="case time limit ${limit}s reached"; stopped=1
      elif ((grace_end > 0 && SECONDS >= grace_end)); then why='a peer process failed first and this one did not finish'; stopped=1
      fi
      if ((stopped == 1)); then
        for ((i = 0; i < nproc; i++)); do
          if [[ -n ${pids[i]} ]]; then kill -TERM "${pids[i]}" 2>/dev/null || true; notes[i]="stopped by the launcher: $why"; fi
        done
        sleep 3
        for ((i = 0; i < nproc; i++)); do
          if [[ -n ${pids[i]} ]]; then kill -KILL "${pids[i]}" 2>/dev/null || true; fi
        done
      fi
    fi
    sleep 0.5
  done
  local bad=0
  : >"$cdir/exit-status"
  for ((i = 0; i < nproc; i++)); do
    printf 'proc%d %s %s\n' "$i" "${rcs[i]}" "${notes[i]}" >>"$cdir/exit-status"
    ((rcs[i] == 0)) || bad=1
  done
  exit "$bad"
}

if [[ ${1:-} == --case-worker ]]; then
  shift
  [[ $# == 8 && -n ${XNR_BIN:-} && -x $XNR_BIN ]] || { echo 'case worker: bad arguments' >&2; exit 2; }
  case_worker "$@"
fi

# ---------------------------------------------------------------------------------------------------------------
matrix=full cases='' nranks=2 nccl_build=$STAGE/nccl230-candidate work='' max_ctas=2 wait_s=180 case_timeout=1500
maxc_inproc=4194304 maxc_multi=1048576 list=0
while (($#)); do
  case $1 in --list | -h | --help) ;; *) (($# >= 2)) || usage ;; esac
  case $1 in
    --work) work=${2:-}; shift 2 ;;
    --nccl-build) nccl_build=${2:-}; shift 2 ;;
    --matrix) matrix=${2:-}; shift 2 ;;
    --cases) cases=${2:-}; shift 2 ;;
    --nranks) nranks=${2:-}; shift 2 ;;
    --max-ctas) max_ctas=${2:-}; shift 2 ;;
    --wait-seconds) wait_s=${2:-}; shift 2 ;;
    --case-timeout) case_timeout=${2:-}; shift 2 ;;
    --max-count-inproc) maxc_inproc=${2:-}; shift 2 ;;
    --max-count-multiproc) maxc_multi=${2:-}; shift 2 ;;
    --list) list=1; shift ;;
    -h | --help) usage ;;
    *) usage ;;
  esac
done
[[ $matrix == quick || $matrix == full ]] || usage
for v in "$nranks" "$max_ctas" "$wait_s" "$case_timeout" "$maxc_inproc" "$maxc_multi"; do is_uint "$v" || usage; done
((nranks >= 2 && nranks <= 4 && max_ctas >= 1 && wait_s >= 5 && case_timeout >= 60 && maxc_inproc >= 1 && maxc_multi >= 1)) || usage

selected=("${CASES_QUICK[@]}")
[[ $matrix == quick ]] || selected+=("${CASES_FULL_EXTRA[@]}")
if [[ -n $cases ]]; then
  all=("${CASES_QUICK[@]}" "${CASES_FULL_EXTRA[@]}")
  picked=()
  IFS=, read -r -a wanted <<<"$cases"
  for w in "${wanted[@]}"; do
    found=0
    for spec in "${all[@]}"; do
      if [[ ${spec%%|*} == "$w" ]]; then picked+=("$spec"); found=1; break; fi
    done
    ((found)) || { echo "unknown case '$w' (see --list)" >&2; exit 2; }
  done
  selected=("${picked[@]}")
fi
if ((list)); then
  printf '%-32s %-9s %-9s %-7s %-6s %s\n' name topology transport suite init ctas
  for spec in "${selected[@]}"; do IFS='|' read -r a b c d e f <<<"$spec"; printf '%-32s %-9s %-9s %-7s %-6s %s\n' "$a" "$b" "$c" "$d" "$e" "$f"; done
  exit 0
fi

[[ -n $work && -d $work && ! -L $work ]] || { echo '--work must name an existing private directory' >&2; exit 2; }
work=$(cd "$work" && pwd)
for p in "$work/bin" "$work/results" "$work/expected-index" "$work/expected-index.lock"; do
  [[ ! -e $p && ! -L $p ]] || { echo "refusing to overwrite existing path: $p" >&2; exit 2; }
done
for f in nccl_multirank_samegpu.cu nccl-2.30.7-xavier.patch guard_pytorch_build.sh; do
  [[ -f $work/$f ]] || { echo "missing $work/$f" >&2; exit 2; }
done
[[ $nccl_build =~ ^$STAGE/nccl230-(candidate|clean\.[[:alnum:]]{8})$ ]] || { echo "NCCL build directory must be $STAGE/nccl230-candidate or nccl230-clean.XXXXXXXX" >&2; exit 2; }
src=$nccl_build/src inc=$nccl_build/src/build/include libdir=$nccl_build/src/build/lib
lib=$libdir/libnccl.so.2.30.7
[[ -f $inc/nccl.h && -f $lib ]] || { echo "no built NCCL 2.30.7 under $nccl_build (run scripts/llm/build_nccl230_cuda126.sh)" >&2; exit 2; }
for t in git flock timeout sha256sum readlink awk grep sed sort comm stat xavier-cuda-12.6-env; do
  command -v "$t" >/dev/null || { echo "missing tool: $t" >&2; exit 2; }
done

[[ -f $LOCK && ! -L $LOCK ]] || { echo 'build lock unavailable' >&2; exit 2; }
exec 9<"$LOCK"
flock -x -n 9 || { echo 'board busy: the PyTorch build, archive or another validation holds the build lock; nothing started' >&2; exit 4; }
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

sensors() {
  local f value max=0
  for f in /sys/class/thermal/thermal_zone*/temp; do
    [[ -r $f ]] || continue
    value=$(<"$f") || continue
    [[ $value =~ ^[0-9]+$ ]] && ((value > max)) && max=$value
  done
  TEMP_MC=$max
  RAM_PCT=$(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; h=1} END{if (t>0 && h) print int((t-a)*100/t); else print -1}' /proc/meminfo)
}
sensors
((TEMP_MC > 0 && TEMP_MC < 70000 && RAM_PCT >= 0 && RAM_PCT < 92)) || { echo "unsafe or unreadable sensors: ${TEMP_MC}mC RAM=${RAM_PCT}%" >&2; exit 2; }

# NCCL also reads /etc/nccl.conf and ~/.nccl.conf: a file there could silently defeat the gate or force another transport.
for f in /etc/nccl.conf "${HOME:-/nonexistent}/.nccl.conf"; do
  [[ ! -s $f ]] || { echo "refusing to run: $f is non-empty and could override the settings under test" >&2; exit 2; }
done
while IFS= read -r v; do unset "$v"; done < <(compgen -e | grep '^NCCL_' || true)

echo '== scope =='
echo 'single board, same-GPU ranks only: this is not multi-device, inter-board or multi-node NCCL evidence'
echo "== context (read-only) =="
date -u +%Y-%m-%dT%H:%M:%SZ
uname -a
tr -d '\0' </proc/device-tree/model 2>/dev/null || true
echo
if [[ -r /etc/xavier/userland.conf ]]; then grep -E '^[[:space:]]*R36_CUDA_COMPAT' /etc/xavier/userland.conf || echo 'userland.conf: no R36_CUDA_COMPAT line'; fi
xavier-cuda-12.6-env nvcc --version | tail -n 2
echo "sensors: ${TEMP_MC}mC RAM=${RAM_PCT}%  CUDA_VISIBLE_DEVICES=${CUDA_VISIBLE_DEVICES-unset}"
echo "matrix=$matrix nranks=$nranks max_ctas=$max_ctas wait=${wait_s}s case_timeout=${case_timeout}s max_count inproc=$maxc_inproc multiproc=$maxc_multi"

echo '== NCCL tree and library =='
[[ $(git -C "$src" rev-parse HEAD) == "$NCCL_REV" ]] || { echo "NCCL checkout is not $NCCL_REV" >&2; exit 2; }
[[ -z $(git -C "$src" ls-files --others --exclude-standard) ]] || { echo 'untracked files in the NCCL source tree' >&2; exit 2; }
index=$work/expected-index
trap 'rm -f -- "$index" "$index.lock"' EXIT
GIT_INDEX_FILE="$index" git -C "$src" read-tree HEAD
GIT_INDEX_FILE="$index" git -C "$src" apply --cached "$work/nccl-2.30.7-xavier.patch"
GIT_INDEX_FILE="$index" git -C "$src" diff --quiet || { echo 'NCCL source tree is not the pinned revision plus nccl-2.30.7-xavier.patch' >&2; exit 2; }
echo "source: $NCCL_REV + nccl-2.30.7-xavier.patch (verified identical to the working tree)"
sha256sum "$work/nccl-2.30.7-xavier.patch" "$work/nccl_multirank_samegpu.cu" "$SELF" "$lib"
stat -c 'libnccl.so.2.30.7 mtime %y size %s' "$lib"
expected_lib=$(readlink -f "$lib")

echo '== build =='
mkdir "$work/bin" "$work/results"
bin=$work/bin/nccl-multirank
bash "$work/guard_pytorch_build.sh" -- timeout 600 xavier-cuda-12.6-env nvcc --cudart shared -arch=sm_72 -std=c++14 -O1 \
  -I"$inc" "$work/nccl_multirank_samegpu.cu" -L"$libdir" -lnccl -ldl -o "$bin" || { echo 'BUILD FAIL nccl_multirank_samegpu'; exit 1; }
sha256sum "$bin"
export XNR_BIN=$bin

shm_names() { find /dev/shm -maxdepth 1 -name 'nccl-*' -printf '%f\n' 2>/dev/null | sort || true; }

# evaluate CDIR TOPOLOGY TRANSPORT SUITE INIT GUARD_RC : sets VERDICT and REASONS.
# core/dtypes/graph/gate must exit 0 with a RESULT: PASS line in every process. selfcheck and fault are controls that must FAIL in the
# designed way (a checker or failure path that cannot fire proves nothing); for them PASS means the failure was caught as designed.
evaluate() {
  local cdir=$1 topo=$2 transport=$3 suite=$4 init=$5 grc=$6
  local nproc=1 i line r_i note
  local -a rc=() nt=()
  [[ $topo == inproc ]] || nproc=$nranks
  REASONS=()
  if [[ ! -s $cdir/exit-status ]]; then
    REASONS+=("no launcher exit status recorded (guard/timeout exit $grc; see worker.out)")
  else
    for ((i = 0; i < nproc; i++)); do
      line=$(grep "^proc$i " "$cdir/exit-status" || true)
      if [[ -z $line ]]; then REASONS+=("proc$i: no exit status"); rc[i]=-; nt[i]=; continue; fi
      note=
      read -r _ r_i note <<<"$line"
      rc[i]=$r_i
      nt[i]=$note
    done
    case $suite in
      fault)
        for ((i = 0; i < nproc; i++)); do
          [[ ${rc[i]} != - ]] || continue
          if ((i == nranks - 1)); then
            [[ ${rc[i]} == 77 ]] || REASONS+=("proc$i is the injected crash and must exit 77, exited ${rc[i]}")
          else
            [[ ${rc[i]} == 1 || ${rc[i]} == 3 ]] ||
              REASONS+=("survivor proc$i exited ${rc[i]}${nt[i]:+ (${nt[i]})}: it must fail by itself (1 or 3), not hang or need to be stopped")
            grep -q '^FAIL:' "$cdir/proc$i.out" || REASONS+=("survivor proc$i printed no 'FAIL:' diagnosis")
          fi
        done
        ;;
      selfcheck)
        [[ ${rc[0]} == 1 ]] || REASONS+=("verifier control: proc0 exited ${rc[0]}, expected 1")
        grep -q '^SUBTEST FAIL .* mismatches=1 of ' "$cdir/proc0.out" ||
          REASONS+=('verifier control: the injected single-element corruption was not reported as exactly one mismatch')
        ;;
      *)
        for ((i = 0; i < nproc; i++)); do
          [[ ${rc[i]} != - ]] || continue
          if [[ ${rc[i]} != 0 ]]; then REASONS+=("proc$i exited ${rc[i]}${nt[i]:+ (${nt[i]})}"); continue; fi
          grep -q '^RESULT: PASS' "$cdir/proc$i.out" || REASONS+=("proc$i exited 0 without a 'RESULT: PASS' line")
        done
        ;;
    esac
  fi
  local reported_lib
  reported_lib=$(sed -n 's/^INFO .* libnccl=\(.*\)$/\1/p' "$cdir/proc0.out" 2>/dev/null | head -n 1) || true
  if [[ -z $reported_lib ]]; then REASONS+=('proc0 did not report which libnccl it loaded')
  elif [[ $(readlink -f "$reported_lib" 2>/dev/null || true) != "$expected_lib" ]]; then
    REASONS+=("loaded libnccl $reported_lib is not the tested build $expected_lib")
  fi

  local -a logs=()
  shopt -s nullglob
  logs=("$cdir"/nccl.*.log)
  shopt -u nullglob
  P2P=0 SHM=0 NET=0 MULTI_WARN=0 INITS=0
  local need_log=1
  [[ $suite == gate && $topo == inproc && $init == all ]] && need_log=0
  if ((${#logs[@]} > 0)); then
    P2P=$(cat "${logs[@]}" | grep -c ' via P2P/' || true)
    SHM=$(cat "${logs[@]}" | grep -c ' via SHM/' || true)
    NET=$(cat "${logs[@]}" | grep -c ' via NET/Socket' || true)
    MULTI_WARN=$(cat "${logs[@]}" | grep -c 'Multiple Ranks are using the same GPU/Partition' || true)
    INITS=$(cat "${logs[@]}" | grep -c 'Init COMPLETE' || true)
  elif ((need_log)); then
    REASONS+=('no NCCL debug log was produced')
  fi
  if [[ $suite == gate ]]; then
    ((INITS == 0)) || REASONS+=("gate: $INITS communicator(s) initialized although same-GPU ranks must be rejected")
    if [[ $topo == multiproc || $init == group ]]; then
      ((MULTI_WARN > 0)) || REASONS+=("gate: NCCL's 'Multiple Ranks are using the same GPU' rejection message is absent from the logs")
    fi
  elif ((${#logs[@]} > 0)); then
    local rows ranks buses
    rows=$(cat "${logs[@]}" | grep 'Init COMPLETE' | sed -n 's/^.* rank \([0-9][0-9]*\) nranks \([0-9][0-9]*\) cudaDev \([0-9][0-9]*\) nvmlDev \(-*[0-9][0-9]*\) busId \([0-9a-f]*\) commId.*$/\1 \2 \3 \4 \5/p') || true
    INFO_NVML=$(awk '{print $4}' <<<"$rows" | sort -u | paste -sd, -)
    ((INITS == nranks)) || REASONS+=("expected $nranks 'Init COMPLETE' lines, found $INITS")
    ranks=$(awk '{print $1}' <<<"$rows" | sort -n | paste -sd, -)
    [[ $ranks == "$(seq -s, 0 $((nranks - 1)))" ]] || REASONS+=("NCCL initialized ranks [$ranks], expected 0..$((nranks - 1))")
    [[ -z $(awk -v n="$nranks" '$2 != n' <<<"$rows") ]] || REASONS+=("a communicator reports nranks different from $nranks")
    [[ -z $(awk '$3 != 0' <<<"$rows") ]] || REASONS+=('a communicator is not on CUDA device 0')
    buses=$(awk '{print $5}' <<<"$rows" | sort -u | wc -l)
    ((buses == 1)) || REASONS+=("ranks report $buses distinct bus IDs; they must share one GPU")
    ((MULTI_WARN == 0)) || REASONS+=("NCCL still reported duplicate-GPU ranks with NCCL_MULTI_RANK_GPU_ENABLE=1")
    if [[ $suite != fault ]]; then  # the fault control never completes a collective, so it has no transport evidence
      case $transport in
        shm) ((SHM > 0 && P2P == 0 && NET == 0)) || REASONS+=("forced SHM, but channel lines show P2P=$P2P SHM=$SHM NET=$NET") ;;
        net) ((NET > 0 && P2P == 0 && SHM == 0)) || REASONS+=("forced NET/Socket, but channel lines show P2P=$P2P SHM=$SHM NET=$NET") ;;
        *) ((P2P + SHM + NET > 0)) || REASONS+=('no P2P, SHM or NET channel line: the test did not exercise a transport') ;;
      esac
    fi
  fi
  VERDICT=PASS
  ((${#REASONS[@]} == 0)) || VERDICT=FAIL
}

declare -a summary=()
final=0 aborted=0
base_shm=$(shm_names)
for spec in "${selected[@]}"; do
  IFS='|' read -r name topo transport suite init ctas <<<"$spec"
  echo "== case $name (topology=$topo transport=$transport suite=$suite ranks=$nranks) =="
  cdir=$work/results/$name
  mkdir -- "$cdir"
  maxc=$maxc_inproc
  [[ $topo == inproc ]] || maxc=$maxc_multi
  ws=$wait_s
  [[ $suite != fault ]] || ws=10  # stream watchdog; blocking NCCL connection retries have a separate 90 s launcher grace
  e=("LD_LIBRARY_PATH=$libdir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" NCCL_DEBUG=INFO 'NCCL_DEBUG_SUBSYS=INIT,ENV,GRAPH,P2P,SHM,NET,BOOTSTRAP'
    "NCCL_DEBUG_FILE=$cdir/nccl.%h.%p.log" 'NCCL_SOCKET_IFNAME==lo' "XNR_BIN=$bin")
  [[ $suite == gate ]] || e+=(NCCL_MULTI_RANK_GPU_ENABLE=1)
  [[ $ctas != cap ]] || e+=("NCCL_MAX_CTAS=$max_ctas")
  case $transport in
    shm) e+=(NCCL_P2P_DISABLE=1) ;;
    net) e+=(NCCL_P2P_DISABLE=1 NCCL_SHM_DISABLE=1 NCCL_NET=Socket) ;;
  esac
  printf '%s\n' "${e[@]}" >"$cdir/env.txt"
  t0=$SECONDS grc=0
  env "${e[@]}" bash "$work/guard_pytorch_build.sh" -- timeout --kill-after=15 "$((case_timeout + 90))" \
    xavier-cuda-12.6-env bash "$SELF" --case-worker "$cdir" "$topo" "$nranks" "$suite" "$init" "$ws" "$case_timeout" "$maxc" \
    >"$cdir/worker.out" 2>&1 || grc=$?
  elapsed=$((SECONDS - t0))
  evaluate "$cdir" "$topo" "$transport" "$suite" "$init" "$grc"
  # A name appearing during this case is not proof that this test owns it.
  leaked=$(comm -13 <(printf '%s\n' "$base_shm") <(shm_names) || true)
  if [[ -n $leaked ]]; then
    printf 'note: new /dev/shm/nccl-* entries observed; left untouched:\n%s\n' "$leaked"
  fi
  base_shm=$(shm_names)
  line="CASE $name $VERDICT topology=$topo transport=$transport suite=$suite ranks=$nranks p2p_lines=$P2P shm_lines=$SHM net_lines=$NET elapsed=${elapsed}s"
  if [[ $suite == selfcheck || $suite == fault ]]; then line+=' control=failure-expected (PASS = the failure was caught as designed)'; fi
  echo "$line"
  summary+=("$line")
  for f in "$cdir"/proc*.out; do
    grep -h '^RESULT\|^GATE\|^INFO cuda_devices\|^SUBTEST FAIL\|^SUBTEST SKIP' "$f" | sed "s|^|  $(basename "$f"): |" || true
  done
  [[ -z ${INFO_NVML:-} ]] || echo "  NCCL nvmlDev values seen at init: $INFO_NVML (-1 = the Xavier patch's NVML-unavailable path)"
  cat "$cdir"/nccl.*.log 2>/dev/null | grep -h ' NCCL WARN ' | sed 's/^[^ ]* //' | sort | uniq -c | sort -rn | head -n 5 | sed 's/^/  warn: /' || true
  if [[ $VERDICT == FAIL ]]; then
    final=1
    printf '  reason: %s\n' "${REASONS[@]}"
    for f in "$cdir"/proc*.out; do echo "  --- tail of $(basename "$f") ---"; tail -n 25 "$f" | sed 's/^/  | /' || true; done
    echo '  --- worker.out ---'
    tail -n 15 "$cdir/worker.out" | sed 's/^/  | /'
  fi
  unset INFO_NVML
  if grep -q 'safety abort\|unsafe or unreadable start sensors' "$cdir/worker.out"; then
    echo 'SAFETY ABORT: thermal or RAM limit reached; stopping the matrix here'
    aborted=1
    break
  fi
done

echo '== summary =='
printf '%s\n' "${summary[@]}"
passed=$(printf '%s\n' "${summary[@]}" | grep -c ' PASS ' || true)
echo "cases passed: $passed of ${#selected[@]} selected ($((${#summary[@]})) run)"
((aborted == 0)) || final=1
((${#summary[@]} == ${#selected[@]})) || final=1
echo "results kept in: $work/results (per-case env.txt, proc*.out, worker.out, nccl.*.log)"
echo 'SCOPE: same-GPU ranks on one Xavier. Multi-device, inter-board and multi-node NCCL remain unverified.'
if ((final == 0)); then
  if [[ $matrix == quick && -z $cases ]]; then echo 'RUN RESULT: PASS (quick matrix only; run --matrix full for the transport and datatype coverage)'
  else echo 'RUN RESULT: PASS'; fi
else
  echo 'RUN RESULT: FAIL'
fi
exit "$final"
