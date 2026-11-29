#!/usr/bin/env bash
# soak.sh - long soak of the Xavier on the L4 entry (idle desktop, then CUDA + Docker + network + display cycles) with a 60 s sampler,
#           abort rules and a JSON/TSV summary. Results live on the board and survive any ssh disconnect.
# Purpose: report 31 / FEATURES V06 "S5 24 h soak": prove that temperatures, clocks, CmaFree, memory, the kernel log and the services stay flat over hours
#          of mixed use, not only during the 20-minute checks of tiers 1/2.
# Usage  : soak.sh [run] [options]          run in the foreground ON the board (as the desktop user, passwordless sudo); use `launch` or nohup
#          soak.sh launch [--host HOST] [options]   from the workstation: copy soak/ + cuda-extended/ to ~/xavier-soak-bin on the board, start the
#                                            runner detached (nohup setsid), print the run directory
#          soak.sh status [--host HOST]    one cheap ssh: runner alive?, elapsed, phase/step, last sample, event counts, verdict
#          soak.sh stop [--host HOST] [--now]   ask the runner to finish at the next step boundary (--now: kill the running step too); summary is written
#          (HOST: --host, else XAVIER_HOST, else XOS_BOARD_HOST in ~/.config/xavier-os/config; there is no built-in board. ssh key/options: XOS_SSH_KEY, XOS_SSH_OPTS.
#           On the board itself no host is needed. The desktop user defaults to the login user, override with SOAK_USER or the run's environment.)
#          soak.sh summarize DIR             recompute DIR/summary.{json,tsv} from samples.tsv, events.tsv, steps.tsv (on the board or any copy)
#          soak.sh summarize DIR --adjudicate [--cudx-grace-s N]   judge a finished/running run again, changing nothing: expected nvgpu `sm err state` ERRORs inside a cudx
#                                            step or <= N s (30) after its end count as NOTE; prints RAW and ADJUDICATED verdicts, writes DIR/adjudicated.{tsv,json}, verdict.adjudicated
# Options (run/launch):
#   --hours N | --minutes N   planned duration (default 12 h); a started step may overrun it, a step is never started after it
#   --idle-minutes M          initial idle-desktop phase (default 30); no load of ours, the idle lock and screensaver run as they do for a user
#   --tag T                   suffix of the run directory name
#   --out-root DIR            result root on the board (default /var/tmp/xavier-soak); one directory per run + `current` symlink
#   --model FILE              llama-bench model (default /mnt/llm-models/Qwen3-8B-Q4_K_M.gguf), --llama-args "..." (default "-fa 1 -p 128 -n 32 -r 1")
#   --llama-bench PATH        binary (default: PATH, then ~/llama.cpp-cuda122/build-default/bin, then /home/*/llama.cpp-cuda122/build-default/bin)
#   --net-url URL, --net-mib N   transfer source (default: ALARM mirror tarball, HTTP range of N MiB, default 128), --lan-url URL (optional second source)
#   --idle2-s S               idle between cycles (default 120)
#   --hourly-s S              minimum seconds between two modeset round trips and between two screenshot checks (default 3600: strictly one per hour)
#   --sample-s S              sampling period (default 60), --guard-s S abort-rule polling period (default 10)
#   --temp-abort-c C (80), --cma-abort-mib M (128), --modeset-min-cma-mib M (256), --post-abort-min M (15: keep sampling this long after an abort)
#   --no-cuda --no-docker --no-net --no-modeset --no-shot      leave one workload out
#   --allow-file FILE         extra ERE lines (one per line) whose kernel-log hits are NOTE instead of ERROR
#   --dry-run                 print the plan and the prerequisite check, create nothing, run nothing
# Phases    : idle-initial (M min) -> repeated cycle { cuda (llama-bench short + cuda-extended --no-stress --no-session) -> docker (hello-world + compose up/down) ->
#             net (HTTP range transfer) -> idle (2 min) }, with, at most once per --hourly-s and only between steps: a 1080p<->720p modeset round trip
#             (only when CmaFree > 256 MiB; managed default restored with `hyprctl reload`, CmaFree drift judged) and a grim screenshot check.
# Sampling  : every 60 s one TSV row (samples.tsv): temperatures (3 zones, tmp451 board/diode, NVMe), GPU/CPU/EMC clocks and load, CmaFree, MemAvailable, swap,
#             fan PWM/state, docker containers, nv-update-verifier state, Hyprland pid/mode/DPMS/lock, new dmesg and journal-error lines (cumulative counters).
#             Every 10 s the guard checks the abort rules and classifies new dmesg lines: FATAL (Oops/BUG/hung task/panic/lockup), ERROR (nvgpu/drm/oom/cma/
#             storage/thermal errors, kernel WARNINGs), NOTE (known benign: nvgpu `sm err state` while cuda-extended runs, eqosw, CQE recovery, ...).
# Abort     : temperature > 80 C, CmaFree < 128 MiB **after `sync; drop_caches 1`** (clean page cache in the CMA pool counts as used: a low raw reading is first re-read after the
#             drop and only a still-low value aborts; the recovered case is a NOTE event with the cache size), any FATAL line: the running load is killed, no further load starts,
#             sampling goes on for --post-abort-min, the run is marked FAIL (abort.reason, verdict). Any ERROR event or failed workload step also gives FAIL; WARN/NOTE do not.
# Output    : $OUT_ROOT/<UTC>-<kernel>-soak[-TAG]/{samples.tsv,events.tsv,steps.tsv,steps/,cudx/,shots/,tegrastats.log,runner.log,run.env,verdict,summary.json,summary.tsv}
# Exit      : 0 PASS, 1 FAIL, 2 usage or prerequisite problem, 3 ssh/launch problem, 4 INCOMPLETE (stopped early, nothing failed).
# Rules kept: no nvpmodel/jetson_clocks/MAXN, no /dev/mem of ours (the retry counter is read by retry_counter_read.sh = nvbootctrl, start and end only), no
#             reboot, no package change. Everything the run creates (containers soak-*, compose project soak-compose, a changed display mode) is cleaned up.
# Idempotent: a second runner is refused (flock); leftovers of a killed run (soak-* containers, an unrestored display mode) are cleaned at start.
# Owner     : Soak24 (report 31).
set -euo pipefail
export LC_ALL=C
# shellcheck disable=SC2329,SC2012

VERSION=0.1.0
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SELF=$HERE/$(basename "${BASH_SOURCE[0]}")
ROOT=$(cd "$HERE/.." && pwd)

MODE=run
case ${1:-} in run | launch | status | stop | summarize | _workload | _classify | _guard) MODE=$1; shift ;; esac

# the workstation-side modes read ~/.config/xavier-os/config through the shared reader when this tree has it (on the board it does not, and does not need it)
XOS_ENV_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/../ship/lib/xos-env.sh
# shellcheck source=../../ship/lib/xos-env.sh
[[ ! -r $XOS_ENV_LIB ]] || source "$XOS_ENV_LIB"
HOST=${XAVIER_HOST:-}
OUT_ROOT=/var/tmp/xavier-soak HOURS=12 MINUTES='' IDLE_MIN=30 SAMPLE_S=60 GUARD_S=10 TAG='' IDLE2_S=120 HOURLY_S=3600
TEMP_ABORT_C=80 CMA_ABORT_MIB=128 MODESET_MIN_CMA_MIB=256 POST_ABORT_MIN=15
MODEL=/mnt/llm-models/Qwen3-8B-Q4_K_M.gguf LLAMA_ARGS='-fa 1 -p 128 -n 32 -r 1' LB_ARG='' PROFILE=auto
NET_URL='http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz' NET_MIB=128 LAN_URL=''
NO_CUDA=0 NO_DOCKER=0 NO_NET=0 NO_MODESET=0 NO_SHOT=0 DRY=0 NOW_KILL=0 LOCAL=0 ALLOW_FILE='' DESK_USER=${SOAK_USER:-${SUDO_USER:-$(id -un)}}
[[ -r /proc/device-tree/model ]] && grep -qai jetson /proc/device-tree/model && LOCAL=1 # on the board itself: no ssh hop
SUMDIR='' ADJ=0
# the nvgpu SM error that cuda-extended's planted out-of-bounds kernel (CUDX-14, compute-sanitizer) always logs: expected while a cudx step runs and CUDX_GRACE_S after it
RE_NVGPU_EXPECTED='sm err state|hww_global_esr|record_sm_error_state'
CUDX_GRACE_S=${SOAK_CUDX_GRACE_S:-30}
PASSTHRU=()   # options forwarded by `launch`
usage() { sed -n '2,/^set -euo/p' "$SELF" | sed '$d' | sed 's/^# \{0,1\}//'; }
need() { [[ -n ${2:-} ]] || { echo "soak.sh: $1 needs a value" >&2; exit 2; }; }
if [[ $MODE != _workload ]]; then
  while (($#)); do
    case $1 in
      --host) need "$1" "${2:-}"; HOST=$2; shift 2 ;;
      --hours) need "$1" "${2:-}"; HOURS=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --minutes) need "$1" "${2:-}"; MINUTES=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --idle-minutes) need "$1" "${2:-}"; IDLE_MIN=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --tag) need "$1" "${2:-}"; TAG=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --out-root) need "$1" "${2:-}"; OUT_ROOT=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --model) need "$1" "${2:-}"; MODEL=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --llama-args) need "$1" "${2:-}"; LLAMA_ARGS=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --llama-bench) need "$1" "${2:-}"; LB_ARG=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --profile) need "$1" "${2:-}"; PROFILE=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --net-url) need "$1" "${2:-}"; NET_URL=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --net-mib) need "$1" "${2:-}"; NET_MIB=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --lan-url) need "$1" "${2:-}"; LAN_URL=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --idle2-s) need "$1" "${2:-}"; IDLE2_S=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --hourly-s) need "$1" "${2:-}"; HOURLY_S=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --sample-s) need "$1" "${2:-}"; SAMPLE_S=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --guard-s) need "$1" "${2:-}"; GUARD_S=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --temp-abort-c) need "$1" "${2:-}"; TEMP_ABORT_C=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --cma-abort-mib) need "$1" "${2:-}"; CMA_ABORT_MIB=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --modeset-min-cma-mib) need "$1" "${2:-}"; MODESET_MIN_CMA_MIB=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --post-abort-min) need "$1" "${2:-}"; POST_ABORT_MIN=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --allow-file) need "$1" "${2:-}"; ALLOW_FILE=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --no-cuda) NO_CUDA=1; PASSTHRU+=("$1"); shift ;;
      --no-docker) NO_DOCKER=1; PASSTHRU+=("$1"); shift ;;
      --no-net) NO_NET=1; PASSTHRU+=("$1"); shift ;;
      --no-modeset) NO_MODESET=1; PASSTHRU+=("$1"); shift ;;
      --no-shot) NO_SHOT=1; PASSTHRU+=("$1"); shift ;;
      --dry-run) DRY=1; PASSTHRU+=("$1"); shift ;;
      --adjudicate) ADJ=1; shift ;;
      --cudx-grace-s) need "$1" "${2:-}"; CUDX_GRACE_S=$2; PASSTHRU+=("$1" "$2"); shift 2 ;;
      --now) NOW_KILL=1; shift ;;
      --local) LOCAL=1; shift ;;
      -h | --help) usage; exit 0 ;;
      -*) echo "soak.sh: unknown option $1" >&2; usage >&2; exit 2 ;;
      *) if [[ $MODE == summarize && -z $SUMDIR ]]; then SUMDIR=$1; shift; else echo "soak.sh: unexpected argument $1" >&2; exit 2; fi ;;
    esac
  done
