#!/usr/bin/env bash
# shellcheck disable=SC2329
# run.sh - CUDA extended test suite for the Xavier (CUDX-01..26): replayable on every boot entry that runs the NVIDIA GPU stack.
# Purpose: prove that CUDA works beyond the one-line sanity of xavier-validate (GPU-03..06): streams/events, managed memory, graphs, cooperative
#   groups, NVRTC + driver API, Volta tensor cores, cuBLAS/cuBLASLt/cuFFT/cuRAND/cuSPARSE/cuSOLVER, compute-sanitizer, multi-process sharing,
#   a 16 GiB memory stress, llama-bench against the per-entry baseline, a CUDA load next to the Hyprland session, GPU cap, thermal ceiling, kernel log.
# Why: "build proper tests we can replay to validate cuda and other features" (user, 2026-11-12). One entry point, per-test ids, thresholds in
#   thresholds.conf, PASS/FAIL/WARN/SKIP like xavier-validate, JSON in the same schema (xavier_os/validate/xavier-validate) plus a TSV.
# Usage (on the board, normal user is enough; sudo only widens what the kernel-log check can read):
#   run.sh [--profile auto|primary|rescue|mainline-l3|mainline-l4] [--only ID|GROUP[,..]] [--skip ID[,..]] [--list] [--dry-run]
#          [--bench MODEL.gguf] [--llama-bench PATH] [--no-session] [--no-stress] [--out DIR [--tag T]] [--json FILE] [--tsv FILE]
#          [--keep] [--strict] [--quiet]
#   Copy the whole directory to the board first (README.md: tar | ssh xavier tar -x), the suite needs data/, catalogue.tsv and thresholds.conf.
# Environment: any threshold of thresholds.conf can be overridden (MEM_GIB=20 run.sh --only CUDX-19); CUDX_CUDA_HOME (default follows the
#   userland decision: 12.6 on an R36 boot when installed, 12.2 otherwise),
#   CUDX_ENV_CMD (default xavier-cuda-env, else cuda-12.2-env, else plain LD_LIBRARY_PATH), CUDX_CACHE=DIR keeps compiled binaries between runs,
#   CUDX_ROOT=DIR reads /proc and /sys from a fixture tree (tests/selftest.sh), CUDX_NVCC="cmd" replaces nvcc (the self-test stub).
# Exit codes: 0 no blocker failed (WARN/SKIP do not count; --strict counts WARN) | 1 at least one FAIL | 2 usage error or a check that crashed.
# Safety (the board runs MODE_15W_DESKTOP, MAXN is not approved): a background monitor samples the hottest thermal zone, RAM use and the GPU devfreq
#   clock once a second; a test is not started at or above TEMP_MAX_C (70 C), and the running test is killed at TEMP_ABORT_C (75 C) or RAM_KILL_PCT (92 %).
#   The suite never writes a sysfs/UEFI/boot file, never changes a clock or power mode and never reboots.
# Idempotent: all files live in one temp directory (removed on exit unless --keep); nothing is installed.
# No `set -e` on purpose (same as xavier-validate): a failing test must be recorded, not abort the suite; every status is derived explicitly.
set -uo pipefail

CUDX_VERSION=0.1.0
CUDX_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DATA=$CUDX_DIR/data
CATALOGUE=${CUDX_CATALOGUE:-$CUDX_DIR/catalogue.tsv}
R=${CUDX_ROOT:-}
R=${R%/}

PROFILE_ARG=auto ONLY='' SKIP='' LIST=0 DRY=0 BENCH_MODEL='' LB_ARG='' NO_SESSION=0 NO_STRESS=0 OUT_DIR='' TAG='' JSON_OUT='' TSV_OUT='' KEEP=0 STRICT=0 QUIET=0
usage() { sed -n '3,22p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { echo "cuda-extended: $*" >&2; exit 2; }
while (($#)); do
  case $1 in
    --profile) PROFILE_ARG=${2:?--profile needs a value}; shift ;;
    --only) ONLY="$ONLY,${2:?--only needs an ID}"; shift ;;
    --skip) SKIP="$SKIP,${2:?--skip needs an ID}"; shift ;;
    --list) LIST=1 ;;
    --dry-run) DRY=1 ;;
    --bench) BENCH_MODEL=${2:?--bench needs a model file}; shift ;;
    --llama-bench) LB_ARG=${2:?--llama-bench needs a path}; shift ;;
    --no-session) NO_SESSION=1 ;;
    --no-stress) NO_STRESS=1 ;;
    --out) OUT_DIR=${2:?--out needs a directory}; shift ;;
    --tag) TAG=${2:?--tag needs a label}; shift ;;
    --json) JSON_OUT=${2:?--json needs a file}; shift ;;
    --tsv) TSV_OUT=${2:?--tsv needs a file}; shift ;;
    --keep) KEEP=1 ;;
    --strict) STRICT=1 ;;
    --quiet) QUIET=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option $1 (see --help)" ;;
  esac
  shift
done

# ---- thresholds: thresholds.conf, but an environment variable of the same name wins -----------------------------------------------------
THR=${CUDX_THRESHOLDS:-$CUDX_DIR/thresholds.conf}
[[ -r $THR ]] || die "no thresholds file at $THR"
declare -A _ENVSAVE=()
while IFS= read -r _n; do
  [[ -n ${!_n+x} ]] && _ENVSAVE[$_n]=${!_n}
done < <(sed -n 's/^\([A-Za-z_][A-Za-z0-9_]*\)=.*/\1/p' "$THR")
# shellcheck source=thresholds.conf
source "$THR"
for _n in "${!_ENVSAVE[@]}"; do printf -v "$_n" '%s' "${_ENVSAVE[$_n]}"; done
# The default toolkit follows the userland decision (ADR 0024): CUDA 12.6 on an R36 boot when installed, 12.2 otherwise.
# An explicit CUDX_CUDA_HOME or DEFAULT_TOOLKIT_RELEASE still wins.
XU_DEFAULT_CUDA=/usr/local/cuda-12.2
if [[ $(cat /run/xavier/userland 2>/dev/null) == r36 && -x /usr/local/cuda-12.6/bin/nvcc ]]; then XU_DEFAULT_CUDA=/usr/local/cuda-12.6; fi
[[ -n ${_ENVSAVE[DEFAULT_TOOLKIT_RELEASE]:-} ]] || DEFAULT_TOOLKIT_RELEASE=${XU_DEFAULT_CUDA##*/cuda-}

# ---- helpers: reading the system (live or fixture) --------------------------------------------------------------------------------------
rf() { [[ -r $R$1 ]] || return 1; cat -- "$R$1" 2>/dev/null; }
rv() { local v; v=$(rf "$1" 2>/dev/null | tr -d '\0') || return 1; printf '%s' "${v%%$'\n'*}"; }
json_esc() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\r'/ }; s=${s//$'\n'/ }; s=${s//$'\t'/ }
  printf '%s' "$s"
}
TIMEOUT=$(command -v timeout || command -v gtimeout || true)
[[ -n $TIMEOUT ]] || die "timeout(1) not found"
# (shellcheck SC2329 is disabled file-wide at the top: the chk_* functions are called indirectly)

# ---- profile ----------------------------------------------------------------------------------------------------------------------------
ALL_PROFILES="primary rescue mainline-l1 mainline-l2 mainline-l3 mainline-l4"
detect_profile() {
  local kv cmd
  kv=$(rv /proc/sys/kernel/osrelease) || return 1
  cmd=$(rv /proc/cmdline) || cmd=
  case $kv in
    5.10.*) [[ -s $R/etc/xavier-usb-release ]] && echo rescue || echo primary ;;
    6.*-gpu | 7.*-gpu) [[ $cmd == *modprobe.blacklist=*tegra_drm* ]] && echo mainline-l4 || echo mainline-l3 ;;
    6.* | 7.*) [[ $cmd == *modprobe.blacklist=tegra_drm* ]] && echo mainline-l1 || echo mainline-l2 ;;
    *) return 1 ;;
  esac
}
if ((LIST)) && [[ $PROFILE_ARG == auto ]]; then PROFILE_ARG=all; fi
if [[ $PROFILE_ARG == auto ]]; then
  PROFILE=$(detect_profile) || die "cannot derive the profile from the kernel release; pass --profile"
  PROFILE_SRC=auto
