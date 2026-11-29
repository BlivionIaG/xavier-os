# shellcheck shell=bash disable=SC2046,SC2012,SC2154
# baseline_section.sh - tests of the per-board baselines and of capture_baseline.sh (SOURCED by run_tests.sh: shares its helpers, $OUT, counters).
# Purpose: prove that (1) identity checks never judge a board without ITS baseline (SKIP naming capture_baseline.sh, never PASS/FAIL, never somebody else's
#   values), (2) the lookup order is override > <profile>.env > common.env > tracked json, @{ref} expands and cannot loop, fixture mode never reads ~/.config,
#   (3) capture_baseline.sh writes exactly the whitelisted keys, mode 600, never prints values, merges instead of clobbering, and its output round-trips through
#   the checks (capture from a golden tree, then every check passes with the override gone), (4) the scripts that need a board stop when none is configured.
# Why: the tracked tree carries no board's identity (it is exportable); these tests are what keeps that honest. Owner: BaseValidation.

echo "== per-board baselines"
BLD=$OUT/bl
rm -rf "$BLD"
mkdir -p "$BLD"
for _p in primary rescue mainline-l4; do [[ -d $OUT/golden-$_p ]] || mk_golden "$_p" "$OUT/golden-$_p"; done
echo '{}' >"$BLD/empty.json"

run_bl() { # run_bl PROFILE TREE BASELINE-DIR [args...] : override json empty (or $BL_OVR), so only the .env files and the tracked json answer
  local p=$1 t=$2 b=$3; shift 3
  XAVIER_VALIDATE_ROOT=$t XAVIER_VALIDATE_BASELINE_OVERRIDE=${BL_OVR:-$BLD/empty.json} XAVIER_BOARD_BASELINES=$b XAVIER_LOCK_DIR=/lock \
    "$VAL/xavier-validate" --profile "$p" --deep "$@" >"$OUT/run.out" 2>"$OUT/stderr.last"
  RUN_RC=$?
  RUN_OUT=$(<"$OUT/run.out")
}
mode_of() { ls -ld "$1" | cut -c1-10; }
gp=$OUT/golden-primary

# ---- 1. no baseline: identity checks SKIP and say how to get one --------------------------------------------------------------------
BL_OVR=$BLD/none.json run_bl primary "$gp" "$BLD/nodir"
assert "no per-board baseline: exit 0 (got $RUN_RC)" "$RUN_RC"
for id in IDENT-01 IDENT-03 IDENT-04 BOOT-07 BOOT-08 BOOT-10 NET-04 STOR-09 SEC-08 OMA-06; do
  s=$(st_of "$RUN_OUT" "$id"); d=$(detail_of "$RUN_OUT" "$id")
  assert "$id SKIPs without a per-board baseline and names capture_baseline.sh (${s:-none}: $d)" $([[ $s == SKIP && $d == *capture_baseline.sh* ]] && echo 0 || echo 1)
done
assert "no per-board baseline: no FAIL and no ERROR ($(grep -c '^FAIL\|^ERROR' <<<"$RUN_OUT"))" $(($(grep -c '^FAIL\|^ERROR' <<<"$RUN_OUT") == 0 ? 0 : 1))
s=$(st_of "$RUN_OUT" IDENT-02); assert "the generic IDENT-02 (Arch Linux ARM) still passes without a baseline (${s:-none})" $([[ $s == PASS ]] && echo 0 || echo 1)
s=$(st_of "$RUN_OUT" IDENT-05); assert "the generic IDENT-05 (machine-id initialised) still passes without a baseline (${s:-none})" $([[ $s == PASS ]] && echo 0 || echo 1)
grep -q '^note: no per-board baseline' "$OUT/run.out" "$OUT/stderr.last"; assert "the run says that no per-board baseline was found" $?