fi
for n in HOURS IDLE_MIN SAMPLE_S GUARD_S IDLE2_S HOURLY_S TEMP_ABORT_C CMA_ABORT_MIB MODESET_MIN_CMA_MIB POST_ABORT_MIN NET_MIB CUDX_GRACE_S; do
  [[ ${!n} =~ ^[0-9]+$ ]] || { echo "soak.sh: $n must be a whole number, got '${!n}'" >&2; exit 2; }
done
[[ -z $MINUTES || $MINUTES =~ ^[0-9]+$ ]] || { echo "soak.sh: --minutes must be a whole number" >&2; exit 2; }
if [[ -n $MINUTES ]]; then PLAN_S=$((MINUTES * 60)); else PLAN_S=$((HOURS * 3600)); fi
((SAMPLE_S >= GUARD_S && SAMPLE_S % GUARD_S == 0)) || { echo "soak.sh: --sample-s must be a multiple of --guard-s" >&2; exit 2; }

if ((EUID == 0)); then SUDO=(env); else SUDO=(sudo -n); fi

ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# ---------------------------------------------------------------------------------------------------------------------------------------------
# launch / status / stop: workstation side (ssh), nothing of the run logic
# ---------------------------------------------------------------------------------------------------------------------------------------------
BOARD_SSH=(ssh -o BatchMode=yes -o ConnectTimeout=6)
if declare -F xos_cfg >/dev/null; then
  _k=$(xos_cfg XOS_SSH_KEY || true); [[ -z $_k ]] || BOARD_SSH+=(-i "$_k")
  _o=$(xos_cfg XOS_SSH_OPTS || true)
  # shellcheck disable=SC2206
  [[ -z $_o ]] || BOARD_SSH+=($_o)
fi
need_host() { # the board's ssh login: --host, XAVIER_HOST or XOS_BOARD_HOST; never a built-in value
  [[ -z $HOST ]] || return 0
  if declare -F xos_need_cfg >/dev/null; then HOST=$(xos_cfg XAVIER_HOST || xos_need_cfg "the board's ssh alias or user@host; XAVIER_HOST overrides it per run" XOS_BOARD_HOST) || exit 2
  else echo "soak.sh: no board: pass --host HOST or set XAVIER_HOST" >&2; exit 2; fi
}
BIN_DIR='$HOME/xavier-soak-bin'

do_launch() {
  local stamp quoted=''
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  need_host
  local a; for a in "${PASSTHRU[@]+"${PASSTHRU[@]}"}"; do quoted+=" $(printf '%q' "$a")"; done
  if ((DRY)); then
    echo "launch (dry run): copy $ROOT/{soak,cuda-extended} to $HOST:$BIN_DIR, then on the board:"
    echo "  nohup setsid bash $BIN_DIR/soak/soak.sh run$quoted > $OUT_ROOT/launch-$stamp.log 2>&1 < /dev/null &"
    return 0
  fi
  "${BOARD_SSH[@]}" "$HOST" "mkdir -p $BIN_DIR $OUT_ROOT" || { echo "soak.sh: cannot reach $HOST" >&2; exit 3; }
  ( cd "$ROOT" && COPYFILE_DISABLE=1 tar -cf - --exclude='._*' --exclude='tests' soak cuda-extended ) | "${BOARD_SSH[@]}" "$HOST" "tar -C $BIN_DIR -xf -" || { echo "soak.sh: copy failed" >&2; exit 3; }
  "${BOARD_SSH[@]}" "$HOST" "cd $BIN_DIR && chmod +x soak/*.sh cuda-extended/run.sh && { nohup setsid bash $BIN_DIR/soak/soak.sh run$quoted > $OUT_ROOT/launch-$stamp.log 2>&1 < /dev/null & }; sleep 8; cat $OUT_ROOT/launch-$stamp.log" || { echo "soak.sh: start failed" >&2; exit 3; }
  echo "launched on $HOST; follow with: soak.sh status --host $HOST   (log $OUT_ROOT/launch-$stamp.log)"
}

remote_or_local() { # SUBCOMMAND... : run `soak.sh SUBCOMMAND --local` on the board
  if ((LOCAL)); then return 0; fi
  need_host
  local a="$1"; shift
  "${BOARD_SSH[@]}" "$HOST" "bash $BIN_DIR/soak/soak.sh $a --local --out-root $OUT_ROOT $*" || exit 3
  exit 0
}

current_run() { local c=$OUT_ROOT/current; [[ -L $c || -d $c ]] && (cd "$c" && pwd -P) || true; }

do_status() {
  remote_or_local status
  local r; r=$(current_run)
  [[ -n $r && -d $r ]] || { echo "no run under $OUT_ROOT"; exit 0; }
  local alive=no pid=''
  [[ -s $r/runner.pid ]] && pid=$(<"$r/runner.pid") && kill -0 "$pid" 2>/dev/null && alive=yes
  echo "run:      $r"
  echo "runner:   pid ${pid:-?} alive=$alive   planned $(grep '^PLAN_S=' "$r/run.env" 2>/dev/null | cut -d= -f2) s   now $(ts)"
  echo "phase:    $(cat "$r/.phase" 2>/dev/null) / step: $(cat "$r/.step" 2>/dev/null)"
  [[ -e $r/abort.reason ]] && echo "ABORT:    $(cat "$r/abort.reason")"
  [[ -e $r/verdict ]] && echo "verdict:  $(cat "$r/verdict")"
  if [[ -s $r/samples.tsv ]]; then
    echo "samples:  $(($(wc -l <"$r/samples.tsv") - 1)) rows; last:"
    awk -F'\t' 'NR==1{for(i=1;i<=NF;i++)h[i]=$i; next} {l=$0} END{n=split(l,v,"\t"); for(i=1;i<=n;i++) printf "%s=%s ", h[i], v[i]; print ""}' "$r/samples.tsv" | fold -w 150
  fi
  [[ -s $r/events.tsv ]] && echo "events:   $(cut -f3 "$r/events.tsv" | sort | uniq -c | tr '\n' ' ')" && grep -E $'\t(FATAL|ERROR)\t' "$r/events.tsv" | tail -n 5
  [[ -s $r/steps.tsv ]] && echo "steps:    $(($(wc -l <"$r/steps.tsv"))) done; last: $(tail -n 1 "$r/steps.tsv" | cut -f3-7)"
  exit 0
}

do_stop() {
  remote_or_local stop "$( ((NOW_KILL)) && echo --now)"
  local r; r=$(current_run)
  [[ -n $r ]] || { echo "no run under $OUT_ROOT"; exit 0; }
  touch "$r/STOP"
  if ((NOW_KILL)) && [[ -s $r/runner.pid ]]; then kill -TERM "$(cat "$r/runner.pid")" 2>/dev/null || true; fi
  echo "stop requested for $r"
  exit 0
}

# ---------------------------------------------------------------------------------------------------------------------------------------------
# summarize: samples.tsv + events.tsv + steps.tsv -> summary.json / summary.tsv
# ---------------------------------------------------------------------------------------------------------------------------------------------
col_stats() { # FILE COLUMN-NAME -> "min max avg p95 n" ("- - - - 0" when empty)
  awk -F'\t' -v c="$2" 'NR==1 {for (i=1;i<=NF;i++) if ($i==c) col=i; next} col && $col ~ /^-?[0-9]+(\.[0-9]+)?$/ {print $col}' "$1" | sort -n |
    awk '{a[NR]=$1; s+=$1} END { if (NR==0) {print "- - - - 0"; exit} i=int(0.95*NR+0.5); if (i<1) i=1; if (i>NR) i=NR; printf "%s %s %.2f %s %d\n", a[1], a[NR], s/NR, a[i], NR }'
}
col_slope() { # FILE COLUMN-NAME PHASE-ERE -> least-squares slope per hour ("-" when < 3 points)
  awk -F'\t' -v c="$2" -v pre="$3" 'NR==1 {for (i=1;i<=NF;i++) {if ($i==c) col=i; if ($i=="elapsed_s") ec=i; if ($i=="phase") pc=i}; next}
    col && $col ~ /^-?[0-9]+(\.[0-9]+)?$/ && $pc ~ pre {x=$ec/3600; y=$col; n++; sx+=x; sy+=y; sxx+=x*x; sxy+=x*y}
    END { d=n*sxx-sx*sx; if (n<3 || d==0) print "-"; else printf "%.3f\n", (n*sxy-sx*sy)/d }' "$1"
}
col_first_last() { # FILE COLUMN-NAME -> "first last"
  awk -F'\t' -v c="$2" 'NR==1 {for (i=1;i<=NF;i++) if ($i==c) col=i; next} col && $col ~ /^-?[0-9]+(\.[0-9]+)?$/ {if (f=="") f=$col; l=$col} END {printf "%s %s\n", (f==""?"-":f), (l==""?"-":l)}' "$1"
}
jnum() { [[ $1 =~ ^-?[0-9]+(\.[0-9]+)?$ ]] && printf '%s' "$1" || printf 'null'; }
jstr() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\t'/ }; printf '"%s"' "${s//$'\n'/ }"; }