else
  PROFILE=$PROFILE_ARG PROFILE_SRC=given
  [[ $PROFILE == all || " $ALL_PROFILES " == *" $PROFILE "* ]] || die "unknown profile '$PROFILE' (one of: $ALL_PROFILES auto)"
fi
PKEY=${PROFILE//-/_}

# ---- catalogue --------------------------------------------------------------------------------------------------------------------------
[[ -r $CATALOGUE ]] || die "no catalogue at $CATALOGUE"
declare -a C_ID=() C_GROUP=() C_PROF=() C_SEV=() C_KIND=() C_DESC=() C_HOW=() C_PASS=()
while IFS=$'\t' read -r id group profs sev kind desc how pass; do
  [[ -z $id || $id == \#* || $id == id ]] && continue
  [[ $sev == blocker || $sev == warn ]] || die "catalogue: $id has severity '$sev'"
  [[ $kind == file || $kind == cmd || $kind == bench ]] || die "catalogue: $id has kind '$kind'"
  C_ID+=("$id") C_GROUP+=("$group") C_PROF+=("$profs") C_SEV+=("$sev") C_KIND+=("$kind") C_DESC+=("$desc") C_HOW+=("$how") C_PASS+=("$pass")
done <"$CATALOGUE"
((${#C_ID[@]})) || die "empty catalogue"
applies() { [[ $PROFILE == all ]] || [[ ",${C_PROF[$1]}," == *",$PROFILE,"* ]]; }
sel() { # sel ID GROUP LIST
  local t; local IFS=,
  for t in $3; do [[ -z $t ]] && continue; [[ $t == "$1" || $t == "$2" ]] && return 0; done
  return 1
}

if ((LIST)); then
  for i in "${!C_ID[@]}"; do
    applies "$i" || continue
    printf '%-8s %-12s %-7s %-6s %s\n' "${C_ID[i]}" "${C_GROUP[i]}" "${C_SEV[i]}" "${C_KIND[i]}" "${C_DESC[i]}"
  done
  exit 0
fi
if [[ -n $ONLY ]]; then
  for t in ${ONLY//,/ }; do
    found=0
    for i in "${!C_ID[@]}"; do [[ ${C_ID[i]} == "$t" || ${C_GROUP[i]} == "$t" ]] && found=1; done
    ((found)) || die "--only: '$t' is neither a check ID nor a group"
  done
fi

# ---- run context ------------------------------------------------------------------------------------------------------------------------
host=$(rv /etc/hostname) || host=$(hostname 2>/dev/null || echo unknown)
kernel=$(rv /proc/sys/kernel/osrelease) || kernel=unknown
boot_id=$(rv /proc/sys/kernel/random/boot_id) || boot_id=unknown
date_utc=$(date -u +%FT%TZ)
STAMP=$(date -u +%Y%m%dT%H%M%SZ)

if [[ $PROFILE == mainline-l1 || $PROFILE == mainline-l2 ]]; then
  echo "== xavier cuda-extended $CUDX_VERSION profile=$PROFILE kernel=$kernel: this boot entry has no NVIDIA GPU driver (L1/L2 are display/boot rungs): nothing to test, exit 0"
  exit 0
fi

CUDA_HOME=${CUDX_CUDA_HOME:-$XU_DEFAULT_CUDA}
if [[ -n ${CUDX_ENV_CMD+x} ]]; then
  read -r -a ENVCMD <<<"$CUDX_ENV_CMD"
elif command -v xavier-cuda-env >/dev/null 2>&1; then ENVCMD=(xavier-cuda-env)
elif command -v cuda-12.2-env >/dev/null 2>&1; then ENVCMD=(cuda-12.2-env)
else ENVCMD=(env "LD_LIBRARY_PATH=$CUDA_HOME/lib64" "PATH=$CUDA_HOME/bin:$PATH")
fi
if [[ -n ${CUDX_NVCC:-} ]]; then read -r -a NVCC <<<"$CUDX_NVCC"; else NVCC=("${ENVCMD[@]}" nvcc); fi
SANITIZER=${CUDX_SANITIZER:-$CUDA_HOME/bin/compute-sanitizer}
TEGRASTATS=${CUDX_TEGRASTATS:-tegrastats}

((DRY)) && WORK=$(mktemp -d "${TMPDIR:-/var/tmp}/cuda-extended-dry.XXXXXX") || WORK=$(mktemp -d "${CUDX_WORKROOT:-${TMPDIR:-/var/tmp}}/cuda-extended.XXXXXX") || die "cannot create a work directory"
BIN=${CUDX_CACHE:-$WORK/bin}
mkdir -p "$BIN" || die "cannot create $BIN"
MON_LOG=$WORK/mon.log MON_PIDS=$WORK/mon.pids
: >"$MON_LOG"; : >"$MON_PIDS"
MON_PID=''
cleanup() {
  [[ -z $MON_PID ]] || kill "$MON_PID" 2>/dev/null
  if ((KEEP)); then echo "work directory kept: $WORK"; else rm -rf "$WORK"; fi
}
trap cleanup EXIT

# ---- sensors ----------------------------------------------------------------------------------------------------------------------------
max_temp_mc() { # hottest thermal zone in milli-degrees C
  local m=0 t z
  for z in "$R"/sys/class/thermal/thermal_zone*/temp; do
    [[ -r $z ]] || continue
    t=$(<"$z") 2>/dev/null || continue
    [[ $t =~ ^[0-9]+$ ]] && ((t > m)) && m=$t
  done
  echo "$m"
}
used_pct() { awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} END{ if (t>0) printf "%d", (t-a)*100/t; else print 0 }' "$R/proc/meminfo" 2>/dev/null || echo 0; }
# CmaFree counts clean page cache sitting in the CMA pool as used (movable pages may live there: writing 14 GB took CmaFree 402 -> 12 MiB in 5 s and
# `drop_caches` gave it all back, report 31). Every reading is therefore taken after `sync; echo 1 > /proc/sys/vm/drop_caches` (clean cache only, harmless), so
# file I/O of a test cannot fake a CMA drift; a drift that survives the drop is real. CUDX_DROP_CMD replaces the drop (self-test); with CUDX_ROOT it is skipped.
drop_caches() {
  if [[ -n ${CUDX_DROP_CMD:-} ]]; then bash -c "$CUDX_DROP_CMD" >/dev/null 2>&1 || true; return 0; fi
  [[ -z $R ]] || return 0
  sync
  if ((EUID == 0)); then echo 1 >/proc/sys/vm/drop_caches 2>/dev/null || true; else sudo -n tee /proc/sys/vm/drop_caches <<<1 >/dev/null 2>&1 || true; fi
}
cma_free_kb() { drop_caches; awk '/^CmaFree:/{print $2; exit}' "$R/proc/meminfo" 2>/dev/null; }
devfreq_dir() {
  local d
  for d in /sys/class/devfreq/17000000.gpu /sys/devices/17000000.gpu/devfreq/17000000.gpu /sys/devices/gpu.0/devfreq/17000000.gpu; do
    [[ -r $R$d/max_freq ]] && { echo "$d"; return 0; }
  done
  return 1
}
gpu_hz() { local d; d=$(devfreq_dir) && rv "$d/cur_freq" || echo 0; }
mon_sample() { printf '%s %s %s %s\n' "$(date +%s)" "$(max_temp_mc)" "$(used_pct)" "$(gpu_hz)" >>"$MON_LOG"; }
mon_start() {
  (
    while :; do
      mon_sample
      read -r _ t u _ < <(tail -n 1 "$MON_LOG")
      reason=''
      ((t >= TEMP_ABORT_C * 1000)) && reason="temperature $((t / 1000)) C >= ${TEMP_ABORT_C} C"
      ((u >= RAM_KILL_PCT)) && reason="RAM use ${u} % >= ${RAM_KILL_PCT} %"
      if [[ -n $reason ]]; then
        while read -r p; do
          kill -0 "$p" 2>/dev/null || continue
          echo "$reason" >"$WORK/killed.$p"
          pkill -TERM -P "$p" 2>/dev/null
          kill -TERM "$p" 2>/dev/null
        done <"$MON_PIDS"
      fi
      sleep 1
    done
  ) &
  MON_PID=$!
}
peaks_since() { # peaks_since EPOCH -> "tempmC used% gpuhz" (max over samples since EPOCH)
  awk -v s="$1" '$1 >= s { if ($2 > t) t = $2; if ($3 > u) u = $3; if ($4 > g) g = $4 } END { printf "%d %d %d", t, u, g }' "$MON_LOG"
}

# ---- kernel log -------------------------------------------------------------------------------------------------------------------------
klog() {
  if [[ -n $R ]]; then cat "$R/klog" 2>/dev/null
  elif dmesg >/dev/null 2>&1; then dmesg
  else journalctl -k -b --no-pager -o short-monotonic 2>/dev/null
  fi
}
# journald ingests /dev/kmsg with a delay (the nvgpu SM-error line of the sanitizer's OOB trap showed up a second after the program exited), so wait
# before a snapshot that is compared with an earlier one. Fixture runs do not wait.
klog_settle() { [[ -n $R ]] || sleep "${CUDX_KLOG_SETTLE:-2}"; }
KLOG_RE='Oops|BUG:|Call trace|Unable to handle kernel|Internal error|SError|Out of memory|oom-kill|Killed process|nvgpu: .*\[(ERR|WRN)\]|mmu fault|sched error|fifo error|gr exception|NVRM: Xid|nvmap.*(error|fail)|nvhost.*(error|timeout)|channel .*timeout|soft lockup|hung task|drm.*failed to allocate buffer|page allocation failure|cma: .*(alloc failed|failure)'

# ---- result recording (same record file idea as xavier-validate) -----------------------------------------------------------------
ok() { printf 'ok\t%s\n' "${*//$'\n'/ }" >>"$_REC"; }
bad() { printf 'bad\t%s\n' "${*//$'\n'/ }" >>"$_REC"; }
warn() { printf 'warn\t%s\n' "${*//$'\n'/ }" >>"$_REC"; }
na() { printf 'na\t%s\n' "${*//$'\n'/ }" >>"$_REC"; }
info() { printf 'info\t%s\n' "${*//$'\n'/ }" >>"$_REC"; }

# ---- building and running the programs --------------------------------------------------------------------------------------------------
declare -A LIBS=([t_cufft]="-lcufft" [t_curand]="-lcurand" [t_cusparse]="-lcusparse" [t_cusolver]="-lcusolver -lcublas -lcusparse" [t_cublas]="-lcublas -lcublasLt" [t_cublaslt]="-lcublas -lcublasLt"
  [t_nvrtc]="-lnvrtc -L$CUDA_HOME/lib64/stubs -lcuda" [t_vmm_ipc]="-L$CUDA_HOME/lib64/stubs -lcuda" [t_cudnn]="-lcudnn" [t_cudnn_ext]="-lcudnn" [t_driver]="-L$CUDA_HOME/lib64/stubs -lcuda")
build_prog() { # build_prog NAME: compiles data/NAME.cu once (cached by content hash); returns 1 and leaves NAME.build.log on failure
  local n=$1 src=$DATA/$1.cu libs=${LIBS[$1]:-} sh exe
  [[ -r $src ]] || { echo "no source $src" >"$WORK/$n.build.log"; return 1; }
  sh=$(cat "$src" "$DATA/cudx.h" | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -c1-12)
  exe=$BIN/$n.$sh
  BUILT_EXE[$n]=$exe
  [[ -x $exe ]] && return 0
  [[ -e $WORK/$n.failed ]] && return 1
  local nice=()
  command -v nice >/dev/null 2>&1 && nice=(nice -n 10)
  # shellcheck disable=SC2086
  if "${nice[@]}" "${NVCC[@]}" -arch=sm_72 -O2 -std=c++14 -I"$DATA" "$src" -o "$exe.tmp" $libs >"$WORK/$n.build.log" 2>&1; then
    mv -f "$exe.tmp" "$exe"
  else
    rm -f "$exe.tmp"; : >"$WORK/$n.failed"; return 1
  fi
}
declare -A BUILT_EXE=()

thermal_gate() { # refuse to start a test on a hot board
  local t
  mon_sample
  t=$(max_temp_mc)
  if ((t >= TEMP_MAX_C * 1000)); then na "thermal guard: $((t / 1000)) C >= ${TEMP_MAX_C} C, test not started"; return 1; fi
  return 0
}
run_prog() { # run_prog NAME TIMEOUT args...: runs the built program under the safety guard; sets POUT (output file), PRC, PKILL, PPEAK
  local n=$1 to=$2; shift 2
  local ts pid
  POUT=$WORK/$n.$RANDOM.out
  ts=$(date +%s)
  "$TIMEOUT" "$to" "${ENVCMD[@]}" "${BUILT_EXE[$n]}" "$@" >"$POUT" 2>&1 &
  pid=$!
  echo "$pid" >>"$MON_PIDS"
  wait "$pid"
  PRC=$?
  PKILL=''
  [[ -e $WORK/killed.$pid ]] && PKILL=$(<"$WORK/killed.$pid")
  mon_sample
  PPEAK=$(peaks_since "$ts")
}
apply_result() { # parse the RESULT line of POUT into ok/warn/bad/na and the INFO lines into notes
  local line st detail l
  if [[ -n $PKILL ]]; then bad "killed by the safety guard: $PKILL"; return 1; fi
  line=$(grep '^RESULT ' "$POUT" | tail -n 1)
  if [[ -z $line ]]; then bad "no RESULT line (exit $PRC; 124 = timeout): $(tail -n 3 "$POUT" | tr '\n' ' ' | cut -c1-300)"; return 1; fi
  st=$(awk '{print $3}' <<<"$line")
  detail=${line#RESULT * * }
  while IFS= read -r l; do [[ -z $l ]] || info "${l#INFO }"; done < <(grep '^INFO ' "$POUT")
  read -r pt pu pg <<<"$PPEAK"
  info "peak during the test: $((pt / 1000)) C, RAM $pu %, GPU cur_freq $((pg / 1000000)) MHz"
  case $st in
    PASS) ((PRC == 0)) && ok "$detail" || bad "RESULT PASS but exit code $PRC" ;;
    WARN) warn "$detail" ;;
    SKIP) na "$detail" ;;
    *) bad "$detail"; return 1 ;;
  esac
  return 0
}
need_prog() { # need_prog NAME: thermal gate + build, records a bad/na and returns 1 when the test cannot run
  thermal_gate || return 1
  build_prog "$1" || { bad "build of $1.cu failed: $(grep -m3 -E 'error|Error' "$WORK/$1.build.log" | tr '\n' ' ' | cut -c1-300)"; return 1; }
  return 0
}
run_simple() { need_prog "$1" || return 0; run_prog "$@"; apply_result; return 0; } # run_simple NAME TIMEOUT args...

# ---- checks -----------------------------------------------------------------------------------------------------------------------------
declare -a ALL_PROGS=()
for f in "$DATA"/t_*.cu; do [[ -e $f ]] && { b=${f##*/}; ALL_PROGS+=("${b%.cu}"); }; done

chk_CUDX_01() {
  local o v n=0 failed=() p
  o=$("${NVCC[@]}" --version 2>&1) || { bad "nvcc not runnable via '${NVCC[*]}': $(tail -n 1 <<<"$o")"; return 0; }
  v=$(grep -o 'release [0-9.]*, V[0-9.]*' <<<"$o" | head -n1)
  info "nvcc: $v"
  local expected_nvcc=${CUDX_EXPECT_NVCC_RELEASE:-$DEFAULT_TOOLKIT_RELEASE}
  [[ $o == *"release $expected_nvcc,"* ]] || warn "nvcc is not release $expected_nvcc ($v)"
  for p in "${ALL_PROGS[@]}"; do
    if [[ $p == t_cudnn || $p == t_cudnn_ext ]] && ! find_one 'libcudnn.so*' >/dev/null; then
      info "cuDNN absent: skipping optional t_cudnn build"
      continue
    fi
    build_prog "$p" || failed+=("$p")
    n=$((n + 1))
  done
  if ((${#failed[@]})); then bad "build failed: ${failed[*]} ($(grep -h -m1 -E 'error' "$WORK/${failed[0]}.build.log" | cut -c1-200))"; return 0; fi
  local co=${CUDX_CUOBJDUMP:-$CUDA_HOME/bin/cuobjdump}
  local expected_arch=${CUDX_EXPECT_SM:-sm_72}
  if [[ -x $co ]]; then
    o=$("${ENVCMD[@]}" "$co" -lelf "${BUILT_EXE[t_props]}" 2>&1)
    [[ $o == *"$expected_arch"* ]] && ok "nvcc $v built $n programs; ${BUILT_EXE[t_props]##*/} embeds $expected_arch SASS" || bad "no $expected_arch ELF in t_props: $(head -n1 <<<"$o")"
  else
    warn "cuobjdump not found at $co: built $n programs but the sm_72 SASS was not inspected"
  fi
}

toolkit_release() { # toolkit_release: the selected nvcc MAJOR.MINOR (e.g. 12.6), empty when unparsable
  local v
  v=$("${NVCC[@]}" --version 2>/dev/null | grep -o 'release [0-9][0-9.]*' | head -n1 | awk '{print $2}')
  [[ $v =~ ^[0-9]+\.[0-9]+ ]] || return 0
  printf '%s' "${BASH_REMATCH[0]}"
}

chk_CUDX_02() {
  local dev sm sms drv rt var want mem
  need_prog t_props || return 0
  run_prog t_props 60
  apply_result || return 0
  dev=$(grep -m1 '^DEVICE ' "$POUT")
  sm=$(grep -o 'sm=[0-9.]*' <<<"$dev" | cut -d= -f2); sms=$(grep -o 'sms=[0-9]*' <<<"$dev" | cut -d= -f2)
  drv=$(grep -o 'driver=[0-9]*' <<<"$dev" | cut -d= -f2); rt=$(grep -o 'runtime=[0-9]*' <<<"$dev" | cut -d= -f2)
  mem=$(grep -o 'total_mib=[0-9]*' "$POUT" | head -n1 | cut -d= -f2)
  [[ $sm == "$EXPECT_SM" ]] || bad "compute capability $sm != $EXPECT_SM"
  [[ $sms == "$EXPECT_SMS" ]] || bad "SM count $sms != $EXPECT_SMS"
  local rel want_rt=$EXPECT_RUNTIME
  rel=$(toolkit_release)
  if [[ -z ${_ENVSAVE[EXPECT_RUNTIME]:-} && -n $rel ]]; then
    want_rt=$((10#${rel%%.*} * 1000 + 10#${rel#*.} * 10))
    [[ $want_rt == "$EXPECT_RUNTIME" ]] || info "runtime expectation follows the selected toolkit $rel: $want_rt (thresholds.conf has $EXPECT_RUNTIME for the default toolkit)"
  fi
  [[ $rt == "$want_rt" ]] || bad "runtime version $rt != $want_rt (selected toolkit ${rel:-unknown})"
  [[ -n $drv && -n $rt ]] && ((drv >= rt)) || bad "driver $drv is older than the runtime $rt: the selected toolkit cannot run"
  var=EXPECT_DRIVER_$PKEY; want=${!var:-}
  if [[ -z $want ]]; then info "no driver-version expectation for profile $PROFILE (driver $drv)"
  elif [[ $drv != "$want" ]]; then warn "driver version $drv != $want expected for $PROFILE (a new libcuda? update thresholds.conf and docs/status/cuda.md)"; fi
  info "device: sm $sm, $sms SMs, driver $drv, runtime $rt, ${mem:-?} MiB shared memory"
}
chk_CUDX_03() { run_simple t_streams 120; }
chk_CUDX_04() { run_simple t_managed 120; }
chk_CUDX_05() { run_simple t_graphs 120; }
chk_CUDX_06() { run_simple t_coop 120; }
chk_CUDX_07() { run_simple t_nvrtc 120; }
chk_CUDX_08() { run_simple t_wmma 120; }
chk_CUDX_09() { run_simple t_cufft 180; }
chk_CUDX_10() { run_simple t_curand 180; }
chk_CUDX_11() { run_simple t_cusparse 180; }
chk_CUDX_12() { run_simple t_cusolver 180; }
chk_CUDX_13() { run_simple t_cublas 240; }
chk_CUDX_27() { run_simple t_vmm_ipc 120; }
chk_CUDX_28() { run_simple t_api 240; }
chk_CUDX_30() { run_simple t_driver 180; }
chk_CUDX_31() { run_simple t_cublaslt 240; }
chk_CUDX_29() {
  if ! find_one 'libcudnn.so*' >/dev/null; then na "cuDNN absent for selected toolkit"; return 0; fi
  run_simple t_cudnn_ext 180
}
chk_CUDX_26() {
  if ! find_one 'libcudnn.so*' >/dev/null; then na "cuDNN absent for selected toolkit"; return 0; fi
  run_simple t_cudnn 120
}

san_summary() { grep -o 'ERROR SUMMARY: [0-9]* error' "$1" | tail -n1 | grep -o '[0-9]*'; }
chk_CUDX_14() {
  local n_ok n_oob
  [[ -x $SANITIZER ]] || { na "compute-sanitizer not found at $SANITIZER (cuda-tools-12-2 not installed)"; return 0; }
  thermal_gate || return 0
  build_prog t_streams && build_prog t_oob || { bad "build of t_streams/t_oob failed"; return 0; }
  # The sanitizer stops the planted OOB kernel with a debugger trap; nvgpu logs that as "sm err state ... hww_global_esr 32" (bpt_pause).
  # That window is accounted here (shown as info, excluded from CUDX-24); a suspicious line in the clean run's window is a real failure.
  local k0=$WORK/klog.san0 k1=$WORK/klog.san1 k2=$WORK/klog.san2 e_ok e_oob
  klog >"$k0" 2>/dev/null
  POUT=$WORK/san1.out
  "$TIMEOUT" 300 "${ENVCMD[@]}" "$SANITIZER" --tool memcheck "${BUILT_EXE[t_streams]}" >"$POUT" 2>&1 & echo $! >>"$MON_PIDS"; wait $!
  n_ok=$(san_summary "$POUT")
  klog_settle; klog >"$k1" 2>/dev/null
  POUT=$WORK/san2.out
  "$TIMEOUT" 300 "${ENVCMD[@]}" "$SANITIZER" --tool memcheck "${BUILT_EXE[t_oob]}" >"$POUT" 2>&1 & echo $! >>"$MON_PIDS"; wait $!
  n_oob=$(san_summary "$POUT")
  klog_settle; klog >"$k2" 2>/dev/null
  mon_sample
  e_ok=$(grep -v -x -F -f "$k0" "$k1" | grep -c -i -E "$KLOG_RE")
  grep -v -x -F -f "$k1" "$k2" | grep -i -E "$KLOG_RE" >"$WORK/klog.expected" 2>/dev/null
  e_oob=$(wc -l <"$WORK/klog.expected" | tr -d ' ')
  ((e_oob == 0)) || info "kernel log during the planted OOB (expected, excluded from CUDX-24): $(head -n 1 "$WORK/klog.expected" | cut -c1-200)"
  ((e_ok == 0)) || bad "kernel log reports $e_ok suspicious line(s) while the CLEAN program ran under the sanitizer"
  [[ -n $n_ok && -n $n_oob ]] || { bad "no 'ERROR SUMMARY' line (sanitizer cannot attach on this driver?): $(tail -n 2 "$WORK/san1.out" | tr '\n' ' ' | cut -c1-200)"; return 0; }
  if ((n_ok == 0)) && ((n_oob >= 1)); then ok "compute-sanitizer memcheck: 0 errors on t_streams, $n_oob error(s) on the planted OOB write of t_oob"
  elif ((n_ok > 0)); then bad "memcheck reports $n_ok error(s) on t_streams"
  else bad "memcheck did not flag the planted out-of-bounds write (0 errors on t_oob): the sanitizer does not instrument kernels here"; fi
}
chk_CUDX_15() {
  local co=${CUDX_CUOBJDUMP:-$CUDA_HOME/bin/cuobjdump} gdb=${CUDX_CUDAGDB:-$CUDA_HOME/bin/cuda-gdb} nd=${CUDX_NVDISASM:-$CUDA_HOME/bin/nvdisasm} o h
  [[ -x $gdb ]] || bad "cuda-gdb missing at $gdb"
  [[ -x $nd ]] || bad "nvdisasm missing at $nd"
  if [[ -x $gdb ]]; then
    if o=$("${ENVCMD[@]}" "$gdb" --version 2>&1); then info "cuda-gdb: ${o:0:80}"
    else bad "cuda-gdb --version failed: ${o:0:100}"; fi
  fi
  build_prog t_wmma || { bad "build of t_wmma failed"; return 0; }
  [[ -x $co ]] || { bad "cuobjdump missing at $co"; return 0; }
  h=$("${ENVCMD[@]}" "$co" -sass "${BUILT_EXE[t_wmma]}" 2>&1 | grep -c HMMA)
  ((h > 0)) && ok "cuda-gdb, nvdisasm, cuobjdump run; t_wmma SASS has $h HMMA (Volta tensor-core) instructions" || bad "no HMMA instruction in the WMMA kernel SASS"
}
find_one() { # find_one GLOB: first existing file matching GLOB in the usual library directories
  local d f
  for d in "$CUDA_HOME/lib64" "$CUDA_HOME"/targets/*/lib "$R/usr/lib" "$R/usr/lib/aarch64-linux-gnu" "$R/usr/lib/aarch64-linux-gnu/nvidia" "$R/usr/local/lib" "$R/usr/lib/aarch64-linux-gnu/tegra"; do
    for f in "$d"/$1; do [[ -e $f ]] && { echo "$f"; return 0; }; done
  done
  return 1
}
chk_CUDX_16() {
  local cudnn trt state_c state_t
  cudnn=$(find_one 'libcudnn.so*' || true); trt=$(find_one 'libnvinfer.so*' || true)
  state_c=absent; [[ -n $cudnn ]] && state_c=present
  state_t=absent; [[ -n $trt ]] && state_t=present
  info "cuDNN: $state_c ${cudnn}; TensorRT: $state_t ${trt}"
  local rel; rel=$(toolkit_release)
  if [[ -z ${_ENVSAVE[EXPECT_CUDNN]:-}${_ENVSAVE[EXPECT_TENSORRT]:-} && ( $rel == 12.6 || $rel == 13.0 ) ]]; then
    # The native 12.6 stack (and opt-in CUDA 13 forwarders atop it) carries its own optional libraries (cuDNN 9 present, TensorRT 10 absent); the
    # 12.2-era expectations in thresholds.conf describe the JetPack set, so 12.6/13.0 presence is reported, not judged.
    info "selected toolkit $rel: optional-library presence is reported, not judged"
    ok "cuDNN $state_c, TensorRT $state_t inside toolkit $rel"
    return
  fi
  [[ $state_c == "$EXPECT_CUDNN" ]] && ok "cuDNN $state_c (expected $EXPECT_CUDNN)" || warn "cuDNN is $state_c but thresholds.conf expects $EXPECT_CUDNN: update docs/status/cuda.md"
  [[ $state_t == "$EXPECT_TENSORRT" ]] && ok "TensorRT $state_t (expected $EXPECT_TENSORRT)" || warn "TensorRT is $state_t but thresholds.conf expects $EXPECT_TENSORRT: update docs/status/cuda.md"
}
chk_CUDX_17() {
  local f=$WORK/tegrastats.out line
  command -v "$TEGRASTATS" >/dev/null 2>&1 || { bad "tegrastats not found (package l4t-tools)"; return 0; }
  "$TIMEOUT" 4 "$TEGRASTATS" --interval 1000 >"$f" 2>&1
  line=$(grep -m1 GR3D_FREQ "$f")
  [[ -n $line ]] && ok "tegrastats works: ${line:0:200}" || bad "tegrastats printed no GR3D_FREQ line: $(head -c 200 "$f" | tr '\n' ' ')"
  command -v nvidia-smi >/dev/null 2>&1 && info "nvidia-smi exists (unexpected on Tegra)" || info "nvidia-smi absent, as on every Tegra (NVML does not exist); use tegrastats"
}
chk_CUDX_18() {
  local i pids=() rcs=() passes=() p
  need_prog t_streams || return 0
  local ts; ts=$(date +%s)
  for i in 1 2; do
    "$TIMEOUT" $((MULTI_SECONDS + 90)) "${ENVCMD[@]}" "${BUILT_EXE[t_streams]}" --seconds "$MULTI_SECONDS" >"$WORK/multi$i.out" 2>&1 &
    pids+=($!); echo $! >>"$MON_PIDS"
  done
  for p in "${pids[@]}"; do wait "$p"; rcs+=($?); done
  mon_sample
  for i in 1 2; do passes+=("$(grep -o 'passes=[0-9]*' "$WORK/multi$i.out" | head -n1 | cut -d= -f2)"); done
  for p in "${pids[@]}"; do [[ -e $WORK/killed.$p ]] && { bad "killed by the safety guard: $(<"$WORK/killed.$p")"; return 0; }; done
  for i in 1 2; do
    if ! grep -q '^RESULT streams PASS' "$WORK/multi$i.out" || ((${rcs[i - 1]} != 0)); then bad "process $i failed (exit ${rcs[i - 1]}): $(grep -m1 -E '^RESULT|rror' "$WORK/multi$i.out" | cut -c1-200)"; return 0; fi
  done
  read -r pt pu pg <<<"$(peaks_since "$ts")"
  ok "2 concurrent processes x ${MULTI_SECONDS} s: both PASS, verified passes ${passes[0]} and ${passes[1]}"
  info "peak: $((pt / 1000)) C, RAM $pu %, GPU $((pg / 1000000)) MHz"
}
chk_CUDX_19() {
  ((NO_STRESS)) && { na "--no-stress"; return 0; }
  run_simple t_memstress 300 --gib "$MEM_GIB" --ram-stop-pct "$MEM_STOP_PCT"
}
# bench_ref KEY: a reference number from the PER-BOARD baseline (<dir>/<profile>.env, then <dir>/common.env; same files and format as xavier-validate lib.sh).
#   <dir> = $XAVIER_BOARD_BASELINES, else ~/.config/xavier-os/baselines, else /etc/xavier-validate/baselines (fixture mode reads only $XAVIER_BOARD_BASELINES).
#   There is no built-in reference: a board has to measure its own (capture_baseline.sh --bench-pp512 N --bench-tg128 N, or BENCH_PP_<profile>/BENCH_TG_<profile> in the environment).
bench_ref() {
  local d=${XAVIER_BOARD_BASELINES:-} c f v
  if [[ -z $d && -z $R ]]; then
    for c in "${XDG_CONFIG_HOME:-${HOME:-/nonexistent}/.config}/xavier-os/baselines" /etc/xavier-validate/baselines; do [[ -d $c ]] && { d=$c; break; }; done
  fi
  for f in "$d/$PROFILE.env" "$d/common.env"; do
    [[ -r $f ]] || continue
    v=$(awk -v k="$1" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); found = 1; exit } END { exit !found }' "$f") && { printf '%s' "$v"; return 0; }
  done
  return 1
}
find_llama_bench() {
  local c
  for c in "$LB_ARG" "${LLAMA_BENCH:-}"; do [[ -n $c && -x $c ]] && { echo "$c"; return 0; }; done
  c=$(command -v llama-bench 2>/dev/null) && { echo "$c"; return 0; }
  for c in "$HOME"/llama.cpp-cuda122/build-default/bin/llama-bench /home/*/llama.cpp-cuda122/build-default/bin/llama-bench; do [[ -x $c ]] && { echo "$c"; return 0; }; done
  return 1
}
chk_CUDX_20() {
  local lb d o rc ppv tgv rpp rtg var pp tg minpp mintg
  [[ -n $BENCH_MODEL ]] || { na "no --bench MODEL.gguf given (llama-bench takes ~3 min, so it is opt-in)"; return 0; }
  lb=$(find_llama_bench) || { na "llama-bench not found (use --llama-bench PATH or LLAMA_BENCH=)"; return 0; }
  [[ -r $BENCH_MODEL ]] || { bad "model $BENCH_MODEL not readable"; return 0; }
  var=BENCH_PP_$PKEY; rpp=${!var:-}; var=BENCH_TG_$PKEY; rtg=${!var:-}
  [[ -n $rpp ]] || rpp=$(bench_ref bench.pp512) || rpp=''
  [[ -n $rtg ]] || rtg=$(bench_ref bench.tg128) || rtg=''
  [[ -n $rpp && -n $rtg ]] || { na "no llama-bench reference for profile $PROFILE: record your own (capture_baseline.sh --bench-pp512 N --bench-tg128 N) or set BENCH_PP_$PKEY / BENCH_TG_$PKEY"; return 0; }
  thermal_gate || return 0
  d=$(dirname "$lb")
  local ts; ts=$(date +%s)
  # shellcheck disable=SC2086
  LD_LIBRARY_PATH="$d${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$TIMEOUT" 900 "${ENVCMD[@]}" "$lb" -m "$BENCH_MODEL" $BENCH_ARGS >"$WORK/llama.out" 2>&1 &
  echo $! >>"$MON_PIDS"; local pid=$!; wait "$pid"; rc=$?
  mon_sample
  [[ -e $WORK/killed.$pid ]] && { bad "killed by the safety guard: $(<"$WORK/killed.$pid")"; return 0; }
  o=$(<"$WORK/llama.out")
  pp=$(printf '%s\n' "$o" | awk -F'|' '/pp512/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
  tg=$(printf '%s\n' "$o" | awk -F'|' '/tg128/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
  [[ -n $pp && -n $tg ]] || { bad "could not parse llama-bench output (exit $rc): $(tail -n 3 "$WORK/llama.out" | tr '\n' ' ' | cut -c1-300)"; return 0; }
  minpp=$(awk -v b="$rpp" -v p="$BENCH_MIN_PCT" 'BEGIN{printf "%.2f", b*p/100}'); mintg=$(awk -v b="$rtg" -v p="$BENCH_MIN_PCT" 'BEGIN{printf "%.2f", b*p/100}')
  ppv=$(awk -v a="$pp" -v b="$minpp" 'BEGIN{print (a>=b)}'); tgv=$(awk -v a="$tg" -v b="$mintg" 'BEGIN{print (a>=b)}')
  [[ $ppv == 1 ]] && ok "pp512 $pp tok/s >= $minpp (${BENCH_MIN_PCT} % of $rpp)" || bad "pp512 $pp tok/s < $minpp (${BENCH_MIN_PCT} % of $rpp)"
  [[ $tgv == 1 ]] && ok "tg128 $tg tok/s >= $mintg (${BENCH_MIN_PCT} % of $rtg)" || bad "tg128 $tg tok/s < $mintg (${BENCH_MIN_PCT} % of $rtg)"
  read -r pt pu pg <<<"$(peaks_since "$ts")"
  info "llama-bench $lb ${BENCH_MODEL##*/} $BENCH_ARGS: pp512=$pp tg128=$tg; peak $((pt / 1000)) C, GPU $((pg / 1000000)) MHz"
}
chk_CUDX_21() {
  local pid owner uid xdg sig wl p0 ms rc n lp t0 end probes=0 slow=0 fails=0 gfails=0 maxms=0 cpu0 cpu1 ticks
  ((NO_SESSION)) && { na "--no-session"; return 0; }
  pid=${CUDX_SESSION_PID:-$(pgrep -x Hyprland 2>/dev/null | head -n1)}
  [[ -n $pid ]] || { na "no Hyprland process on this boot entry: no desktop session to share the GPU with"; return 0; }
  owner=$(ps -o user= -p "$pid" 2>/dev/null | tr -d ' '); [[ -n $owner ]] || { bad "cannot read the owner of Hyprland pid $pid"; return 0; }
  uid=$(id -u "$owner"); xdg=/run/user/$uid
  # shellcheck disable=SC2012,SC2010  # the names are fixed hyprland/wayland socket names
  sig=$(ls -t "$xdg/hypr" 2>/dev/null | head -n1)
  wl=''; for s in "$xdg"/wayland-[0-9]*; do [[ -S $s ]] && { wl=${s##*/}; break; }; done
  local -a AS=(env "XDG_RUNTIME_DIR=$xdg" "HYPRLAND_INSTANCE_SIGNATURE=$sig" "WAYLAND_DISPLAY=${wl:-wayland-1}")
  ((EUID == 0)) && [[ $owner != root ]] && AS=(runuser -u "$owner" -- "${AS[@]}")
  # An output in DPMS off (idle-blanked, or the TV switched off) cannot be screencopied: wake it first, and say so when it
  # stays off instead of blaming the compositor for a probe that has nothing to capture.
  mon_json() { "${AS[@]}" hyprctl monitors -j 2>/dev/null; }
  if mon_json | grep -q '"dpmsStatus":[[:space:]]*false'; then
    info "the output is in DPMS off: waking it before the probes"
    "${AS[@]}" hyprctl eval 'hl.dsp.dpms("on")' >/dev/null 2>&1 || "${AS[@]}" hyprctl dispatch dpms on >/dev/null 2>&1
    for _ in 1 2 3 4 5 6; do sleep 0.5; mon_json | grep -q '"dpmsStatus":[[:space:]]*false' || break; done
    if mon_json | grep -q '"dpmsStatus":[[:space:]]*false'; then
      na "the display stays in DPMS off (TV off or idle-blanked): a screencopy probe is impossible; wake the TV and rerun"
      return 0
    fi
  fi
  need_prog t_streams || return 0
  probe() { # probe NAME CMD...: timed run, rc and ms in PROBE_RC / PROBE_MS
    local t=${EPOCHREALTIME/./}
    "$TIMEOUT" 5 "${AS[@]}" "$@" >"$WORK/probe.out" 2>&1
    PROBE_RC=$?
    PROBE_MS=$(((${EPOCHREALTIME/./} - t) / 1000))
  }
  probe hyprctl version
  ((PROBE_RC == 0)) || { bad "hyprctl does not answer before the load (rc $PROBE_RC): $(head -c 150 "$WORK/probe.out")"; return 0; }
  have_grim=0; command -v grim >/dev/null 2>&1 && have_grim=1
  ticks=$(getconf CLK_TCK 2>/dev/null || echo 100)
  cpu0=$(awk '{print $14+$15}' "/proc/$pid/stat" 2>/dev/null || echo 0)
  t0=$(date +%s)
  "$TIMEOUT" $((SESSION_SECONDS + 90)) "${ENVCMD[@]}" "${BUILT_EXE[t_streams]}" --seconds "$SESSION_SECONDS" >"$WORK/session-load.out" 2>&1 &
  lp=$!; echo "$lp" >>"$MON_PIDS"
  end=$((t0 + SESSION_SECONDS))
  while kill -0 "$lp" 2>/dev/null && (($(date +%s) < end)); do
    sleep 3
    probe hyprctl version; probes=$((probes + 1)); ms=$PROBE_MS
    if ((PROBE_RC != 0)); then fails=$((fails + 1)); elif ((ms > SESSION_PROBE_MS)); then slow=$((slow + 1)); fi
    ((ms > maxms)) && maxms=$ms
    if ((have_grim)); then
      t=${EPOCHREALTIME/./}
      n=$("$TIMEOUT" 5 "${AS[@]}" grim -t jpeg -q 30 - 2>/dev/null | wc -c)
      ms=$(((${EPOCHREALTIME/./} - t) / 1000)); probes=$((probes + 1))
      if ((n < 1000)); then fails=$((fails + 1)); gfails=$((gfails + 1)); elif ((ms > SESSION_PROBE_MS)); then slow=$((slow + 1)); fi
      ((ms > maxms)) && maxms=$ms
    fi
  done
  wait "$lp"; rc=$?
  mon_sample
  [[ -e $WORK/killed.$lp ]] && { bad "killed by the safety guard: $(<"$WORK/killed.$lp")"; return 0; }
  cpu1=$(awk '{print $14+$15}' "/proc/$pid/stat" 2>/dev/null || echo "$cpu0")
  p0=$(ps -o pid= -p "$pid" 2>/dev/null | tr -d ' ')
  info "session probes: $probes (hyprctl$( ((have_grim)) && echo ' + grim')), max latency $maxms ms, Hyprland CPU $(((cpu1 - cpu0) * 100 / ticks / (SESSION_SECONDS > 0 ? SESSION_SECONDS : 1))) % of one core during the load"
  [[ $p0 == "$pid" ]] || { bad "Hyprland (pid $pid) is gone after the CUDA load"; return 0; }
  grep -q '^RESULT streams PASS' "$WORK/session-load.out" && ((rc == 0)) || { bad "the CUDA load failed next to the session (exit $rc): $(grep -m1 -E '^RESULT|rror' "$WORK/session-load.out" | cut -c1-200)"; return 0; }
  ((fails == 0)) || { bad "$fails of $probes compositor probes failed during the CUDA load (grim failures: $gfails of $((probes / 2)))"; return 0; }
  ((slow == 0)) || { bad "$slow of $probes compositor probes took more than ${SESSION_PROBE_MS} ms (max $maxms ms)"; return 0; }
  if command -v coredumpctl >/dev/null 2>&1 && coredumpctl list --no-pager --since "-5min" 2>/dev/null | grep -qi -E 'hyprland|quickshell|sddm'; then bad "a session process dumped core during the run (coredumpctl)"; return 0; fi
  ok "Hyprland pid $pid answered $probes probes (max $maxms ms) during ${SESSION_SECONDS} s of verified CUDA stream load; no crash"
}
chk_CUDX_22() {
  local d max min cur hz
  d=$(devfreq_dir) || { na "no GPU devfreq node (nvgpu not loaded, or this kernel has none)"; return 0; }
  max=$(rv "$d/max_freq"); min=$(rv "$d/min_freq"); cur=$(rv "$d/cur_freq")
  read -r _ _ hz <<<"$(peaks_since 0)"
  info "devfreq $d: min $min max $max cur $cur; highest sampled cur_freq $hz"
  [[ $max =~ ^[0-9]+$ ]] || { bad "unreadable devfreq max_freq '$max'"; return 0; }
  ((max <= GPU_CAP_MAX_HZ)) || bad "devfreq max_freq $max Hz is above the MODE_15W_DESKTOP cap $GPU_CAP_MAX_HZ Hz"
  ((hz <= GPU_CAP_MAX_HZ)) || bad "sampled cur_freq $hz Hz is above the cap $GPU_CAP_MAX_HZ Hz"
  [[ $PROFILE == primary || $PROFILE == rescue ]] || { [[ $min =~ ^[0-9]+$ ]] && ((min >= GPU_CAP_MIN_HZ)) || warn "devfreq min_freq $min below the expected $GPU_CAP_MIN_HZ (cap rule not applied?)"; }
  ok "GPU clock capped: devfreq ${min:-?}..$max Hz, highest sampled $hz Hz <= $GPU_CAP_MAX_HZ"
}
chk_CUDX_23() {
  local pt pu pg
  mon_sample
  read -r pt pu pg <<<"$(peaks_since 0)"
  ((pt < TEMP_MAX_C * 1000)) && ok "peak temperature $((pt / 1000)) C < ${TEMP_MAX_C} C over the run (RAM peak $pu %)" || bad "peak temperature $((pt / 1000)) C >= ${TEMP_MAX_C} C"
}
chk_CUDX_24() {
  local post n
  klog_settle; klog >"$WORK/klog.post" 2>/dev/null
  if [[ -s $WORK/klog.pre ]]; then
    grep -v -x -F -f "$WORK/klog.pre" "$WORK/klog.post" >"$WORK/klog.new" 2>/dev/null
    post=$WORK/klog.new
  else
    [[ -s $WORK/klog.post ]] || { na "kernel log unreadable (run as root or in the systemd-journal group)"; return 0; }
    post=$WORK/klog.post
    info "no start snapshot: scanned the whole boot's kernel log"
  fi
  if [[ -s $WORK/klog.expected ]]; then
    grep -v -x -F -f "$WORK/klog.expected" "$post" >"$WORK/klog.scan" 2>/dev/null; post=$WORK/klog.scan
    info "$(wc -l <"$WORK/klog.expected" | tr -d ' ') line(s) from the CUDX-14 planted-OOB window excluded"
  fi
  n=$(grep -c -i -E "$KLOG_RE" "$post" 2>/dev/null)
  if ((n == 0)); then ok "no oops/BUG/nvgpu fault/OOM line in the kernel log during the run ($(wc -l <"$post" | tr -d ' ') new lines)"
  else bad "$n suspicious kernel log line(s): $(grep -i -E "$KLOG_RE" "$post" | head -n 2 | cut -c1-160 | tr '\n' '|')"; fi
}
chk_CUDX_25() {
  local f=$WORK/cma.tsv id b a d lim=$((CMA_DRIFT_MIB * 1024)) lim1 start_kb='' n=0 worst=0 worst_id='' badl='' line=''
  [[ -s $f ]] || { na "no earlier test recorded CmaFree (run CUDX-25 together with the GPU tests, or this kernel has no CmaFree in /proc/meminfo)"; return 0; }
  while IFS=$'\t' read -r id b a; do
    [[ -n $b && -n $a ]] || continue
    [[ -n $start_kb ]] || start_kb=$b
    line+="${line:+ }$id:$((b / 1024))->$((a / 1024))"
    [[ ",$CMA_EXCLUDE," == *",$id,"* ]] && continue
    d=$((b - a)); lim1=$lim
    # The first GPU context after a boot permanently takes CMA once (measured on L4: 37 MiB, later 23 contexts and a 16 GiB stress took 0):
    # the first judged test gets CMA_FIRST_OPEN_MIB; it is shown as info and every later test must stay within CMA_DRIFT_MIB.
    if ((n == 0)); then lim1=$((CMA_FIRST_OPEN_MIB * 1024)); ((lim1 < lim)) && lim1=$lim; ((d > lim)) && info "first GPU test $id took $((d / 1024)) MiB of CMA (one-time allowance ${CMA_FIRST_OPEN_MIB} MiB; the first CUDA context of a boot is expected to cost that once)"; fi
    n=$((n + 1))
    ((d > worst)) && { worst=$d; worst_id=$id; }
    ((d > lim1)) && badl+="${badl:+, }$id lost $((d / 1024)) MiB (before $((b / 1024)) MiB, after $((a / 1024)) MiB)"
  done <"$f"
  [[ -n $start_kb ]] || { na "CmaFree is not reported by this kernel"; return 0; }
  info "CmaFree MiB before->after per test: $line"
  ((start_kb >= CMA_MIN_FREE_MIB * 1024)) || warn "CmaFree is only $((start_kb / 1024)) MiB at the start of the run (CMA exhausted or the display is starved): a leak cannot be detected, reboot to a clean boot first"
  if [[ -n $badl ]]; then bad "CmaFree not returned to within ${CMA_DRIFT_MIB} MiB: $badl"
  else ok "CmaFree returned to within ${CMA_DRIFT_MIB} MiB after every one of $n tests (worst drop $((worst / 1024)) MiB${worst_id:+ at $worst_id}, start $((start_kb / 1024)) MiB)"; fi
}

# ---- plan (--dry-run) -------------------------------------------------------------------------------------------------------------------
if ((DRY)); then
  echo "== xavier cuda-extended $CUDX_VERSION DRY RUN profile=$PROFILE ($PROFILE_SRC) kernel=$kernel host=$host"
  echo "env command : ${ENVCMD[0]}   nvcc: ${NVCC[*]: -1}   CUDA_HOME: $CUDA_HOME   cache/bin dir: $BIN"
  echo "thresholds  : temp<${TEMP_MAX_C}C (abort ${TEMP_ABORT_C}C) RAM kill ${RAM_KILL_PCT}% GPU cap ${GPU_CAP_MAX_HZ}Hz mem stress ${MEM_GIB}GiB (stop ${MEM_STOP_PCT}%) multi ${MULTI_SECONDS}s session ${SESSION_SECONDS}s bench >=${BENCH_MIN_PCT}%"
  for i in "${!C_ID[@]}"; do
    applies "$i" || continue
    [[ -z $ONLY ]] || sel "${C_ID[i]}" "${C_GROUP[i]}" "$ONLY" || continue
    ! sel "${C_ID[i]}" "${C_GROUP[i]}" "$SKIP" || continue
    printf 'would run %-8s [%s/%s] %s\n          how: %s\n' "${C_ID[i]}" "${C_GROUP[i]}" "${C_SEV[i]}" "${C_DESC[i]}" "${C_HOW[i]}"
  done
  echo "nothing was compiled or run (no GPU access, no files outside $WORK)"
  exit 0
fi

# ---- main loop --------------------------------------------------------------------------------------------------------------------------
n_pass=0 n_fail=0 n_warn=0 n_skip=0 n_err=0
declare -a J_RES=() T_RES=()
((QUIET)) || echo "== xavier cuda-extended $CUDX_VERSION profile=$PROFILE ($PROFILE_SRC) host=$host kernel=$kernel $date_utc"
klog >"$WORK/klog.pre" 2>/dev/null || : >"$WORK/klog.pre"
mon_start
mon_sample
_REC=$WORK/rec

for i in "${!C_ID[@]}"; do
  id=${C_ID[i]}
  applies "$i" || continue
  [[ -z $ONLY ]] || sel "$id" "${C_GROUP[i]}" "$ONLY" || continue
  ! sel "$id" "${C_GROUP[i]}" "$SKIP" || continue
  fn=chk_${id//-/_}
  status='' detail='' notes=''
  t_start=$SECONDS
  cma0=$(cma_free_kb)
  if ! declare -F "$fn" >/dev/null; then
    status=ERROR detail="no implementation $fn in run.sh"
  else
    : >"$_REC"
    rm -f "$WORK/done.$id"
    ( set +e; "$fn"; : >"$WORK/done.$id" ) >/dev/null 2>"$WORK/err.$id"
    rc=$?
    bads=$(awk -F'\t' '$1=="bad"{printf "%s%s", s, $2; s="; "}' "$_REC")
    warns=$(awk -F'\t' '$1=="warn"{printf "%s%s", s, $2; s="; "}' "$_REC")
    oks=$(awk -F'\t' '$1=="ok"{printf "%s%s", s, $2; s="; "}' "$_REC")
    nas=$(awk -F'\t' '$1=="na"{printf "%s%s", s, $2; s="; "}' "$_REC")
    notes=$(awk -F'\t' '$1=="info"{print $2}' "$_REC")
    if [[ ! -e $WORK/done.$id ]]; then status=ERROR detail="check aborted (rc $rc): $(tr '\n' ' ' <"$WORK/err.$id" | cut -c1-200)"
    elif [[ -n $bads ]]; then
      if [[ ${C_SEV[i]} == blocker ]]; then status=FAIL; else status=WARN; fi
      detail=$bads${warns:+; $warns}
    elif [[ -n $warns ]]; then status=WARN detail=$warns${oks:+; $oks}
    elif [[ -n $oks ]]; then status=PASS detail=$oks
    elif [[ -n $nas ]]; then status=SKIP detail=$nas
    else status=ERROR detail="check recorded no result"
    fi
  fi
  secs=$((SECONDS - t_start))
  cma1=$(cma_free_kb)
  [[ -z $cma0 && -z $cma1 ]] || { printf '%s\t%s\t%s\n' "$id" "$cma0" "$cma1" >>"$WORK/cma.tsv"; notes+=${notes:+$'\n'}"CmaFree before=${cma0:-?} kB after=${cma1:-?} kB"; }
  case $status in
    PASS) n_pass=$((n_pass + 1)) ;; FAIL) n_fail=$((n_fail + 1)) ;; WARN) n_warn=$((n_warn + 1)) ;; SKIP) n_skip=$((n_skip + 1)) ;; ERROR) n_err=$((n_err + 1)) ;;
  esac
  if ((!QUIET)) || [[ $status != PASS ]]; then printf '%-5s %-8s %s\n' "$status" "$id" "$detail"; fi
  nj=''
  while IFS= read -r l; do [[ -z $l ]] || nj+="${nj:+,}\"$(json_esc "$l")\""; done <<<"$notes"
  J_RES+=("{\"id\":\"$id\",\"group\":\"${C_GROUP[i]}\",\"severity\":\"${C_SEV[i]}\",\"kind\":\"${C_KIND[i]}\",\"status\":\"$status\",\"detail\":\"$(json_esc "$detail")\",\"notes\":[$nj],\"seconds\":$secs,\"cma_free_before_kb\":${cma0:-null},\"cma_free_after_kb\":${cma1:-null}}")
  T_RES+=("$id"$'\t'"${C_GROUP[i]}"$'\t'"${C_SEV[i]}"$'\t'"$status"$'\t'"$secs"$'\t'"${detail//$'\t'/ }")
done

echo "== summary: $n_pass pass, $n_fail fail, $n_warn warn, $n_skip skip, $n_err error  (profile $PROFILE)"

if [[ -n $OUT_DIR ]]; then
  mkdir -p "$OUT_DIR" || die "cannot create $OUT_DIR"
  base=$OUT_DIR/$STAMP-$kernel-$PROFILE-cuda-extended${TAG:+-$TAG}
  JSON_OUT=${JSON_OUT:-$base.json}; TSV_OUT=${TSV_OUT:-$base.tsv}
fi
if [[ -n $JSON_OUT ]]; then
  mkdir -p "$(dirname "$JSON_OUT")" || die "cannot create the directory of $JSON_OUT"
  {
    printf '{"schema":1,"tool":"xavier-cuda-extended","version":"%s","profile":"%s","profile_source":"%s","host":"%s","kernel":"%s","boot_id":"%s","date_utc":"%s","fixture":%s,' \
      "$CUDX_VERSION" "$PROFILE" "$PROFILE_SRC" "$(json_esc "$host")" "$(json_esc "$kernel")" "$(json_esc "$boot_id")" "$date_utc" "$([[ -n $R ]] && echo true || echo false)"
    printf '"summary":{"pass":%d,"fail":%d,"warn":%d,"skip":%d,"error":%d},"results":[' "$n_pass" "$n_fail" "$n_warn" "$n_skip" "$n_err"
    for i in "${!J_RES[@]}"; do ((i == 0)) || printf ','; printf '\n%s' "${J_RES[i]}"; done
    printf '\n]}\n'
  } >"$JSON_OUT" || die "cannot write $JSON_OUT"
  echo "wrote $JSON_OUT"
fi
if [[ -n $TSV_OUT ]]; then
  mkdir -p "$(dirname "$TSV_OUT")" || die "cannot create the directory of $TSV_OUT"
  { printf 'id\tgroup\tseverity\tstatus\tseconds\tdetail\n'; printf '%s\n' "${T_RES[@]}"; } >"$TSV_OUT" || die "cannot write $TSV_OUT"
  echo "wrote $TSV_OUT"
fi

((n_err == 0)) || exit 2
((n_fail == 0)) || exit 1
((STRICT && n_warn > 0)) && exit 1
exit 0
