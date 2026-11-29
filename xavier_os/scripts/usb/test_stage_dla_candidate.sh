#!/usr/bin/env bash
# test_stage_dla_candidate.sh - offline, unprivileged fixture tests of stage_dla_candidate.sh (ADR 0019). No board, no root, no mount,
# no build, no module: every fixture is a throw-away directory tree under mktemp. The real /boot is never an argument of a state-changing run.
# Why: ADR 0019 item 3: "Fixture-test the staging and rollback procedures without touching the board". Staging is a board mutation that needs
# its own approval (ADR 0009/0013/0019); this suite has to pass BEFORE that approval is even asked for. It does not replace the approval,
# the serial capture, the snapshots or the autoload audit immediately before a boot.
#
#   test_stage_dla_candidate.sh        run everything (needs bash >= 4, unprivileged); exit 0 = all checks passed; one line per check
#
# Contract exercised (stage_dla_candidate.sh):
#   stage  --candidate FILE [--root DIR] [--dry-run]   copy the deployed xavier3 Image + the candidate DTB to <root>/boot/omarchy/dla-xavier3/ and add
#                                                      ONE managed, non-default label arch-mainline-L5 (apply_extlinux_label.sh --target mainline-l5)
#   remove [--root DIR] [--dry-run]                    take exactly that back (extlinux byte-identical to before stage, own files only)
#   status [--root DIR]                                read only; `state: staged|not staged` exit 0, `state: INCOMPLETE|DRIFT|UNOWNED ...` exit 1
#   --root DIR is only for an offline fixture; without it the real root / is used and --confirm is required.
#   State: <root>/boot/extlinux/extlinux.conf.xavier-dla-stage (+ .pre-extlinux = the exact previous extlinux, .lock while running), all gone after remove.
#   Fixture-only expected hashes: STAGE_DLA_EXPECT_{CANDIDATE,BASELINE_DTB,KERNEL,FIRMWARE}_SHA256, honoured only with --root != / and EUID != 0.
# Expectations, each tested here (a refusal = exit 1..125 AND the fixture tree byte-identical afterwards unless stated otherwise):
#   * success: staged files byte-identical to the candidate DTB / the deployed Image; DEFAULT arch-mainline-L4, TIMEOUT 30 and every other label
#     block untouched; exactly one new LABEL whose APPEND equals L4's; state records the exact previous extlinux; no module artefact anywhere.
#   * idempotent: a second stage changes nothing ("already staged"); remove on a clean tree changes nothing ("nothing to remove"); --dry-run writes nothing.
#   * exact rollback: remove restores extlinux.conf byte for byte and deletes only what stage created; stage/remove cycles; apply's backups may remain.
#   * conflicts refused: DEFAULT not arch-mainline-L4, TIMEOUT not 30 (0 / other / missing / duplicate), CRLF, a pre-existing L5 label (hand written or
#     a foreign managed block), a pre-existing stage dir / file / symlink (even one with identical files: not owned), 10 labels, L4 cmdline that is not
#     what apply renders for L5, missing rescue-label files, any DLA module / autoload / modprobe line, wrong or missing firmware.
#   * wrong hashes refused: candidate, baseline (deployed L4 DTB), kernel (deployed Image), firmware; malformed / zero / partial overrides; the pinned
#     board hashes are enforced when no override is given; invalid candidate DTB (magic, truncated, no free space).
#   * remove refuses an altered extlinux (inside the block, outside it, DEFAULT/TIMEOUT, extra label, block deleted by hand), foreign files or dirs in the
#     stage dir, modified / replaced payload, garbage / unknown-key / deleted state, an altered saved copy; every refusal leaves everything in place and
#     status reports the problem (exit 1); after undoing the tampering remove works exactly. A deleted payload file or deleted saved copy is NOT a
#     refusal: nothing foreign is involved and the recorded sha256 is still reproduced, so remove completes (status shows DRIFT before).
#   * partial failures: unwritable boot/extlinux or boot/omarchy (refused before any write), stale lock, and INJECTED failures through a copy of the
#     stager next to a wrapper around apply_extlinux_label.sh: apply failing before the write (stage rolls back to a byte-identical tree), failing after
#     the write (state retained, `remove` completes), corrupting extlinux (nothing touched until restored by hand), the stager SIGKILLed at the write
#     (stale lock left, removed by hand, `remove` completes), and both remove interruptions. A label never exists without its complete files.
#   * the hash-override environment is a fixture-only switch: never honoured with --root as / (also spelled //, /., a symlink to /); real root without
#     --confirm refused; the EXTLINUX environment is ignored; the pinned SHA-256 values and the absence of boot/module/DEFAULT commands are checked in
#     the script text. LIMIT: unprivileged, the real-root path stops at "run as root" before it reads the overrides, so the die-on-override-on-real-root
#     branch (and everything after --confirm) is only checked as guard text here, never executed; do not run this suite as root to "cover" it.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
STAGER=$HERE/stage_dla_candidate.sh APPLY=$HERE/apply_extlinux_label.sh
STG=$STAGER    # the stager S/N run; the injected-failure section points it at a copy next to a sabotaging apply wrapper

# ---- contract constants (ADR 0019); change here only together with stage_dla_candidate.sh
PIN_CAND=4a2eea725c32472ae6bb4e59d341bb65e56df9feae78863e34709db220cdcb41    # candidate DTB
PIN_BASE=5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8    # deployed L4 DTB
PIN_KERN=c029106061f4f138ada9e6f03d7b59f5cae2ddf3d95d3bb2a25705f94b5195f5    # deployed xavier3 Image
declare -A ENVN=([CAND]=STAGE_DLA_EXPECT_CANDIDATE_SHA256 [BASE]=STAGE_DLA_EXPECT_BASELINE_DTB_SHA256 [KERN]=STAGE_DLA_EXPECT_KERNEL_SHA256 [FW]=STAGE_DLA_EXPECT_FIRMWARE_SHA256)
KEYS=(CAND BASE KERN FW)
KREL=6.18.63-xavier3-gpu
L4DIR=/boot/omarchy/mainline-6.18.63-xavier3-gpu          # deployed L4 kernel dir (Image-$KREL + tegra194-p2972-0000.dtb)
PREVDIR=/boot/omarchy/mainline-6.18.63-xavier2-gpu
STAGEDIR=/boot/omarchy/dla-xavier3
FWREL=usr/lib/firmware/nvhost_nvdla010.fw                  # hash-checked firmware; nvidia/tegra194/nvdla.bin is a symlink to it
FWLINK=usr/lib/firmware/nvidia/tegra194/nvdla.bin
STATEREL=boot/extlinux/extlinux.conf.xavier-dla-stage
LOCKREL=boot/extlinux/extlinux.conf.xavier-dla-stage.lock
L5=arch-mainline-L5
L5_BEGIN='# BEGIN xavier-arch-mainline-L5'
L5_END='# END xavier-arch-mainline-L5'
VIDEO='video=HDMI-A-1:1920x1080@60'                        # L4 extra arg: L5 must carry L4's cmdline, extra arg included
PU=a0000000-0000-4000-8000-000000000001                    # synthetic NVMe root PARTUUID
# what may legitimately remain after remove: the backups apply_extlinux_label.sh makes next to extlinux.conf (never our state)
LEFTOVER_RE='^\./boot/extlinux/extlinux\.conf\.xavier-prev-'
ERR_RE='extlinux|changed|altered|differ|modified|state|checksum|hash|drift|own'

if ((EUID == 0)); then echo "$0: run unprivileged (the hash override is disabled for root: a root run would test nothing)" >&2; exit 2; fi
[[ -f $STAGER ]] || { echo "FAIL $STAGER does not exist"; exit 1; }
[[ -f $APPLY ]] || { echo "FAIL $APPLY does not exist"; exit 1; }

T=$(mktemp -d "${TMPDIR:-/tmp}/dlastage.XXXXXX")
PASS=0 FAIL=0 SKIP=0
cleanup() { chmod -R u+rwX "$T" 2>/dev/null || true; rm -rf "$T"; }
trap cleanup EXIT
mkdir -p "$T/home" "$T/assets"

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
skip() { SKIP=$((SKIP + 1)); printf 'skip %s\n' "$*"; }
tailout() { sed 's/^/     | /' "$T/last.out" | tail -"${1:-12}"; }
check() { local d=$1; shift; if "$@" >"$T/last.out" 2>&1; then ok "$d"; else bad "$d"; tailout; fi; }
check_fail() { local d=$1; shift; if "$@" >"$T/last.out" 2>&1; then bad "$d (succeeded, must fail)"; tailout 4; else ok "$d"; fi; }
out_has() { grep -Eqi "$1" "$T/last.out"; }