do_summarize() {
  local d=${1:-}
  [[ -d $d && -s $d/samples.tsv ]] || { echo "soak.sh summarize: $d has no samples.tsv" >&2; return 2; }
  local S=$d/samples.tsv E=$d/events.tsv T=$d/steps.tsv
  [[ -e $E ]] || : >"$E"; [[ -e $T ]] || : >"$T"
  local nsamp first_ep last_ep dur planned kernel bootid host start_utc end_utc verdict abort fatal err warn note
  nsamp=$(($(wc -l <"$S") - 1))
  first_ep=$(awk -F'\t' 'NR==2{print $2}' "$S"); last_ep=$(awk -F'\t' 'END{print $2}' "$S")
  dur=$((last_ep - first_ep))
  planned=$(grep '^PLAN_S=' "$d/run.env" 2>/dev/null | cut -d= -f2 || true); planned=${planned:-0}
  kernel=$(grep '^KERNEL=' "$d/run.env" 2>/dev/null | cut -d= -f2- || true)
  bootid=$(grep '^BOOT_ID=' "$d/run.env" 2>/dev/null | cut -d= -f2- || true)
  host=$(grep '^HOSTNAME_=' "$d/run.env" 2>/dev/null | cut -d= -f2- || true)
  start_utc=$(awk -F'\t' 'NR==2{print $1}' "$S"); end_utc=$(awk -F'\t' 'END{print $1}' "$S")
  abort=$(cat "$d/abort.reason" 2>/dev/null || true)
  fatal=$(awk -F'\t' '$3=="FATAL"' "$E" | wc -l | tr -d ' '); err=$(awk -F'\t' '$3=="ERROR"' "$E" | wc -l | tr -d ' ')
  warn=$(awk -F'\t' '$3=="WARN"' "$E" | wc -l | tr -d ' '); note=$(awk -F'\t' '$3=="NOTE"' "$E" | wc -l | tr -d ' ')
  verdict=$(verdict_of "$abort" "$fatal" "$err" "$dur" "$planned")
  local m cols=(temp_cpu temp_gpu temp_aux temp_board temp_diode temp_nvme temp_max gpu_mhz gpu_util cpu_mhz_avg cpu_mhz_max cpu_busy emc_mhz emc_util load1 load5 cma_free_mib mem_avail_mib swap_used_mib fan_pwm fan_state docker_running cached_mib cma_free_after_drop_mib)
  local j='' tsv=''
  tsv+="verdict	$verdict"$'\n'"abort	${abort:--}"$'\n'"samples	$nsamp"$'\n'"duration_s	$dur"$'\n'"planned_s	$planned"$'\n'
  tsv+="events_fatal	$fatal"$'\n'"events_error	$err"$'\n'"events_warn	$warn"$'\n'"events_note	$note"$'\n'
  for m in "${cols[@]}"; do
    local mn mx av p9 n
    read -r mn mx av p9 n <<<"$(col_stats "$S" "$m")"
    tsv+="$m	min=$mn max=$mx avg=$av p95=$p9 n=$n"$'\n'
    j+="$(jstr "$m"):{\"min\":$(jnum "$mn"),\"max\":$(jnum "$mx"),\"avg\":$(jnum "$av"),\"p95\":$(jnum "$p9"),\"n\":$n},"
  done
  local cs_all cs_idle cm_first cm_last
  cs_all=$(col_slope "$S" cma_free_mib '.*'); cs_idle=$(col_slope "$S" cma_free_mib '^idle')
  read -r cm_first cm_last <<<"$(col_first_last "$S" cma_free_mib)"
  tsv+="cma_slope_mib_per_h_all	$cs_all"$'\n'"cma_slope_mib_per_h_idle	$cs_idle"$'\n'"cma_first_last_mib	$cm_first $cm_last"$'\n'
  # the raw CmaFree includes page cache in the pool; the idle phases are also read after sync + drop_caches (samples column cma_free_after_drop_mib): that is the leak trend
  local cs_ad ad_first ad_last
  cs_ad=$(col_slope "$S" cma_free_after_drop_mib '.*'); read -r ad_first ad_last <<<"$(col_first_last "$S" cma_free_after_drop_mib)"
  tsv+="cma_after_drop_slope_mib_per_h_idle	$cs_ad"$'\n'"cma_after_drop_first_last_mib	$ad_first $ad_last"$'\n'
  local ms_all ms_idle
  ms_all=$(col_slope "$S" mem_avail_mib '.*'); ms_idle=$(col_slope "$S" mem_avail_mib '^idle')
  tsv+="memavail_slope_mib_per_h_all	$ms_all"$'\n'"memavail_slope_mib_per_h_idle	$ms_idle"$'\n'
  local tm_slope; tm_slope=$(col_slope "$S" temp_max '^idle')
  tsv+="temp_max_slope_c_per_h_idle	$tm_slope"$'\n'
  # per-step aggregates
  local steps_json='' step
  for step in $(cut -f4 "$T" | sort -u); do
    local agg; agg=$(awk -F'\t' -v s="$step" '$4==s {n++; if ($5!=0 && $5!="skip") f++; t+=$6; if ($6>m) m=$6} END {printf "%d %d %d %.0f %d", n, f+0, t, (n?t/n:0), m}' "$T")
    local sn sf st sa sm; read -r sn sf st sa sm <<<"$agg"
    tsv+="step_$step	runs=$sn fail=$sf total_s=$st avg_s=$sa max_s=$sm"$'\n'
    steps_json+="$(jstr "$step"):{\"runs\":$sn,\"fail\":$sf,\"total_s\":$st,\"avg_s\":$sa,\"max_s\":$sm},"
  done
  local cycles
  cycles=$(awk -F'\t' '$4=="idle2" && $5==0' "$T" | wc -l | tr -d ' ')
  tsv+="cycles	$cycles"$'\n'
  local idle_s load_s
  idle_s=$(awk -F'\t' 'NR>1 && $4 ~ /^idle/ {n++} END {print n*'"$SAMPLE_S"'+0}' "$S"); load_s=$(awk -F'\t' 'NR>1 && $4 !~ /^idle/ {n++} END {print n*'"$SAMPLE_S"'+0}' "$S")
  tsv+="idle_s	$idle_s"$'\n'"load_s	$load_s"$'\n'
  local ev_json=''
  ev_json=$(awk -F'\t' '($3=="FATAL"||$3=="ERROR"||$3=="WARN") && n<200 {gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); printf "%s{\"utc\":\"%s\",\"class\":\"%s\",\"source\":\"%s\",\"text\":\"%s\"}", (n++?",":""), $1, $3, $4, substr($5,1,300)}' "$E")
  {
    printf '{"schema":1,"tool":"xavier-soak","version":"%s","verdict":"%s","abort":%s,' "$VERSION" "$verdict" "$(jstr "${abort:-}")"
    printf '"host":%s,"kernel":%s,"boot_id":%s,"start_utc":%s,"end_utc":%s,"duration_s":%d,"planned_s":%d,"samples":%d,"cycles":%d,"idle_s":%d,"load_s":%d,' \
      "$(jstr "$host")" "$(jstr "$kernel")" "$(jstr "$bootid")" "$(jstr "$start_utc")" "$(jstr "$end_utc")" "$dur" "$planned" "$nsamp" "$cycles" "$idle_s" "$load_s"
    printf '"events":{"fatal":%d,"error":%d,"warn":%d,"note":%d},' "$fatal" "$err" "$warn" "$note"
    printf '"cma":{"slope_mib_per_h_all":%s,"slope_mib_per_h_idle":%s,"first_mib":%s,"last_mib":%s,"slope_after_drop_mib_per_h_idle":%s,"after_drop_first_mib":%s,"after_drop_last_mib":%s},' "$(jnum "$cs_all")" "$(jnum "$cs_idle")" "$(jnum "$cm_first")" "$(jnum "$cm_last")" "$(jnum "$cs_ad")" "$(jnum "$ad_first")" "$(jnum "$ad_last")"
    printf '"memavail_slope_mib_per_h_idle":%s,"temp_max_slope_c_per_h_idle":%s,' "$(jnum "$ms_idle")" "$(jnum "$tm_slope")"
    printf '"metrics":{%s},"steps":{%s},"flagged_events":[%s]}\n' "${j%,}" "${steps_json%,}" "$ev_json"
  } >"$d/summary.json"
  printf '%s' "$tsv" >"$d/summary.tsv"
  echo "$verdict" >"$d/verdict"
  echo "summary: $verdict, $nsamp samples over ${dur}s, events fatal=$fatal error=$err warn=$warn note=$note -> $d/summary.json"
  return 0
}

verdict_of() { # ABORT FATAL ERROR DURATION PLANNED -> PASS|FAIL|INCOMPLETE
  if [[ -n $1 || $2 -gt 0 || $3 -gt 0 ]]; then echo FAIL
  elif (($5 > 0 && $4 + 120 < $5)); then echo INCOMPLETE
  else echo PASS; fi
}

