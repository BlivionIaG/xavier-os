#!/usr/bin/env bash
# run_tests.sh - offline test suite of the xavier-os CLI (xavier_os/ship). Needs no board, no network, no ssh key, no root: run it on any
#   Linux or macOS machine with bash >= 4, git, tar, curl, make.
# Purpose: prove, as far as an offline machine can, that every subcommand has --help and --dry-run, that nothing personal is built in, that the board
#   probe cannot change state, that fetch gates NVIDIA downloads on an acknowledgement and verifies sha256, that the mutating commands print before they
#   act, that a stub "board" is handled for every probe outcome, and that `export` is committed-content-only, scrubbed, explained (MANIFEST) and
#   BIT-IDENTICAL across runs.
# Why: the CLI is the part a stranger runs on their own hardware; the authors cannot test it there. What this suite exercises is the logic, with stubs:
#   a fake ssh that only knows the host "fake-board", a fake curl that serves local files, a fixture git repository, a copy of the tool in a fake tree
#   whose pipeline scripts are loggers. It does NOT prove that any flashing, build or on-board step works on real hardware: that is [UNTESTED] by design.
# Safety: HOME, XOS_* and PATH are isolated; ssh/curl are stubs that refuse everything except fake-board / local files; the real repository is only
#   read (git archive) by the export tests. Nothing here contacts a network or any machine.
# Usage: tests/run_tests.sh [--no-real-export] [--keep] [--out DIR]       Exit: 0 all assertions passed, 1 any failed, 2 usage/environment.
# Owner: ShipInstaller.
# shellcheck disable=SC2319,SC2329,SC2016,SC2088,SC2012,SC2010,SC2034  # '[[ ]]; assert ... $?' is the intended idiom; helpers are used indirectly; patterns are literal on purpose
set -uo pipefail

if ((BASH_VERSINFO[0] < 4)); then
  for b in /opt/homebrew/bin/bash /usr/local/bin/bash "$(command -v bash)"; do
    if [[ -x $b ]] && [[ $("$b" -c 'echo ${BASH_VERSINFO[0]}') -ge 4 ]]; then exec "$b" "$0" "$@"; fi
  done
  echo "run_tests.sh: bash >= 4 required" >&2
  exit 2
fi

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SHIP=$(cd "$HERE/.." && pwd)
ROOT=$(cd "$SHIP/../.." && pwd)
FIX=$HERE/fixtures
REAL_EXPORT=1 KEEP=0 OUTDIR=''
while (($#)); do
  case $1 in
    --no-real-export) REAL_EXPORT=0 ;;
    --keep) KEEP=1 ;;
    --out) OUTDIR=${2:?}; shift ;;
    -h | --help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done

TMP=${OUTDIR:-$(mktemp -d "${TMPDIR:-/tmp}/xos-test.XXXXXX")}
mkdir -p "$TMP"
TMP=$(cd "$TMP" && pwd -P)
cleanup() { ((KEEP)) || rm -rf "$TMP"; }
trap cleanup EXIT

# ---- isolation -----------------------------------------------------------------------------------------------------------------------------
# (the patterns below use '.' inside the authors' names so that this file itself carries none of them: it is exported and scrubbed too)
for v in $(compgen -v | grep -E '^(XOS_|STUB_|XV_|MI.?ABI|BOARD|L4T_DIR|SSH_PUBKEY)'); do unset "$v"; done
export HOME=$TMP/home GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"
export XOS_CONFIG=$TMP/config.none XOS_WORK=$TMP/work
export STUB_LOG=$TMP/stub.log STUB_SRV=$TMP/srv
mkdir -p "$STUB_SRV" "$TMP/bin"
: >"$STUB_LOG"
STUB_REAL_CURL=$(command -v curl) || { echo "curl not found" >&2; exit 2; }
export STUB_REAL_CURL
cp "$FIX/stub-ssh" "$TMP/bin/ssh"
cp "$FIX/stub-curl" "$TMP/bin/curl"
chmod +x "$TMP/bin/ssh" "$TMP/bin/curl"
export PATH="$TMP/bin:$PATH"
export XOS_SSH_CMD=$TMP/bin/ssh
export STUB_PROBE=$FIX/probe-healthy.kv
X=$SHIP/xavier-os

