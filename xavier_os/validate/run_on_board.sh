#!/usr/bin/env bash
# run_on_board.sh - run xavier-validate on the Xavier from the workstation and fetch the JSON + text report.
# Purpose: one command for "validate the board I just booted"; the result lands in docs/research/benchmarks/validation/.
#   tier 1 (default): the read-only state checks (~1 min).  --tier functional: the replayable feature tests of tier 2 (functional/, docs/status/REPLAY.md).
# Why: report 19. The suite is copied to /tmp on the board (nothing is installed), run through `sudo -n`, and removed again; the only other
#   writes are the GPU sanity binary cache in /var/tmp (CUDA checks) and, with --bench, a llama-bench run. Tier 2 additionally acts on the board
#   (display modesets, containers, a 256 MiB file, CPU load) and restores everything; its per-run artifacts stay in /var/tmp/xavier-functional/<UTC>.
# Usage: xavier_os/validate/run_on_board.sh [--host HOST] [--profile auto|primary|mainline-l1|mainline-l2|mainline-l3|mainline-l4|mainline-l5-736|rescue]
#          [--tier 1|functional] [--only GROUP|ID] [--skip ID|GROUP] [--deep] [--with-modesets] [--user NAME] [--lan-url URL | --no-lan-server]
#          [--with-reboots N [--ssh-limit S]] [--bench MODEL.gguf] [--llama-bench PATH_ON_BOARD] [--no-gpu] [--out DIR] [--tag LABEL] [--keep-remote]
#          [--dry-run] [-- extra xavier-validate args]
#   --host defaults to XAVIER_HOST (environment) or XOS_BOARD_HOST (~/.config/xavier-os/config); with neither the script stops (no built-in board). --out defaults to
#   docs/research/benchmarks/validation/ of a full checkout, else <XOS_WORK>/validation. Files: <UTC>-<kernel>-<profile>[-<tag>][-functional].json and .txt; tier 2 also
#   .artifacts/ (small text artifacts, files > 200 KB stay on the board) and, with --with-reboots, -reboots.json/.tsv and -reboots/ (one TSV per boot).
#   Tier 2 LAN throughput: unless --lan-url or --no-lan-server is given, a throw-away python3 http.server on the workstation serves a 200 MiB file.
#   --with-reboots N (tier 2, mainline-l4 only): after the tests, N guarded warm reboots with l4_cycle.sh (serial capture on the serial-reader host, XOS_SERIAL_SSH, REQUIRED, the retry-counter
#   guard refuses any reboot unless the counter reads 3, stops at the first failure; ADR 0013). Opt-in, never implied by --deep.
#   Per-board baselines (identity, ids, hashes: written by capture_baseline.sh) are read from $XAVIER_BOARD_BASELINES or ~/.config/xavier-os/baselines and copied to the
#   board next to the suite for the run; without them the identity checks SKIP ("run capture_baseline.sh").
#   Exit code: the remote xavier-validate code (0 pass, 1 failures, 2 errors), 3 = ssh/copy problem, 4 = reboot replay refused or failed.
# Idempotent: every run uses its own /tmp/xavier-validate.<stamp> directory and removes it. Owner: BaseValidation, ReplayTests (tier 2).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
# shellcheck source=../ship/lib/xos-env.sh
source "$HERE/../ship/lib/xos-env.sh" || { echo "run_on_board: cannot read $HERE/../ship/lib/xos-env.sh (incomplete tree)" >&2; exit 3; }
HOST='' PROFILE=auto BENCH='' LLAMA_BENCH_PATH='' NOGPU=0 OUT='' TAG='' KEEP=0 DRY=0
TIER=1 ONLY='' SKIP='' DEEP=0 MODESETS=0 DUSER='' LAN_URL='' LAN_SERVER=1 REBOOTS=0 SSH_LIMIT=600
# the machine that reads the board's serial console (only --with-reboots needs it): an ssh command prefix, e.g. "ssh -i KEY user@host"; no default
SERIAL_SSH=$(xos_cfg XOS_SERIAL_SSH || true)
SERIAL_DEV=$(xos_cfg XOS_SERIAL_DEVICE || printf '/dev/ttyUSB3')
SERIAL_DIR=$(xos_cfg XOS_BUILDER_DIR || printf 'xavier-build')
EXTRA=()
usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//'; }
die() { echo "run_on_board: $*" >&2; exit 3; }
while (($#)); do
  case $1 in
    --host) HOST=$2; shift ;;
    --profile) PROFILE=$2; shift ;;
    --tier) TIER=$2; shift ;;
    --only) ONLY=$2; shift ;;
    --skip) SKIP=$2; shift ;;
    --deep) DEEP=1 ;;
    --with-modesets) MODESETS=1 ;;
    --user) DUSER=$2; shift ;;
    --lan-url) LAN_URL=$2; shift ;;
    --no-lan-server) LAN_SERVER=0 ;;
    --with-reboots) REBOOTS=$2; shift ;;
    --ssh-limit) SSH_LIMIT=$2; shift ;;
    --bench) BENCH=$2; shift ;;
    --llama-bench) LLAMA_BENCH_PATH=$2; shift ;;
    --no-gpu) NOGPU=1 ;;
    --out) OUT=$2; shift ;;
    --tag) TAG=$2; shift ;;
    --keep-remote) KEEP=1 ;;
    --dry-run) DRY=1 ;;
    -h | --help) usage; exit 0 ;;
    --) shift; EXTRA=("$@"); break ;;
    *) echo "unknown argument $1" >&2; usage >&2; exit 3 ;;
  esac
  shift