# do_adjudicate DIR: judge an existing run again WITHOUT changing it. An ERROR event is re-classified NOTE only when it is a dmesg line of the expected nvgpu SM error
# (RE_NVGPU_EXPECTED: what cuda-extended's planted OOB kernel, CUDX-14, always logs) AND its time lies inside a recorded cudx step or at most CUDX_GRACE_S after its end
# (steps.tsv; both files count seconds from the run start). Everything else (other patterns, the same line with no cudx step nearby, step failures) stays ERROR.
# Writes DIR/adjudicated.tsv (the re-classified events), DIR/adjudicated.json and DIR/verdict.adjudicated; verdict, summary.* and events.tsv are not touched.
do_adjudicate() {
  local d=${1:-}
  [[ -d $d && -s $d/samples.tsv && -e $d/events.tsv && -e $d/steps.tsv ]] || { echo "soak.sh summarize --adjudicate: $d needs samples.tsv, events.tsv and steps.tsv" >&2; return 2; }
  local S=$d/samples.tsv E=$d/events.tsv T=$d/steps.tsv A=$d/adjudicated.tsv
  local first_ep last_ep dur planned abort fatal err warn note nadj rverd averd
  first_ep=$(awk -F'\t' 'NR==2{print $2}' "$S"); last_ep=$(awk -F'\t' 'END{print $2}' "$S"); dur=$((last_ep - first_ep))
  planned=$(grep '^PLAN_S=' "$d/run.env" 2>/dev/null | cut -d= -f2 || true); planned=${planned:-0}
  abort=$(cat "$d/abort.reason" 2>/dev/null || true)
  fatal=$(awk -F'\t' '$3=="FATAL"' "$E" | wc -l | tr -d ' '); err=$(awk -F'\t' '$3=="ERROR"' "$E" | wc -l | tr -d ' ')
  warn=$(awk -F'\t' '$3=="WARN"' "$E" | wc -l | tr -d ' '); note=$(awk -F'\t' '$3=="NOTE"' "$E" | wc -l | tr -d ' ')
  awk -F'\t' -v g="$CUDX_GRACE_S" -v re="$RE_NVGPU_EXPECTED" '
    NR == FNR { if ($4 == "cudx" && $2 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/) { n++; lo[n] = $2 - $6; hi[n] = $2 + g; en[n] = $2 } next }
    $3 == "ERROR" && $4 == "dmesg" && $2 ~ /^[0-9]+$/ && tolower($5) ~ re {
      for (i = 1; i <= n; i++) if ($2 >= lo[i] && $2 <= hi[i]) {
        printf "%s\t%s\tERROR->NOTE\tdmesg\tinside/after the cudx step that ended at +%ss (event %+ds from the end, grace %ss)\t%s\n", $1, $2, en[i], $2 - en[i], g, $5
        next
      }
    }' "$T" "$E" >"$A"
  nadj=$(grep -c . "$A" || true)
  rverd=$(verdict_of "$abort" "$fatal" "$err" "$dur" "$planned")
  averd=$(verdict_of "$abort" "$fatal" "$((err - nadj))" "$dur" "$planned")
  local rest j_re j_rest
  rest=$(awk -F'\t' 'NR == FNR { k[$1 FS $2 FS $6] = 1; next } $3 == "ERROR" && !(($1 FS $2 FS $5) in k)' "$A" "$E")
  j_re=$(awk -F'\t' '{gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); printf "%s{\"utc\":\"%s\",\"elapsed_s\":%s,\"why\":\"%s\",\"text\":\"%s\"}", (n++?",":""), $1, $2, $5, substr($6,1,300)}' "$A")
  j_rest=$(awk -F'\t' '{gsub(/\\/,"\\\\"); gsub(/"/,"\\\""); printf "%s{\"utc\":\"%s\",\"elapsed_s\":%s,\"source\":\"%s\",\"text\":\"%s\"}", (n++?",":""), $1, $2, $4, substr($5,1,300)}' <<<"$rest")
  [[ -n $rest ]] || j_rest=''
  {
    printf '{"schema":1,"tool":"xavier-soak","version":"%s","rule":"ERROR dmesg lines matching %s inside a cudx step or <= %s s after its end become NOTE; nothing else changes",' "$VERSION" "$RE_NVGPU_EXPECTED" "$CUDX_GRACE_S"
    printf '"raw":{"verdict":"%s","events":{"fatal":%d,"error":%d,"warn":%d,"note":%d}},' "$rverd" "$fatal" "$err" "$warn" "$note"
    printf '"adjudicated":{"verdict":"%s","events":{"fatal":%d,"error":%d,"warn":%d,"note":%d},"reclassified":%d},' "$averd" "$fatal" "$((err - nadj))" "$warn" "$((note + nadj))" "$nadj"
    printf '"abort":%s,"reclassified_events":[%s],"remaining_errors":[%s]}\n' "$(jstr "${abort:-}")" "$j_re" "$j_rest"
  } >"$d/adjudicated.json"
  echo "$averd" >"$d/verdict.adjudicated"
  echo "RAW          verdict $rverd   (fatal=$fatal error=$err warn=$warn note=$note)   [verdict file and summary.* untouched]"
  echo "ADJUDICATED  verdict $averd   (fatal=$fatal error=$((err - nadj)) warn=$warn note=$((note + nadj)); $nadj of $err ERROR event(s) re-classified NOTE: expected nvgpu sm error within ${CUDX_GRACE_S}s of a cudx step)"
  if [[ -n $rest ]]; then echo "remaining ERROR event(s):"; cut -f1,2,4,5 <<<"$rest" | cut -c1-220 | sed 's/^/  /'; fi
  echo "written: $A $d/adjudicated.json $d/verdict.adjudicated"
  case $averd in PASS) return 0 ;; FAIL) return 1 ;; *) return 4 ;; esac
}

[[ $MODE == launch ]] && { do_launch; exit 0; }
[[ $MODE == status ]] && do_status
[[ $MODE == stop ]] && do_stop
if [[ $MODE == summarize ]]; then
  if ((ADJ)); then do_adjudicate "$SUMDIR"; else do_summarize "$SUMDIR"; fi
  exit $?
fi