# ---- 2. lookup order, @{ref}, loops, ~/.config isolation ----------------------------------------------------------------------------
mkdir -p "$BLD/e1" "$BLD/e2" "$BLD/e3"
printf 'identity.hostname=from-common-host\n' >"$BLD/e1/common.env"
run_bl primary "$gp" "$BLD/e1" --only IDENT-01
s=$(st_of "$RUN_OUT" IDENT-01); d=$(detail_of "$RUN_OUT" IDENT-01)
assert "common.env is read (a different hostname FAILs, expected value shown: ${s:-none}: $d)" $([[ $s == FAIL && $d == *from-common-host* ]] && echo 0 || echo 1)
printf 'identity.hostname=xavier-board\n' >"$BLD/e1/primary.env"
run_bl primary "$gp" "$BLD/e1" --only IDENT-01
s=$(st_of "$RUN_OUT" IDENT-01); assert "<profile>.env wins over common.env (${s:-none})" $([[ $s == PASS ]] && echo 0 || echo 1)
run_bl mainline-l4 "$OUT/golden-mainline-l4" "$BLD/e1" --only IDENT-01
s=$(st_of "$RUN_OUT" IDENT-01); assert "the primary.env of another profile is not read (${s:-none})" $([[ $s == FAIL ]] && echo 0 || echo 1)
printf '{\n  "identity.hostname": "from-override"\n}\n' >"$BLD/ovr.json"
BL_OVR=$BLD/ovr.json run_bl primary "$gp" "$BLD/e1" --only IDENT-01
s=$(st_of "$RUN_OUT" IDENT-01); d=$(detail_of "$RUN_OUT" IDENT-01)
assert "the override json wins over both .env files (${s:-none}: $d)" $([[ $s == FAIL && $d == *from-override* ]] && echo 0 || echo 1)
# @{ref}: the tracked mainline baselines say root=PARTUUID=@{boot.app_partuuid}; the value comes from the .env file
ml=$OUT/golden-mainline-l4
run_bl mainline-l4 "$ml" "$BLD/e2" --only BOOT-08,KERN-04
s=$(st_of "$RUN_OUT" KERN-04); d=$(detail_of "$RUN_OUT" KERN-04)
assert "an @{ref} to a missing per-board key SKIPs and names that key (${s:-none}: $d)" $([[ $s == SKIP && $d == *boot.app_partuuid* ]] && echo 0 || echo 1)
printf 'boot.app_partuuid=%s\n' "$APP" >"$BLD/e2/common.env"
run_bl mainline-l4 "$ml" "$BLD/e2" --only KERN-04
s=$(st_of "$RUN_OUT" KERN-04); d=$(detail_of "$RUN_OUT" KERN-04)
assert "an @{ref} expands from common.env: KERN-04 judges the cmdline (${s:-none}: $d)" $([[ $s == PASS ]] && echo 0 || echo 1)
printf 'boot.app_partuuid=@{boot.app_partuuid}\n' >"$BLD/e3/common.env"
TMO=(); ! command -v timeout >/dev/null || TMO=(timeout 30)
XAVIER_VALIDATE_ROOT=$ml XAVIER_VALIDATE_BASELINE_OVERRIDE=$BLD/empty.json XAVIER_BOARD_BASELINES=$BLD/e3 XAVIER_LOCK_DIR=/lock \
  ${TMO[@]+"${TMO[@]}"} "$VAL/xavier-validate" --profile mainline-l4 --only BOOT-08,KERN-04 >"$OUT/loop.out" 2>&1 </dev/null
lrc=$?
nsk=$(grep -c '^SKIP' "$OUT/loop.out")
assert "a self-referencing @{ref} terminates (rc $lrc, not a timeout) and SKIPs ($nsk)" $((lrc != 124 && nsk >= 1 ? 0 : 1))
# fixture mode never reads the user's real ~/.config/xavier-os/baselines (our own values must not leak into a test)
mkdir -p "$BLD/fakehome/.config/xavier-os/baselines"
printf 'identity.hostname=leaked-host\n' >"$BLD/fakehome/.config/xavier-os/baselines/common.env"
HOME=$BLD/fakehome XAVIER_VALIDATE_ROOT=$gp XAVIER_VALIDATE_BASELINE_OVERRIDE=$BLD/empty.json XAVIER_LOCK_DIR=/lock \
  "$VAL/xavier-validate" --profile primary --only IDENT-01 >"$OUT/run.out" 2>&1