done
case $TIER in 1) ;; 2 | functional) TIER=functional ;; *) die "--tier must be 1 or functional" ;; esac
[[ $REBOOTS =~ ^[0-9]+$ ]] || die "--with-reboots needs a number"
((REBOOTS == 0)) || [[ $TIER == functional ]] || die "--with-reboots belongs to --tier functional"
((REBOOTS == 0)) || [[ $PROFILE == mainline-l4 || $PROFILE == auto ]] || die "--with-reboots is written for the mainline-l4 entry (REB-01), got --profile $PROFILE"
[[ -n $HOST ]] || HOST=$(xos_cfg XAVIER_HOST || xos_need_cfg "the board's ssh alias or user@host; XAVIER_HOST overrides it per run" XOS_BOARD_HOST) || exit 2
if [[ -z $OUT ]]; then
  if [[ -d $REPO/docs/research ]]; then OUT=$REPO/docs/research/benchmarks/validation
  else OUT=$(xos_cfg XOS_WORK || printf '%s' "${XDG_DATA_HOME:-$HOME/.local/share}/xavier-os")/validation; fi
fi
# the per-board baselines of this workstation (never part of the repository): copied to the board for the run
BL_DIR=$(xos_cfg XAVIER_BOARD_BASELINES || printf '%s' "$(dirname "$XOS_CONFIG_FILE")/baselines")
BL_FILES=()
for _f in "$BL_DIR"/*.env; do [[ -f $_f ]] && BL_FILES+=("${_f##*/}"); done