n_ok=0 n_bad=0 n_skip=0
ok() { n_ok=$((n_ok + 1)); }
bad() { n_bad=$((n_bad + 1)); printf 'FAIL-TEST %s\n' "$*"; ((${#OUT} > 0)) && printf '    output: %s\n' "$(printf '%s' "$OUT" | tail -n 6 | cut -c1-220 | tr '\n' '|')"; return 0; }
skip() { n_skip=$((n_skip + 1)); printf 'SKIP-TEST %s\n' "$*"; }
OUT='' RC=0
# run ARGS...: the CLI with a clean stdin; output in $OUT, exit code in $RC
run() { OUT=$("$X" "$@" 2>&1 </dev/null); RC=$?; }
runin() { local f=$1; shift; OUT=$("$X" "$@" 2>&1 <"$f"); RC=$?; }
rc_is() { if [[ $RC == "$1" ]]; then ok; else bad "$2 (exit $RC, expected $1)"; fi; }
out_has() { if grep -qE -- "$1" <<<"$OUT"; then ok; else bad "$2 (output lacks /$1/)"; fi; }
out_not() { if grep -qE -- "$1" <<<"$OUT"; then bad "$2 (output has /$1/)"; else ok; fi; }
log_has() { if grep -qE -- "$1" "$STUB_LOG"; then ok; else bad "$2 (stub log lacks /$1/)"; fi; }
log_not() { if grep -qE -- "$1" "$STUB_LOG"; then bad "$2 (stub log has /$1/)"; else ok; fi; }
assert() { if (($2 == 0)); then ok; else bad "$1"; fi; }
section() { printf '== %s\n' "$1"; }
fresh() { rm -rf "$XOS_WORK" "$XOS_CONFIG" "$TMP/config.d"; : >"$STUB_LOG"; }

# ---- 1. static -----------------------------------------------------------------------------------------------------------------------------
section "static: syntax, lint, no personal values, probe is read-only"
for f in "$X" "$SHIP"/lib/*.sh "$HERE/run_tests.sh" "$FIX/stub-ssh" "$FIX/stub-curl"; do
  bash -n "$f" 2>/dev/null; assert "bash -n $(basename "$f")" $?
done
sh -n "$SHIP/lib/board-probe.sh" 2>/dev/null; assert "sh -n board-probe.sh (POSIX sh)" $?
if command -v shellcheck >/dev/null 2>&1; then
  shellcheck -x -P "$SHIP" -s bash "$X" "$SHIP"/lib/*.sh >/dev/null 2>&1; assert "shellcheck: xavier-os and lib/*.sh" $?
  shellcheck -s sh "$SHIP/lib/board-probe.sh" >/dev/null 2>&1; assert "shellcheck -s sh: board-probe.sh" $?
  shellcheck -x -s bash "$HERE/run_tests.sh" "$FIX/stub-ssh" "$FIX/stub-curl" >/dev/null 2>&1; assert "shellcheck: tests" $?
else skip "shellcheck not installed"; fi
for f in "$X" "$SHIP"/lib/*.sh; do
  head -n 12 "$f" | grep -qiE '^# .*(purpose|why)' ; assert "header comment (purpose) in $(basename "$f")" $?
done
# nothing personal: values of the authors' hosts/accounts/keys/disks must not appear in the tool (docs/ship/DEVELOPER.md section 1 is where they are discussed)
personal='kl.?etor|che.?nco|par1-dg.?x|19.?2\.168\.|48:b0:2.?d|7a:9.?1|id_ed25519_.?ansible|mi.?abi|ubuntu_ed2.?5519|DataTrave.?ler|/dev/tty.?USB3|LG ?TV'
hits=$(grep -nEi -- "$personal" "$X" "$SHIP"/lib/*.sh "$SHIP"/export/* "$SHIP/VERSION" 2>/dev/null | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#.*DataTrave.?ler' || true)
OUT=$hits; [[ -z $hits ]]; assert "no personal values in the tool (grep: $personal)" $?
# positive control: the pattern really matches the authors' values when they are present (the wildcard '.?' keeps this file itself clean)
ctrl="$(printf 'kl%s' etor) $(printf '19%s.168.1.50' 2) $(printf 'MI%s' ABI) $(printf 'par1-dg%s' xsparkatom)"
[[ $(grep -Eoi -- "$personal" <<<"$ctrl" | wc -l | tr -d ' ') -eq 4 ]]; assert "the personal-value pattern detects the authors' values (positive control)" $?
# the probe: no write/state-changing verb, no redirection to a file, no network
probe_code=$(grep -vE '^[[:space:]]*#' "$SHIP/lib/board-probe.sh" | sed -e 's/2>&1//g' -e 's#2>/dev/null##g' -e 's#>/dev/null##g' -E -e 's/systemctl is-(active|enabled|system-running)( [a-z]+)?//g')
forbidden='(^|[^a-z_-])(rm|mv|cp|tee|dd|mkfs[.a-z0-9]*|mke2fs|tune2fs|e2fsck|fsck|reboot|poweroff|shutdown|halt|chmod|chown|ln|touch|mkdir|rmdir|truncate|wget|curl|scp|ssh|apt|apt-get|pacman|dpkg|efibootmgr|flash|parted|sgdisk|fdisk|wipefs|mount|umount|kill|pkill|crontab|useradd|passwd|modprobe|insmod|rmmod|sysctl|iptables|ufw|nft)([[:space:]]|$)'
OUT=$(grep -nE -- "$forbidden" <<<"$probe_code" || true); [[ -z $OUT ]]; assert "board-probe.sh has no state-changing command" $?
OUT=$(grep -nE '(systemctl[[:space:]]+(start|stop|restart|enable|disable|mask|unmask|daemon-reload|reset-failed|kill|isolate|set-default))|nvbootctrl[^|)]*(verify|set-|-t[[:space:]]+rootfs[[:space:]]+(verify|set))|nvpmodel[[:space:]]+-m|sed[[:space:]]+-i|--install' <<<"$probe_code" || true); [[ -z $OUT ]]; assert "board-probe.sh: no systemctl/nvbootctrl/nvpmodel mutation, no sed -i" $?
OUT=$(grep -nE '(^|[[:space:]])[0-9]?>>?[[:space:]]*[^&[:space:]]' <<<"$probe_code" || true); [[ -z $OUT ]]; assert "board-probe.sh: no redirection into a file" $?
OUT=$(grep -oE 'sx [a-z0-9-]+' "$SHIP/lib/board-probe.sh" | sort -u | tr '\n' ' '); [[ $OUT == "sx dumpe2fs sx nvbootctrl sx nvpmodel " ]]; assert "board-probe.sh: sudo (sx) is used only for dumpe2fs, nvbootctrl, nvpmodel (got: $OUT)" $?
OUT=$(grep -oE 'sx (dumpe2fs|nvbootctrl|nvpmodel)[^"|)]*' "$SHIP/lib/board-probe.sh" | sort -u | tr '\n' ';')
[[ $OUT == *"sx dumpe2fs -h"* && $OUT == *"sx nvbootctrl dump-slots-info"* && $OUT == *"sx nvpmodel -q"* ]]; assert "board-probe.sh: the sudo'd commands are the read-only forms (-h, dump-slots-info, -q): $OUT" $?
# every lib file is sourced, not executable
for f in "$SHIP"/lib/*.sh; do [[ ! -x $f ]]; assert "lib/$(basename "$f") is not executable (sourced)" $?; done

# ---- 2. help / usage / exit codes ------------------------------------------------------------------------------------------------------------
section "help, usage errors, exit codes"
run --help; rc_is 0 "--help"; out_has 'Usage: xavier-os' "main help has usage"
run; rc_is 2 "no arguments prints help and exits 2"
run version; rc_is 0 "version"; out_has '^xavier-os [0-9]' "version string"; out_has "^xavier-os $(tr -d '[:space:]' <"$SHIP/VERSION")$" "version matches VERSION file"
run frobnicate; rc_is 2 "unknown command exits 2"
run help nosuch; rc_is 2 "help of an unknown command exits 2"
for c in init doctor fetch build flash-plan image install-onboard validate export status; do
  run "$c" --help; rc_is 0 "$c --help"; out_has "Usage: xavier-os $c" "$c --help has a usage line"
  run help "$c"; rc_is 0 "help $c"
  run "$c" --definitely-not-an-option; rc_is 2 "$c rejects an unknown option with exit 2"
done

# ---- 3. config -------------------------------------------------------------------------------------------------------------------------------
section "config: precedence, parsing, never sourced, init"
fresh
cat >"$TMP/config.t" <<EOF
# a comment
XOS_HOSTNAME = fileHost
XOS_USER="fileUser"
XOS_WORK=~/work-from-file
XOS_NOT_A_KEY=1
XOS_BOARD_HOST=\$(touch $TMP/PWNED)
XOS_SSH_PUBKEY=$TMP/key.pub; touch $TMP/PWNED2
EOF
unset XOS_WORK
XOS_CONFIG=$TMP/config.t run status --no-board; rc_is 0 "status with a config file"
out_has 'hostname fileHost, user fileUser' "values come from the config file (quotes and spaces handled)"
out_has "work +$HOME/work-from-file" "~/ expands to HOME"
out_has 'unknown key XOS_NOT_A_KEY' "unknown keys are reported"
[[ ! -e $TMP/PWNED && ! -e $TMP/PWNED2 ]]; assert "config values are never executed (no command substitution, no ;)" $?
XOS_CONFIG=$TMP/config.t XOS_USER=envUser run status --no-board; out_has 'user envUser' "environment beats the config file"
XOS_CONFIG=$TMP/config.t run --config "$TMP/other.cfg" status --no-board; out_has 'other.cfg \(missing' "--config FILE overrides XOS_CONFIG"
export XOS_WORK=$TMP/work
fresh
run init; rc_is 0 "init"; [[ -f $XOS_CONFIG ]]; assert "init writes $XOS_CONFIG" $?
perm=$(ls -l "$XOS_CONFIG" | cut -c1-10); [[ $perm == -rw------- ]]; assert "config is mode 600 ($perm)" $?
cp "$XOS_CONFIG" "$TMP/config.first"; echo '# edited' >>"$XOS_CONFIG"
run init; rc_is 0 "init again"; out_has 'left untouched' "init does not overwrite"; grep -q '# edited' "$XOS_CONFIG"; assert "existing config kept" $?
run init --force; rc_is 0 "init --force"; ! grep -q '# edited' "$XOS_CONFIG"; assert "--force rewrites" $?
OUT=$(grep -vE '^#|^$' "$XOS_CONFIG" || true); [[ -z $OUT ]]; assert "the template has only comments (no value is preset)" $?
OUT=$(grep -Ei 'password|passwd|BEGIN [A-Z ]*KEY' "$XOS_CONFIG" || true); [[ -z $OUT ]]; assert "the template holds no password or key material" $?
run status --no-board; out_not 'unknown key' "the template loads without warnings"
fresh
run --dry-run init; rc_is 0 "init --dry-run"; [[ ! -e $XOS_CONFIG ]]; assert "init --dry-run writes nothing" $?

# ---- 4. --dry-run of every subcommand writes nothing ----------------------------------------------------------------------------------------
section "--dry-run: every subcommand, nothing created, nothing contacted"
fresh
export XOS_BOARD_HOST=fake-board XOS_USER=alice XOS_HOSTNAME=alicebox XOS_USB_DEVICE=/dev/sdz
cmds=("init" "doctor --no-board" "doctor" "fetch --group bsp" "fetch --group all" "build" "build --target kernel --kernel build" "build --target kernel --kernel build --profile boot"
  "flash-plan" "flash-plan --yes" "image" "image --yes" "install-onboard" "install-onboard --yes" "validate" "validate --tier all" "status" "export --out $TMP/dry-out")
export XOS_SSH_PUBKEY=$TMP/key.pub
echo "ssh-ed25519 AAAAfixture alice@fixture" >"$TMP/key.pub"
for c in "${cmds[@]}"; do
  # shellcheck disable=SC2086
  run --dry-run $c
  case $c in
    doctor*) [[ $RC == 0 || $RC == 1 ]]; assert "--dry-run $c (exit 0, or 1 when this workstation lacks a prerequisite: $RC)" $? ;;
    *) rc_is 0 "--dry-run $c" ;;
  esac
done
[[ ! -e $XOS_WORK ]]; assert "--dry-run created nothing below XOS_WORK" $?
[[ ! -e $TMP/dry-out ]]; assert "export --dry-run created no output directory" $?
OUT=$(grep -vE 'cmd=sh -s|opts=-V$' "$STUB_LOG" || true); [[ -z $OUT ]]; assert "--dry-run ran no command on the board (only 'ssh -V' of the workstation check is allowed; stub calls above)" $?
unset XOS_USB_DEVICE
run --dry-run image; out_has 'alice' "image plan uses the configured user"; out_has 'CAVEATS' "image plan lists its caveats"
out_not 'kl.?etor([^a-z]|$)|19.?2\.168\.|che.?nco' "image plan carries none of the authors' values"
run --dry-run flash-plan; out_has 'new user: alice' "flash-plan uses the configured user"; out_has 'UNTESTED' "flash-plan says it is untested on a second board"
run --dry-run build; out_has 'HOSTNAME_=alicebox' "build passes the configured hostname"; out_has 'TARGET_USER=alice' "build passes the configured user"
out_has "BUILD_ROOT=$XOS_WORK" "build confines everything below XOS_WORK"
out_has 'LIVE_UPGRADE=1.*build_packages.sh build omarchy-desktop' "omarchy-desktop is built separately against the live mirror"
mk=$(grep -E 'make -C' <<<"$OUT" | grep -E 'PKGS=' | head -n1 || true)
if [[ -n $mk ]]; then [[ $mk != *omarchy-desktop* ]]; assert "the main make call excludes omarchy-desktop from PKGS" $?; else skip "no make PKGS line in the build plan"; fi
run --dry-run build --target kernel --kernel build; out_has 'XAVIER_LOCALVERSION=-xavier1' "kernel plan: the release suffix (default)"; out_has 'OOT_DISPLAY=1' "kernel plan (gpu): display OOT set"
XOS_LOCALVERSION=-mine run --dry-run build --target kernel --kernel build; out_has 'XAVIER_LOCALVERSION=-mine' "kernel plan: XOS_LOCALVERSION sets the release suffix"
out_has "WORK=$XOS_WORK/mainline" "kernel plan: work area below XOS_WORK"; out_has 'build.sh keygen' "kernel plan: your own signing key is generated"
out_has 'modsign' "kernel plan says where the key lives"
run --dry-run build --target kernel --kernel build --profile boot; out_not 'OOT_DISPLAY' "boot profile has no display OOT set"
run build --target kernel --kernel prebuilt; rc_is 4 "--kernel prebuilt is blocked (exit 4), not silently ignored"; out_has 'BLOCKED' "blocked message"
run build --target kernel; rc_is 2 "kernel target without --kernel is a usage error"
run build --profile weird; rc_is 2 "unknown profile is a usage error"
run --dry-run fetch --group all; ln_all=$(grep -c '^\[dry-run\] would fetch' <<<"$OUT" || true)
nvd=$(grep -c '\[NVIDIA\]' <<<"$OUT" || true)
nv_expected=$(awk -F'\t' '$4 ~ /^sha256:[0-9a-f]{64}$/ && $6 ~ /^https?:\/\/([a-z0-9.-]+\.)?nvidia\.com\// && $2 ~ /^(deb-nvidia|deb-ubuntu|tarball-.*|file|alarm-tarball|kernel-src|toolchain|firmware|bsp)$/ { n++ } END { print n + 0 }' "$ROOT/xavier_os/lock/inputs.lock")
[[ $nvd -eq $nv_expected && $nv_expected -gt 0 ]]; assert "fetch marks exactly the NVIDIA-host rows of the real lock ($nvd flagged, $nv_expected expected, $ln_all rows)" $?
red_no_not_nv=$(awk -F'\t' '$4 ~ /^sha256:[0-9a-f]{64}$/ && $6 ~ /^https?:/ && $8 == "no" && $6 !~ /^https?:\/\/([a-z0-9.-]+\.)?nvidia\.com\// { n++ } END { print n + 0 }' "$ROOT/xavier_os/lock/inputs.lock")
[[ $red_no_not_nv -eq 0 ]]; assert "every non-redistributable row of the lock is served from nvidia.com (so the licence gate covers it): $red_no_not_nv exceptions" $?

# ---- 5. doctor against the stub board ----------------------------------------------------------------------------------------------------------
section "doctor: workstation (honest on this machine) and a stub board for every probe outcome"
fresh
unset XOS_BOARD_HOST XOS_SSH_PUBKEY
run doctor --no-board --scope workstation; out_has '^== workstation' "doctor workstation section"; out_has '^doctor: [0-9]+ pass' "doctor summary line"
[[ $RC == 0 || $RC == 1 ]]; assert "doctor exits 0 or 1 (got $RC)" $?
run doctor --scope bogus; rc_is 2 "doctor: bad scope is a usage error"
run doctor --scope board; rc_is 0 "doctor --scope board without an address skips (exit 0)"; out_has 'no board address' "says why it skipped"
export XOS_BOARD_HOST=fake-board
board() { # board [sed-expression] -> doctor --scope board against the fixture, optionally edited
  : >"$STUB_LOG"
  if [[ -n ${1:-} ]]; then STUB_PROBE_SED=$1 run doctor --scope board; else run doctor --scope board; fi
}
board; rc_is 0 "healthy board: exit 0"; out_has 'PASS +model: NVIDIA Jetson AGX Xavier' "model recognised"; out_has 'L4T release R35.6.5|PASS +L4T' "L4T 6.5 recognised"
out_has 'PASS +root is on the NVMe' "NVMe root"; out_has 'RootfsStatusSlotA = 0 \(Normal\)' "UEFI status Normal"; out_has 'PASS +root ext4 features have no metadata_csum_seed' "ext4 features"
out_has 'PASS +serial console ttyTCU0' "serial console"; out_has 'power mode: NV Power Mode' "power mode shown"
[[ $(grep -c 'cmd=sh -s' "$STUB_LOG") -eq 1 ]]; assert "exactly one ssh round trip for the board check" $?
log_has "stdin_sha=$(shasum -a 256 <"$SHIP/lib/board-probe.sh" | cut -d' ' -f1)" "what was piped to the board is board-probe.sh, byte for byte"
log_has 'BatchMode=yes' "ssh is non-interactive (BatchMode)"
board 's/^rootfs_status_slot_a=.*/rootfs_status_slot_a=ff000000/'; rc_is 1 "unbootable UEFI slot: exit 1"; out_has 'FAIL +UEFI RootfsStatusSlotA = 0xFF' "reports the lockout"; out_has 'Device Manager' "tells how to reset it"
board 's/^root_ext4_features=.*/root_ext4_features=has_journal metadata_csum_seed extent/'; rc_is 1 "metadata_csum_seed: exit 1"; out_has 'FAIL +root filesystem has ext4 metadata_csum_seed' "reports metadata_csum_seed"
board 's/^root_free_kb=.*/root_free_kb=4000000/'; rc_is 1 "4 GiB free: exit 1"; out_has 'FAIL +[0-9]+ GiB free on /' "reports low space"
board 's/^model=.*/model=Raspberry Pi 4 Model B/'; rc_is 1 "wrong model: exit 1"; out_has "FAIL +model 'Raspberry" "reports the model"
board 's/^model=.*/model=NVIDIA Jetson AGX Xavier Industrial/;s/^mem_total_kb=.*/mem_total_kb=63000000/'; rc_is 0 "64 GB module: warns, exit 0"; out_has 'WARN +memory .* untested' "other memory sizes are called untested"
board 's/^l4t_release=.*/l4t_release=# R36 (release), REVISION: 5.0, BOARD: generic/'; rc_is 0 "R36 board: warn only"; out_has 'WARN +L4T R36' "R36 is flagged as not the tested generation"
board 's/^extlinux_timeout=.*/extlinux_timeout=0/'; out_has 'WARN +extlinux TIMEOUT 0' "TIMEOUT 0 is flagged"
board 's/^sudo_nopasswd=.*/sudo_nopasswd=no/'; out_has 'WARN +no passwordless sudo' "missing sudo is flagged"
board 's/^root_source=.*/root_source=\/dev\/mmcblk0p1/'; out_has 'WARN +root is on the eMMC' "eMMC root is flagged"
board 's/^serial_tty=.*/serial_tty=no/'; out_has 'WARN +no /dev/ttyTCU0' "missing serial tty is flagged"
: >"$STUB_LOG"; STUB_UNREACHABLE=1 run doctor --scope board; rc_is 1 "unreachable board: exit 1"; out_has 'FAIL +cannot run the probe' "reports the ssh failure"; out_has 'key-based login' "tells how to fix ssh"
: >"$STUB_LOG"; XOS_BOARD_HOST=192.0.2.77 run doctor --scope board; rc_is 1 "a host other than fake-board is refused by the stub (the suite never reaches a real machine)"
log_has 'host=192.0.2.77' "that call was only logged by the stub"
: >"$STUB_LOG"; XOS_SSH_KEY=/k/id_test XOS_SSH_OPTS='-o UserKnownHostsFile=/dev/null' run doctor --scope board; log_has '-i /k/id_test' "XOS_SSH_KEY becomes -i"; log_has 'UserKnownHostsFile=/dev/null' "XOS_SSH_OPTS reach ssh"

# ---- 6. fetch ----------------------------------------------------------------------------------------------------------------------------------
section "fetch: gate, sha256, resume, corruption (local files; curl is a stub that cannot reach a network)"
fresh
unset XOS_BOARD_HOST
mkdir -p "$STUB_SRV"
head -c 70000 /dev/urandom >"$STUB_SRV/open-a.bin"
head -c 90000 /dev/urandom >"$STUB_SRV/nv-b.deb"
head -c 50000 /dev/urandom >"$STUB_SRV/open-c.bin"
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
sz() { wc -c <"$1" | tr -d ' '; }
mklock() { # rows for the three fixtures: id kind version sha256 size url dest redistributable license pin where note
  local T=$'\t'
  {
    echo "# fixture lock"
    echo "id${T}kind${T}version${T}hash${T}size${T}url${T}dest${T}redistributable${T}license${T}pin${T}where${T}note"
    echo "open-a${T}file${T}1${T}sha256:$(sha "$STUB_SRV/open-a.bin")${T}-${T}file://$STUB_SRV/open-a.bin${T}open-a.bin${T}yes${T}MIT${T}hashed${T}x${T}n"
    echo "nv-b${T}deb-nvidia${T}1${T}sha256:$(sha "$STUB_SRV/nv-b.deb")${T}$(sz "$STUB_SRV/nv-b.deb")${T}https://developer.download.nvidia.com/fixture/nv-b.deb${T}debs/nv-b.deb${T}no${T}NVIDIA${T}hashed${T}x${T}n"
    echo "open-c${T}deb-ubuntu${T}1${T}sha256:$(sha "$STUB_SRV/open-c.bin")${T}$(sz "$STUB_SRV/open-c.bin")${T}file://$STUB_SRV/open-c.bin${T}open-c.bin${T}yes${T}GPL${T}hashed${T}x${T}n"
  } >"$TMP/fixture.lock"
}
mklock
export XOS_LOCK_FILE=$TMP/fixture.lock
CACHE=$XOS_WORK/rootfs/dl
run fetch --check; rc_is 1 "fetch --check on an empty cache fails"; out_has 'MISSING/WRONG: debs/nv-b.deb' "lists what is missing"
run fetch; rc_is 3 "NVIDIA row present, no acknowledgement, no terminal: exit 3"; out_has 'licence' "explains the licence step"; out_has 'Tegra_Software_License_Agreement' "names the licence documents"
[[ ! -e $CACHE/open-a.bin && ! -e $CACHE/debs/nv-b.deb ]]; assert "nothing at all is downloaded before consent (not even the open files)" $?
[[ ! -e $CACHE/.xavier-os/nvidia-eula-accepted ]]; assert "no acknowledgement recorded on refusal" $?
run build --target packages; [[ $RC == 3 ]]; assert "build refuses without the inputs / acknowledgement / Linux (exit $RC)" $?
: >"$STUB_LOG"
run fetch --id '^open-'; rc_is 0 "fetching only non-NVIDIA rows needs no acknowledgement"; [[ -s $CACHE/open-a.bin && -s $CACHE/open-c.bin && ! -e $CACHE/debs/nv-b.deb ]]; assert "--id selects rows" $?
[[ ! -e $CACHE/.xavier-os/nvidia-eula-accepted ]]; assert "no acknowledgement for rows that are not NVIDIA's" $?
run fetch --accept-nvidia-eula; rc_is 0 "fetch --accept-nvidia-eula"; [[ -s $CACHE/debs/nv-b.deb ]]; assert "the NVIDIA row is downloaded after the flag" $?
[[ $(sha "$CACHE/debs/nv-b.deb") == "$(sha "$STUB_SRV/nv-b.deb")" ]]; assert "downloaded file has the pinned sha256" $?
ack=$CACHE/.xavier-os/nvidia-eula-accepted
grep -q '^accepted_utc=20' "$ack" && grep -q '^accepted_by=' "$ack" && grep -q '^via=flag' "$ack" && grep -q '^eula_url=https://developer.download.nvidia.com/embedded/L4T/r35' "$ack"; assert "acknowledgement record has UTC time, user, mode and the licence URLs" $?
grep -q '^inputs_lock_sha256='"$(sha "$TMP/fixture.lock")" "$ack"; assert "acknowledgement is bound to the lock file's sha256" $?
log_has 'curl-stub https://developer.download.nvidia.com/fixture/nv-b.deb' "the NVIDIA URL was requested (through the stub, no network)"
rm -f "$CACHE/debs/nv-b.deb"
grep -v 'eula_url=https://docs.nvidia.com/cuda/archive/12.6.3/' "$ack" >"$ack.old"
mv "$ack.old" "$ack"
run fetch; rc_is 3 "old acknowledgement does not cover the CUDA 12.6 EULA"
[[ ! -e $CACHE/debs/nv-b.deb ]]; assert "no NVIDIA download before accepting the updated licence list" $?
run fetch --accept-nvidia-eula; rc_is 0 "updated NVIDIA licence acknowledgement permits the download"
rm -f "$CACHE/debs/nv-b.deb"
grep -v 'eula_url=https://archive.docs.nvidia.com/nsight-systems/2024.5/' "$ack" >"$ack.old"
mv "$ack.old" "$ack"
run fetch; rc_is 3 "old acknowledgement does not cover the Nsight Systems agreement"
[[ ! -e $CACHE/debs/nv-b.deb ]]; assert "no NVIDIA download before accepting the Nsight Systems agreement" $?
run fetch --accept-nvidia-eula; rc_is 0 "Nsight Systems acknowledgement permits the download"
run fetch; rc_is 0 "second fetch is a no-op"; out_has '0 fetched' "nothing re-downloaded"
run fetch --check; rc_is 0 "fetch --check passes when everything verifies"
# corruption: change one byte to a different value (the file is random: a fixed byte would equal the old one once in 256 runs)
old=$(dd if="$CACHE/open-a.bin" bs=1 skip=10 count=1 2>/dev/null | od -An -tu1 | tr -d ' ')
printf '%b' "\\0$(printf '%03o' $(((old + 1) % 256)))" | dd of="$CACHE/open-a.bin" bs=1 seek=10 conv=notrunc 2>/dev/null
run fetch --check; rc_is 1 "a corrupted cache file is detected"; out_has 'MISSING/WRONG: open-a.bin' "names the corrupted file"
run fetch; rc_is 0 "fetch repairs it"; [[ $(sha "$CACHE/open-a.bin") == "$(sha "$STUB_SRV/open-a.bin")" ]]; assert "repaired file verifies" $?
rm -f "$CACHE/open-a.bin"; head -c 70000 /dev/zero >"$CACHE/open-a.bin.part"
run fetch; rc_is 0 "unknown-size corrupt partial is restarted"
[[ $(sha "$CACHE/open-a.bin") == "$(sha "$STUB_SRV/open-a.bin")" ]]; assert "unknown-size download verifies after restart" $?
# resume: a truncated .part
rm -f "$CACHE/open-c.bin"; head -c 20000 "$STUB_SRV/open-c.bin" >"$CACHE/open-c.bin.part"
run fetch; rc_is 0 "resume from a partial download"; [[ $(sha "$CACHE/open-c.bin") == "$(sha "$STUB_SRV/open-c.bin")" ]]; assert "resumed file verifies" $?
[[ ! -e $CACHE/open-c.bin.part ]]; assert "no .part left" $?
log_has 'curl-args .*-C -' "curl was told to resume (-C -)"
# a .part as large as the pin but wrong
rm -f "$CACHE/open-c.bin"; head -c 50000 /dev/zero >"$CACHE/open-c.bin.part"
run fetch; rc_is 0 "an oversized wrong .part is discarded and fetched again"; [[ $(sha "$CACHE/open-c.bin") == "$(sha "$STUB_SRV/open-c.bin")" ]]; assert "verifies after restart" $?
# the server serves different bytes than the lock pins
rm -f "$CACHE/open-a.bin"; cp "$STUB_SRV/open-a.bin" "$TMP/open-a.orig"; head -c 70000 /dev/urandom >"$STUB_SRV/open-a.bin"
run fetch; rc_is 1 "a download that does not match the pin fails (exit 1)"; out_has 'MISMATCH' "says MISMATCH"
[[ ! -e $CACHE/open-a.bin && ! -e $CACHE/open-a.bin.part ]]; assert "a wrong download never stays in the cache" $?
cp "$TMP/open-a.orig" "$STUB_SRV/open-a.bin"
# the unreachable URL
rm -f "$CACHE/debs/nv-b.deb"; mv "$STUB_SRV/nv-b.deb" "$TMP/nv-b.deb.hold"
run fetch; rc_is 1 "an unreachable URL fails (exit 1)"; out_has 'failed' "says the download failed"
mv "$TMP/nv-b.deb.hold" "$STUB_SRV/nv-b.deb"
run fetch --group nonsense; rc_is 2 "unknown group is a usage error"
rm -f "$CACHE/.xavier-os/nvidia-eula-accepted"; run status --no-board; out_has 'NVIDIA licence +not acknowledged' "status shows the missing acknowledgement"
run fetch --accept-nvidia-eula >/dev/null; run status --no-board; out_has 'acknowledged: 20' "status shows the recorded acknowledgement"
unset XOS_LOCK_FILE
# the real lock file parses (no download)
run --dry-run fetch --group all; rc_is 0 "the real inputs.lock parses"; out_has 'group=all: [0-9]+ pinned rows' "real lock: row count shown"

# ---- 7. mutating commands in a fake tree --------------------------------------------------------------------------------------------------------
section "image / flash-plan / install-onboard / validate: plan first, --yes runs the pipeline scripts (here: loggers in a fake tree)"
FT=$TMP/ft
mkdir -p "$FT/xavier_os" "$FT/scripts/flash" "$FT/xavier_os/scripts/usb" "$FT/xavier_os/scripts/omarchy" "$FT/xavier_os/validate" "$FT/xavier_os/lock"
cp -R "$SHIP" "$FT/xavier_os/ship"
rm -rf "$FT/xavier_os/ship/tests" "$FT/xavier_os/ship/scrub" "$FT/xavier_os/ship/manifest"
for s in scripts/flash/extract_bsp.sh scripts/flash/preflight_host.sh scripts/flash/flash_xavier.sh xavier_os/scripts/usb/prepare_usb.sh xavier_os/scripts/usb/stage_mainline_e4.sh \
  xavier_os/scripts/omarchy/install_omarchy_desktop.sh xavier_os/scripts/omarchy/enable_ufw.sh xavier_os/validate/run_on_board.sh xavier_os/validate/capture_baseline.sh; do
  cat >"$FT/$s" <<'EOS'
#!/usr/bin/env bash
printf 'LOGGER %s %s env: XAVIER_HOST=%s PEER=%s SERIAL=%s XV_SSH_OPTS=%s STATE=%s L4T_DIR=%s BOARD=%s\n' "$(basename "$0")" "$*" "${XAVIER_HOST:-}" "${XOS_PEER_SSH:-}" "${XOS_SERIAL_SSH:-}" "${XV_SSH_OPTS:-}" "${STATE:-}" "${L4T_DIR:-}" "${BOARD:-}" >>"$STUB_LOG"
exit 0
EOS
  chmod +x "$FT/$s"
done
printf 'stock-modules:\n\t@printf "LOGGER make stock-modules BUILD_ROOT=$(BUILD_ROOT) L4T_DIR=$(L4T_DIR) USB_STATE=$(USB_STATE)\\n" >>"$(STUB_LOG)"\n' >"$FT/xavier_os/Makefile"
XT=$FT/xavier_os/ship/xavier-os
# a 'uname' that says Linux x86_64 so the host-side --yes paths run on a Mac too (only in this section, only for the copy of the tool in the fake tree)
mkdir -p "$TMP/linuxbin"
printf '#!/bin/sh\ncase "$1" in -s) echo Linux ;; -m) echo x86_64 ;; *) exec /usr/bin/uname "$@" ;; esac\n' >"$TMP/linuxbin/uname"; chmod +x "$TMP/linuxbin/uname"
runt() { OUT=$(PATH="$TMP/linuxbin:$PATH" XOS_LOCK_FILE="$ROOT/xavier_os/lock/inputs.lock" "$XT" "$@" 2>&1 </dev/null); RC=$?; }
fresh
export XOS_BOARD_HOST=fake-board XOS_USER=alice XOS_HOSTNAME=alicebox XOS_SSH_PUBKEY=$TMP/key.pub XOS_L4T_DIR=$TMP/l4t XOS_USB_DEVICE=/dev/sdz
runt image; rc_is 0 "image without --yes prints the plan"; out_has 'plan only: nothing was run' "image: says nothing ran"; log_not 'LOGGER' "image: no script ran without --yes"
runt image --yes; rc_is 0 "image --yes (part A only)"
log_has 'LOGGER make stock-modules BUILD_ROOT='"$XOS_WORK" "image --yes ran the stock-modules step with the user's work dir"
log_has 'LOGGER prepare_usb.sh --device /dev/sdz .*--hostname alicebox --user alice --yes' "image --yes ran prepare_usb.sh with the user's device, hostname and user"
log_has 'STATE='"$XOS_WORK/usb" "prepare_usb.sh state dir is below XOS_WORK"
log_not 'LOGGER (extract_bsp|flash_xavier)' "image --yes ran no flashing step"
XOS_USB_DEVICE='' runt image --yes; rc_is 2 "image --yes without XOS_USB_DEVICE is refused (exit 2)"
XOS_SSH_PUBKEY='' runt image --yes; rc_is 2 "image --yes without a public key is refused (exit 2)"
: >"$STUB_LOG"
runt flash-plan; rc_is 0 "flash-plan prints"; log_not 'LOGGER' "flash-plan without --yes ran nothing"
if [[ $(uname -s) == Linux ]]; then
  : >"$STUB_LOG"; runt flash-plan --yes; log_has 'LOGGER extract_bsp.sh' "flash-plan --yes runs extract_bsp.sh"; log_has 'LOGGER flash_xavier.sh --nvme' "flash-plan --yes runs flash_xavier.sh --nvme"
else
  runt flash-plan --yes; rc_is 3 "flash-plan --yes refuses on a non-Linux host (exit 3)"; log_not 'LOGGER flash_xavier' "and runs no flashing step"
fi
# install-onboard
mkdir -p "$XOS_WORK/rootfs/repo"
for p in omarchy-desktop-1-1-any.pkg.tar.zst omarchy-jetson-platform-1-1-any.pkg.tar.zst SHA256SUMS l4t-r36-x-1-1-aarch64.pkg.tar.zst xavier-userland-select-1-1-any.pkg.tar.zst; do echo fixture >"$XOS_WORK/rootfs/repo/$p"; done
: >"$STUB_LOG"
runt install-onboard; rc_is 0 "install-onboard without --yes prints the plan"; out_has 'plan only' "says plan only"
[[ ! -s $STUB_LOG ]]; assert "install-onboard without --yes never contacts the board (stub log empty)" $?
runt install-onboard --yes; rc_is 0 "install-onboard --yes against a healthy stub board"
log_has 'cmd=sh -s' "the board probe ran first"
d1=$(grep -n 'install_omarchy_desktop.sh --dry-run' "$STUB_LOG" | head -n1 | cut -d: -f1); d2=$(grep -n 'install_omarchy_desktop.sh --pkg-dir' "$STUB_LOG" | head -n1 | cut -d: -f1)
[[ -n $d1 && -n $d2 && $d1 -lt $d2 ]]; assert "desktop: the script's own --dry-run precedes the real run (lines ${d1:-?} < ${d2:-?})" $?
log_has 'install_omarchy_desktop.sh --pkg-dir /tmp/xavier-onboard/pkgs --user alice --autostart off' "desktop runs for the configured user, autostart off by default"
log_has 'LOGGER enable_ufw.sh plan env: XAVIER_HOST=fake-board PEER=false' "firewall: plan then apply, driven at the user's board, the authors' second-machine probe disabled"
log_has 'LOGGER enable_ufw.sh apply env: XAVIER_HOST=fake-board PEER=false' "firewall apply"
log_has 'stage_mainline_e4.sh pkgs --pkgdir /tmp/xavier-onboard/r36 --compat both' "gpu: userland packages step"
log_not 'stage_mainline_e4.sh stage( |$)' "gpu: the kernel is never staged by install-onboard"
log_not 'host=(xavier|192\.168)' "no ssh to any other host"
: >"$STUB_LOG"; STUB_PROBE_SED='s/^rootfs_status_slot_a=.*/rootfs_status_slot_a=ff000000/' runt install-onboard --yes; rc_is 3 "install-onboard --yes refuses when the probe reports a FAIL (exit 3)"
log_not 'install_omarchy_desktop' "nothing was installed on a board whose probe failed"; log_not 'LOGGER enable_ufw' "no firewall change either"
: >"$STUB_LOG"; STUB_PROBE_SED='s/^rootfs_status_slot_a=.*/rootfs_status_slot_a=ff000000/' runt install-onboard --yes --force; rc_is 0 "--force overrides the refusal"; log_has 'install_omarchy_desktop.sh --pkg-dir' "…and installs"
: >"$STUB_LOG"; STUB_FAIL_MATCH='--dry-run' runt install-onboard --yes --step desktop; [[ $RC != 0 ]]; assert "a failing remote --dry-run aborts the step (exit $RC)" $?
log_not 'install_omarchy_desktop.sh --pkg-dir' "the real desktop install never ran after a failed dry-run"
: >"$STUB_LOG"; STUB_UNREACHABLE=1 runt install-onboard --yes; rc_is 3 "unreachable board: refused (exit 3)"
runt install-onboard --yes --step nonsense; rc_is 2 "bad --step is a usage error"
runt install-onboard --yes --autostart sometimes; rc_is 2 "bad --autostart is a usage error"
XOS_BOARD_HOST='' runt install-onboard; rc_is 2 "no board address is a usage error"
rm -f "$XOS_WORK"/rootfs/repo/omarchy-*; : >"$STUB_LOG"; runt install-onboard --yes --step desktop; rc_is 3 "missing packages: refused with a pointer to 'build' (exit 3)"; out_has "run 'xavier-os build'|run 'xavier-os' build|build' first" "…says to build first"
# validate
: >"$STUB_LOG"
runt validate; rc_is 0 "validate (tier 1)"; log_has 'LOGGER run_on_board.sh --host fake-board --profile auto --out '"$XOS_WORK/validation"' --user alice --tier 1' "tier 1 runs the runner for the configured board and user"
log_has 'SERIAL=false' "the serial-reader ssh command is disabled (XOS_SERIAL_SSH=false)"
: >"$STUB_LOG"; runt validate --tier functional; rc_is 0 "validate --tier functional prints the plan"; log_not 'LOGGER run_on_board.sh --host fake-board --profile auto --out [^ ]* --user alice --tier functional$' "functional tier needs --yes: the runner was only called with --dry-run"
log_has 'run_on_board.sh .*--dry-run' "…in dry-run mode"
: >"$STUB_LOG"; XOS_SSH_KEY=/k/id_test XOS_SSH_OPTS='-o Foo=bar' runt validate; log_has 'XV_SSH_OPTS=-i /k/id_test -o Foo=bar' "ssh key/options are passed to the runner"
: >"$STUB_LOG"; runt validate --capture-baseline; rc_is 0 "validate --capture-baseline"; log_has 'LOGGER capture_baseline.sh --host fake-board --profile auto --out [^ ]*/baselines --user alice' "capture-baseline runs the capture script for the configured board and user, output below the baselines directory (outside the tree)"
: >"$STUB_LOG"; runt validate --capture-baseline --profile primary; log_has 'capture_baseline.sh --host fake-board --profile primary' "capture-baseline takes --profile"; log_not 'run_on_board.sh' "capture-baseline does not run the validation"
runt validate --tier bogus; rc_is 2 "bad tier is a usage error"
export XOS_USB_DEVICE=
unset XOS_L4T_DIR

# ---- 8. export: the exclusion language ----------------------------------------------------------------------------------------------------------
section "export: rule matching"
(
  # shellcheck disable=SC1091
  XOS_SHIP=$SHIP; export XOS_SHIP
  # shellcheck source=/dev/null
  source "$SHIP/lib/common.sh"
  # shellcheck source=/dev/null
  source "$SHIP/lib/export.sh"
  fails=0
  m() { # path pattern expect(1/0)
    if export_match "$1" "$2"; then got=1; else got=0; fi
    [[ $got == "$3" ]] || { echo "FAIL-TEST export_match '$1' '$2' expected $3 got $got"; fails=$((fails + 1)); }
  }
  m a/b/c.txt c.txt 1; m c.txt c.txt 1; m a/b/c.txt /c.txt 0; m c.txt /c.txt 1; m a/b/cc.txt c.txt 0
  m docs/research/x.md docs/research/ 1; m x/docs/research/y.md docs/research/ 0; m docs/research docs/research/ 0
  m x/evidence/y evidence/ 1; m evidence/y evidence/ 1; m xevidence/y evidence/ 0; m a/evidence.txt evidence/ 0
  m a/b.pem '*.pem' 1; m a/b.pem.txt '*.pem' 0; m key.pem '*.pem' 1
  m docs/a/b/c '/docs/*' 1; m xdocs/a '/docs/*' 0; m docs/ship/a '/docs/ship/' 1; m docs/shipx/a '/docs/ship/' 0
  m a/id_rsa.pub 'id_rsa*' 1; m x/known_hosts 'known_hosts*' 1; m xavier_os/kernel/reports/a xavier_os/kernel/reports/ 1
  m a/b/c 'a/*' 1; m a/b/c 'a/b/c' 1; m a/b/cc 'a/b/c' 0
  # rule order: last match wins, '!' re-includes
  RULE_PAT=('/docs/*' '/docs/ship/' '*.pem') RULE_NEG=(0 1 0) RULE_SRC=(t t t) RULE_CNT=(0 0 0)
  d() { export_decide "$1"; [[ $EXC == "$2" ]] || { echo "FAIL-TEST export_decide '$1' expected $2 got $EXC"; fails=$((fails + 1)); }; }
  d docs/research/a 1; d docs/ship/a 0; d docs/ship/x.pem 1; d xavier_os/a 0; d docs/shipping 1
  exit "$fails"
)
rc=$?; OUT=''; if ((rc == 0)); then ok; else bad "export rule matching ($rc failing cases, printed above)"; fi

# ---- 9. export on a fixture repository ---------------------------------------------------------------------------------------------------------
section "export: committed content only, exclusions, MANIFEST, scrub hook, determinism (fixture repository)"
FR=$TMP/fixrepo
mkdir -p "$FR"
(
  cd "$FR" || exit 1
  export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid
  export GIT_AUTHOR_DATE='2026-01-02T03:04:05+0000' GIT_COMMITTER_DATE='2026-01-02T03:04:05+0000'
  git init -q -b main . 2>/dev/null || git init -q .
  mkdir -p docs/ship docs/private xavier_os/ship scripts "a dir" deeply/nested
  printf 'hello\n' >a.txt
  printf '#!/bin/sh\necho hi\n' >scripts/run.sh; chmod 755 scripts/run.sh
  ln -s a.txt link-to-a
  printf 'public doc\n' >docs/ship/README.md
  printf 'PRIVATE NOTES\n' >docs/private/notes.md
  printf 'AGENT SECRET HANDBOOK\n' >AGENTS.md
  printf -- '%s PRIVATE KEY-----\nfixture\n' '-----BEGIN' >server.pem
  printf 'space\n' >"a dir/my file.txt"
  printf '9.9.9\n' >xavier_os/ship/VERSION
  printf 'AGENTS PUBLIC FIXTURE\n' >xavier_os/ship/AGENTS-public.fixture
  long=deeply/nested/$(printf 'x%.0s' $(seq 1 60))/$(printf 'y%.0s' $(seq 1 60))
  mkdir -p "$long"; printf 'long path\n' >"$long/file.txt"
  git add -A
  git commit -q -m 'fixture commit one'
  printf 'second\n' >>a.txt; git add -A; git commit -q -m 'fixture commit two'
)
FIXC1=$(git -C "$FR" rev-parse HEAD~1) FIXC2=$(git -C "$FR" rev-parse HEAD)
# uncommitted noise that must NOT be exported
printf 'uncommitted change\n' >>"$FR/a.txt"; printf 'untracked\n' >"$FR/untracked.txt"
printf 'docs/private/\n# comment\n\n!docs/private/keep.md\n' >"$TMP/exc.txt"
printf '#!/usr/bin/env bash\necho "scrub: clean ($1)"; exit 0\n' >"$TMP/scrub-ok.sh"
printf '#!/usr/bin/env bash\necho "a.txt:1  [HOSTNAME]  fi..(9)"; echo "scrub_check: FAIL - 1 finding(s)"; exit 1\n' >"$TMP/scrub-bad.sh"
EXP=(--repo "$FR" --exclude-file "$TMP/exc.txt" --scrub-script "$TMP/scrub-ok.sh")
run export --out "$TMP/o1" "${EXP[@]}"; rc_is 0 "export of the fixture repository"; D1=$TMP/o1/xavier-os-9.9.9
[[ -d $D1 && -f $D1.tar.gz && -f $D1.tar.gz.sha256 ]]; assert "directory, tarball and tarball sha256 exist (named after VERSION at the commit)" $?
[[ ! -e $D1/untracked.txt ]]; assert "an untracked file is not exported" $?
! grep -q 'uncommitted' "$D1/a.txt"; assert "an uncommitted change is not exported (a.txt is the committed content)" $?
[[ $(cat "$D1/a.txt") == $'hello\nsecond' ]]; assert "a.txt is exactly the committed bytes" $?
[[ ! -e $D1/docs/private && ! -e $D1/server.pem ]]; assert "--exclude-file rule and the built-in secret rule remove their files" $?
! grep -rq 'AGENT SECRET HANDBOOK' "$D1"; assert "the repository's AGENTS.md is not exported" $?
grep -q 'public export' "$D1/AGENTS.md"; assert "a generated sanitised AGENTS.md takes its place" $?
[[ -f "$D1/a dir/my file.txt" ]]; assert "a path with a space survives" $?
[[ -x $D1/scripts/run.sh && ! -x $D1/a.txt ]]; assert "the executable bit follows the committed mode (755 / 644)" $?
[[ -L $D1/link-to-a && $(readlink "$D1/link-to-a") == a.txt ]]; assert "a symlink stays a symlink" $?
[[ -f $D1/MANIFEST && -f $D1/SHA256SUMS ]]; assert "MANIFEST and SHA256SUMS exist" $?
grep -q "^commit	$FIXC2\$" "$D1/MANIFEST"; assert "MANIFEST records the exported commit" $?
grep -q '^scrub	passed' "$D1/MANIFEST"; assert "MANIFEST records that the scrub hook passed" $?
grep -qE '^1	file	docs/private/' "$D1/MANIFEST"; assert "MANIFEST lists the exclusion rule with its match count" $?
grep -qE '^1	(builtin|manifest)	\*\.pem' "$D1/MANIFEST"; assert "MANIFEST lists the safety-net rule that removed server.pem" $?
bad_sums=0
while IFS=$'\t' read -r h _ s p; do
  [[ $h =~ ^[0-9a-f]{64}$ ]] || continue
  [[ $p == *' -> '* ]] && continue
  [[ $(sha "$D1/$p") == "$h" && $(sz "$D1/$p") == "$s" ]] || { bad_sums=$((bad_sums + 1)); echo "  manifest mismatch: $p"; }
done < <(sed -n '/^\[files\]/,$p' "$D1/MANIFEST" | tail -n +2)
assert "every file's sha256 and size in the MANIFEST match the exported file ($bad_sums mismatches)" $bad_sums
n_man=$(sed -n '/^\[files\]/,$p' "$D1/MANIFEST" | tail -n +2 | grep -vc ' -> ' || true)
n_disk=$(cd "$D1" && find . -type f ! -name MANIFEST ! -name SHA256SUMS | wc -l | tr -d ' ')
[[ $n_man -eq $n_disk ]]; assert "the MANIFEST lists every exported file and nothing else ($n_man vs $n_disk)" $?
(cd "$D1" && if command -v sha256sum >/dev/null 2>&1; then sha256sum -c SHA256SUMS; else shasum -a 256 -c SHA256SUMS; fi) >/dev/null 2>&1; assert "SHA256SUMS verifies with sha256sum -c" $?
[[ $(grep -c . "$D1.excluded-paths.txt") -ge 2 ]]; assert "the list of excluded paths is written beside the tree (not inside it)" $?
! grep -rq 'docs/private/notes.md' "$D1"; assert "the excluded file names do not appear inside the tree" $?
# extraction of the tarball equals the directory
mkdir -p "$TMP/x1"; tar -xzf "$D1.tar.gz" -C "$TMP/x1"; diff -r "$D1" "$TMP/x1/xavier-os-9.9.9" >/dev/null; assert "the tarball extracts to the exported tree" $?
(cd "$TMP/o1" && if command -v sha256sum >/dev/null 2>&1; then sha256sum -c xavier-os-9.9.9.tar.gz.sha256; else shasum -a 256 -c xavier-os-9.9.9.tar.gz.sha256; fi) >/dev/null 2>&1; assert "the .tar.gz.sha256 file verifies" $?
OUT=$(tar -tvzf "$D1.tar.gz" | head -n 3); [[ $OUT != *"$(id -un)"* ]]; assert "the tarball carries no local user name" $?
# DETERMINISM: same commit, different output dir, different umask, later in time, a changed working tree
sleep 1.2
touch "$FR/a.txt" "$FR/untracked.txt"; printf 'more noise\n' >>"$FR/untracked.txt"
( umask 077; "$X" export --out "$TMP/o2" "${EXP[@]}" >/dev/null 2>&1 </dev/null ); D2=$TMP/o2/xavier-os-9.9.9
diff -r "$D1" "$D2" >/dev/null; assert "two exports of one commit: the trees are identical (diff -r)" $?
cmp "$D1/MANIFEST" "$D2/MANIFEST"; assert "two exports of one commit: MANIFEST identical" $?
cmp "$D1.tar.gz" "$D2.tar.gz"; assert "two exports of one commit: the .tar.gz files are BIT-IDENTICAL (cmp)" $?
cmp "$D1.tar.gz.sha256" "$D2.tar.gz.sha256"; assert "two exports of one commit: identical tarball sha256 (rc $?)" $?
[[ $(find "$D1" -newermt '2026-01-02 03:04:06' | wc -l | tr -d ' ') -eq 0 ]]; assert "all mtimes are the commit time or older (nothing carries the export time)" $?
if tar --version 2>/dev/null | grep -q 'GNU tar'; then
  [[ $(tar -tvzf "$D1.tar.gz" | awk '{print $2}' | sort -u | tr '\n' ' ') == "0/0 " ]]; assert "GNU tar: every entry is owned 0/0" $?
fi
# a different commit gives a different, equally reproducible export
run export --out "$TMP/o3" --rev "$FIXC1" "${EXP[@]}"; rc_is 0 "export of the parent commit"
[[ $(cat "$TMP/o3/xavier-os-9.9.9/a.txt") == hello ]]; assert "--rev selects the commit" $?
! cmp -s "$TMP/o3/xavier-os-9.9.9.tar.gz" "$D1.tar.gz"; assert "different commits give different tarballs" $?
run export --out "$TMP/o4" --rev "$FIXC2" "${EXP[@]}"; cmp "$TMP/o4/xavier-os-9.9.9.tar.gz" "$D1.tar.gz"; assert "HEAD and its full hash name the same export (bit-identical)" $?
# refusals
run export --out "$TMP/o1" "${EXP[@]}"; rc_is 3 "an existing target is refused without --force"
run export --out "$TMP/o1" --force "${EXP[@]}"; rc_is 0 "--force replaces it"
run export --out "$TMP/o5" --rev no-such-rev "${EXP[@]}"; rc_is 3 "an unknown revision is refused"
run export --out "$TMP/o5" --repo "$TMP" --scrub-script "$TMP/scrub-ok.sh"; rc_is 3 "a directory that is not a git work tree is refused"
run export --out "$TMP/o5" --scrub-script "$TMP/does-not-exist"; rc_is 2 "an explicit scrub script that does not exist is refused (exit 2)"
# scrub failure: nothing is produced
run export --out "$TMP/o6" --repo "$FR" --exclude-file "$TMP/exc.txt" --scrub-script "$TMP/scrub-bad.sh"; rc_is 1 "a scrub finding fails the export (exit 1)"; out_has 'export REFUSED' "says REFUSED"
[[ -z $(ls -A "$TMP/o6" 2>/dev/null) ]]; assert "…and leaves nothing behind (no tree, no tarball, no temp dir)" $?
run export --out "$TMP/o7" --repo "$FR" --exclude-file "$TMP/exc.txt" --scrub-script "$TMP/scrub-bad.sh" --keep-failed; rc_is 1 "--keep-failed still fails"
[[ -d $TMP/o7/xavier-os-9.9.9.rejected && ! -e $TMP/o7/xavier-os-9.9.9.tar.gz ]]; assert "--keep-failed keeps only a .rejected tree, never a tarball" $?
run export --out "$TMP/o8" --list-rules --repo "$FR"; rc_is 0 "--list-rules"; out_has 'builtin' "lists built-in rules"; out_has 'AGENTS.md' "AGENTS.md is a rule"
# a re-include rule from the exclude file
printf '*.txt\n!a.txt\n' >"$TMP/exc2.txt"
run export --out "$TMP/o9" --repo "$FR" --exclude-file "$TMP/exc2.txt" --scrub-script "$TMP/scrub-ok.sh"; rc_is 0 "export with a '!' re-include rule"
[[ -f $TMP/o9/xavier-os-9.9.9/a.txt && ! -e "$TMP/o9/xavier-os-9.9.9/a dir/my file.txt" ]]; assert "'*.txt' excludes, '!a.txt' re-includes" $?
# the real scrub tool, when present, on a clean tiny repository and on a dirty one
SCRUB=$SHIP/scrub/scrub_check.sh
if [[ -r $SCRUB ]]; then
  CR=$TMP/cleanrepo; mkdir -p "$CR/docs/ship"
  (cd "$CR" && git init -q . && printf 'nothing personal here\n' >docs/ship/README.md && git add -A && git -c user.name=f -c user.email=f@example.invalid commit -q -m clean)
  run export --out "$TMP/oc" --repo "$CR" --name clean; rc_is 0 "the real scrub tool passes a clean repository"; grep -q '^scrub	passed (scrub_check.sh sha256 [0-9a-f]\{64\})' "$TMP/oc/clean/MANIFEST"; assert "MANIFEST records the scrub tool's sha256" $?
  DR=$TMP/dirtyrepo; mkdir -p "$DR"
  (cd "$DR" && git init -q . && printf 'ssh %s@%s\n' "$(printf 'kl%s' etor)" "$(printf '19%s.168.1.144' 2)" >notes.txt && git add -A && git -c user.name=f -c user.email=f@example.invalid commit -q -m dirty)
  run export --out "$TMP/od" --repo "$DR" --name dirty; rc_is 1 "the real scrub tool fails a repository that names a host and an account"; out_has 'export REFUSED' "export refused"
else skip "scrub tool not present"; fi

# ---- 10. export of the real repository ------------------------------------------------------------------------------------------------------------
section "export: the real repository HEAD (reads it with git archive; writes only below the temp dir)"
if ((REAL_EXPORT)) && git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1 && [[ $(git -C "$ROOT" rev-parse --show-toplevel) == "$ROOT" ]]; then
  run export --out "$TMP/r1" --keep-failed; r1=$RC
  run export --out "$TMP/r2" --keep-failed; r2=$RC
  [[ $r1 == "$r2" ]]; assert "the real export gives the same result twice (exit $r1 / $r2)" $?
  if [[ $r1 == 0 ]]; then
    N=$(ls "$TMP/r1" | grep -v -e '\.tar\.gz' -e excluded-paths | head -n1)
    cmp "$TMP/r1/$N.tar.gz" "$TMP/r2/$N.tar.gz"; assert "real HEAD: two exports are BIT-IDENTICAL tarballs" $?
    diff -r "$TMP/r1/$N" "$TMP/r2/$N" >/dev/null; assert "real HEAD: identical trees" $?
    echo "  real export passed the scrub hook: $N"
  else
    N=$(ls "$TMP/r1" | grep -e '\.rejected$' | head -n1)
    if [[ -n $N ]]; then
      diff -r "$TMP/r1/$N" "$TMP/r2/$N" >/dev/null; assert "real HEAD: the staged trees of two runs are identical (the scrub still refuses: expected until ShipLicense's rewrites land)" $?
      cmp "$TMP/r1/$N/MANIFEST" "$TMP/r2/$N/MANIFEST"; assert "real HEAD: identical MANIFEST" $?
      [[ ! -e $TMP/r1/${N%.rejected}.tar.gz ]]; assert "a scrub-refused real export produced no tarball" $?
      echo "  NOTE: the real tree is currently REFUSED by the scrub hook (exit $r1); this is the designed outcome until the findings in docs/ship/SCRUB.md are fixed."
    else bad "real export failed (exit $r1) without a rejected tree: $(printf '%s' "$OUT" | tail -n 2 | tr '\n' '|')"; fi
  fi
else skip "real-repository export (--no-real-export, or the work tree is not the repository root)"; fi

printf '\n%d assertions passed, %d failed, %d skipped\n' "$n_ok" "$n_bad" "$n_skip"
((n_bad == 0)) || exit 1
exit 0