s=$(st_of "$(<"$OUT/run.out")" IDENT-01)
assert "fixture mode does not read ~/.config/xavier-os/baselines (IDENT-01 ${s:-none}, not FAIL)" $([[ $s == SKIP ]] && echo 0 || echo 1)
# the tracked baselines carry no machine identity: no UUID, MAC or IPv4 address
# (version strings such as the cuBLAS 12.2.5.6 look like an address: they are not checked)
bad=$(grep -En '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}|(^|[^0-9.])[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}([^0-9.]|$)' "$VAL"/baselines/*.json | grep -v '_version"' | cut -c1-80 | cut -d: -f1,2)
assert "tracked baselines/*.json hold no UUID, MAC or IPv4 address (${bad:-clean})" $([[ -z $bad ]] && echo 0 || echo 1)

# ---- 3. capture_baseline.sh against a fixture tree through the stub ssh ------------------------------------------------------------------
cap() { # cap [args...] : capture from the primary golden tree into $CAPD, output in $CAP_OUT, rc in $CAP_RC
  XAVIER_VALIDATE_ROOT=${CAP_TREE:-$gp} XV_SSH_CMD=$HERE/stub_ssh.sh XAVIER_BOARD_BASELINES=$CAPD "$VAL/capture_baseline.sh" --host stub "$@" >"$OUT/cap.out" 2>&1
  CAP_RC=$?
  CAP_OUT=$(<"$OUT/cap.out")
}
CAPD=$BLD/cap1
cap --profile auto --user "$FX_USER"
assert "capture_baseline.sh exits 0 on the golden primary tree (rc $CAP_RC: $(head -c 200 <<<"$CAP_OUT"))" "$CAP_RC"
assert "capture writes common.env and primary.env" $([[ -s $CAPD/common.env && -s $CAPD/primary.env ]] && echo 0 || echo 1)
assert "baseline files are mode 600 and the directory 700 ($(mode_of "$CAPD/common.env") $(mode_of "$CAPD"))" $([[ $(mode_of "$CAPD/common.env") == -rw------- && $(mode_of "$CAPD/primary.env") == -rw------- && $(mode_of "$CAPD") == drwx------ ]] && echo 0 || echo 1)
leak=0
for v in "$FX_HOST" "$FX_FP" "$FX_MID" "$FX_MAC" "$FX_IP" "$APP" "$KEY" "$FSU"; do [[ $CAP_OUT != *"$v"* ]] || leak=1; done
assert "capture prints key names and counts, never a value" "$leak"
miss=''
for k in identity.hostname identity.user identity.hostkey_fp identity.machine_id boot.app_partuuid boot.key_partuuid boot.fs_uuid boot.stock_image_sha256 net.mac net.ip nvme.model_contains usb.key_id; do
  grep -q "^$k=" "$CAPD/common.env" || miss+=" $k"
done
assert "common.env has the identity, partition, hash, network, nvme and usb keys (missing:${miss:- none})" $([[ -z $miss ]] && echo 0 || echo 1)
grep -q "^identity.hostname=$FX_HOST\$" "$CAPD/common.env" && grep -q "^usb.key_id=$FX_USB_VID:$FX_USB_PID\$" "$CAPD/common.env" && grep -q "^boot.key_partuuid=$KEY\$" "$CAPD/common.env"
assert "captured values equal what the board showed (hostname, usb id, key PARTUUID)" $?
grep -q '^boot.default=' "$CAPD/primary.env" && grep -q '^kernel.release=' "$CAPD/primary.env"; assert "primary.env has the per-entry keys" $?
grep -qi 'serial\|password\|passwd' "$CAPD"/*.env; assert "no serial number, password or secret in the baseline files" $((1 - $?))
# the round trip: no override json, only what was captured: every check passes (GPU-06 is opt-in)
run_bl primary "$gp" "$CAPD"
assert "round trip: the checks of the captured tree PASS with the captured baseline (rc $RUN_RC, $(grep -c '^FAIL' <<<"$RUN_OUT") FAIL, $(grep -c '^SKIP' <<<"$RUN_OUT") SKIP)" \
  $((RUN_RC == 0 && $(grep -c '^FAIL\|^WARN\|^ERROR' <<<"$RUN_OUT") == 0 && $(grep -c '^SKIP' <<<"$RUN_OUT") == 1 ? 0 : 1))
s=$(st_of "$RUN_OUT" IDENT-04); assert "round trip: IDENT-04 (host key) PASS (${s:-none})" $([[ $s == PASS ]] && echo 0 || echo 1)
# a captured baseline still catches drift: mutate the tree after the capture
m=$OUT/mut-cap; rm -rf "$m"; cp -a "$gp" "$m"; mutate IDENT-04 primary "$m"
run_bl primary "$m" "$CAPD" --only IDENT-04; s=$(st_of "$RUN_OUT" IDENT-04); assert "a host key that changed after the capture is a FAIL (${s:-none})" $([[ $s == FAIL ]] && echo 0 || echo 1)
rm -rf "$m"; cp -a "$gp" "$m"; mutate NET-04 primary "$m"
run_bl primary "$m" "$CAPD" --only NET-04; s=$(st_of "$RUN_OUT" NET-04); assert "an address that changed after the capture is a FAIL (${s:-none})" $([[ $s == FAIL ]] && echo 0 || echo 1)
# recapture merges: foreign keys stay, captured keys are replaced, nothing is duplicated
printf 'custom.keep=1\nidentity.hostname=old-name\n' >"$BLD/merge.env"
CAPD=$BLD/cap2; mkdir -p "$CAPD"; chmod 700 "$CAPD"; cp "$BLD/merge.env" "$CAPD/common.env"; chmod 600 "$CAPD/common.env"
cap --profile primary --user "$FX_USER"
grep -q '^custom.keep=1$' "$CAPD/common.env" && [[ $(grep -c '^identity.hostname=' "$CAPD/common.env") == 1 ]] && grep -q "^identity.hostname=$FX_HOST\$" "$CAPD/common.env"
assert "recapture keeps foreign keys, replaces captured ones, no duplicates" $?
# a board that answers with junk: only whitelisted keys with printable values are written
CAPD=$BLD/cap3
STUB_EXTRA='evil.key=1\ncapture.profile=rescue\nidentity.user=bad\001ctl\nboot.default=\n' cap --profile auto --user "$FX_USER"
assert "junk answer: capture still exits 0 (rc $CAP_RC)" "$CAP_RC"
! grep -q '^evil\.key=\|^capture\.' "$CAPD"/*.env; assert "junk answer: keys outside the whitelist are dropped" $?
grep -q "^identity.user=$FX_USER\$" "$CAPD/common.env"; assert "junk answer: a value with a control character is dropped, the genuine one stays" $?
# wrong profile requested: nothing written
CAPD=$BLD/cap4
cap --profile rescue --user "$FX_USER"
nw=1; [[ -e $CAPD/common.env || -e $CAPD/rescue.env || -e $CAPD/primary.env ]] || nw=0
assert "--profile rescue against a primary board exits 3 and writes nothing (rc $CAP_RC)" $((CAP_RC == 3 && nw == 0 ? 0 : 1))
# rescue board
CAPD=$BLD/cap5; CAP_TREE=$OUT/golden-rescue cap --profile auto --user "$FX_USER"
nw=0; [[ -s $CAPD/rescue.env ]] || nw=1
assert "capture from the golden rescue tree exits 0 and writes rescue.env (rc $CAP_RC)" $((CAP_RC == 0 && nw == 0 ? 0 : 1))
grep -q "^boot.key_partuuid=$KEY\$" "$CAPD/common.env"; assert "rescue: the key PARTUUID is the root device's" $?
CAP_TREE=
# --bench-*: numbers are stored per entry; --no-probe contacts nothing
CAPD=$BLD/cap6
XAVIER_BOARD_BASELINES=$CAPD "$VAL/capture_baseline.sh" --no-probe --profile mainline-l4 --bench-pp512 149.25 --bench-tg128 8.68 >"$OUT/cap.out" 2>&1
grep -q '^bench.pp512=149.25$' "$CAPD/mainline-l4.env" && grep -q '^bench.tg128=8.68$' "$CAPD/mainline-l4.env" && [[ ! -e $CAPD/common.env ]]
assert "--no-probe --bench-pp512/--bench-tg128 writes only mainline-l4.env" $?
"$VAL/capture_baseline.sh" --no-probe --profile primary --bench-pp512 fast --bench-tg128 1 >/dev/null 2>&1; rc=$?; assert "a non-numeric --bench value is refused (rc $rc)" $((rc == 2 ? 0 : 1))
# --dry-run writes and contacts nothing
CAPD=$BLD/cap7
XV_SSH_CMD=/nonexistent/ssh XAVIER_BOARD_BASELINES=$CAPD "$VAL/capture_baseline.sh" --host stub --dry-run >"$OUT/cap.out" 2>&1; rc=$?
nw=0; [[ -e $CAPD ]] && nw=1
assert "--dry-run exits 0, prints the plan, creates nothing (rc $rc)" $((rc == 0 && nw == 0 && $(grep -c '^would:' "$OUT/cap.out") >= 1 ? 0 : 1))

# ---- 4. scripts that need a board fail loudly when none is configured ----------------------------------------------------------------
NOCFG=$BLD/noconfig
needhost() { # needhost DESCRIPTION CMD...: rc 2 and a message that names XOS_BOARD_HOST and the config file; no board identity anywhere
  local what=$1; shift
  env -u XAVIER_HOST -u XOS_BOARD_HOST XOS_CONFIG="$NOCFG" "$@" >"$OUT/nh.out" 2>&1 </dev/null
  local rc=$?
  assert "$what stops with exit 2 and names XOS_BOARD_HOST ($rc: $(head -c 160 "$OUT/nh.out" | tr '\n' ' '))" $((rc == 2 && $(grep -c 'XOS_BOARD_HOST' "$OUT/nh.out") >= 1 ? 0 : 1))
}
needhost "run_on_board.sh without a configured board" "$VAL/run_on_board.sh" --dry-run
needhost "capture_baseline.sh without a configured board" "$VAL/capture_baseline.sh" --profile primary
needhost "soak.sh launch without a configured board" "$VAL/soak/soak.sh" launch --dry-run
rm -rf "${BLD:?}/fakehome" "${BLD:?}"/cap* "${BLD:?}/e1" "${BLD:?}/e2" "${BLD:?}/e3"