# ---------------------------------------------------------------------------------------------------------------------------------------------
# board side: helpers shared by the runner and the workload processes
# ---------------------------------------------------------------------------------------------------------------------------------------------
desk_env() { # prints KEY=VALUE words for the desktop user's Wayland session (the signature changes when the compositor restarts)
  local uid rt sig
  uid=$(id -u "$DESK_USER" 2>/dev/null || echo 1000); rt=/run/user/$uid
  sig=$(ls -t "$rt/hypr" 2>/dev/null | head -n 1 || true)
  printf 'XDG_RUNTIME_DIR=%s HYPRLAND_INSTANCE_SIGNATURE=%s WAYLAND_DISPLAY=wayland-1 OMARCHY_PATH=/usr/share/omarchy PATH=/usr/share/omarchy/bin:%s\n' "$rt" "$sig" "$PATH"
}
as_user() { # CMD... : run as the desktop user inside its session environment
  local e; read -ra e <<<"$(desk_env)"
  if ((EUID == 0)); then runuser -u "$DESK_USER" -- env "${e[@]}" "$@"; else env "${e[@]}" "$@"; fi
}
hyj() { as_user timeout 8 hyprctl -j "$@" 2>/dev/null; }
MEMINFO=${SOAK_MEMINFO:-/proc/meminfo}
cma_free_mib() { awk '/^CmaFree:/ {printf "%d", $2/1024}' "$MEMINFO"; }
cached_mib() { awk '/^Cached:/ {printf "%d", $2/1024}' "$MEMINFO"; }
# CmaFree counts clean page cache in the CMA pool as used (report 31). drop_cache = sync + drop the clean cache (harmless), wait SOAK_DROP_WAIT s (2) for the pool to settle;
# cma_free_dropped = the reading taken after it. SOAK_DROP_CMD replaces the drop (selftest).
drop_cache() {
  if [[ -n ${SOAK_DROP_CMD:-} ]]; then bash -c "$SOAK_DROP_CMD" >/dev/null 2>&1 || true
  else sync; echo 1 | "${SUDO[@]}" tee /proc/sys/vm/drop_caches >/dev/null 2>&1 || true; fi
  sleep "${SOAK_DROP_WAIT:-2}"
}
cma_free_dropped() { drop_cache; cma_free_mib; }
rdnum() { local v; v=$(cat "$1" 2>/dev/null) && [[ $v =~ ^-?[0-9]+$ ]] && printf '%s' "$v" || printf -- '-'; }
milli() { [[ $1 =~ ^-?[0-9]+$ ]] && awk -v v="$1" 'BEGIN{printf "%.1f", v/1000}' || printf -- '-'; }
find_llama_bench() {
  local c
  for c in "$LB_ARG" "${LLAMA_BENCH:-}"; do [[ -n $c && -x $c ]] && { echo "$c"; return 0; }; done
  c=$(command -v llama-bench 2>/dev/null) && { echo "$c"; return 0; }
  for c in "$HOME"/llama.cpp-cuda122/build-default/bin/llama-bench /home/*/llama.cpp-cuda122/build-default/bin/llama-bench; do [[ -x $c ]] && { echo "$c"; return 0; }; done
  return 1
}
nvme_temp() { "${SUDO[@]}" nvme smart-log /dev/nvme0 2>/dev/null | awk '/^temperature/ {print $3; exit}'; }
display_name() { hyj monitors | jq -r '[.[] | select(.name != "VNC-1")][0].name // empty' 2>/dev/null; }

# ---------------------------------------------------------------------------------------------------------------------------------------------
# workloads (separate processes: `soak.sh _workload NAME` with the run's env file), killable as one process group
# ---------------------------------------------------------------------------------------------------------------------------------------------
wl_llama() {
  local lb model d
  lb=$(find_llama_bench) || { echo "no llama-bench found"; return 2; }
  model=$MODEL; [[ -r $model ]] || { echo "model $model not readable"; return 2; }
  d=$(dirname "$lb")
  # shellcheck disable=SC2086
  LD_LIBRARY_PATH="$d${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" xavier-cuda-env "$lb" -m "$model" $LLAMA_ARGS 2>&1 | tee /dev/stderr |
    awk -F'|' '/pp[0-9]+|tg[0-9]+/ {t=$(NF-2); v=$(NF-1); gsub(/ /,"",t); sub(/ ±.*/,"",v); gsub(/ /,"",v); printf "%s=%s ", t, v} END {print ""}' | sed 's/^/RESULT /'
  return "${PIPESTATUS[0]}"
}
wl_cudx() {
  local out=$RUN/cudx rc=0 tag
  tag=c$(cat "$RUN/.cycle" 2>/dev/null || echo 0)
  [[ -f $ROOT/cuda-extended/run.sh ]] || { echo "cuda-extended/run.sh missing"; return 2; }
  mkdir -p "$out"; touch "$RUN/.cudx-active"
  # shellcheck disable=SC2064
  trap "rm -f '$RUN/.cudx-active'" EXIT
  # --no-session: CUDX-21 grabs the compositor with grim during the load; the soak desktop is idle-locked with DPMS off most of the time (lock after 300 s) and
  # grim then blocks until its 5 s timeout (the 10 min live test failed CUDX-21 exactly when the lock engaged). The compositor is judged by the hourly `shot` step instead.
  CUDX_CACHE=$OUT_ROOT/cudx-cache bash "$ROOT/cuda-extended/run.sh" --profile "$PROFILE" --no-stress --no-session --quiet --out "$out" --tag "$tag" || rc=$?
  echo "RESULT cuda-extended exit $rc"
  return "$rc"
}
wl_docker() {
  local d=$RUN/docker rc=0 o
  mkdir -p "$d"
  o=$("${SUDO[@]}" timeout 120 docker run --rm --label xavier-soak=1 hello-world 2>&1) || { echo "hello-world failed: ${o: -300}"; return 1; }
  [[ $o == *"Hello from Docker!"* ]] || { echo "hello-world output wrong: ${o: -300}"; return 1; }
  cat >"$d/compose.yml" <<'YML'
name: soak-compose
services:
  web:
    image: busybox
    labels: { xavier-soak: "1" }
    command: sh -c "mkdir -p /www && echo soak-compose-ok >/www/index.html && httpd -f -p 80 -h /www"
  client:
    image: busybox
    labels: { xavier-soak: "1" }
    command: sleep 300
YML
  "${SUDO[@]}" timeout 180 docker compose -p soak-compose -f "$d/compose.yml" up -d >"$d/up.log" 2>&1 || { echo "compose up failed: $(tail -n 3 "$d/up.log" | tr '\n' ' ')"; "${SUDO[@]}" docker compose -p soak-compose -f "$d/compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true; return 1; }
  rc=1
  for _ in 1 2 3 4 5; do
    o=$("${SUDO[@]}" timeout 30 docker compose -p soak-compose -f "$d/compose.yml" exec -T client wget -qO- http://web/ 2>&1) && [[ $o == *soak-compose-ok* ]] && { rc=0; break; }
    sleep 2
  done
  "${SUDO[@]}" timeout 120 docker compose -p soak-compose -f "$d/compose.yml" down -v --remove-orphans >/dev/null 2>&1 || true
  ((rc == 0)) || { echo "compose client could not reach web: ${o: -200}"; return 1; }
  echo "RESULT docker hello-world + compose up/down ok"
}
net_one() { # URL LABEL: HTTP range download to /dev/null
  local url=$1 label=$2 want o bps size code
  want=$((NET_MIB * 1048576))
  o=$(curl -sL -m 240 -r "0-$((want - 1))" -o /dev/null -w '%{speed_download} %{size_download} %{http_code}' "$url" 2>&1) || { echo "$label: curl failed: ${o: -200}"; return 1; }
  read -r bps size code <<<"$o"
  [[ $code == 200 || $code == 206 ]] || { echo "$label: HTTP $code"; return 1; }
  ((${size%.*} >= want * 9 / 10)) || { echo "$label: only ${size} of $want bytes"; return 1; }
  awk -v l="$label" -v b="$bps" -v s="$size" 'BEGIN {printf "RESULT %s %.0f MiB at %.0f Mbit/s\n", l, s/1048576, b*8/1000000}'
}
wl_net() {
  local rc=0
  net_one "$NET_URL" wan || rc=1
  [[ -z $LAN_URL ]] || net_one "$LAN_URL" lan || rc=1
  return "$rc"
}
wl_idle2() { sleep "$IDLE2_S"; echo "RESULT idle ${IDLE2_S}s"; }
wl_shot() { # one grim screenshot of the live desktop: judged like DSP-08 (geometry, colours, sd); wakes DPMS first when asleep
  local n out f o st geo colors sd dpms
  n=$(cat "$RUN/.shotn" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" >"$RUN/.shotn"
  mkdir -p "$RUN/shots"; f=$RUN/shots/shot-$(printf %02d "$n").png
  out=$(display_name); [[ -n $out ]] || { echo "no output in hyprctl monitors"; return 1; }
  dpms=$(hyj monitors | jq -r --arg o "$out" '.[] | select(.name == $o) | .dpmsStatus' 2>/dev/null)
  if [[ $dpms == false ]]; then as_user hyprctl eval 'hl.dispatch(hl.dsp.dpms({action="on"}))' >/dev/null 2>&1 || true; sleep 2; echo "woke DPMS"; fi
  as_user timeout 60 grim "$f" 2>"$f.err" || { echo "grim failed: $(head -c 200 "$f.err")"; return 1; }
  st=$(magick "$f" -format '%wx%h %k %[fx:standard_deviation]' info: 2>&1) || { echo "magick failed: $st"; return 1; }
  read -r geo colors sd <<<"$st"
  echo "RESULT shot $geo colours=$colors sd=$sd lock=$(as_user omarchy-shell lock status 2>/dev/null | jq -r .sessionLocked 2>/dev/null)"
  awk -v c="$colors" -v s="$sd" 'BEGIN {exit !(c >= 5000 && s >= 0.03)}' || { echo "not a rendered frame (need >= 5000 colours and sd >= 0.03)"; return 1; }
}
wl_modeset() { # 1080p -> 720p -> managed default (hyprctl reload); CmaFree judged
  local out c0 c1 c2 want start now drift
  out=$(display_name); [[ -n $out ]] || { echo "no output in hyprctl monitors"; return 1; }
  start=$(hyj monitors | jq -r --arg o "$out" '.[] | select(.name == $o) | "\(.width)x\(.height)"')
  c0=$(cma_free_dropped)
  ((c0 > MODESET_MIN_CMA_MIB)) || { echo "SKIP: CmaFree $c0 MiB <= $MODESET_MIN_CMA_MIB MiB"; return 3; }
  hyj monitors | jq -e --arg o "$out" '.[] | select(.name == $o) | .availableModes[] | select(startswith("1280x720@"))' >/dev/null 2>&1 || { echo "SKIP: 1280x720 not advertised by $out"; return 3; }
  touch "$OUT_ROOT/.modeset-active"
  as_user hyprctl eval 'hl.dispatch(hl.dsp.dpms({action="on"}))' >/dev/null 2>&1 || true
  as_user hyprctl eval "hl.monitor({output=\"$out\", mode=\"1280x720@60\", position=\"auto\", scale=1})" >/dev/null 2>&1 || true
  sleep 6
  now=$(hyj monitors | jq -r --arg o "$out" '.[] | select(.name == $o) | "\(.width)x\(.height)"')
  c1=$(cma_free_dropped)
  as_user hyprctl reload >/dev/null 2>&1 || true
  sleep 6
  want=$(hyj monitors | jq -r --arg o "$out" '.[] | select(.name == $o) | "\(.width)x\(.height)"')
  c2=$(cma_free_dropped)
  rm -f "$OUT_ROOT/.modeset-active"
  drift=$((c0 - c2))
  echo "RESULT modeset $out $start -> $now -> $want, CmaFree $c0 -> $c1 -> $c2 MiB (drift $drift MiB)"
  [[ $now == 1280x720 ]] || { echo "the 720p mode did not take (got $now)"; return 1; }
  [[ $want == "$start" ]] || { echo "restore failed: $want instead of $start"; return 1; }
  ((drift <= 48)) || { echo "CMA leak: $drift MiB not returned after the round trip"; return 4; }
  return 0
}

if [[ $MODE == _workload ]]; then
  WL=${1:?workload name}
  RUN=${SOAK_RUN_DIR:?SOAK_RUN_DIR not set}
  # shellcheck disable=SC1091
  source "$RUN/run.env"
  set +e
  "wl_$WL"
  exit $?
fi

# ---------------------------------------------------------------------------------------------------------------------------------------------
# runner
# ---------------------------------------------------------------------------------------------------------------------------------------------
RE_FATAL='Oops|BUG:|Unable to handle kernel|Internal error|kernel panic|Call trace|rcu[: ].*(stall|self-detected)|soft lockup|hard lockup|blocked for more than [0-9]+ seconds|hung_task|task .* blocked|Bad mode|SError Interrupt|Synchronous External Abort'
RE_ERR='nvgpu.*(\[ERR\]|error|fault|timeout|fail)|nvmap.*(error|fail)|(\[drm[^]]*\]|drm drm:|tegra-drm|tegradc|host1x|tegra_drm).*(error|fail|timeout|underflow|fault|ENOMEM)|failed to allocate buffer|smmu.*(fault|error)|EXT4-fs (error|warning)|I/O error|blk_update_request|nvme[0-9n]*: .*(timeout|controller is down)|Out of memory|oom-kill|Killed process|page allocation failure|cma.*(fail|alloc)|thermal.*(critical|shutdown)|throttl|over-current|WARNING: CPU|eth0.*(timeout|tx hang)|stmmac.*(error|timeout|fail)|unable to enumerate|device descriptor read'
RE_BENIGN='tegra-mc .*eqosw|CQE recovery|bpf-restrict-fs|regulatory\.db|actmon.*-19|Ignoring duplicate name|gkr-pam'

log() { printf '[%s +%ss] %s\n' "$(ts)" "$((SECONDS - T0_SEC))" "$*" | tee -a "$RUN/runner.log"; }
event() { # CLASS SOURCE TEXT
  printf '%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$((SECONDS - T0_SEC))" "$1" "$2" "${3//$'\t'/ }" >>"$RUN/events.tsv"
}
cudx_recent() { # a cuda-extended step runs now, or ended at most CUDX_GRACE_S ago (its planted OOB kernel, CUDX-14, logs the nvgpu SM error just after the step)
  local e
  [[ -e $RUN/.cudx-active ]] && return 0
  e=$(cat "$RUN/.cudx-end" 2>/dev/null) || return 1
  [[ $e =~ ^[0-9]+$ ]] || return 1
  (($(date +%s) - e <= CUDX_GRACE_S))
}
classify() { # LINE -> FATAL|ERROR|NOTE|"" (case-insensitive)
  local l=$1 r=''
  shopt -s nocasematch
  if [[ $l =~ $RE_FATAL ]]; then r=FATAL
  elif [[ $l =~ $RE_NVGPU_EXPECTED ]] && cudx_recent; then r=NOTE
  elif [[ $l =~ $RE_BENIGN ]]; then r=NOTE
  elif [[ -n $ALLOW_RE && $l =~ $ALLOW_RE ]]; then r=NOTE
  elif [[ $l =~ $RE_ERR ]]; then r=ERROR
  fi
  shopt -u nocasematch
  printf '%s' "$r"
}
if [[ $MODE == _classify ]]; then # selftest hook: SOAK_RUN_DIR=DIR SOAK_LINE=TEXT soak.sh _classify -> the class of one kernel-log line (tests/selftest.sh)
  RUN=${SOAK_RUN_DIR:?SOAK_RUN_DIR not set} ALLOW_RE=${SOAK_ALLOW_RE:-}
  classify "${SOAK_LINE:?SOAK_LINE not set}"; echo
  exit 0
fi

kill_load() {
  local pg
  [[ -s $RUN/.load.pgid ]] || return 0
  pg=$(<"$RUN/.load.pgid")
  kill -TERM -- "-$pg" 2>/dev/null || true
  sleep 3
  kill -KILL -- "-$pg" 2>/dev/null || true
}
abort_now() { # REASON
  [[ -e $RUN/abort.reason ]] && return 0
  printf '%s\n' "$1" >"$RUN/abort.reason"
  date +%s >"$RUN/.abort.epoch"
  event FATAL abort "$1"
  log "ABORT: $1 (load stopped, sampling continues for $POST_ABORT_MIN min)"
  kill_load
}

# --- sampler -------------------------------------------------------------------------------------------------------------------------------------
SAMPLE_HEADER=(ts epoch elapsed_s phase step temp_cpu temp_gpu temp_aux temp_board temp_diode temp_nvme temp_max gpu_mhz gpu_util cpu_mhz_avg cpu_mhz_max cpu_busy emc_mhz emc_util load1 load5 cma_free_mib mem_avail_mib swap_used_mib fan_pwm fan_state docker_running verifier hypr_pid mode dpms locked dmesg_new dmesg_fatal dmesg_error dmesg_note jerr_new jerr_unknown uptime_s cached_mib cma_free_after_drop_mib)
LAST_TS=0 D_NEW=0 D_FATAL=0 D_ERR=0 D_NOTE=0 J_NEW=0 J_UNK=0 PREV_TOTAL=0 PREV_IDLE=0 LAST_J=0 PREV_HYPR='' LAST_CMA_NOTE=0

zone_temps() { # sets T_CPU T_GPU T_AUX T_MAX_MILLI from the thermal zones
  local z ty v mx=0
  T_CPU=- T_GPU=- T_AUX=-
  for z in /sys/class/thermal/thermal_zone*; do
    [[ -r $z/temp ]] || continue
    ty=$(cat "$z/type" 2>/dev/null || echo "?"); v=$(cat "$z/temp" 2>/dev/null || echo 0)
    [[ $v =~ ^-?[0-9]+$ ]] || continue
    case $ty in CPU*) T_CPU=$(milli "$v") ;; GPU*) T_GPU=$(milli "$v") ;; AUX*) T_AUX=$(milli "$v") ;; esac
    ((v > mx)) && mx=$v
  done
  T_MAX_MILLI=$mx
}
hwmon_by_name() { local h; for h in /sys/class/hwmon/hwmon*; do [[ $(cat "$h/name" 2>/dev/null) == "$1" ]] && { echo "$h"; return 0; }; done; return 1; }