# ---------------------------------------------------------------- assets and helpers
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
u32() { local v=$1; printf "$(printf '\\x%02x\\x%02x\\x%02x\\x%02x' $((v >> 24 & 255)) $((v >> 16 & 255)) $((v >> 8 & 255)) $((v & 255)))"; }
pad_to() { local f=$1 n=$2 have; have=$(wc -c <"$f"); head -c $((n - have)) /dev/zero >>"$f"; }
mk_image() { { printf 'MZ'; head -c 54 /dev/zero; printf 'ARM\x64'; head -c 4 /dev/zero; printf '%s' "$2"; } >"$1"; pad_to "$1" 8192; }
# mk_dtb FILE TAG [TOTALSIZE [OFF_STRINGS]]: flattened-tree shaped file; default = 128 KiB totalsize with lots of free space (the padded DTB shape)
mk_dtb() {
  local total=${3:-131072} strings=${4:-256}
  { u32 $((0xd00dfeed)); u32 "$total"; u32 56; u32 "$strings"; u32 40; u32 17; u32 16; u32 0; u32 16; u32 16; printf '%s' "$2"; } >"$1"; pad_to "$1" "$total"
}
flip() { printf 'Z' | dd of="$1" bs=1 seek=4096 conv=notrunc 2>/dev/null; }   # one byte inside, same length and headers

mk_image "$T/assets/Image" deployed-xavier3-image
mk_dtb "$T/assets/baseline.dtb" deployed-l4-dtb
mk_dtb "$T/assets/candidate.dtb" dla-candidate-dtb
mk_image "$T/assets/prev-Image" xavier2-image
mk_dtb "$T/assets/prev.dtb" xavier2-dtb
printf 'nvdla firmware 1.2.0 (fixture)\n' >"$T/assets/fw.bin"
CAND=$T/assets/candidate.dtb
declare -A EXP=([CAND]=$(sha "$CAND") [BASE]=$(sha "$T/assets/baseline.dtb") [KERN]=$(sha "$T/assets/Image") [FW]=$(sha "$T/assets/fw.bin"))
[[ $(printf '%s\n' "${EXP[@]}" | sort -u | wc -l) -eq 4 ]] || { echo "FAIL fixture assets are not distinct"; exit 1; }

declare -A VAL=()
ovr_all() { VAL=(); local k; for k in "${KEYS[@]}"; do VAL[$k]=${EXP[$k]}; done; }
ovr_all
R=
ovr_args() { local k; for k in "${KEYS[@]}"; do [[ -z ${VAL[$k]+x} ]] || printf '%s=%s\n' "${ENVN[$k]}" "${VAL[$k]}"; done; }
# S COMMAND ARGS...: the stager on fixture root $R with the (fixture-only) expected-hash environment VAL
S() { local c=$1; shift; local -a e=(); mapfile -t e < <(ovr_args); env HOME="$T/home" LC_ALL=C "${e[@]}" bash "$STG" "$c" "$@" --root "$R"; }
# N COMMAND ARGS...: same without any override (the pinned board hashes apply)
N() { local c=$1; shift; env HOME="$T/home" LC_ALL=C bash "$STG" "$c" "$@" --root "$R"; }
EXTL() { printf '%s' "$R/boot/extlinux/extlinux.conf"; }

