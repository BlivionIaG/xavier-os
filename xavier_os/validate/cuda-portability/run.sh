#!/usr/bin/env bash
# run.sh - version-neutral CUDA portability runner for the Xavier (AGX, sm_72): check_tools.sh + t_runtime.cu + t_libraries.cu + t_interop.cu.
# Purpose: build and run the standalone portability programs against ONE explicitly named toolkit (e.g. the experimental CUDA 12.6 today, a
#   future 12.9 once someone installs it) and aggregate their results. The runner never decides what the toolkit supports: every verdict comes
#   from the program that exercised the feature. It does not touch the existing suite (../cuda-extended/run.sh).
# Usage:
#   CUDX_CUDA_HOME=/usr/local/cuda-12.6 [CUDX_ENV_CMD=/path/to/env-wrapper] run.sh [--egl | --egl-only] [--imaging | --imaging-only] [--keep] [--help]
#   --egl adds EGL interop; --imaging adds NPP/nvJPEG. The corresponding --*-only option runs just that case.
# Environment:
#   CUDX_CUDA_HOME  REQUIRED, absolute toolkit root (no default, never inferred from PATH or /usr/local/cuda). nvcc is $CUDX_CUDA_HOME/bin/nvcc.
#   CUDX_ENV_CMD    optional executable (absolute path, or a bare name on PATH; no arguments) used as a prefix: "$CUDX_ENV_CMD cmd args...".
#                   Every compile, ldd and run goes through ONE generated launcher: wrapper first, then (inside it) the selected toolkit is
#                   forced: LD_LIBRARY_PATH starts with its lib dirs, PATH starts with its bin dir, CUDA_HOME/CUDA_PATH are set to it, and nvcc
#                   is always called by absolute path. LD_PRELOAD/LD_AUDIT set by the wrapper abort the run, and every binary is checked with
#                   ldd: a toolkit library resolving outside CUDX_CUDA_HOME fails the step. A wrapper therefore cannot switch toolkits silently.
#   CUDX_COMPILE_TIMEOUT (default 600 s), CUDX_TEST_TIMEOUT (default 300 s): per-step limits, positive integers.
#   CUDX_TEMP_MAX_C / CUDX_TEMP_ABORT_C / CUDX_RAM_KILL_PCT: safety thresholds, may only be LOWERED from 70 / 75 / 92 (see Safety).
#   Exported to check_tools.sh and the tests: CUDX_CUDA_HOME, CUDX_NVCC (absolute nvcc), CUDX_NVCC_RELEASE (e.g. 12.6), CUDX_NVCC_VERSION.
# Build: nvcc -arch=sm_72 -O2 SRC -o EXE -L$HOME/lib64 [-L$HOME/lib64/stubs if it exists] -lcublas -lcufft -lcusparse -lcusolver -lcuda -ldl
#   (-arch=sm_72 = sm_72 SASS + compute_72 PTX; nvcc deprecation warnings for older GPU targets are kept in the log, not suppressed.
#    -lcuda links the toolkit stub when the toolkit has one; at run time the DRIVER's libcuda.so.1 is used. If a library of the toolkit is
#    missing, the link or the run fails and the step is a FAIL: nothing is skipped on the runner's own authority.)
# Per-program contract (check_tools.sh follows it too): exit 0 = PASS, 1 = FAIL, 3 = SKIP/UNSUPPORTED (the program names what and why).
#   Any other exit code (crash, signal, timeout 124) and any compile/link error is a FAIL. A missing source file is a FAIL.
# Safety (same limits as ../cuda-extended/run.sh; the board runs MODE_15W_DESKTOP, MAXN is not approved): the runner FAILS CLOSED. It refuses to start
#   (exit 2) unless the hottest /sys/class/thermal zone and /proc/meminfo are readable and pgrep is available, or while another heavy build (ninja,
#   cc1plus, cicc, ptxas, nvcc, fatbinary: e.g. the PyTorch build) is running. While a step runs, the runner itself samples temperature and RAM
#   use every second; a step is not started at or above 70 C, and the running step is sent SIGTERM (timeout(1) then stops its whole process group
#   and escalates to SIGKILL) at 75 C or 92 % RAM use, or when a sensor becomes unreadable; a killed step is a FAIL. The runner holds at most one
#   child, never records PIDs and leaves no delayed kill tasks. It writes no sysfs/UEFI/boot file, never changes a clock or power mode, never reboots.
# Runner exit: 1 if any step FAILED | 2 usage or preflight error (nothing was built or run) | 3 no FAIL but at least one SKIP (NOT a full pass:
#   unsupported features stay visible) | 0 every step PASSED.
# Temp workspace: one mktemp -d directory, removed on exit (also on INT/TERM) unless --keep.
set -uo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SOURCES=(t_runtime.cu t_libraries.cu t_interop.cu)
TOOLS=check_tools.sh
LIBS=(-lcublas -lcufft -lcusparse -lcusolver -lcuda -ldl)

