#!/usr/bin/env bash
# validate.sh - `xavier-os validate`: run the repository's board validation suite from the workstation over ssh. SOURCED.
# Purpose: wrap validate/run_on_board.sh (tier 1 state checks, tier 2 functional tests, the CUDA replay) with the user's board address and a result directory
#   below the work area instead of docs/research/benchmarks/validation/ of the checkout.
# Why: the suite is the project's definition of "works"; a second person needs the same one-line way to run it. Tier 1 is read-only; tier 2 and the CUDA
#   replay act on the board (display modesets, containers, a 256 MiB file, CPU/GPU load) and restore it, so they need --yes.
# Owner: ShipInstaller.

help_validate() {
  cat <<EOF
Usage: $XOS_PROG validate [--tier 1|functional|cuda|all] [--profile auto|primary|mainline-l1..l5|mainline-l5-736|rescue] [--only GROUP|ID] [--deep] [--out DIR] [--yes] [--dry-run]
       $XOS_PROG validate --capture-baseline [--profile P|auto]

Run xavier-validate on the board $XOS_BOARD_HOST (XOS_BOARD_HOST) through xavier_os/validate/run_on_board.sh. Results (JSON + text) go to --out
(default \$XOS_WORK/validation).

  --tier 1           (default) read-only state checks, 1-2 min
  --tier functional  end-to-end functional tests, 45-70 min: acts on the board and restores it -> needs --yes
  --tier cuda        CUDA replay (device query, vector add, SGEMM, cuda-extended), 3-4 min -> needs --yes
  --tier all         tier 1 then functional -> needs --yes
  --deep             also the opt-in tests (desktop lock/logout, 16 GiB CUDA stress); never implied
  Reboot replays (--with-reboots) are NOT exposed here: they need a serial reader and a human go (ADR 0013).

Per-board baselines: the identity checks (hostname, host-key fingerprint, machine-id, disk and partition UUIDs, MAC, IP) compare against a baseline of YOUR board, which is
not in the repository. After a first good boot run '$XOS_PROG validate --capture-baseline' (read-only ssh): it writes common.env (board-wide) and <profile>.env below
\$XAVIER_BOARD_BASELINES (default: baselines/ next to the config file). Until they exist those identity checks report SKIP, not PASS. [UNTESTED on a second board]
Exit: the remote xavier-validate exit code (0 pass, 1 failures, 2 errors), 3 = ssh/copy problem.
EOF
}

cmd_validate() {
  local tier=1 profile=auto only='' deep=0 out='' capture=0
  while (($#)); do
    case $1 in
      -h | --help) help_validate; return 0 ;;
      --tier) tier=${2:?--tier needs 1|functional|cuda|all}; shift ;;
      --profile) profile=${2:?--profile needs a value}; shift ;;
      --only) only=${2:?--only needs a value}; shift ;;
      --deep) deep=1 ;;
      --out) out=${2:?--out needs a directory}; shift ;;
      --capture-baseline) capture=1 ;;
      --yes) YES=1 ;;
      *) xos_usage_err "validate: unknown argument $1" ;;
    esac
    shift
  done
  case $tier in 1 | functional | cuda | all) ;; *) xos_usage_err "validate: --tier must be 1, functional, cuda or all" ;; esac
  xos_need_board
  [[ -n $out ]] || out=$XOS_WORK/validation
  local runner=$XOS_DIR/validate/run_on_board.sh
  [[ -x $runner ]] || xos_die -c 3 "missing $runner"
  # run_on_board.sh reads the ssh command of a 'serial reader' machine from XOS_SERIAL_SSH: `false` here, so nothing is sent to a machine the user did not name for it (see common.sh)
  local xvopts=''
  [[ -z $XOS_SSH_KEY ]] || xvopts="-i $XOS_SSH_KEY"
  [[ -z $XOS_SSH_OPTS ]] || xvopts="$xvopts $XOS_SSH_OPTS"
  if ((capture)); then
    # per-board baseline: read-only ssh round trip, written below XAVIER_BOARD_BASELINES (outside the repository)
    local cap=$XOS_DIR/validate/capture_baseline.sh
    [[ -x $cap ]] || xos_die -c 3 "missing $cap"
    local -a ccmd=(env)
    [[ -z $xvopts ]] || ccmd+=("XV_SSH_OPTS=${xvopts# }")
    ccmd+=("$cap" --host "$XOS_BOARD_HOST" --profile "$profile" --out "$XAVIER_BOARD_BASELINES")
    [[ -z $XOS_USER ]] || ccmd+=(--user "$XOS_USER")
    ((!DRY)) || ccmd+=(--dry-run)
    { printf '+ '; printf '%q ' "${ccmd[@]}"; printf '\n'; } >&2
    "${ccmd[@]}"
    return $?
  fi
  local -a base=(env XOS_SERIAL_SSH=false)
  [[ -z $xvopts ]] || base+=("XV_SSH_OPTS=${xvopts# }")
  base+=("$runner" --host "$XOS_BOARD_HOST" --profile "$profile" --out "$out")
  [[ -z $XOS_USER ]] || base+=(--user "$XOS_USER")
  ((!deep)) || base+=(--deep)

  if [[ $tier != 1 ]] && ((!YES)); then
    xos_note "tier '$tier' acts on the board (and restores it): showing the plan only; add --yes to run"
    DRY=1
  fi
  local -a runs=()
  case $tier in
    1) runs=("1") ;;
    functional) runs=("functional") ;;
    cuda) runs=("cuda") ;;
    all) runs=("1" "functional") ;;
  esac
  local rc=0 r r2 t
  for r in "${runs[@]}"; do
    local -a cmd=("${base[@]}")
    case $r in
      1) cmd+=(--tier 1) ;;
      functional) cmd+=(--tier functional) ;;
      cuda) cmd+=(--tier functional --only CUF) ;;
    esac
    [[ -z $only ]] || { [[ $r == cuda ]] || cmd+=(--only "$only"); }
    ((!DRY)) || cmd+=(--dry-run)
    { printf '+ '; printf '%q ' "${cmd[@]}"; } >&2
    printf '\n' >&2
    r2=0
    "${cmd[@]}" || r2=$?
    t=$r2
    ((t <= rc)) || rc=$t
  done
  return "$rc"
}