dmesg_scan() { # new kernel-log lines since LAST_TS: count, classify, record
  local all new nl line cls shown=0 maxts
  all=$("${SUDO[@]}" dmesg 2>/dev/null) || return 0
  [[ -n $all ]] || return 0
  new=$(awk -v last="$LAST_TS" '{t=$0; if (substr(t,1,1)!="[") next; sub(/^\[ */,"",t); sub(/\].*/,"",t); if (t+0 > last+0) print}' <<<"$all")
  maxts=$(awk '{t=$0; if (substr(t,1,1)!="[") next; sub(/^\[ */,"",t); sub(/\].*/,"",t); l=t} END {print l+0}' <<<"$all")
  LAST_TS=$maxts
  [[ -n $new ]] || return 0
  nl=$(grep -c . <<<"$new" || true); D_NEW=$((D_NEW + nl))
  while IFS= read -r line; do
    [[ -n $line ]] || continue
    cls=$(classify "$line")
    [[ -n $cls ]] || continue
    case $cls in FATAL) D_FATAL=$((D_FATAL + 1)) ;; ERROR) D_ERR=$((D_ERR + 1)) ;; NOTE) D_NOTE=$((D_NOTE + 1)) ;; esac
    if ((shown < 40)); then event "$cls" dmesg "$line"; shown=$((shown + 1)); fi
    if [[ $cls == FATAL ]]; then abort_now "kernel log: ${line:0:200}"; fi
  done < <(grep -iE "$RE_FATAL|$RE_ERR|$RE_NVGPU_EXPECTED|$RE_BENIGN${ALLOW_RE:+|$ALLOW_RE}" <<<"$new" | head -n 400)
}

journal_scan() { # new journal priority<=err lines (not kernel: dmesg covers those) minus the allowlist: WARN events, counted
  local now cur new unk n=0
  now=$(date +%s)
  cur=$("${SUDO[@]}" journalctl --since "@$LAST_J" --until "@$now" -p err --no-pager -o short-iso -q 2>/dev/null | grep -v ' kernel: ' || true)
  LAST_J=$now
  new=$(grep -vxFf "$RUN/.jprev" <<<"$cur" 2>/dev/null || true)
  printf '%s\n' "$cur" >"$RUN/.jprev"
  [[ -n $new ]] || return 0
  n=$(grep -c . <<<"$new" || true); J_NEW=$((J_NEW + n))
  unk=$(grep -vEf "$RUN/allow.ere" <<<"$new" || true)
  [[ -n $unk ]] || return 0
  n=$(grep -c . <<<"$unk" || true); J_UNK=$((J_UNK + n))
  head -n 5 <<<"$unk" | while IFS= read -r line; do event WARN journal "$line"; done
}