die() { echo "cuda-portability: $*" >&2; exit 2; }
usage() { sed -n '2,33p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
((BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1))) || die "bash >= 5.1 required (found $BASH_VERSION)"

KEEP=0 ONLY=''
while (($#)); do
  case $1 in
    --egl) SOURCES+=(t_egl_interop.cu) ;;
    --imaging) SOURCES+=(t_imaging.cu) ;;
    --egl-only | --imaging-only) [[ -z $ONLY ]] || die "only one --*-only option is allowed"; ONLY=$1 ;;
    --keep) KEEP=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done
if [[ -n $ONLY ]]; then
  ((${#SOURCES[@]} == 3)) || die "--*-only cannot be combined with --egl or --imaging"
  if [[ $ONLY == --egl-only ]]; then SOURCES=(t_egl_interop.cu); else SOURCES=(t_imaging.cu); fi
fi

# ---- inputs -----------------------------------------------------------------------------------------------------------------------------
[[ -n ${CUDX_CUDA_HOME:-} ]] || die "CUDX_CUDA_HOME is required (absolute toolkit root, e.g. /usr/local/cuda-12.6); there is no default"
CUDA_HOME=${CUDX_CUDA_HOME%/}
[[ $CUDA_HOME == /* ]] || die "CUDX_CUDA_HOME must be absolute: $CUDX_CUDA_HOME"
[[ $CUDA_HOME != *[[:space:]:]* ]] || die "CUDX_CUDA_HOME must not contain whitespace or ':'"
[[ -d $CUDA_HOME ]] || die "CUDX_CUDA_HOME is not a directory: $CUDA_HOME"
NVCC_BIN=$CUDA_HOME/bin/nvcc
[[ -f $NVCC_BIN && -x $NVCC_BIN ]] || die "no executable nvcc at $NVCC_BIN"
REAL_HOME=$(cd "$CUDA_HOME" && pwd -P) || die "cannot resolve $CUDA_HOME"

ENV_CMD=''
if [[ -n ${CUDX_ENV_CMD:-} ]]; then
  [[ $CUDX_ENV_CMD != *[[:space:]]* ]] || die "CUDX_ENV_CMD must be a single executable without arguments: $CUDX_ENV_CMD"
  if [[ $CUDX_ENV_CMD == /* ]]; then ENV_CMD=$CUDX_ENV_CMD; else ENV_CMD=$(command -v -- "$CUDX_ENV_CMD" || true); fi
  [[ -n $ENV_CMD && -f $ENV_CMD && -x $ENV_CMD ]] || die "CUDX_ENV_CMD is not an executable file: $CUDX_ENV_CMD"
fi

CTO=${CUDX_COMPILE_TIMEOUT:-600} TTO=${CUDX_TEST_TIMEOUT:-300}
[[ $CTO =~ ^[1-9][0-9]*$ && $TTO =~ ^[1-9][0-9]*$ ]] || die "CUDX_COMPILE_TIMEOUT and CUDX_TEST_TIMEOUT must be positive integers"
TIMEOUT=$(command -v timeout || command -v gtimeout || true)
[[ -n $TIMEOUT ]] || die "timeout(1) not found"
if command -v sha256sum >/dev/null 2>&1; then SHA=(sha256sum)
elif command -v shasum >/dev/null 2>&1; then SHA=(shasum -a 256)
else die "neither sha256sum nor shasum found"; fi
command -v ldd >/dev/null 2>&1 || die "ldd not found (needed to prove the binaries link the selected toolkit)"
command -v pgrep >/dev/null 2>&1 || die "pgrep not found (needed for the concurrent-build guard)"

# Safety thresholds: defaults are the cuda-extended limits and can only be lowered.
TEMP_MAX_C=70 TEMP_ABORT_C=75 RAM_KILL_PCT=92
lower() { # lower NAME ENVVAR: apply the override if it is an integer in [1, default]
  local v=${!2:-}
  [[ -z $v ]] && return 0
  [[ $v =~ ^[1-9][0-9]*$ ]] && ((v <= ${!1})) || die "$2=$v must be an integer between 1 and ${!1} (limits can only be lowered)"
  printf -v "$1" '%s' "$v"
}
lower TEMP_MAX_C CUDX_TEMP_MAX_C; lower TEMP_ABORT_C CUDX_TEMP_ABORT_C; lower RAM_KILL_PCT CUDX_RAM_KILL_PCT

# ---- sensors ----------------------------------------------------------------------------------------------------------------------------
max_temp_mc() { # hottest thermal zone in milli-degrees C; 0 if none is readable
  local m=0 t z
  for z in /sys/class/thermal/thermal_zone*/temp; do
    [[ -r $z ]] || continue
    t=$(<"$z") 2>/dev/null || continue
    [[ $t =~ ^[0-9]+$ ]] && ((t > m)) && m=$t
  done
  echo "$m"
}
used_pct() { # (MemTotal-MemAvailable)/MemTotal in %; -1 if unreadable
  awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2; h=1} END{ if (t>0 && h) printf "%d", (t-a)*100/t; else print -1 }' /proc/meminfo 2>/dev/null || echo -1
}
T0=$(max_temp_mc); U0=$(used_pct)
((T0 > 0)) || die "no readable /sys/class/thermal/thermal_zone*/temp: the thermal safeguard cannot be provided, refusing to run (this runner is for the board)"
((U0 >= 0)) || die "/proc/meminfo has no MemTotal/MemAvailable: the memory safeguard cannot be provided, refusing to run"
((T0 < TEMP_MAX_C * 1000)) || die "board too hot to start: $((T0 / 1000)) C >= ${TEMP_MAX_C} C"
((U0 < RAM_KILL_PCT)) || die "RAM use ${U0} % >= ${RAM_KILL_PCT} % before the start"
busy=$(pgrep -l -x 'ninja|cc1plus|cicc|ptxas|nvcc|fatbinary' 2>/dev/null | head -n 5 | tr '\n' ';')
[[ -z $busy ]] || die "a heavy build is running (${busy%;}); refusing to run next to it (e.g. wait for the PyTorch build)"

# ---- workspace --------------------------------------------------------------------------------------------------------------------------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/cuda-portability.XXXXXX") || die "mktemp failed"
[[ -d $WORK && $WORK == /* ]] || die "bad workspace '$WORK'"
# Stop the step that may still be running (job spec: only a job bash still owns is signalled) and wait for it, so no process outlives the
# runner or uses the workspace after it is removed. timeout(1) escalates to SIGKILL by itself within its --kill-after.
cleanup() {
  trap '' INT TERM
  kill -TERM %% 2>/dev/null
  wait 2>/dev/null
  if ((KEEP)); then echo "workspace kept: $WORK"; else rm -rf -- "$WORK"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---- toolkit launcher ---------------------------------------------------------------------------------------------------------------------
RT_LIBS=''
for d in "$CUDA_HOME/lib64" "$CUDA_HOME/targets/aarch64-linux/lib"; do # stubs excluded on purpose: they must never satisfy a run
  [[ -d $d ]] && RT_LIBS=${RT_LIBS:+$RT_LIBS:}$d
done
[[ -n $RT_LIBS ]] || die "no lib64 or targets/aarch64-linux/lib under $CUDA_HOME"
LINK_L=("-L$CUDA_HOME/lib64")
[[ -d $CUDA_HOME/lib64/stubs ]] && LINK_L+=("-L$CUDA_HOME/lib64/stubs")
[[ -d $CUDA_HOME/lib64 ]] || LINK_L=()

# A real executable (timeout(1) cannot run shell functions): [ENV_CMD] sh -c 'force the toolkit; exec "$@"'.
WRAP=$WORK/launch.sh
{
  echo '#!/bin/sh'
  echo "inner='LD_LIBRARY_PATH=\"\$1\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}\"; CUDA_HOME=\$2; CUDA_PATH=\$2; PATH=\"\$2/bin:\$PATH\"; export LD_LIBRARY_PATH CUDA_HOME CUDA_PATH PATH; shift 2; exec \"\$@\"'"
  printf 'exec %s sh -c "$inner" sh %q %q "$@"\n' "${ENV_CMD:+$(printf '%q' "$ENV_CMD")}" "$RT_LIBS" "$CUDA_HOME"
} >"$WRAP"
chmod 700 "$WRAP"

# ---- toolkit identity ---------------------------------------------------------------------------------------------------------------------
NVCC_OUT=$("$WRAP" "$NVCC_BIN" --version 2>&1) || { echo "$NVCC_OUT" >&2; die "nvcc --version failed ($NVCC_BIN)"; }
NVCC_REL=$(sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\),.*/\1/p' <<<"$NVCC_OUT" | head -n1)
NVCC_VER=$(sed -n 's/.*release [0-9.]*, V\([0-9.]*\).*/\1/p' <<<"$NVCC_OUT" | head -n1)
[[ -n $NVCC_REL && -n $NVCC_VER ]] || { echo "$NVCC_OUT" >&2; die "cannot parse the release from nvcc --version"; }
# Never mix toolkits: directory name, version.json and nvcc must agree when they state a version.
base=${REAL_HOME##*/}
if [[ $base =~ ^cuda-([0-9]+\.[0-9]+)$ && ${BASH_REMATCH[1]} != "$NVCC_REL" ]]; then
  die "toolkit mix: $REAL_HOME is named for ${BASH_REMATCH[1]} but its nvcc is release $NVCC_REL"
fi
JSON_VER=''
if [[ -r $CUDA_HOME/version.json ]]; then
  JSON_VER=$(tr -d '\n' <"$CUDA_HOME/version.json" | sed -n 's/.*"cuda" *: *{[^}]*"version" *: *"\([^"]*\)".*/\1/p')
  if [[ -n $JSON_VER && $JSON_VER != "$NVCC_REL"* ]]; then
    die "toolkit mix: version.json says CUDA $JSON_VER but nvcc is release $NVCC_REL"
  fi
fi
# Inspect the wrapper environment for preloads; only selected non-secret settings are printed below.
WENV=$("$WRAP" sh -c 'env' 2>&1) || die "launcher failed: $WENV"
for v in LD_PRELOAD LD_AUDIT; do
  grep -q "^$v=." <<<"$WENV" && die "the environment wrapper sets $v ($(grep "^$v=" <<<"$WENV")); refusing to run"
done
PATH_NVCC=$("$WRAP" sh -c 'command -v nvcc' 2>/dev/null || true)
[[ -z $PATH_NVCC || $PATH_NVCC -ef $NVCC_BIN ]] || die "nvcc on PATH inside the launcher is $PATH_NVCC, not $NVCC_BIN"
export CUDX_CUDA_HOME=$CUDA_HOME CUDX_NVCC=$NVCC_BIN CUDX_NVCC_RELEASE=$NVCC_REL CUDX_NVCC_VERSION=$NVCC_VER

# ---- guard sensors ------------------------------------------------------------------------------------------------------------------------
MON_LOG=$WORK/monitor.log
: >"$MON_LOG"
# sample_sensors: logs "epoch temp_mC ram_pct" and sets REASON when a kill limit is reached or a sensor is unreadable.
sample_sensors() {
  local t u
  t=$(max_temp_mc); u=$(used_pct)
  echo "$(date +%s) $t $u" >>"$MON_LOG"
  REASON=''
  ((t >= TEMP_ABORT_C * 1000)) && REASON="temperature $((t / 1000)) C >= ${TEMP_ABORT_C} C"
  ((u >= RAM_KILL_PCT)) && REASON="RAM use ${u} % >= ${RAM_KILL_PCT} %"
  ((t == 0 || u < 0)) && REASON="safety sensor unreadable (temp=${t} mC, RAM=${u} %)"
  return 0
}
peaks_since() { awk -v s="$1" '$1 >= s { n++; if ($2 > t) t = $2; if ($3 > u) u = $3 } END { if (n) printf "%d C, RAM %d %% (%d samples)", t / 1000, u, n; else print "no monitor sample" }' "$MON_LOG"; }

# ---- header -------------------------------------------------------------------------------------------------------------------------------
echo "== cuda-portability: toolkit CUDA $NVCC_VER (nvcc release $NVCC_REL), target sm_72"
echo "date (UTC)    : $(date -u +%FT%TZ)"
echo "host / kernel : $(hostname 2>/dev/null || echo unknown) / $(uname -srm)"
echo "CUDX_CUDA_HOME: $CUDA_HOME (real: $REAL_HOME)${JSON_VER:+  version.json: $JSON_VER}"
echo "nvcc          : $NVCC_BIN"
sed 's/^/                /' <<<"$NVCC_OUT"
echo "env command   : ${ENV_CMD:-<none>}"
echo "runtime libs  : $RT_LIBS (first on LD_LIBRARY_PATH); PATH starts with $CUDA_HOME/bin"
echo "selected environment:"
{ grep -E '^(CUDA_HOME|CUDA_PATH|CUDA_VISIBLE_DEVICES|LD_LIBRARY_PATH|NVIDIA_VISIBLE_DEVICES)=' <<<"$WENV" | sort | sed 's/^/                /'; } || true
echo "host compiler : $("$WRAP" sh -c 'c++ --version 2>&1 | head -n1' 2>&1 || echo unknown)"
echo "timeouts      : compile ${CTO}s, run ${TTO}s"
echo "safety        : start < ${TEMP_MAX_C} C, kill at ${TEMP_ABORT_C} C or ${RAM_KILL_PCT} % RAM; now $((T0 / 1000)) C, RAM ${U0} %"
echo "sha256:"
for f in run.sh "$TOOLS" "${SOURCES[@]}"; do
  if [[ -f $DIR/$f ]]; then printf '  %s  %s\n' "$("${SHA[@]}" <"$DIR/$f" | cut -d' ' -f1)" "$f"; else printf '  %-64s  %s\n' MISSING "$f"; fi
done

# ---- step bookkeeping ---------------------------------------------------------------------------------------------------------------------
N_STEP=() S_STAT=() S_WHY=()
record() { N_STEP+=("$1"); S_STAT+=("$2"); S_WHY+=("$3"); }
show_log() { [[ -r $1 ]] && sed 's/^/    | /' "$1"; return 0; }
show_tail() { tail -n 60 "$1" | sed 's/^/    | /'; }
qcmd() { local o='' a; for a in "$@"; do o+=$(printf '%q ' "$a"); done; printf '%s' "${o% }"; }

# guarded LIMIT LOG CMD...: runs CMD via the launcher under timeout(1) and polls the sensors while it runs; sets GRC (exit code) and GKILL (reason,
# if the guard stopped it). Ownership: the runner has at most ONE background job (the step) and never stores its PID for later signalling. The guard
# signals it with the job spec %% (bash refuses a job it has already reaped, so a recycled PID can never be hit), once, SIGTERM only: timeout(1)
# forwards it to its whole process group and, via --kill-after, escalates to SIGKILL itself. No separate monitor process, no delayed kill tasks.
guarded() {
  local to=$1 log=$2 t tick=0
  shift 2
  GRC=0 GKILL=''
  t=$(max_temp_mc)
  if ((t >= TEMP_MAX_C * 1000)); then GRC=125 GKILL="thermal guard: $((t / 1000)) C >= ${TEMP_MAX_C} C, step not started"; return 0; fi
  GSTART=$(date +%s)
  "$TIMEOUT" --kill-after=10 "$to" "$WRAP" "$@" >"$log" 2>&1 &
  local child=$!
  while [[ -n $(jobs -rp) ]]; do
    if ((tick % 10 == 0)) && [[ -z $GKILL ]]; then
      sample_sensors
      if [[ -n $REASON ]]; then GKILL=$REASON; kill -TERM %% 2>/dev/null; fi
    fi
    tick=$((tick + 1))
    sleep 0.1
  done
  wait "$child"
  GRC=$?
  return 0
}

# Verdict from the program's exit status: 0 PASS, 1 FAIL, 3 SKIP, anything else FAIL.
verdict() { # verdict STEP RC
  if [[ -n $GKILL ]]; then record "$1" FAIL "killed by the safety guard: $GKILL"; return; fi
  case $2 in
    0) record "$1" PASS "exit 0" ;;
    3) record "$1" SKIP "exit 3 (program reported SKIP/UNSUPPORTED; see its output)" ;;
    1) record "$1" FAIL "exit 1 (program reported FAIL)" ;;
    124 | 137) record "$1" FAIL "timed out (exit $2)" ;;
    *) record "$1" FAIL "unexpected exit $2" ;;
  esac
}

# Libraries of the selected toolkit must not resolve anywhere else (CUDA 12.2 vs 12.6 mixing). libcuda.so.1 is the driver and is reported only.
check_linkage() { # check_linkage EXE -> 0 ok, 1 mixed/unresolved
  local out line name path real bad=0
  out=$("$WRAP" ldd "$1" 2>&1) || { echo "    ldd failed: $out"; return 1; }
  while IFS= read -r line; do
    case $line in
      *"not found"*) echo "    UNRESOLVED: ${line# }"; bad=1; continue ;;
      *"=>"*) ;;
      *) continue ;;
    esac
    name=${line%%=>*}; name=${name//[[:space:]]/}
    path=${line#*=>}; path=${path# }; path=${path%% (*}
    case $name in
      libcuda.so*) echo "    driver lib: $name => $path"; continue ;;
      libcudart* | libcublas* | libcufft* | libcusparse* | libcurand* | libcusolver* | libnvrtc* | libnvJitLink* | libnvfatbin* | libcudnn* | libnpp* | libnvjpeg*) ;;
      *) continue ;;
    esac
    real=$(readlink -f -- "$path" 2>/dev/null || echo "$path")
    if [[ $path == "$CUDA_HOME"/* || $path == "$REAL_HOME"/* || $real == "$REAL_HOME"/* ]]; then
      echo "    toolkit lib: $name => $path"
    else
      echo "    MIXED: $name => $path (real $real) is outside $REAL_HOME"; bad=1
    fi
  done <<<"$out"
  return "$bad"
}

run_tools() {
  local s=$TOOLS log=$WORK/$TOOLS.log
  echo; echo "---- $s"
  if [[ ! -f $DIR/$s ]]; then echo "    missing: $DIR/$s"; record "$s" FAIL "script missing"; return; fi
  echo "    cmd: $(qcmd bash "$DIR/$s")"
  guarded "$TTO" "$log" bash "$DIR/$s"
  [[ -n $GKILL ]] && echo "    $GKILL"
  show_log "$log"
  echo "    peak since start: $(peaks_since "${GSTART:-0}")"
  verdict "$s" "$GRC"
}

run_source() {
  local src=$1 stem=${1%.cu} exe log
  exe=$WORK/$stem log=$WORK/$stem.build.log
  echo; echo "---- $src"
  if [[ ! -f $DIR/$src ]]; then echo "    missing: $DIR/$src"; record "$stem" FAIL "source missing"; return; fi
  local cmd=("$NVCC_BIN" -arch=sm_72 -O2 "$DIR/$src" -o "$exe" ${LINK_L[@]+"${LINK_L[@]}"} "${LIBS[@]}")
  if [[ $src == t_imaging.cu ]]; then
    cmd+=(--cudart shared -DT_IMAGING_NPP=1 -DT_IMAGING_NVJPEG=1 -lnppc -lnppial -lnppicc -lnppidei -lnppif -lnppig -lnppist -lnvjpeg)
  fi
  command -v nice >/dev/null 2>&1 && cmd=(nice -n 10 "${cmd[@]}")
  echo "    compile: $(qcmd "${cmd[@]}")"
  guarded "$CTO" "$log" "${cmd[@]}"
  if [[ -n $GKILL ]]; then echo "    $GKILL"; record "$stem" FAIL "killed by the safety guard: $GKILL"; return; fi
  if ((GRC != 0)) || [[ ! -x $exe ]]; then
    echo "    compile/link FAILED (exit $GRC); last lines of the log:"
    show_tail "$log"
    record "$stem" FAIL "compile/link failed (exit $GRC)"
    return
  fi
  echo "    compiled; warning lines in build log: $(grep -ci 'warning' "$log" || true)"
  if ! check_linkage "$exe"; then
    record "$stem" FAIL "linked libraries unresolved or outside $REAL_HOME"
    return
  fi
  echo "    run: $(qcmd "$exe")"
  guarded "$TTO" "$WORK/$stem.out" "$exe"
  [[ -n $GKILL ]] && echo "    $GKILL"
  show_log "$WORK/$stem.out"
  echo "    peak since start: $(peaks_since "${GSTART:-0}")"
  verdict "$stem" "$GRC"
}

[[ -n $ONLY ]] || run_tools
for s in "${SOURCES[@]}"; do run_source "$s"; done

# ---- summary ------------------------------------------------------------------------------------------------------------------------------
echo; echo "== summary: CUDA $NVCC_VER (release $NVCC_REL), sm_72, CUDX_CUDA_HOME=$CUDA_HOME; whole run peak: $(peaks_since 0)"
np=0 nf=0 ns=0
for i in "${!N_STEP[@]}"; do
  printf '  %-5s %-14s %s\n' "${S_STAT[i]}" "${N_STEP[i]}" "${S_WHY[i]}"
  case ${S_STAT[i]} in PASS) np=$((np + 1)) ;; FAIL) nf=$((nf + 1)) ;; SKIP) ns=$((ns + 1)) ;; esac
done
echo "  PASS=$np FAIL=$nf SKIP=$ns"
if ((nf)); then echo "RESULT: FAIL"; exit 1; fi
if ((ns)); then echo "RESULT: INCOMPLETE - $ns step(s) SKIPPED/UNSUPPORTED; this is not a full pass"; exit 3; fi
echo "RESULT: PASS (only what the programs above exercised on this toolkit; nothing else is implied)"
exit 0