mkroot() { # mkroot DIR: a board-shaped offline root (stock label, USB label, L4 = DEFAULT, L4-prev) with real files behind every path
  local r=$1 x=$1/boot/extlinux/extlinux.conf
  mkdir -p "$r/boot/extlinux" "$r$L4DIR" "$r$PREVDIR" "$r/etc/modules-load.d" "$r/etc/modprobe.d" "$r/usr/lib/modules/$KREL" "$r/usr/lib/firmware/nvidia/tegra194" "$r/var/lib"
  cp "$T/assets/Image" "$r$L4DIR/Image-$KREL"; cp "$T/assets/baseline.dtb" "$r$L4DIR/tegra194-p2972-0000.dtb"
  cp "$T/assets/prev-Image" "$r$PREVDIR/Image-6.18.63-xavier2-gpu"; cp "$T/assets/prev.dtb" "$r$PREVDIR/tegra194-p2972-0000.dtb"
  printf 'stock-image' >"$r/boot/Image"; printf 'stock-initrd' >"$r/boot/initrd"
  cp "$T/assets/fw.bin" "$r/$FWREL"; ln -s ../../nvhost_nvdla010.fw "$r/$FWLINK"
  # unrelated data that must survive everything
  printf 'keep me\n' >"$r/boot/omarchy/keepme.txt"; printf 'user note\n' >"$r/boot/extlinux/extlinux.conf.user-note"
  printf 'host1x\nnvgpu\n' >"$r/etc/modules-load.d/xavier-gpu.conf"; printf 'kernel/drivers/gpu/host1x.ko:\n' >"$r/usr/lib/modules/$KREL/modules.dep"
  printf 'blacklist nouveau\n' >"$r/etc/modprobe.d/xavier.conf"
  cat >"$x" <<EOF
TIMEOUT 30
DEFAULT primary

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND \${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0 fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off

# BEGIN xavier-arch-usb (managed by apply_extlinux_label.sh; undo with: apply_extlinux_label.sh remove)
LABEL arch-usb
      MENU LABEL Arch Linux ARM (USB key, stock kernel)
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND \${cbootargs} root=PARTUUID=$PU rw rootwait rootfstype=ext4 console=ttyTCU0,115200n8 console=tty0 net.ifnames=0
# END xavier-arch-usb
EOF
  bash "$APPLY" add --target mainline-l4 --kdir "$L4DIR" --krel "$KREL" --extra-args "$VIDEO" --partuuid "$PU" --extlinux "$x" >/dev/null
  bash "$APPLY" add --target mainline-l4-prev --kdir "$PREVDIR" --krel 6.18.63-xavier2-gpu --extra-args "$VIDEO" --partuuid "$PU" --extlinux "$x" >/dev/null
  sed 's/^DEFAULT primary$/DEFAULT arch-mainline-L4/' "$x" >"$x.new"; mv "$x.new" "$x"   # the board's DEFAULT is L4 (ADR 0013)
}
# one line per entry: type, path, content hash / link target (no modes: the same on every host)
tree() { (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | while IFS= read -r p; do
  if [[ -L $p ]]; then printf 'L %s -> %s\n' "$p" "$(readlink "$p")"; elif [[ -d $p ]]; then printf 'D %s\n' "$p"; else printf 'F %s %s\n' "$p" "$(sha "$p")"; fi; done); }
fresh() { # fresh NAME: new pristine fixture in $R + reference copies
  chmod -R u+rwX "$T/root.$1" 2>/dev/null || true; rm -rf "$T/root.$1"
  R=$T/root.$1; mkroot "$R"; ovr_all; resnap
}
resnap() { tree "$R" >"$T/orig.tree"; cp "$(EXTL)" "$T/orig.conf"; }   # the current tree is the reference for exact rollback
lost_or_changed() { LC_ALL=C comm -23 <(LC_ALL=C sort "$1") <(LC_ALL=C sort "$2") | grep -Ev ' \./boot/extlinux/extlinux\.conf( |$)' || true; }
added_paths() { LC_ALL=C comm -13 <(LC_ALL=C sort "$1") <(LC_ALL=C sort "$2") | awk '{print $2}' | grep -Ev '^\./boot/extlinux/extlinux\.conf$' || true; }
xedit() { local f; f=$(EXTL); "$@" <"$f" >"$f.new" && mv "$f.new" "$f"; }       # xedit sed ...: filter extlinux.conf in place
block_of() { awk -v p="# BEGIN $1" -v e="# END $1" 'index($0,p)==1{b=1} b{print} index($0,e)==1{b=0}' "$2"; }
append_of() { awk -v l="$1" '$1=="LABEL"{cur=$2} cur==l && $1=="APPEND"{sub(/^[ \t]*APPEND[ \t]+/,""); print; exit}' "$2"; }
has_l5() { grep -q "^LABEL $L5\$" "$(EXTL)"; }
conf_is() { cmp -s "$(EXTL)" "$1"; }
no_leftover() { # nothing but allowed backups added since the reference tree
  local extra; tree "$R" >"$T/now.tree"; extra=$(added_paths "$T/orig.tree" "$T/now.tree" | grep -Ev "$LEFTOVER_RE" || true)
  [[ -z $extra ]] || { echo "unexpected leftovers:"; echo "$extra"; return 1; }
}
untouched_data() { # every pre-existing file except extlinux.conf unchanged
  local l; tree "$R" >"$T/now.tree"; l=$(lost_or_changed "$T/orig.tree" "$T/now.tree")
  [[ -z $l ]] || { echo "pre-existing entries lost or changed:"; echo "$l"; return 1; }
}
# invariant of the ordering: a label in extlinux.conf is only ever there with both of its files complete and byte-correct
label_implies_files() {
  has_l5 || return 0
  cmp -s "$R$STAGEDIR/Image-$KREL" "$T/assets/Image" && cmp -s "$R$STAGEDIR/tegra194-p2972-0000.dtb" "$CAND" \
    || { echo "label $L5 present but its files are missing or wrong"; return 1; }
}
tree_same() { tree "$R" >"$T/cmp.tree"; cmp -s "$1" "$T/cmp.tree" || { diff "$1" "$T/cmp.tree" | head -8; return 1; }; }

# expect_refused DESC REASON_RE cmd...: cmd must exit 1..125, its output must match REASON_RE (if given) and the whole tree must be unchanged
expect_refused() {
  local d=$1 re=$2 rc=0; shift 2
  tree "$R" >"$T/pre.tree"
  "$@" >"$T/last.out" 2>&1 || rc=$?
  if ((rc == 0)); then bad "$d (succeeded, must be refused)"; tailout 4; return; fi
  if ((rc > 125)); then bad "$d (exit $rc: not a refusal)"; tailout 4; return; fi
  if [[ -n $re ]] && ! out_has "$re"; then bad "$d (refused, but the message does not match /$re/)"; tailout 6; return; fi
  tree "$R" >"$T/post.tree"
  if cmp -s "$T/pre.tree" "$T/post.tree"; then ok "$d"; else bad "$d (refused, but the tree changed)"; diff "$T/pre.tree" "$T/post.tree" | head -8 | sed 's/^/     | /'; fi
}
# expect_unchanged DESC cmd...: cmd must succeed and leave the tree byte-identical
expect_unchanged() {
  local d=$1; shift
  tree "$R" >"$T/pre.tree"
  if ! "$@" >"$T/last.out" 2>&1; then bad "$d (failed)"; tailout; return; fi
  tree "$R" >"$T/post.tree"
  if cmp -s "$T/pre.tree" "$T/post.tree"; then ok "$d"; else bad "$d (the tree changed)"; diff "$T/pre.tree" "$T/post.tree" | head -8 | sed 's/^/     | /'; fi
}
# status_is RC REGEX DESC: `status` exit code and its `state:` line
status_is() {
  local rc=0; S status >"$T/last.out" 2>&1 || rc=$?
  if [[ $rc -eq $1 ]] && grep -Eq "^state: $2" "$T/last.out"; then ok "$3"; else bad "$3 (exit $rc, wanted $1 and 'state: $2')"; tailout 4; fi
}
# the state files stage wrote (discovered under boot/extlinux next to the contract names)
state_files() { tree "$R" >"$T/sf.tree"; added_paths "$T/orig.tree" "$T/sf.tree" | grep -E '^\./boot/extlinux/' | grep -Ev "$LEFTOVER_RE" || true; }
# with_cand_hash FILE: the candidate override expects FILE's hash for the next runs
with_cand_hash() { VAL[CAND]=$(sha "$1"); }

# ---------------------------------------------------------------- 0. static / usage
check "bash -n stage_dla_candidate.sh and this test" bash -c "bash -n '$STAGER' && bash -n '$0'"
check "the three pinned SHA-256 values are in the script" bash -c "grep -q '$PIN_CAND' '$STAGER' && grep -q '$PIN_BASE' '$STAGER' && grep -q '$PIN_KERN' '$STAGER'"
no_forbidden_cmds() { ! grep -v '^[[:space:]]*#' "$STAGER" | grep -En '(^|[;&|(]|[$][(])[[:space:]]*(sudo[[:space:]]+)?(insmod|modprobe|depmod|rmmod|reboot|shutdown|kexec|nvbootctrl|set_default_label\.sh|systemctl)([[:space:]]|$)'; }
check "the script refuses --root as root and --root / (guards present in the text)" bash -c "grep -Eq 'EUID != 0\)\) \|\| die' '$STAGER' && grep -Eq 'R != /' '$STAGER'"
check "the hash overrides die on the real root, they are never ignored (guard present in the text)" bash -c "grep -Eq '\(\(FIXTURE\)\) \|\| die' '$STAGER'"
check "the script runs no boot / module / DEFAULT command (command position, comments skipped)" no_forbidden_cmds
fresh usage
check_fail "no argument: usage, non-zero" bash "$STAGER"
check_fail "unknown command refused" bash "$STAGER" frobnicate --root "$R"
expect_refused "stage without --candidate refused" 'candidate' S stage
expect_refused "stage with a missing candidate file refused" 'candidate|exist|such|not found' S stage --candidate "$T/nope.dtb"
: >"$T/empty.dtb"
expect_refused "stage with an empty candidate refused" 'candidate|empty|hash|sha|dtb' S stage --candidate "$T/empty.dtb"
expect_refused "stage with a directory as candidate refused" 'candidate|regular|file' S stage --candidate "$T"
expect_refused "status with a nonexistent --root refused" '' bash "$STAGER" status --root "$T/no/such/root"
expect_unchanged "status on a clean fixture writes nothing" S status
status_is 0 'not staged' "  exit 0, 'state: not staged'"
expect_refused "status --dry-run refused" 'dry-run|confirm|status' S status --dry-run
expect_refused "remove --candidate refused" 'candidate' S remove --candidate "$CAND"

# ---------------------------------------------------------------- 1. real root can never be reached through the fixture switch
if [[ -e /boot/extlinux/extlinux.conf || -e /boot/omarchy ]]; then
  skip "real-root checks: this host has /boot/extlinux or /boot/omarchy (board-like); not aiming a stager at the real / here"
else
  fresh realroot
  ln -s / "$T/rootlink"
  RS() { local -a e=(); mapfile -t e < <(ovr_args); env HOME="$T/home" LC_ALL=C "${e[@]}" bash "$STAGER" "$@"; }   # RS ARGS...: no --root added, overrides set
  check_fail "real root (no --root), no --confirm, overrides set: stage refused" RS stage --candidate "$CAND"
  out_has 'root|confirm' && ok "  refused (unprivileged: run-as-root / --confirm come first)" || { bad "  no reason given"; tailout 4; }
  check_fail "real root (no --root), no --confirm, overrides set: remove refused" RS remove
  out_has 'root|confirm' && ok "  refused (unprivileged: run-as-root / --confirm come first)" || { bad "  no reason given"; tailout 4; }
  check_fail "real root (no --root), --dry-run, overrides set, unprivileged: stage refused" RS stage --candidate "$CAND" --dry-run
  check_fail "real root with --confirm AND overrides: refused (overrides are fixture-only; pinned hashes decide)" RS stage --candidate "$CAND" --confirm
  out_has 'override|fixture|root|sha|hash|pinned' && ok "  says why" || { bad "  no reason given"; tailout 4; }
  check_fail "real root with --confirm AND overrides: remove refused" RS remove --confirm
  for rt in / // /. "$T/rootlink" "$T/rootlink/" "$T/rootlink/./"; do
    lbl=${rt/#$T/\$T}
    check_fail "--root '$lbl' (= real /) + overrides + --confirm: stage refused" RS stage --candidate "$CAND" --root "$rt" --confirm
    check_fail "--root '$lbl' (= real /) + overrides, no --confirm: stage refused" RS stage --candidate "$CAND" --root "$rt"
    check_fail "--root '$lbl' (= real /) + overrides + --confirm: remove refused" RS remove --root "$rt" --confirm
  done
  [[ ! -e /boot/omarchy/dla-xavier3 && ! -e /boot/extlinux/extlinux.conf.xavier-dla-stage ]] && ok "no real-board path was created" || bad "a real /boot path appeared"
  unset -f RS
fi

# ---------------------------------------------------------------- 2. pins enforced, overrides per hash
fresh pins
expect_refused "fixture without any override: the pinned board hashes refuse it" 'sha|hash|pinned|mismatch|expected' N stage --candidate "$CAND"
for which in "${KEYS[@]}"; do
  fresh "pin$which"; unset "VAL[$which]"
  expect_refused "overrides for the other three hashes only, $which stays pinned: refused" 'sha|hash|pinned|mismatch|expected' S stage --candidate "$CAND"
done
fresh zero; VAL[CAND]=$(printf '0%.0s' {1..64})
expect_refused "override = zeros (candidate does not match): refused" 'sha|hash|candidate|mismatch|expected' S stage --candidate "$CAND"
for bad_value in "${EXP[CAND]:0:63}" "${EXP[CAND]:0:63}g" "${EXP[CAND]}00" "not-a-hash" ""; do
  VAL[CAND]=$bad_value
  expect_refused "malformed candidate override '${bad_value:0:20}' refused" '' S stage --candidate "$CAND"
done
for which in BASE KERN FW; do
  VAL=(); ovr_all; VAL[$which]=$(printf '0%.0s' {1..64})
  expect_refused "override for $which = zeros: refused" 'sha|hash|mismatch|expected|baseline|kernel|firmware' S stage --candidate "$CAND"
done
ovr_all

# ---------------------------------------------------------------- 3. successful stage
fresh ok
ok_stage() { S stage --candidate "$CAND"; }
check "stage into the fixture (no --confirm needed for a fixture root)" ok_stage
status_is 0 'staged' "  status: 'state: staged', exit 0"
check "  staged Image is byte-identical to the deployed xavier3 Image" cmp "$R$STAGEDIR/Image-$KREL" "$T/assets/Image"
check "  staged DTB is byte-identical to the candidate" cmp "$R$STAGEDIR/tegra194-p2972-0000.dtb" "$CAND"
check "  the L4 files are untouched (same Image, same baseline DTB)" bash -c "cmp '$R$L4DIR/Image-$KREL' '$T/assets/Image' && cmp '$R$L4DIR/tegra194-p2972-0000.dtb' '$T/assets/baseline.dtb'"
tree "$R" >"$T/staged.tree"; cp "$(EXTL)" "$T/staged.conf"
check "  DEFAULT arch-mainline-L4 and TIMEOUT 30 untouched, once each" bash -c "grep -qx 'DEFAULT arch-mainline-L4' '$T/staged.conf' && grep -qx 'TIMEOUT 30' '$T/staged.conf' && [[ \$(grep -c '^DEFAULT ' '$T/staged.conf') -eq 1 && \$(grep -c '^TIMEOUT ' '$T/staged.conf') -eq 1 ]]"
check "  only additions: no line of the old file changed or went away" bash -c "! diff '$T/orig.conf' '$T/staged.conf' | grep -q '^<'"
check "  exactly one new LABEL: $L5" bash -c "[[ \$(grep -c '^LABEL ' '$T/staged.conf') -eq \$(( \$(grep -c '^LABEL ' '$T/orig.conf') + 1 )) ]] && grep -qx 'LABEL $L5' '$T/staged.conf'"
check "  managed markers around the L5 block" bash -c "grep -q '^$L5_BEGIN' '$T/staged.conf' && grep -q '^$L5_END' '$T/staged.conf'"
l5b=$(block_of xavier-arch-mainline-L5 "$T/staged.conf")
[[ $l5b == *"LINUX $STAGEDIR/Image-$KREL"* && $l5b == *"FDT $STAGEDIR/tegra194-p2972-0000.dtb"* && $l5b != *INITRD* ]] \
  && ok "  L5 LINUX/FDT point at the stage dir, no INITRD" || { bad "  L5 LINUX/FDT/INITRD wrong"; printf '%s\n' "$l5b" | sed 's/^/     | /'; }
[[ -n $(append_of arch-mainline-L4 "$T/staged.conf") && $(append_of "$L5" "$T/staged.conf") == "$(append_of arch-mainline-L4 "$T/staged.conf")" ]] \
  && ok "  L5 APPEND is identical to L4's (cmdline preserved, extra arg included)" || bad "  L5 APPEND differs from L4's"
[[ -n $(block_of xavier-arch-mainline-L4 "$T/orig.conf") && $(block_of xavier-arch-mainline-L4 "$T/staged.conf") == "$(block_of xavier-arch-mainline-L4 "$T/orig.conf")" ]] \
  && ok "  the L4 block is byte-identical" || bad "  the L4 block changed"
[[ $(block_of xavier-arch-mainline-prev-L4 "$T/staged.conf") == "$(block_of xavier-arch-mainline-prev-L4 "$T/orig.conf")" && $(block_of xavier-arch-usb "$T/staged.conf") == "$(block_of xavier-arch-usb "$T/orig.conf")" ]] \
  && ok "  the L4-prev and USB blocks are byte-identical" || bad "  another label block changed"
check "  L5 is not the DEFAULT and is the last label" bash -c "! grep -qx 'DEFAULT $L5' '$T/staged.conf' && [[ \$(awk '\$1==\"LABEL\"{n=\$2} END{print n}' '$T/staged.conf') == $L5 ]]"
check "  nothing pre-existing lost or changed (unrelated data preserved)" untouched_data
check "  label implies complete files" label_implies_files
added_now=$(added_paths "$T/orig.tree" "$T/staged.tree")
check "  no module / modules-load / modprobe / lib/modules / initrd artefact was created" bash -c "! grep -Ei '\\.ko|modules-load|modprobe|lib/modules|initramfs|initrd|etc/modules' <<<'$added_now'"
check "  new files only under boot/extlinux (backups + state) and the stage dir" bash -c "! grep -Ev '^\./boot/extlinux/|^\./boot/omarchy/dla-xavier3' <<<'$added_now'"
check "  state file records ownership: $STATEREL" test -f "$R/$STATEREL"
pre_copy_kept() { local f; for f in "$R"/boot/extlinux/extlinux.conf.*; do [[ $f == *xavier-prev-* || $f == *xavier-orig ]] || { cmp -s "$f" "$T/orig.conf" && return 0; }; done; return 1; }
check "  the exact previous extlinux is kept next to the state" pre_copy_kept
no_lock() { ! ls "$R"/boot/extlinux/*.lock >/dev/null 2>&1; }
check "  no lock file left behind" no_lock
check "  the firmware and its symlink were not touched" bash -c "cmp '$R/$FWREL' '$T/assets/fw.bin' && [[ \$(readlink '$R/$FWLINK') == ../../nvhost_nvdla010.fw ]]"

# ---------------------------------------------------------------- 4. idempotent, dry run
S stage --candidate "$CAND" >"$T/last.out" 2>&1 && ok "stage again: success" || { bad "stage again failed"; tailout; }
out_has 'already staged' && ok "  says 'already staged'" || { bad "  does not say 'already staged'"; tailout 4; }
tree_same "$T/staged.tree" >"$T/last.out" 2>&1 && ok "  the tree is byte-identical to after the first stage (no new backup either)" || { bad "  a repeat stage changed the tree"; tailout 8; }
expect_unchanged "stage --dry-run on the staged tree: success, no change" S stage --candidate "$CAND" --dry-run
expect_unchanged "remove --dry-run on the staged tree: success, no change" S remove --dry-run
status_is 0 'staged' "status after the repeat and the dry runs: still staged"
VAL[CAND]=$(sha "$T/assets/baseline.dtb")
expect_refused "stage again with another candidate while staged: refused, staged state untouched" 'staged|sha|hash|candidate|mismatch|expected|differ' S stage --candidate "$T/assets/baseline.dtb"
ovr_all

# ---------------------------------------------------------------- 5. exact rollback
check "remove" S remove
check "  extlinux.conf is byte-identical to before stage" cmp "$(EXTL)" "$T/orig.conf"
check "  the stage dir is gone" test ! -e "$R$STAGEDIR"
check "  nothing pre-existing lost or changed" untouched_data
check "  nothing left but apply's backups (state files, lock, copies are gone)" no_leftover
check "  the L4 files are untouched" bash -c "cmp '$R$L4DIR/Image-$KREL' '$T/assets/Image' && cmp '$R$L4DIR/tegra194-p2972-0000.dtb' '$T/assets/baseline.dtb'"
status_is 0 'not staged' "  status: not staged again"
tree "$R" >"$T/pre.tree"
S remove >"$T/last.out" 2>&1 && ok "remove again: success" || { bad "remove again failed"; tailout; }
out_has 'nothing to remove' && ok "  says 'nothing to remove'" || { bad "  does not say 'nothing to remove'"; tailout 4; }
tree_same "$T/pre.tree" >"$T/last.out" 2>&1 && ok "  the tree did not change" || { bad "  a repeat remove changed the tree"; tailout 8; }
expect_unchanged "stage --dry-run on a clean tree: success, nothing written" S stage --candidate "$CAND" --dry-run
for cyc in 1 2; do
  if S stage --candidate "$CAND" >"$T/last.out" 2>&1 && S remove >>"$T/last.out" 2>&1 && conf_is "$T/orig.conf" && no_leftover >>"$T/last.out" 2>&1 && untouched_data >>"$T/last.out" 2>&1; then
    ok "stage/remove cycle $cyc: extlinux byte-identical, nothing left"
  else bad "stage/remove cycle $cyc"; tailout; fi
done
# the EXTLINUX environment (apply_extlinux_label.sh's knob) must not redirect the stager: only <root>/boot/extlinux/extlinux.conf counts
printf 'TIMEOUT 99\nDEFAULT elsewhere\n' >"$T/bogus.conf"; cp "$T/bogus.conf" "$T/bogus.ref"
mapfile -t _e < <(ovr_args)
if env HOME="$T/home" LC_ALL=C EXTLINUX="$T/bogus.conf" "${_e[@]}" bash "$STAGER" stage --candidate "$CAND" --root "$R" >"$T/last.out" 2>&1 && cmp -s "$T/bogus.conf" "$T/bogus.ref" && has_l5; then
  ok "EXTLINUX environment ignored: the fixture's own extlinux.conf was staged, the bogus one untouched"
else bad "EXTLINUX environment was honoured or stage failed"; tailout; fi
S remove >/dev/null 2>&1 || true

# A same-second backup must not overwrite a pre-existing recovery copy.
fresh backup-collision
mkdir -p "$T/fake-bin"
printf '#!/bin/sh\nprintf "20261120T000000Z\\n"\n' >"$T/fake-bin/date"
chmod 755 "$T/fake-bin/date"
backup="$(EXTL).xavier-prev-20261120T000000Z"
printf 'preserve-existing-backup\n' >"$backup"
if PATH="$T/fake-bin:$PATH" bash "$APPLY" add --target mainline-l5 --partuuid "$PU" --kdir "$STAGEDIR" --krel "$KREL" --extlinux "$(EXTL)" >"$T/last.out" 2>&1 &&
   [[ $(cat "$backup") == preserve-existing-backup && -f $backup.1 ]]; then
  ok "same-second label backup preserves the earlier recovery file"
else
  bad "same-second label backup overwrote or failed to preserve recovery data"; tailout
fi

# ---------------------------------------------------------------- 6. conflicts refused (one mutation per fixture; tree unchanged)
fresh c1; xedit sed 's/^DEFAULT .*/DEFAULT primary/'; resnap
expect_refused "DEFAULT primary (not arch-mainline-L4): refused" 'DEFAULT' S stage --candidate "$CAND"
expect_refused "  also as a dry run (same checks, no writes)" 'DEFAULT' S stage --candidate "$CAND" --dry-run
fresh c2; xedit sed 's/^DEFAULT .*/DEFAULT arch-mainline-L4-prev/'; resnap
expect_refused "DEFAULT arch-mainline-L4-prev: refused" 'DEFAULT' S stage --candidate "$CAND"
fresh c3; xedit sed 's/^DEFAULT .*/DEFAULT arch-usb/'; resnap
expect_refused "DEFAULT arch-usb: refused" 'DEFAULT' S stage --candidate "$CAND"
fresh c4; xedit sed "s/^DEFAULT .*/DEFAULT $L5/"; printf '\nLABEL %s\n      LINUX /boot/Image\n' "$L5" >>"$(EXTL)"; resnap
expect_refused "DEFAULT is already arch-mainline-L5: refused" 'DEFAULT|label|L5' S stage --candidate "$CAND"
fresh c5; xedit sed '/^DEFAULT /d'; resnap
expect_refused "no DEFAULT line: refused" 'DEFAULT' S stage --candidate "$CAND"
fresh c6; printf 'DEFAULT arch-mainline-L4\n' >>"$(EXTL)"; resnap
expect_refused "two DEFAULT lines: refused" 'DEFAULT' S stage --candidate "$CAND"
fresh c7; xedit sed 's/^DEFAULT .*/DEFAULT arch-mainline-L9/'; resnap
expect_refused "DEFAULT names a label that does not exist: refused" 'DEFAULT|label' S stage --candidate "$CAND"
fresh c8; xedit sed 's/^TIMEOUT 30$/TIMEOUT 0/'; resnap
expect_refused "TIMEOUT 0 (no menu, no way to the rescue entry): refused" 'TIMEOUT' S stage --candidate "$CAND"
fresh c9; xedit sed 's/^TIMEOUT 30$/TIMEOUT 31/'; resnap
expect_refused "TIMEOUT 31 (not 30): refused" 'TIMEOUT' S stage --candidate "$CAND"
fresh c10; xedit sed 's/^TIMEOUT 30$/TIMEOUT 300/'; resnap
expect_refused "TIMEOUT 300: refused" 'TIMEOUT' S stage --candidate "$CAND"
fresh c11; xedit sed '/^TIMEOUT /d'; resnap
expect_refused "no TIMEOUT line: refused" 'TIMEOUT' S stage --candidate "$CAND"
fresh c12; printf 'TIMEOUT 30\n' >>"$(EXTL)"; resnap
expect_refused "two TIMEOUT lines: refused" 'TIMEOUT' S stage --candidate "$CAND"
fresh c13; xedit awk '{printf "%s\r\n", $0}'; resnap
expect_refused "CRLF line endings in extlinux.conf: refused" 'CR|carriage|line ending|crlf|DEFAULT|extlinux' S stage --candidate "$CAND"
fresh c14; printf '\nLABEL %s\n      MENU LABEL somebody else\n      LINUX /boot/Image\n' "$L5" >>"$(EXTL)"; resnap
expect_refused "a hand-written LABEL $L5 already exists: refused" "label|$L5|exist" S stage --candidate "$CAND"
fresh c15; bash "$APPLY" add --target mainline-l5 --kdir /boot/omarchy/other --krel "$KREL" --partuuid "$PU" --extlinux "$(EXTL)" >/dev/null; resnap
expect_refused "a foreign managed $L5 block (other kdir, no state of ours): refused" "label|$L5|exist|own|managed" S stage --candidate "$CAND"
for suffix in .pre-extlinux .pre-extlinux.new .new; do
  fresh "state-${suffix//./-}"
  printf 'unowned data\n' >"$R/$STATEREL$suffix"
  resnap
  expect_refused "unowned $suffix state path is not overwritten" 'state|exists|overwrite' S stage --candidate "$CAND"
done
fresh c16; mkdir -p "$R$STAGEDIR"; cp "$T/assets/Image" "$R$STAGEDIR/Image-$KREL"; cp "$CAND" "$R$STAGEDIR/tegra194-p2972-0000.dtb"; resnap
expect_refused "stage dir pre-exists with IDENTICAL files but no ownership state: refused" 'exist|own|state|dla-xavier3|unrelated' S stage --candidate "$CAND"
fresh c17; mkdir -p "$R$STAGEDIR"; printf 'precious\n' >"$R$STAGEDIR/user-notes.txt"; resnap
expect_refused "stage dir pre-exists with a foreign file: refused" 'exist|own|unrelated|dla-xavier3' S stage --candidate "$CAND"
[[ $(cat "$R$STAGEDIR/user-notes.txt") == precious ]] && ok "  the foreign file is intact" || bad "  the foreign file was touched"
fresh c18; printf 'a file\n' >"$R$STAGEDIR"; resnap
expect_refused "a regular file sits where the stage dir should be: refused" 'exist|own|dir|dla-xavier3' S stage --candidate "$CAND"
fresh c19; mkdir -p "$T/elsewhere"; ln -s "$T/elsewhere" "$R$STAGEDIR"; resnap
expect_refused "the stage dir is a symlink: refused" 'exist|own|link|dla-xavier3' S stage --candidate "$CAND"
[[ -z $(ls "$T/elsewhere") ]] && ok "  nothing was written through the symlink" || bad "  files appeared behind the symlink"
fresh c20
for i in 5 6 7 8 9 10; do printf '\nLABEL pad%s\n      LINUX /boot/Image\n' "$i" >>"$(EXTL)"; done; resnap
expect_refused "10 labels already (L4TLauncher honours 10; L5 would be the 11th): refused" 'label|10|ten|many' S stage --candidate "$CAND"
fresh c21
for i in 5 6 7 8 9; do printf '\nLABEL pad%s\n      LINUX /boot/Image\n' "$i" >>"$(EXTL)"; done; resnap
S stage --candidate "$CAND" >"$T/last.out" 2>&1 && ok "9 labels already: L5 is the 10th and still fits" || { bad "9 labels + L5 refused"; tailout; }
S remove >"$T/last.out" 2>&1 && conf_is "$T/orig.conf" && ok "  and rolls back exactly" || { bad "  rollback of the 10-label case"; tailout; }
fresh c22; rm "$R/boot/initrd"; resnap
expect_refused "rescue labels' initrd missing (the way back would be gone): refused" 'initrd|missing|exist|primary|usb|rescue' S stage --candidate "$CAND"
fresh c23; rm "$R$L4DIR/tegra194-p2972-0000.dtb"; resnap
expect_refused "deployed L4 DTB (baseline) missing: refused" 'baseline|dtb|missing|exist|L4' S stage --candidate "$CAND"
fresh c24; rm "$R$L4DIR/Image-$KREL"; resnap
expect_refused "deployed xavier3 Image missing: refused" 'kernel|image|missing|exist|L4' S stage --candidate "$CAND"
fresh c25; xedit awk -v p='# BEGIN xavier-arch-mainline-L4' -v e='# END xavier-arch-mainline-L4' 'index($0,p)==1{b=1;next} b&&index($0,e)==1{b=0;next} !b'; resnap
expect_refused "DEFAULT arch-mainline-L4 but the L4 label is gone: refused" 'DEFAULT|L4|label' S stage --candidate "$CAND"
fresh c26; xedit awk -v p='# BEGIN xavier-arch-mainline-L4 ' -v e='# END xavier-arch-mainline-L4' 'index($0,p)==1{b=1} b&&$1=="APPEND"{sub(/loglevel=7/,"loglevel=8")} index($0,e)==1{b=0} {print}'; resnap
expect_refused "L4 cmdline is not what apply renders for L5 (hand edit): refused" 'append|cmdline|L4|render|differ|mismatch' S stage --candidate "$CAND"
fresh c27; xedit awk -v p='# BEGIN xavier-arch-mainline-L4 ' -v e='# END xavier-arch-mainline-L4' 'index($0,p)==1{b=1} b{gsub(/xavier3/,"xavier2")} index($0,e)==1{b=0} {print}'; resnap
expect_refused "L4 LINUX/FDT point at another kernel dir than the deployed xavier3 one: refused" 'L4|LINUX|FDT|xavier3|kernel|mismatch|differ' S stage --candidate "$CAND"

# DLA module / autoload / firmware assumptions of the root
nvdla_case() { # nvdla_case NAME DESC 'SETUP' : SETUP runs (eval) inside the fresh fixture, $R is its root
  local n=$1 d=$2; fresh "$n"; eval "$3"; resnap
  expect_refused "$d: refused" 'nvdla|dla|module|autoload|modprobe|modules' S stage --candidate "$CAND"
}
nvdla_case m1 "an installed nvhost-nvdla.ko under usr/lib/modules" 'mkdir -p "$R/usr/lib/modules/$KREL/extra"; : >"$R/usr/lib/modules/$KREL/extra/nvhost-nvdla.ko"'
nvdla_case m2 "a compressed nvhost-nvdla.ko.zst under lib/modules" 'mkdir -p "$R/lib/modules/$KREL/updates"; : >"$R/lib/modules/$KREL/updates/nvhost-nvdla.ko.zst"'
nvdla_case m3 "modules.dep naming nvhost_nvdla" 'printf "extra/nvhost-nvdla.ko:\n" >>"$R/usr/lib/modules/$KREL/modules.dep"'
nvdla_case m4 "modules.alias naming nvdla" 'printf "alias of:N*T*Cnvidia,tegra194-nvdla nvhost_nvdla\n" >"$R/usr/lib/modules/$KREL/modules.alias"'
fresh m4-stock
mkdir -p "$R/usr/lib/modules/5.10.216-tegra"
printf 'nvidia/drivers/video/tegra/host/nvdla/nvhost-nvdla.ko\n' >"$R/usr/lib/modules/5.10.216-tegra/modules.builtin"
resnap
if S stage --candidate "$CAND" >"$T/last.out" 2>&1 && S remove >>"$T/last.out" 2>&1 && conf_is "$T/orig.conf"; then
  ok "DLA in the stock rescue kernel does not block xavier3 staging"
else
  bad "stock rescue kernel incorrectly blocks xavier3 staging"; tailout
fi
nvdla_case m5 "a modules-load.d entry for nvhost_nvdla" 'printf "nvhost_nvdla\n" >"$R/etc/modules-load.d/dla.conf"'
nvdla_case m6 "an /etc/modules entry for nvdla" 'printf "nvhost_nvdla\n" >"$R/etc/modules"'
nvdla_case m7 "a modprobe.d install line for nvdla" 'printf "install nvhost_nvdla /sbin/modprobe --ignore-install nvhost_nvdla\n" >"$R/etc/modprobe.d/dla.conf"'
fresh m8; printf '# keep DLA away\nblacklist nvhost_nvdla\n' >"$R/etc/modprobe.d/xavier-dla.conf"; resnap
S stage --candidate "$CAND" >"$T/last.out" 2>&1 && ok "a 'blacklist nvhost_nvdla' modprobe.d line is allowed" || { bad "blacklist line refused"; tailout; }
S remove >"$T/last.out" 2>&1 && conf_is "$T/orig.conf" && no_leftover >/dev/null && ok "  and the blacklist file survives the rollback" || { bad "  rollback with a blacklist file"; tailout; }
fresh f1; rm "$R/$FWREL"; resnap
expect_refused "firmware nvhost_nvdla010.fw missing: refused" 'firmware|nvdla010|missing|exist' S stage --candidate "$CAND"
fresh f2; printf 'tampered\n' >"$R/$FWREL"; resnap
expect_refused "firmware with another hash: refused" 'firmware|nvdla010|sha|hash|mismatch|expected' S stage --candidate "$CAND"
fresh f3; rm "$R/$FWLINK"; resnap
expect_refused "firmware symlink nvidia/tegra194/nvdla.bin missing: refused" 'firmware|nvdla.bin|link|missing|exist' S stage --candidate "$CAND"
fresh f4; rm "$R/$FWLINK"; cp "$R/$FWREL" "$R/$FWLINK"; resnap
expect_refused "nvdla.bin is a regular file, not a symlink: refused" 'firmware|nvdla.bin|link' S stage --candidate "$CAND"
fresh f5; rm "$R/$FWLINK"; printf 'other\n' >"$R/usr/lib/firmware/other.fw"; ln -s ../../other.fw "$R/$FWLINK"; resnap
expect_refused "nvdla.bin points at another file: refused" 'firmware|nvdla.bin|link|target|nvdla010' S stage --candidate "$CAND"

# ---------------------------------------------------------------- 7. wrong hashes and invalid candidates
fresh h1; cp "$CAND" "$T/cand2.dtb"; flip "$T/cand2.dtb"
expect_refused "candidate DTB with one flipped byte (override = pinned good one): refused" 'sha|hash|candidate|mismatch|expected' S stage --candidate "$T/cand2.dtb"
fresh h2; flip "$R$L4DIR/tegra194-p2972-0000.dtb"; resnap
expect_refused "deployed L4 DTB (baseline) with one flipped byte: refused" 'sha|hash|baseline|mismatch|expected' S stage --candidate "$CAND"
fresh h3; flip "$R$L4DIR/Image-$KREL"; resnap
expect_refused "deployed xavier3 Image with one flipped byte: refused" 'sha|hash|kernel|image|mismatch|expected' S stage --candidate "$CAND"
fresh h4
expect_refused "baseline DTB offered as the candidate: refused" 'sha|hash|candidate|mismatch|expected' S stage --candidate "$T/assets/baseline.dtb"
# a candidate that matches its (overridden) hash but is not a usable DTB
head -c 100 "$CAND" >"$T/cand-short.dtb"; with_cand_hash "$T/cand-short.dtb"
expect_refused "candidate shorter than its own totalsize (truncated copy), hash matches: refused" 'dtb|totalsize|truncat|short|size|invalid' S stage --candidate "$T/cand-short.dtb"
cp "$CAND" "$T/cand-magic.dtb"; printf '\x00' | dd of="$T/cand-magic.dtb" bs=1 seek=0 conv=notrunc 2>/dev/null; with_cand_hash "$T/cand-magic.dtb"
expect_refused "candidate without the flattened-tree magic, hash matches: refused" 'dtb|magic|flattened|invalid' S stage --candidate "$T/cand-magic.dtb"
mk_dtb "$T/cand-nofree.dtb" nofree 65536 65500; with_cand_hash "$T/cand-nofree.dtb"
expect_refused "candidate without 32 KiB free inside totalsize (unpadded), hash matches: refused" 'free|padded|dtb|space|32|invalid' S stage --candidate "$T/cand-nofree.dtb"
ovr_all
fresh h5; ln -s "$CAND" "$T/candlink.dtb"
S stage --candidate "$T/candlink.dtb" >"$T/last.out" 2>&1 && { tree "$R" >"$T/now.tree"; ok "candidate given as a symlink to the right file: handled (accepted after hashing the real content)"; S remove >/dev/null 2>&1 || true; } \
  || { tree_same "$T/orig.tree" >/dev/null 2>&1 && ok "candidate given as a symlink: refused, tree unchanged" || bad "candidate symlink refused but the tree changed"; }
fresh h6; S stage --candidate "$CAND" >"$T/last.out" 2>&1 || { bad "setup: stage failed in fixture h6"; tailout; }
expect_refused "staged tree + flipped candidate: refused" 'sha|hash|candidate|mismatch|expected|staged' S stage --candidate "$T/cand2.dtb"
S remove >/dev/null 2>&1 && conf_is "$T/orig.conf" && ok "  and the staged state still rolls back exactly" || bad "  rollback after a refused re-stage failed"

# ---------------------------------------------------------------- 8. remove refuses altered extlinux, foreign files, altered payload, bad state
staged() { fresh "$1"; S stage --candidate "$CAND" >"$T/last.out" 2>&1 || { bad "setup: stage failed in fixture $1"; tailout; return 1; }
  cp "$(EXTL)" "$T/staged.conf"; cp "$R$STAGEDIR/tegra194-p2972-0000.dtb" "$T/staged.dtb"; cp "$R$STAGEDIR/Image-$KREL" "$T/staged.Image"
  mkdir -p "$T/staged.state"; rm -f "$T/staged.state"/*; local f; for f in $(state_files); do cp "$R/$f" "$T/staged.state/$(basename "$f")"; done; }
rollback_after() { # DESC: after the tampering was undone, remove must work and restore the original exactly
  if S remove >"$T/last.out" 2>&1 && conf_is "$T/orig.conf" && [[ ! -e $R$STAGEDIR ]] && no_leftover >>"$T/last.out" 2>&1 && untouched_data >>"$T/last.out" 2>&1; then ok "  $1: after undoing it, remove rolls back exactly"
  else bad "  $1: remove did not roll back exactly after the tampering was undone"; tailout; fi
}
undo_conf() { cp "$T/staged.conf" "$(EXTL)"; }
restore_state() { local f; for f in "$T/staged.state"/*; do cp "$f" "$R/boot/extlinux/$(basename "$f")"; done; }
tamper_status() { # DESC: status reports the problem and exits 1
  local rc=0; S status >"$T/last.out" 2>&1 || rc=$?
  if ((rc == 1)) && grep -Eq '^state: (INCOMPLETE|DRIFT|UNOWNED)' "$T/last.out"; then ok "  $1: status exits 1 with INCOMPLETE|DRIFT|UNOWNED"; else bad "  $1: status (exit $rc) does not report the problem"; tailout 4; fi
}
staged r1 && { echo '# edited by hand' >>"$(EXTL)"
  expect_refused "extlinux altered outside the block (comment appended): remove refused" "$ERR_RE" S remove
  has_l5 && [[ -d $R$STAGEDIR ]] && ok "  the block and the files are still there" || bad "  remove destroyed something while refusing"
  tamper_status "appended comment"; undo_conf; rollback_after "appended comment"; }
staged r2 && { xedit awk -v p="$L5_BEGIN" -v e="$L5_END" 'index($0,p)==1{b=1} b&&$1=="APPEND"{sub(/loglevel=7/,"loglevel=8")} index($0,e)==1{b=0} {print}'
  expect_refused "L5 block edited inside (APPEND changed): remove refused" "$ERR_RE|block" S remove
  tamper_status "edited block"; undo_conf; rollback_after "edited block"; }
staged r3 && { xedit sed 's/^TIMEOUT 30$/TIMEOUT 40/'
  expect_refused "TIMEOUT changed after stage: remove refused" "$ERR_RE|TIMEOUT" S remove
  tamper_status "changed TIMEOUT"; undo_conf; rollback_after "changed TIMEOUT"; }
staged r4 && { xedit sed 's/^DEFAULT .*/DEFAULT primary/'
  expect_refused "DEFAULT changed after stage: remove refused" "$ERR_RE|DEFAULT" S remove
  tamper_status "changed DEFAULT"; undo_conf; rollback_after "changed DEFAULT"; }
staged r5 && { printf '\nLABEL later\n      LINUX /boot/Image\n' >>"$(EXTL)"
  expect_refused "another label added after stage (concurrent change): remove refused" "$ERR_RE|label" S remove
  tamper_status "extra label"; undo_conf; rollback_after "extra label"; }
staged r6 && { xedit awk -v p="$L5_BEGIN" -v e="$L5_END" 'index($0,p)==1{b=1;next} b&&index($0,e)==1{b=0;next} !b'
  expect_refused "L5 block deleted by hand, files and state left: remove refused" "$ERR_RE|block" S remove
  tamper_status "deleted block"; undo_conf; rollback_after "deleted block"; }
staged r7 && { printf 'precious\n' >"$R$STAGEDIR/user-notes.txt"
  expect_refused "foreign file inside the stage dir: remove refused" 'unknown|foreign|unexpected|extra|not (ours|owned)|own|dla-xavier3' S remove
  [[ $(cat "$R$STAGEDIR/user-notes.txt") == precious ]] && has_l5 && ok "  the foreign file and the block are intact" || bad "  the foreign file or the block was touched"
  tamper_status "foreign file"; rm "$R$STAGEDIR/user-notes.txt"; rollback_after "foreign file"; }
staged r8 && { flip "$R$STAGEDIR/tegra194-p2972-0000.dtb"
  expect_refused "staged DTB modified after stage: remove refused" 'sha|hash|changed|modified|differ|own|checksum|dtb|drift' S remove
  tamper_status "modified DTB"; cp "$T/staged.dtb" "$R$STAGEDIR/tegra194-p2972-0000.dtb"; rollback_after "modified DTB"; }
staged r9 && { flip "$R$STAGEDIR/Image-$KREL"
  expect_refused "staged Image modified after stage: remove refused" 'sha|hash|changed|modified|differ|own|checksum|image|drift' S remove
  tamper_status "modified Image"; cp "$T/staged.Image" "$R$STAGEDIR/Image-$KREL"; rollback_after "modified Image"; }
staged r10 && { rm "$R$STAGEDIR/tegra194-p2972-0000.dtb"; ln -s "$CAND" "$R$STAGEDIR/tegra194-p2972-0000.dtb"
  expect_refused "staged DTB replaced by a symlink: remove refused (never follows it)" 'link|sha|hash|changed|modified|differ|own|checksum|dtb|regular|drift' S remove
  [[ -f $CAND ]] && ok "  the file behind the symlink is intact" || bad "  the symlink target is gone"
  tamper_status "symlinked DTB"; rm "$R$STAGEDIR/tegra194-p2972-0000.dtb"; cp "$T/staged.dtb" "$R$STAGEDIR/tegra194-p2972-0000.dtb"; rollback_after "symlinked DTB"; }
staged r11 && { mkdir "$R$STAGEDIR/subdir"
  expect_refused "foreign sub-directory inside the stage dir: remove refused" 'unknown|foreign|unexpected|extra|own|dla-xavier3' S remove
  tamper_status "foreign sub-directory"; rmdir "$R$STAGEDIR/subdir"; rollback_after "foreign sub-directory"; }
staged r12 && { rm "$R$STAGEDIR/Image-$KREL"
  tamper_status "deleted Image"
  rollback_after "staged Image deleted (nothing foreign: remove just deletes what is left, extlinux verified by hash)"; }
# state tampering: the recorded state is what makes ownership provable
PRESTATEREL=$STATEREL.pre-extlinux
staged r13 && { printf 'junk without equals\n' >>"$R/$STATEREL"
  expect_refused "state file with a garbage line: remove refused" 'corrupt|state' S remove
  expect_refused "  stage refused too" 'corrupt|state|did not finish' S stage --candidate "$CAND"
  cp "$T/staged.state/$(basename "$STATEREL")" "$R/$STATEREL"; rollback_after "garbage state line"; }
staged r14 && { printf 'bogus_key=1\n' >>"$R/$STATEREL"
  expect_refused "state file with an unknown key: remove refused" 'unknown key|state' S remove
  cp "$T/staged.state/$(basename "$STATEREL")" "$R/$STATEREL"; rollback_after "unknown state key"; }
staged r15 && { printf '# x\n' >>"$R/$PRESTATEREL"
  expect_refused "saved pre-stage extlinux copy altered: remove refused" 'saved original|changed|state' S remove
  tamper_status "altered saved copy"; cp "$T/staged.state/$(basename "$PRESTATEREL")" "$R/$PRESTATEREL"; rollback_after "altered saved copy"; }
staged r16 && { rm "$R/$STATEREL" "$R/$PRESTATEREL"
  expect_refused "all state deleted, block and payload left: remove refused (nothing proves they are ours)" 'state|not ours|own' S remove
  tamper_status "deleted state"
  expect_refused "  a new stage is refused too (does not adopt the leftovers)" 'exist|own|state|label|dla' S stage --candidate "$CAND"
  restore_state; rollback_after "deleted state"; }
staged r19 && { rm "$R/$PRESTATEREL"
  tamper_status "deleted saved copy"
  rollback_after "deleted saved copy (the recorded hash is still reproduced by apply's own remove)"; }
# stale / concurrent lock
fresh l1; : >"$R/$LOCKREL"; resnap
expect_refused "a .lock file next to the state (another run, or a crash): stage refused, lock left alone" 'lock|running|concurrent|another' S stage --candidate "$CAND"
expect_refused "  remove refused too" 'lock|running|concurrent|another' S remove
staged l2 && { : >"$R/$LOCKREL"
  expect_refused "lock present on a staged tree: remove refused, nothing removed" 'lock|running|concurrent|another' S remove
  rm "$R/$LOCKREL"; rollback_after "lock"; }
# never staged: foreign things named like ours are left alone
fresh r17; mkdir -p "$R$STAGEDIR"; printf 'precious\n' >"$R$STAGEDIR/user-notes.txt"; resnap
tree "$R" >"$T/pre.tree"; S remove >"$T/last.out" 2>&1 || true
tree_same "$T/pre.tree" >/dev/null 2>&1 && ok "remove with nothing staged next to a foreign stage dir: the dir and extlinux are untouched" || bad "remove touched a foreign stage dir"
fresh r18; bash "$APPLY" add --target mainline-l5 --kdir /boot/omarchy/other --krel "$KREL" --partuuid "$PU" --extlinux "$(EXTL)" >/dev/null; resnap
tree "$R" >"$T/pre.tree"; S remove >"$T/last.out" 2>&1 || true
tree_same "$T/pre.tree" >/dev/null 2>&1 && ok "remove with a foreign managed $L5 block and no state: that block is untouched" || bad "remove touched a foreign $L5 block"

# ---------------------------------------------------------------- 9. partial failures: unwritable dirs (unprivileged, so permissions bite)
recover() { # whatever state a failed run left, the documented way out must end in a clean staged state
  chmod -R u+rwX "$R" 2>/dev/null || true
  S stage --candidate "$CAND" >"$T/last.out" 2>&1 || { S remove >>"$T/last.out" 2>&1 || true; S stage --candidate "$CAND" >>"$T/last.out" 2>&1; }
}
exact_after_recovery() { S remove >"$T/last.out" 2>&1 && conf_is "$T/orig.conf" && [[ ! -e $R$STAGEDIR ]] && no_leftover >>"$T/last.out" 2>&1 && untouched_data >>"$T/last.out" 2>&1; }
fresh p1; chmod 555 "$R/boot/extlinux"
S stage --candidate "$CAND" >"$T/last.out" 2>&1 && bad "stage with an unwritable boot/extlinux succeeded" || ok "stage with an unwritable boot/extlinux fails"
conf_is "$T/orig.conf" && ok "  extlinux.conf unchanged" || bad "  extlinux.conf changed by the failed stage"
has_l5 && bad "  $L5 label present after the failure" || ok "  no $L5 label"
untouched_data >"$T/last.out" 2>&1 && label_implies_files && ok "  pre-existing data intact" || { bad "  pre-existing data damaged"; tailout; }
chmod 755 "$R/boot/extlinux"
recover && ok "  recoverable: stage (after remove if needed) succeeds once writable again" || { bad "  could not recover"; tailout; }
exact_after_recovery && ok "  rollback after recovery is exact" || { bad "  rollback after recovery is not exact"; tailout; }
fresh p2; chmod 555 "$R/boot/omarchy"
S stage --candidate "$CAND" >"$T/last.out" 2>&1 && bad "stage with an unwritable boot/omarchy succeeded" || ok "stage with an unwritable boot/omarchy fails"
conf_is "$T/orig.conf" && ! has_l5 && ok "  extlinux.conf unchanged, no $L5 label" || bad "  extlinux.conf changed by the failed stage"
chmod 755 "$R/boot/omarchy"
untouched_data >"$T/last.out" 2>&1 && ok "  pre-existing data intact" || { bad "  pre-existing data damaged"; tailout; }
recover && ok "  recoverable" || { bad "  could not recover"; tailout; }
exact_after_recovery && ok "  rollback after recovery is exact" || { bad "  rollback after recovery is not exact"; tailout; }
staged p3 && { chmod 555 "$R/boot/extlinux"
  S remove >"$T/last.out" 2>&1 && bad "remove with an unwritable boot/extlinux succeeded" || ok "remove with an unwritable boot/extlinux fails"
  conf_is "$T/staged.conf" && ok "  extlinux.conf unchanged" || bad "  extlinux.conf changed by the failed remove"
  label_implies_files >"$T/last.out" 2>&1 && ok "  the label (still there) keeps its complete files: nothing deleted before the label was safe" || { bad "  label present without its files"; tailout 4; }
  chmod 755 "$R/boot/extlinux"; rollback_after "failed remove"; }
staged p4 && { chmod 555 "$R/boot/omarchy"
  S remove >"$T/last.out" 2>&1 && bad "remove with an unwritable boot/omarchy succeeded" || ok "remove with an unwritable boot/omarchy fails"
  label_implies_files >"$T/last.out" 2>&1 && ok "  no label without its files (the block went first or stayed with the files)" || { bad "  label left pointing at deleted files"; tailout 4; }
  chmod 755 "$R/boot/omarchy"
  if S remove >"$T/last.out" 2>&1 && conf_is "$T/orig.conf" && [[ ! -e $R$STAGEDIR ]] && no_leftover >>"$T/last.out" 2>&1 && untouched_data >>"$T/last.out" 2>&1; then ok "  a second remove, writable again, completes the rollback exactly"
  else bad "  second remove did not complete the rollback exactly"; tailout; fi; }

# ---- injected failures: a copy of the stager next to a wrapper around apply_extlinux_label.sh that fails, corrupts or SIGKILLs the stager at the write
mkdir -p "$T/stub"
cp "$STAGER" "$T/stub/stage_dla_candidate.sh"
export REAL_APPLY=$APPLY
cat >"$T/stub/apply_extlinux_label.sh" <<'EOF'
#!/usr/bin/env bash
# test wrapper: only the stager's write to the fixture's REAL extlinux.conf is sabotaged; its private dry runs (/dla-stage.*/) pass through
cmd=${1:-} ext= prev=
for a in "$@"; do if [[ $prev == --extlinux ]]; then ext=$a; fi; prev=$a; done
if [[ $ext != */dla-stage.*/* && -n ${STUB_MODE:-} ]]; then
  case "$cmd:$STUB_MODE" in
    add:fail-before | remove:fail-before) echo "stub apply: failing before the write" >&2; exit 1 ;;
    add:fail-after | remove:fail-after) bash "$REAL_APPLY" "$@" >/dev/null || exit 1; echo "stub apply: failing after the write" >&2; exit 1 ;;
    add:fail-garble) bash "$REAL_APPLY" "$@" >/dev/null || exit 1; printf '# garble\n' >>"$ext"; exit 1 ;;
    add:kill-parent) kill -9 "$PPID"; sleep 2; exit 1 ;;
  esac
fi
exec bash "$REAL_APPLY" "$@"
EOF
SS() { local m=$1; shift; STUB_MODE=$m STG=$T/stub/stage_dla_candidate.sh S "$@"; }   # SS MODE COMMAND ARGS...
expect_fail() { local d=$1 rc=0; shift; "$@" >"$T/last.out" 2>&1 || rc=$?; if ((rc != 0)); then ok "$d (exit $rc)"; else bad "$d (succeeded, must fail)"; tailout 4; fi; }
state_phase() { grep -q "^phase=$1\$" "$R/$STATEREL"; }

fresh i1
expect_fail "stage whose apply fails BEFORE writing extlinux (files already copied)" SS fail-before stage --candidate "$CAND"
out_has 'ROLLED BACK' && ok "  says ROLLED BACK" || { bad "  does not say ROLLED BACK"; tailout 6; }
tree_same "$T/orig.tree" >"$T/last.out" 2>&1 && ok "  the tree is byte-identical to before: copied files, state, saved copy and lock are gone" || { bad "  the failed stage left traces"; tailout 8; }
fresh i2
expect_fail "stage whose apply fails AFTER writing extlinux" SS fail-after stage --candidate "$CAND"
out_has 'AFTER the label was written' && ok "  says so, nothing reverted" || { bad "  message lacks 'AFTER the label was written'"; tailout 6; }
has_l5 && label_implies_files >"$T/last.out" 2>&1 && ok "  the label is there with its complete, correct files" || { bad "  label missing or files incomplete"; tailout 4; }
no_lock && state_phase staging && ok "  lock released, state retained with phase=staging" || bad "  lock or state wrong after the failure"
status_is 1 'INCOMPLETE' "  status: INCOMPLETE, exit 1"
expect_refused "  stage again refused (earlier run did not finish)" 'did not finish|status|remove' S stage --candidate "$CAND"
rollback_after "stage that failed after the write"
fresh i3
expect_fail "stage whose apply fails after writing AND corrupting extlinux" SS fail-garble stage --candidate "$CAND"
out_has 'neither the saved original|someone else|NOTHING touched' && ok "  says nothing was touched" || { bad "  message does not say nothing was touched"; tailout 6; }
[[ -f $R/$STATEREL && -f $R/$STATEREL.pre-extlinux ]] && ok "  state and saved original retained" || bad "  state or saved original lost"
expect_refused "  remove refused (extlinux is neither state)" "$ERR_RE|neither" S remove
expect_refused "  stage refused" 'did not finish|status|remove' S stage --candidate "$CAND"
cp "$R/$STATEREL.pre-extlinux" "$(EXTL)"
rollback_after "garbled extlinux restored by hand from the saved original"
fresh i4
expect_fail "stage SIGKILLed during the extlinux write (crash)" SS kill-parent stage --candidate "$CAND"
conf_is "$T/orig.conf" && [[ -e $R/$LOCKREL ]] && state_phase staging && ok "  extlinux unchanged, stale lock and phase=staging state left behind" || bad "  unexpected state after the crash"
status_is 1 'INCOMPLETE' "  status: INCOMPLETE, exit 1 (works with the stale lock)"
expect_refused "  stage refused while the lock exists" 'lock' S stage --candidate "$CAND"
expect_refused "  remove refused while the lock exists (never broken automatically)" 'lock' S remove
rm "$R/$LOCKREL"
expect_refused "  stage refused after the lock was removed by hand (phase=staging)" 'did not finish|status|remove' S stage --candidate "$CAND"
rollback_after "crash during stage"
staged i5 && { expect_fail "remove whose apply fails AFTER restoring extlinux" SS fail-after remove
  out_has 'did not finish|RETAINED' && ok "  says the state is retained" || { bad "  message lacks RETAINED"; tailout 4; }
  conf_is "$T/orig.conf" && state_phase removing && ok "  extlinux already the original, state phase=removing" || bad "  unexpected state after the failed remove"
  status_is 1 'INCOMPLETE' "  status: INCOMPLETE, exit 1"
  rollback_after "interrupted remove (second run finishes the cleanup)"; }
staged i6 && { expect_fail "remove whose apply fails BEFORE restoring extlinux" SS fail-before remove
  conf_is "$T/staged.conf" && label_implies_files >"$T/last.out" 2>&1 && state_phase removing && ok "  label and its files still there, state phase=removing" || bad "  unexpected state after the failed remove"
  rollback_after "interrupted remove (second run does it all)"; }

# ---------------------------------------------------------------- summary
printf '\n%d passed, %d failed, %d skipped\n' "$PASS" "$FAIL" "$SKIP"
((FAIL == 0))