STAMP=$(date -u +%Y%m%dT%H%M%SZ)
RDIR=/tmp/xavier-validate.$STAMP
ART=/var/tmp/xavier-functional/$STAMP
RARGS=(--profile "$PROFILE" --json "$RDIR/result.json")
[[ $TIER == 1 ]] || RARGS+=(--tier functional --artifacts "$ART")
[[ -z $ONLY || $ONLY == *LAN* ]] || LAN_SERVER=0 # the 200 MiB LAN server is only needed by LAN-04
((NOGPU)) && RARGS+=(--no-gpu)
((DEEP)) && RARGS+=(--deep)
((MODESETS)) && RARGS+=(--with-modesets)
[[ -z $DUSER ]] || RARGS+=(--user "$DUSER")
[[ -z $ONLY ]] || RARGS+=(--only "$ONLY")
[[ -z $SKIP ]] || RARGS+=(--skip "$SKIP")
((REBOOTS == 0)) || RARGS+=(--with-reboots "$REBOOTS")
[[ -z $BENCH ]] || RARGS+=(--bench "$BENCH")
((${#EXTRA[@]} == 0)) || RARGS+=("${EXTRA[@]}")
# the remote command: quoted once here, evaluated by the board's shell
q() { printf '%q ' "$@"; }
RENV=''
[[ -z $LLAMA_BENCH_PATH ]] || RENV="LLAMA_BENCH=$(printf '%q' "$LLAMA_BENCH_PATH") "
((${#BL_FILES[@]} == 0)) || RENV+="XAVIER_BOARD_BASELINES=$RDIR/board-baselines "
LAN_PORT=$((18900 + RANDOM % 100))
SUFFIX=''
[[ $TIER == 1 ]] || SUFFIX=-functional

if ((DRY)); then
  echo "would: ssh -o BatchMode=yes $HOST 'mkdir -p $RDIR' && tar -C $HERE --exclude tests -cf - . | ssh $HOST 'tar -C $RDIR -xf -'"
  if ((${#BL_FILES[@]})); then echo "would: copy the per-board baselines (${BL_FILES[*]}) from $BL_DIR into $RDIR/board-baselines on the board"
  else echo "would: find NO per-board baseline in $BL_DIR: the identity checks will SKIP (run capture_baseline.sh)"; fi
  if [[ $TIER == functional ]]; then
    echo "would: ship retry_counter_read.sh and sweep_desktop.sh into $RDIR/functional/bin"
    if [[ -n $LAN_URL ]]; then echo "would: LAN throughput test against $LAN_URL"
    elif ((LAN_SERVER)); then echo "would: serve a 200 MiB file from this workstation with python3 http.server on a free port, pass --lan-url http://<workstation ip>:<port>/lan-200M.bin"
    else echo "would: skip the LAN throughput test (--no-lan-server)"; fi
  fi
  [[ $TIER == functional ]] && echo "would: wake the output and set Omarchy's stay-awake toggle for the run (idle lock after 300 s), flip it back at exit on the same boot"
  echo "would: ssh $HOST \"cd $RDIR && sudo -n env ${RENV}bash $RDIR/xavier-validate $(q "${RARGS[@]}") >$RDIR/result.txt 2>&1; echo \$? >$RDIR/rc\""
  echo "would: fetch $RDIR/result.json and result.txt into $OUT/<UTC>-<kernel>-<profile>${TAG:+-$TAG}$SUFFIX.{json,txt}"
  [[ $TIER == 1 ]] || echo "would: fetch the small files of $ART into $OUT/<same base>.artifacts/ (the rest stays on the board)"
  ((KEEP)) || echo "would: ssh $HOST 'rm -rf $RDIR'"
  if ((REBOOTS > 0)); then
    echo "would: check the serial reader on the serial-reader host (XOS_SERIAL_SSH: cat $SERIAL_DEV + ~/$SERIAL_DIR/serial/current), deploy ~/rc/{retry_counter_read,check_l4_boot,check_l4_autoload}.sh on the board"
    for ((i = 1; i <= REBOOTS; i++)); do echo "would: reboot $i/$REBOOTS: l4_cycle.sh --tag replay-$STAMP-$i --expect-kernel <kernel> --evidence $OUT/<base>-reboots --desktop --cuda --autoload --ssh-limit $SSH_LIMIT (guard: counter must read 3; stops at the first failure)"; done
  fi
  exit 0
fi

# extra ssh options (e.g. a private known_hosts after a re-flash): XV_SSH_OPTS="-o UserKnownHostsFile=/tmp/kh -o StrictHostKeyChecking=accept-new"
# Without XV_SSH_OPTS the user's own XOS_SSH_KEY / XOS_SSH_OPTS (environment or ~/.config/xavier-os/config) apply.
SSHO=()
if [[ -n ${XV_SSH_OPTS:-} ]]; then
  # shellcheck disable=SC2206
  SSHO=($XV_SSH_OPTS)
else
  _k=$(xos_cfg XOS_SSH_KEY || true)
  [[ -z $_k ]] || SSHO+=(-i "$_k")
  _o=$(xos_cfg XOS_SSH_OPTS || true)
  # shellcheck disable=SC2206
  [[ -z $_o ]] || SSHO+=($_o)
fi
SSH=(ssh -o "BatchMode=yes" -o "ConnectTimeout=10" -o "ServerAliveInterval=30" "${SSHO[@]+"${SSHO[@]}"}" "$HOST")
"${SSH[@]}" true 2>/dev/null || die "cannot ssh to $HOST non-interactively (BatchMode)"
"${SSH[@]}" "sudo -n true" 2>/dev/null || die "sudo -n is not available for the login user on $HOST"

LAN_PID='' LAN_DIR='' GUARD_BOOT=''
# remote helpers of the desktop idle guard (run as the desktop user through `bash -s`; GUARD_STOP gets the boot id the toggle was set on as $1)
IFS= read -r -d '' GUARD_ENV <<'EOS' || true
export XDG_RUNTIME_DIR=/run/user/$(id -u) OMARCHY_PATH=/usr/share/omarchy
export PATH=/usr/share/omarchy/bin:$PATH
sig=$(ls -t "$XDG_RUNTIME_DIR/hypr" 2>/dev/null | head -n 1)
[ -n "$sig" ] || { echo "no Hyprland session"; exit 0; }
export HYPRLAND_INSTANCE_SIGNATURE=$sig
EOS
IFS= read -r -d '' GUARD_START_BODY <<'EOS' || true
hyprctl eval 'hl.dispatch(hl.dsp.dpms({action="on"}))' >/dev/null 2>&1
lock=$(omarchy-shell lock status 2>/dev/null | jq -r .sessionLocked 2>/dev/null)
stay=$(omarchy-shell idle status 2>/dev/null | jq -r .stayAwake 2>/dev/null)
echo "lock=${lock:-?} stayAwake=${stay:-?}"
if [ "$stay" = false ] && omarchy-toggle-idle >/dev/null 2>&1; then echo "toggled boot=$(cat /proc/sys/kernel/random/boot_id)"; fi
EOS
IFS= read -r -d '' GUARD_STOP_BODY <<'EOS' || true
[ "$(cat /proc/sys/kernel/random/boot_id)" = "$1" ] || exit 0
[ "$(omarchy-shell idle status 2>/dev/null | jq -r .stayAwake 2>/dev/null)" = true ] && omarchy-toggle-idle >/dev/null 2>&1
exit 0
EOS
GUARD_START=$GUARD_ENV$'\n'$GUARD_START_BODY
GUARD_STOP=$GUARD_ENV$'\n'$GUARD_STOP_BODY
# shellcheck disable=SC2329 # invoked by the EXIT trap
cleanup() {
  [[ -z $LAN_PID ]] || kill "$LAN_PID" 2>/dev/null || true
  [[ -z $LAN_DIR ]] || rm -rf "$LAN_DIR"
  if [[ -n $GUARD_BOOT ]]; then
    gas=(bash -s -- "$GUARD_BOOT")
    [[ -z $DUSER ]] || gas=(sudo -n runuser -u "$DUSER" -- bash -s -- "$GUARD_BOOT")
    "${SSH[@]}" "$(printf '%q ' "${gas[@]}")" <<<"$GUARD_STOP" >/dev/null 2>&1 || true
  fi
  ((KEEP)) || "${SSH[@]}" "rm -rf $RDIR" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# tier 2 LAN throughput: a file served from the workstation, addressed by the IP the board sees us at
if [[ $TIER == functional && -z $LAN_URL && $LAN_SERVER == 1 ]]; then
  # shellcheck disable=SC2016 # the variable is expanded by the remote shell
  ws_ip=$("${SSH[@]}" 'echo ${SSH_CONNECTION%% *}' 2>/dev/null || true)
  if [[ $ws_ip =~ ^[0-9.]+$ ]] && command -v python3 >/dev/null; then
    LAN_DIR=$(mktemp -d "${TMPDIR:-/tmp}/xv-lan.XXXXXX")
    dd if=/dev/zero of="$LAN_DIR/lan-200M.bin" bs=1048576 count=200 2>/dev/null
    python3 -m http.server "$LAN_PORT" --bind "$ws_ip" --directory "$LAN_DIR" >/dev/null 2>&1 &
    LAN_PID=$!
    sleep 1
    LAN_URL=http://$ws_ip:$LAN_PORT/lan-200M.bin
    echo "run_on_board: LAN file server $LAN_URL (pid $LAN_PID, removed at exit)"
  else
    echo "run_on_board: no workstation IP or python3: the LAN throughput test (LAN-04) will SKIP" >&2
  fi
fi
[[ -z $LAN_URL ]] || RARGS+=(--lan-url "$LAN_URL")
RCMD="cd $RDIR && sudo -n env ${RENV}bash $RDIR/xavier-validate $(q "${RARGS[@]}") >$RDIR/result.txt 2>&1; echo \$? >$RDIR/rc"

"${SSH[@]}" "mkdir -p $RDIR" || die "mkdir on the board failed"
COPYFILE_DISABLE=1 tar -C "$HERE" --exclude './tests' -cf - . | "${SSH[@]}" "tar -C $RDIR -xf -" || die "copy to the board failed"
if ((${#BL_FILES[@]})); then
  "${SSH[@]}" "mkdir -p $RDIR/board-baselines && chmod 700 $RDIR/board-baselines" || die "mkdir board-baselines on the board failed"
  (cd "$BL_DIR" && COPYFILE_DISABLE=1 tar -cf - "${BL_FILES[@]}") | "${SSH[@]}" "tar -C $RDIR/board-baselines -xf -" || die "copy of the per-board baselines failed"
else
  echo "run_on_board: no per-board baseline in $BL_DIR: identity checks will SKIP; run capture_baseline.sh once (see validate/README.md)" >&2
fi
if [[ $TIER == functional ]]; then
  # the helper scripts of the repo that the tests call (functional/lib-func.sh xv_script)
  HB=$(mktemp -d "${TMPDIR:-/tmp}/xv-bin.XXXXXX")
  cp "$REPO/xavier_os/scripts/usb/retry_counter_read.sh" "$REPO/xavier_os/scripts/omarchy/sweep_desktop.sh" "$HB/"
  "${SSH[@]}" "mkdir -p $RDIR/functional/bin" || die "mkdir functional/bin on the board failed"
  COPYFILE_DISABLE=1 tar -C "$HB" -cf - . | "${SSH[@]}" "tar -C $RDIR/functional/bin -xf -" || die "copy of the helper scripts failed"
  rm -rf "$HB"
fi
# the package locks (PKG-03, OMA-15) live in xavier_os/lock/, outside the suite directory: ship the *.lock and *.txt files next to it
LOCKFILES='' lf=''
for lf in "$REPO"/xavier_os/lock/*.lock "$REPO"/xavier_os/lock/*.txt; do [[ -f $lf ]] && LOCKFILES+="./${lf##*/} "; done
if [[ -n $LOCKFILES ]]; then
  "${SSH[@]}" "mkdir -p $RDIR/lock" || die "mkdir lock on the board failed"
  # shellcheck disable=SC2086
  (cd "$REPO/xavier_os/lock" && COPYFILE_DISABLE=1 tar -cf - $LOCKFILES) | "${SSH[@]}" "tar -C $RDIR/lock -xf -" || die "copy of the lock files failed"
fi
"${SSH[@]}" "chmod +x $RDIR/xavier-validate" || die "chmod failed"
# tier 2 drives the real desktop. Omarchy starts the screensaver after 150 s and locks after 300 s without input (and the lock turns DPMS off), so a replay that
# starts on a desktop nobody touched would grab the lock screen with grim and meet a locked session. Wake the output and hold Omarchy's stay-awake toggle for
# the run (the sweeps do the same per sweep: they find it set and leave it alone); cleanup() flips it back only on the same boot (docs/status/REPLAY.md).
if [[ $TIER == functional ]]; then
  gas=(bash -s -- '')
  [[ -z $DUSER ]] || gas=(sudo -n runuser -u "$DUSER" -- bash -s -- '')
  gout=$("${SSH[@]}" "$(printf '%q ' "${gas[@]}")" <<<"$GUARD_START" 2>/dev/null) || gout=''
  echo "run_on_board: desktop idle guard: $(tr '\n' ' ' <<<"${gout:-no answer}")"
  GUARD_BOOT=$(sed -n 's/^toggled boot=//p' <<<"$gout")
  [[ $gout != *lock=true* ]] || echo "run_on_board: the session is idle-locked right now: the DSK sweeps unlock it with their PAM stand-in, screenshots would show the lock screen" >&2
fi
"${SSH[@]}" "$RCMD" || true
rrc=$("${SSH[@]}" "cat $RDIR/rc" 2>/dev/null || echo 2)
[[ $rrc =~ ^[0-9]+$ ]] || rrc=2

mkdir -p "$OUT"
kernel=$("${SSH[@]}" "uname -r" | tr -c 'A-Za-z0-9.\n-' '_')
prof=$("${SSH[@]}" "grep -o '\"profile\":\"[^\"]*\"' $RDIR/result.json 2>/dev/null | head -n1 | cut -d'\"' -f4" || true)
[[ -n $prof ]] || prof=$PROFILE
base=$OUT/$STAMP-$kernel-$prof${TAG:+-$TAG}$SUFFIX
"${SSH[@]}" "cat $RDIR/result.json" >"$base.json" 2>/dev/null || echo "run_on_board: no JSON produced (see the text log)" >&2
"${SSH[@]}" "cat $RDIR/result.txt" >"$base.txt"
echo "wrote $base.txt"
[[ ! -s $base.json ]] || echo "wrote $base.json"
if [[ $TIER == functional ]]; then
  # the small artifacts (sweep TSVs, cuda-extended JSON, failure screenshots stay on the board when > 200 KB)
  mkdir -p "$base.artifacts"
  "${SSH[@]}" "cd $ART 2>/dev/null && find . -type f -size -200k -print0 | tar --null -T - -cf - 2>/dev/null" | tar -C "$base.artifacts" -xf - 2>/dev/null || true
  echo "artifacts: $base.artifacts/ (small files); all of them on the board: $HOST:$ART"
fi
tail -n 3 "$base.txt"

# ---- warm-reboot replay (REB-01) -------------------------------------------------------------------------------------------------
if ((REBOOTS > 0)); then
  [[ $prof == mainline-l4 ]] || { echo "run_on_board: reboot replay refused: the running profile is $prof, REB-01 is for mainline-l4" >&2; exit 4; }
  # serial capture is REQUIRED: a hanging boot must leave a log and the exact power-cycle ask (ADR 0013)
  [[ -n $SERIAL_SSH ]] || { echo "run_on_board: reboot replay refused: no serial-reader host: set XOS_SERIAL_SSH (an ssh command prefix of the machine that reads the board's serial console) in $XOS_CONFIG_FILE" >&2; exit 4; }
  # shellcheck disable=SC2086
  $SERIAL_SSH "test -f ~/$SERIAL_DIR/serial/current && pgrep -f 'cat $SERIAL_DEV' >/dev/null" </dev/null 2>/dev/null ||
    { echo "run_on_board: reboot replay refused: no serial reader on the serial-reader host. Start one first there: bash ~/$SERIAL_DIR/e1_serial.sh start replay-$STAMP (ADR 0013 boot discipline)" >&2; exit 4; }
  rb=$base-reboots
  mkdir -p "$rb"
  # l4_cycle.sh expects ~/rc/{retry_counter_read.sh,check_l4_boot.sh,check_l4_autoload.sh} on the board
  "${SSH[@]}" "mkdir -p ~/rc" && (cd "$REPO/xavier_os/scripts/usb" && COPYFILE_DISABLE=1 tar -cf - retry_counter_read.sh check_l4_boot.sh) | "${SSH[@]}" "tar -C ~/rc -xf -" &&
    (cd "$REPO/xavier_os/scripts/omarchy" && COPYFILE_DISABLE=1 tar -cf - check_l4_autoload.sh) | "${SSH[@]}" "tar -C ~/rc -xf -" || die "deploy to ~/rc failed"
  res=() ok=0 failed=0
  for ((i = 1; i <= REBOOTS; i++)); do
    echo "== reboot replay $i/$REBOOTS"
    set +e
    BOARD_SSH="ssh -o BatchMode=yes -o ConnectTimeout=4 $HOST" bash "$HERE/../scripts/usb/l4_cycle.sh" --tag "replay-$STAMP-$i" --expect-kernel "$kernel" --evidence "$rb" --desktop --cuda --autoload --ssh-limit "$SSH_LIMIT"
    crc=$?
    set -e
    case $crc in
      0) st=PASS; ok=$((ok + 1)) ;;
      *) st=FAIL; failed=$((failed + 1)) ;;
    esac
    res+=("{\"id\":\"REB-01.$i\",\"group\":\"REB\",\"severity\":\"blocker\",\"kind\":\"reboot\",\"status\":\"$st\",\"detail\":\"l4_cycle.sh exit $crc (0 ok, 1 check failed, 3 no ssh in time, 4 guard refused); evidence $(basename "$rb")/replay-$STAMP-$i.tsv\",\"notes\":[]}")
    printf 'REB-01.%s\t%s\tl4_cycle exit %s\n' "$i" "$st" "$crc" >>"$base-reboots.tsv"
    ((crc == 0)) || { echo "run_on_board: reboot $i failed (exit $crc): STOP. Serial tail in $rb; if the board does not answer, ask for a physical power cycle + the serial-console boot menu key 0 (ADR 0013 runbook)" >&2; break; }
  done
  {
    printf '{"schema":1,"tool":"xavier-validate","version":"0.2.0","tier":2,"profile":"mainline-l4","kernel":"%s","date_utc":"%s","fixture":false,"summary":{"pass":%d,"fail":%d,"warn":0,"skip":0,"error":0},"results":[' "$kernel" "$(date -u +%FT%TZ)" "$ok" "$failed"
    for i in "${!res[@]}"; do ((i == 0)) || printf ','; printf '\n%s' "${res[i]}"; done
    printf '\n]}\n'
  } >"$base-reboots.json"
  echo "reboot replay: $ok pass, $failed fail; $base-reboots.json"
  ((failed == 0)) || exit 4
fi
exit "$rrc"