sample() {
  local now el ph st cpu_avg cpu_max n=0 sum=0 mx=0 f kh busy tot idl dt di tg gpu_util emc_util emc_mhz gpu_hz verif h hd fan_pwm fan_state
  local l1 l5 rest cma mem swp dock hp mode dpms locked tmax diode board nv cached cma_ad
  now=$(date +%s); el=$((now - T0_EPOCH))
  ph=$(cat "$RUN/.phase" 2>/dev/null || echo "-"); st=$(cat "$RUN/.step" 2>/dev/null || true); [[ -n $st ]] || st=-
  zone_temps
  hd=$(hwmon_by_name tmp451 || true); board=- diode=-
  [[ -n $hd ]] && { board=$(milli "$(rdnum "$hd/temp1_input")"); diode=$(milli "$(rdnum "$hd/temp2_input")"); }
  nv=$(nvme_temp || true); [[ $nv =~ ^[0-9]+$ ]] || nv=-
  tmax=$(awk -v z="$T_MAX_MILLI" -v d="$diode" 'BEGIN {m=z/1000; if (d != "-" && d+0 > m) m=d+0; printf "%.1f", m}')
  gpu_hz=$(rdnum /sys/class/devfreq/17000000.gpu/cur_freq)
  for f in /sys/devices/system/cpu/cpu[0-9]*/cpufreq/scaling_cur_freq; do
    [[ -r $f ]] || continue
    kh=$(cat "$f" 2>/dev/null) || continue
    [[ $kh =~ ^[0-9]+$ ]] || continue
    n=$((n + 1)); sum=$((sum + kh)); ((kh > mx)) && mx=$kh
  done
  if ((n > 0)); then cpu_avg=$((sum / n / 1000)); cpu_max=$((mx / 1000)); else cpu_avg=- cpu_max=-; fi
  read -r _ u1 n1 s1 i1 w1 q1 sq1 st1 _ </proc/stat
  tot=$((u1 + n1 + s1 + i1 + w1 + q1 + sq1 + st1)); idl=$((i1 + w1))
  dt=$((tot - PREV_TOTAL)); di=$((idl - PREV_IDLE))
  if ((PREV_TOTAL > 0 && dt > 0)); then busy=$(awk -v dt="$dt" -v di="$di" 'BEGIN {printf "%.1f", 100*(dt-di)/dt}'); else busy=-; fi
  PREV_TOTAL=$tot PREV_IDLE=$idl
  tg=$("${SUDO[@]}" timeout 4 tegrastats --interval 700 2>/dev/null | head -n 1 || true)
  [[ -z $tg ]] || printf '%s\n' "$tg" >>"$RUN/tegrastats.log"
  gpu_util=$(sed -n 's/.*GR3D_FREQ \([0-9]*\)%.*/\1/p' <<<"$tg"); [[ -n $gpu_util ]] || gpu_util=-
  emc_util=$(sed -n 's/.*EMC_FREQ \([0-9]*\)%.*/\1/p' <<<"$tg"); [[ -n $emc_util ]] || emc_util=0
  [[ -n $tg ]] || emc_util=-
  emc_mhz=$("${SUDO[@]}" cat /sys/kernel/debug/bpmp/debug/clk/emc/rate 2>/dev/null || true); [[ $emc_mhz =~ ^[0-9]+$ ]] && emc_mhz=$((emc_mhz / 1000000)) || emc_mhz=-
  read -r l1 l5 rest </proc/loadavg
  cma=$(cma_free_mib); cached=$(cached_mib); cma_ad=-
  # the CmaFree trend of the idle phases is read after sync + drop_caches (page cache in the CMA pool counts as used, report 31); load phases keep the raw reading only
  if [[ $ph == idle* ]]; then drop_cache; cma_ad=$(cma_free_mib); fi
  mem=$(awk '/^MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo)
  swp=$(awk '/^SwapTotal:/ {t=$2} /^SwapFree:/ {f=$2} END {printf "%d", (t-f)/1024}' /proc/meminfo)
  hd=$(hwmon_by_name pwmfan || true); fan_pwm=-; [[ -n $hd ]] && fan_pwm=$(rdnum "$hd/pwm1")
  fan_state=$(rdnum /sys/class/thermal/cooling_device0/cur_state)
  dock=$("${SUDO[@]}" timeout 8 docker ps -q 2>/dev/null | grep -c . || true); [[ $dock =~ ^[0-9]+$ ]] || dock=-
  verif=$(systemctl show nv-update-verifier.service -p ActiveState,SubState,Result,NRestarts --value 2>/dev/null | tr '\n' '/' | sed 's#/$##'); [[ -n $verif ]] || verif=-
  hp=$(pgrep -x Hyprland | head -n 1 || true); [[ -n $hp ]] || hp=-
  if [[ -n $PREV_HYPR && $hp != "$PREV_HYPR" ]]; then event ERROR hyprland "Hyprland pid changed $PREV_HYPR -> $hp (compositor restarted)"; fi
  PREV_HYPR=$hp
  mode=- dpms=- locked=-
  if [[ $hp != - ]]; then
    local m; m=$(hyj monitors 2>/dev/null | jq -r '[.[] | select(.name != "VNC-1")][0] | "\(.width)x\(.height)@\(.refreshRate|floor) \(if .dpmsStatus then 1 else 0 end)"' 2>/dev/null || true)
    [[ -n $m ]] && { mode=${m% *}; dpms=${m##* }; }
    locked=$(as_user timeout 8 omarchy-shell lock status 2>/dev/null | jq -r '.sessionLocked' 2>/dev/null || true); [[ -n $locked ]] || locked=-
  fi
  dmesg_scan
  journal_scan
  local gmhz=-
  [[ $gpu_hz =~ ^[0-9]+$ ]] && gmhz=$((gpu_hz / 1000000))
  local row=("$(ts)" "$now" "$el" "$ph" "$st" "$T_CPU" "$T_GPU" "$T_AUX" "$board" "$diode" "$nv" "$tmax"
    "$gmhz" "$gpu_util" "$cpu_avg" "$cpu_max" "$busy" "$emc_mhz" "$emc_util" "$l1" "$l5"
    "$cma" "$mem" "$swp" "$fan_pwm" "$fan_state" "$dock" "$verif" "$hp" "$mode" "$dpms" "$locked"
    "$D_NEW" "$D_FATAL" "$D_ERR" "$D_NOTE" "$J_NEW" "$J_UNK" "$(cut -d. -f1 /proc/uptime)" "$cached" "$cma_ad")
  ((${#row[@]} == ${#SAMPLE_HEADER[@]})) || event WARN sampler "sample row has ${#row[@]} fields, header ${#SAMPLE_HEADER[@]}"
  ( IFS=$'\t'; printf '%s\n' "${row[*]}" ) >>"$RUN/samples.tsv"
}

guard() { # abort rules (every GUARD_S): temperature, CmaFree (the kernel log is checked by sample() and here through dmesg_scan)
  local tmax cma cached after
  zone_temps
  tmax=$(awk -v z="$T_MAX_MILLI" 'BEGIN {printf "%d", z/1000}')
  if ((tmax > TEMP_ABORT_C)); then abort_now "temperature ${tmax} C > ${TEMP_ABORT_C} C"; fi
  cma=$(cma_free_mib)
  if ((cma < CMA_ABORT_MIB)); then
    # clean page cache sitting in the CMA pool counts as used (report 31: 14 GB of file I/O took CmaFree 402 -> 12 MiB, drop_caches returned it, modesets still worked):
    # only a value that is STILL low after sync + drop_caches is an exhaustion
    cached=$(cached_mib); after=$(cma_free_dropped)
    if ((after < CMA_ABORT_MIB)); then abort_now "CmaFree ${cma} MiB < ${CMA_ABORT_MIB} MiB, still ${after} MiB after sync + drop_caches (page cache ${cached} MiB)"
    elif (($(date +%s) - LAST_CMA_NOTE >= 60)); then LAST_CMA_NOTE=$(date +%s); event NOTE cma "CmaFree low but recovered after drop_caches (cache ${cached} MiB): ${cma} -> ${after} MiB"; fi
  fi
}
if [[ $MODE == _guard ]]; then # selftest hook: SOAK_RUN_DIR=DIR [SOAK_MEMINFO=FILE SOAK_DROP_CMD=CMD SOAK_DROP_WAIT=0] soak.sh _guard -> one guard() pass (tests/selftest.sh)
  RUN=${SOAK_RUN_DIR:?SOAK_RUN_DIR not set} T0_SEC=$SECONDS T0_EPOCH=$(date +%s)
  mkdir -p "$RUN"; guard; exit 0
fi

sampler_loop() {
  set +e
  local now tick per=$((SAMPLE_S / GUARD_S)) next
  LAST_TS=$("${SUDO[@]}" dmesg 2>/dev/null | awk '{t=$0; if (substr(t,1,1)!="[") next; sub(/^\[ */,"",t); sub(/\].*/,"",t); l=t} END {print l+0}')
  LAST_J=$(date +%s); : >"$RUN/.jprev"
  sample
  while [[ ! -e $RUN/.done && -d /proc/$$ ]]; do # the runner's pid vanishing (kill -9) must not leave an orphan sampler
    now=$(date +%s)
    next=$(((now / GUARD_S + 1) * GUARD_S))
    sleep $((next - now))
    [[ -e $RUN/.done ]] && break
    guard
    dmesg_scan
    tick=$(((next / GUARD_S) % per))
    ((tick == 0)) && sample
  done
  sample
}

# --- workload driver -----------------------------------------------------------------------------------------------------------------------------
run_step() { # NAME TIMEOUT [WORKLOAD]  -> runs `soak.sh _workload WORKLOAD` as its own process group, records steps.tsv
  local name=$1 tmo=$2 wl=${3:-$1} t0 rc pid logf note ph
  [[ -e $RUN/abort.reason || -e $RUN/STOP ]] && return 0
  ph=$(cat "$RUN/.phase" 2>/dev/null || echo -)
  printf '%s\n' "$name" >"$RUN/.step"
  logf=$RUN/steps/$(date -u +%H%M%S)-$name.log
  t0=$SECONDS
  SOAK_RUN_DIR=$RUN setsid timeout -k 15 "$tmo" bash "$SELF" _workload "$wl" >"$logf" 2>&1 < /dev/null &
  pid=$!
  printf '%s\n' "$pid" >"$RUN/.load.pgid"
  rc=0; wait "$pid" || rc=$?
  rm -f "$RUN/.load.pgid"; : >"$RUN/.step"
  [[ $wl != cudx ]] || date +%s >"$RUN/.cudx-end" # the planted OOB kernel's sm error reaches the kernel log a few seconds AFTER the step ended (grace window in classify)
  note=$(grep -a '^RESULT ' "$logf" | tail -n 1 | cut -c1-200); [[ -n $note ]] || note=$(grep -a . "$logf" | tail -n 1 | cut -c1-200)
  [[ -e $RUN/abort.reason ]] && note="aborted: $note"
  [[ $rc == 124 ]] && note="timeout ${tmo}s: $note"
  if ((rc == 3)); then
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$((SECONDS - T0_SEC))" "$ph" "$name" skip "$((SECONDS - t0))" "$note" >>"$RUN/steps.tsv"
    log "step $name skipped: $note"
    return 0
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(ts)" "$((SECONDS - T0_SEC))" "$ph" "$name" "$rc" "$((SECONDS - t0))" "$note" >>"$RUN/steps.tsv"
  if ((rc != 0)) && [[ ! -e $RUN/abort.reason ]]; then
    if [[ $name == net ]]; then
      NET_FAILS=$((NET_FAILS + 1))
      if ((NET_FAILS >= 3)); then event ERROR step "net transfer failed $NET_FAILS times in a row: $note"; else event WARN step "net transfer failed: $note"; fi
    else
      event ERROR step "$name failed (rc $rc): $note"
    fi
  else
    [[ $name == net ]] && NET_FAILS=0
  fi
  log "step $name rc=$rc in $((SECONDS - t0))s: $note"
  return 0
}

phase() { printf '%s\n' "$1" >"$RUN/.phase"; log "phase $1"; }
nap() { # SECONDS: sleep in 5 s slices so an abort or STOP is noticed
  local end_s=$((SECONDS + $1))
  while ((SECONDS < end_s)); do
    [[ -e $RUN/abort.reason || -e $RUN/STOP ]] && return 0
    sleep $(( (end_s - SECONDS) < 5 ? (end_s - SECONDS) : 5 ))
  done
}
cleanup_leftovers() {
  local ids
  ids=$("${SUDO[@]}" docker ps -aq --filter label=xavier-soak=1 2>/dev/null || true)
  [[ -z $ids ]] || { "${SUDO[@]}" docker rm -f $ids >/dev/null 2>&1 || true; log "removed leftover containers: $ids"; }
  "${SUDO[@]}" docker network ls -q --filter name=soak- 2>/dev/null | xargs -r "${SUDO[@]}" docker network rm >/dev/null 2>&1 || true
  if [[ -e $OUT_ROOT/.modeset-active ]]; then
    as_user hyprctl reload >/dev/null 2>&1 || true
    as_user hyprctl eval 'hl.dispatch(hl.dsp.dpms({action="on"}))' >/dev/null 2>&1 || true
    rm -f "$OUT_ROOT/.modeset-active"; log "restored the display after a killed modeset round trip"
  fi
}
read_counter() { # LABEL -> RETRY_COUNT_A value of retry_counter_read.sh (nvbootctrl's own read), "-" when the helper is absent
  local rd=${RC_READER:-$HOME/rc/retry_counter_read.sh} o
  [[ -r $rd ]] || { echo "-"; return 0; }
  o=$("${SUDO[@]}" bash "$rd" --label "soak-$1" 2>&1 || true)
  sed -n 's/^RETRY_COUNT_A=//p' <<<"$o" | head -n 1
}

hourly_tasks() {
  local now; now=$(date +%s)
  if ((!NO_MODESET)) && [[ ! -e $RUN/abort.reason ]] && ((now - LAST_MODESET >= HOURLY_S)); then
    LAST_MODESET=$now; run_step modeset 120
    # rc 3 (skipped) does not count as the hour's round trip: retry at the next boundary
    [[ $(tail -n 1 "$RUN/steps.tsv" | cut -f5) == skip ]] && LAST_MODESET=$((now - HOURLY_S + 600))
  fi
  if ((!NO_SHOT)) && [[ ! -e $RUN/abort.reason ]] && ((now - LAST_SHOT >= HOURLY_S)); then
    LAST_SHOT=$now; run_step shot 120
  fi
}

print_plan() {
  local lb
  echo "soak.sh $VERSION plan (dry run: nothing is created or run)"
  echo "  kernel            $(uname -r), host $(hostname)"
  echo "  planned duration  ${PLAN_S}s ($((PLAN_S / 60)) min): idle-initial ${IDLE_MIN} min, then cycles until the deadline"
  echo "  sampling          every ${SAMPLE_S}s (guard every ${GUARD_S}s); abort: temp > ${TEMP_ABORT_C} C, CmaFree < ${CMA_ABORT_MIB} MiB, any FATAL kernel line; post-abort sampling ${POST_ABORT_MIN} min"
  echo "  cycle             cuda: llama-bench ($LLAMA_ARGS) + cuda-extended --no-stress | docker: hello-world + compose up/down | net: ${NET_MIB} MiB from $NET_URL | idle ${IDLE2_S}s"
  echo "  hourly (>= ${HOURLY_S}s apart, between steps)  modeset 1080p<->720p only if CmaFree > ${MODESET_MIN_CMA_MIB} MiB; grim screenshot check"
  echo "  result dir        $OUT_ROOT/<UTC>-$(uname -r)-soak${TAG:+-$TAG}/"
  echo "prerequisites:"
  # shellcheck disable=SC2329
  ok() { printf '  %-5s %s\n' "$1" "$2"; }
  [[ -r $MEMINFO ]] && ok OK "CmaFree $(cma_free_mib) MiB, page cache $(cached_mib) MiB (abort below $CMA_ABORT_MIB, judged after sync + drop_caches)"
  "${SUDO[@]}" true 2>/dev/null && ok OK "passwordless sudo" || ok MISS "passwordless sudo (sudo -n true fails)"
  "${SUDO[@]}" dmesg >/dev/null 2>&1 && ok OK "dmesg readable (sudo)" || ok MISS "dmesg not readable"
  zone_temps; ok OK "hottest thermal zone $(awk -v z="$T_MAX_MILLI" 'BEGIN{printf "%.1f", z/1000}') C"
  hyj version >/dev/null 2>&1 && ok OK "Hyprland session for $DESK_USER" || ok MISS "no Hyprland session for $DESK_USER (modeset/screenshot/lock columns would be empty)"
  command -v grim >/dev/null && command -v magick >/dev/null && ok OK "grim + magick" || ok MISS "grim or magick"
  if lb=$(find_llama_bench); then ok OK "llama-bench $lb"; else ok MISS "llama-bench not found (the cuda step would fail)"; fi
  [[ -r $MODEL ]] && ok OK "model $MODEL" || ok MISS "model $MODEL"
  [[ -f $ROOT/cuda-extended/run.sh ]] && ok OK "cuda-extended/run.sh" || ok MISS "cuda-extended/run.sh next to soak/"
  command -v xavier-cuda-env >/dev/null && ok OK "xavier-cuda-env" || ok MISS "xavier-cuda-env"
  "${SUDO[@]}" docker info >/dev/null 2>&1 && ok OK "docker daemon" || ok MISS "docker daemon (sudo docker info fails)"
  curl -sIL -m 8 "$NET_URL" >/dev/null 2>&1 && ok OK "net source reachable" || ok MISS "net source $NET_URL not reachable"
  command -v jq >/dev/null && ok OK "jq" || ok MISS "jq"
  df -Pk "$(dirname "$OUT_ROOT")" | awk 'NR==2 {printf "  OK    %d MiB free for results\n", $4/1024}'
}

on_signal() {
  log "signal $1: finishing"
  touch "$RUN/STOP"; kill_load
}

main_run() {
  command -v jq >/dev/null || { echo "soak.sh: jq is required" >&2; exit 2; }
  if ((DRY)); then print_plan; exit 0; fi
  # preconditions (refuse to start a soak that is already past its own abort rules)
  "${SUDO[@]}" true 2>/dev/null || { echo "soak.sh: passwordless sudo is required (sudo -n true failed)" >&2; exit 2; }
  zone_temps
  ((T_MAX_MILLI / 1000 < TEMP_ABORT_C)) || { echo "soak.sh: board already at $((T_MAX_MILLI / 1000)) C (abort $TEMP_ABORT_C)" >&2; exit 2; }
  (($(cma_free_dropped) >= CMA_ABORT_MIB)) || { echo "soak.sh: CmaFree $(cma_free_mib) MiB is below the abort limit $CMA_ABORT_MIB MiB even after sync + drop_caches: reboot first" >&2; exit 2; }
  mkdir -p "$OUT_ROOT"
  exec 9>"$OUT_ROOT/.runner.lock"
  flock -n 9 || { echo "soak.sh: another soak runner holds $OUT_ROOT/.runner.lock" >&2; exit 2; }

  T0_SEC=$SECONDS T0_EPOCH=$(date +%s) NET_FAILS=0 LAST_MODESET=0 LAST_SHOT=0
  KERNEL=$(uname -r)
  RUN=$OUT_ROOT/$(date -u +%Y%m%dT%H%M%SZ)-$KERNEL-soak${TAG:+-$TAG}
  mkdir -p "$RUN/steps" "$RUN/shots" "$RUN/cudx"
  ln -sfn "$RUN" "$OUT_ROOT/current"
  echo $$ >"$RUN/runner.pid"
  BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)
  # shellcheck disable=SC2034
  HOSTNAME_=$(hostname)
  {
    for v in PLAN_S IDLE_MIN SAMPLE_S GUARD_S IDLE2_S HOURLY_S TEMP_ABORT_C CMA_ABORT_MIB MODESET_MIN_CMA_MIB POST_ABORT_MIN MODEL LLAMA_ARGS LB_ARG PROFILE NET_URL NET_MIB LAN_URL OUT_ROOT DESK_USER KERNEL BOOT_ID HOSTNAME_ ALLOW_FILE ROOT; do
      printf '%s=%q\n' "$v" "${!v}"
    done
    printf 'RUN=%q\nSELF=%q\n' "$RUN" "$SELF"
    printf 'ALLOW_RE=%q\n' ''
  } >"$RUN/run.env"
  : >"$RUN/events.tsv"; : >"$RUN/steps.tsv"
  printf '%s\n' "${SAMPLE_HEADER[@]}" | paste -sd'\t' - >"$RUN/samples.tsv"
  # allowlists: the repo's journal.allow (EREs, column 3) plus --allow-file; used for journal lines and as NOTE patterns for kernel lines
  ALLOW_RE=''
  {
    printf '%s\n' "$RE_BENIGN"
    [[ -r $ROOT/allowlists/journal.allow ]] && awk -F'\t' '$0 !~ /^#/ && NF >= 3 && $3 != "" {print $3}' "$ROOT/allowlists/journal.allow"
    [[ -z $ALLOW_FILE || ! -r $ALLOW_FILE ]] || grep -v '^#' "$ALLOW_FILE" | grep .
  } >"$RUN/allow.ere" || true
  [[ -z $ALLOW_FILE || ! -r $ALLOW_FILE ]] || ALLOW_RE=$(grep -v '^#' "$ALLOW_FILE" | grep . | paste -sd'|' - || true)
  trap 'on_signal TERM' TERM INT HUP
  log "soak.sh $VERSION run $RUN: kernel $KERNEL, boot $BOOT_ID, plan ${PLAN_S}s, idle-initial ${IDLE_MIN} min, sample ${SAMPLE_S}s"
  cleanup_leftovers
  local rc0; rc0=$(read_counter start); event INFO uefi "retry counter at start: ${rc0:--}"
  log "retry counter at start: ${rc0:--} (3 expected after a verified boot)"
  phase idle-initial
  sampler_loop &
  SAMPLER_PID=$!
  local deadline=$((T0_EPOCH + PLAN_S)) cycle=0
  LAST_SHOT=0
  # baseline screenshot of the idle desktop (counts as the first hourly check), then the idle phase
  ((NO_SHOT)) || { LAST_SHOT=$(date +%s); run_step shot 120; }
  nap $((IDLE_MIN * 60))
  while :; do
    [[ -e $RUN/abort.reason || -e $RUN/STOP ]] && break
    (($(date +%s) >= deadline)) && break
    cycle=$((cycle + 1)); echo "$cycle" >"$RUN/.cycle"
    log "cycle $cycle"
    if ((!NO_CUDA)); then
      phase "load-cuda"; run_step llama 600; run_step cudx 1800
    fi
    (($(date +%s) >= deadline)) && break
    if ((!NO_DOCKER)); then phase "load-docker"; run_step docker 420; fi
    if ((!NO_NET)); then phase "load-net"; run_step net 360; fi
    phase idle; run_step idle2 $((IDLE2_S + 60))
    hourly_tasks
  done
  if [[ -e $RUN/abort.reason ]]; then
    local ae; ae=$(cat "$RUN/.abort.epoch" 2>/dev/null || date +%s)
    phase "idle-aborted"
    while (($(date +%s) < ae + POST_ABORT_MIN * 60)) && [[ ! -e $RUN/STOP ]]; do sleep 5; done
  fi
  finish
}

finish() {
  phase finishing
  kill_load
  cleanup_leftovers
  touch "$RUN/.done"
  wait "${SAMPLER_PID:-0}" 2>/dev/null || true
  local rc1; rc1=$(read_counter end); event INFO uefi "retry counter at end: ${rc1:--}"
  log "retry counter at end: ${rc1:--}"
  [[ ${rc1:--} == - || $rc1 == 3 ]] || event ERROR uefi "retry counter reads ${rc1} at the end of the soak (3 expected)"
  do_summarize "$RUN" | tee -a "$RUN/runner.log"
  local v; v=$(cat "$RUN/verdict")
  rm -f "$RUN/runner.pid"
  log "done: $v"
  case $v in PASS) exit 0 ;; FAIL) exit 1 ;; *) exit 4 ;; esac
}

main_run
