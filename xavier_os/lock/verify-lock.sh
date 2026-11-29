#!/usr/bin/env bash
# verify-lock.sh - check that the lock files are well-formed, complete, free of placeholders, still match the PKGBUILDs and recipes they
# describe, and (optionally) that caches and a rootfs match them. Prints one PASS/FAIL/WARN/INFO line per check; exit 1 on any FAIL.
# Why   : a lock that silently drifts from the PKGBUILDs/recipes is worse than none (ADR 0012). Read only: it never downloads or writes.
# Usage : verify-lock.sh [--cache DIR]... [--rootfs DIR] [--no-docker] [--strict]
#           --cache DIR   a directory that may hold downloaded inputs (repeatable); every present file must match its sha256
#                         (a missing file is INFO, or FAIL with --strict)
#           --rootfs DIR  a rootfs tree (root-readable var/lib/pacman/local): its `pacman -Q` must equal packages-base.lock (name + version)
#           --no-docker   skip the comparison of local docker image IDs with the observed ones in inputs.lock (WARN only anyway)
# Env   : none. Needs awk, bash; python3 for --rootfs; bash >= 4 for the PKGBUILD cross-check (else that check is WARN); docker optional.
# Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
xo=$(cd "$here/.." && pwd)
IN=$here/inputs.lock PK=$here/packages-base.lock AR=$here/artifacts.lock
caches=() rootfs= docker_chk=1 strict=0
while (($#)); do
  case $1 in
    --cache) caches+=("${2:?}"); shift ;;
    --rootfs) rootfs=${2:?}; shift ;;
    --no-docker) docker_chk=0 ;;
    --strict) strict=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "verify-lock: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done

fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }
warn() { echo "WARN  $*"; }
info() { echo "INFO  $*"; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

# ---- 1. files exist, have a gaps section, no placeholders ---------------------------------------------------------------------------
for f in "$IN" "$PK" "$AR"; do
  [[ -s $f ]] || { fail "missing or empty $(basename "$f")"; continue; }
  grep -qi '^# Gaps' "$f" && pass "$(basename "$f"): has a Gaps section" || fail "$(basename "$f"): no '# Gaps' section"
  if grep -vE '^#' "$f" | grep -qiE '(^|[^a-z])(TBD|TODO|FIXME|PLACEHOLDER|CHANGEME|XXX)([^a-z]|$)|0{64}'; then
    fail "$(basename "$f"): placeholder text or an all-zero hash"
  else pass "$(basename "$f"): no placeholders"; fi
done

# ---- 2. inputs.lock structure -------------------------------------------------------------------------------------------------------
if [[ -s $IN ]]; then
  bad=$(awk -F'\t' '!/^#/ && $1!="id" && NF>0 {
      if (NF != 12) { print "line " NR ": " NF " columns"; next }
      if ($4 !~ /^(sha256:[0-9a-f]{64}|git:[0-9a-f]{40}|docker:sha256:[0-9a-f]{64}|fingerprint:[0-9A-F]{64})$/) print "line " NR ": bad hash " $4
      if ($10 !~ /^(hashed|rev|observed|rolling)$/) print "line " NR ": bad pin " $10
      if ($8 !~ /^(yes|no)$/) print "line " NR ": bad redistributable " $8
      if ($11 !~ /^(fetch|fetch-nvidia|git|builder|docker|builder-private|repo)$/) print "line " NR ": bad where " $11
    }' "$IN")
  [[ -z $bad ]] && pass "inputs.lock: every row has 12 columns and valid hash/pin/redistributable/where" || { fail "inputs.lock structure:"; echo "$bad" | sed 's/^/        /'; }
  dup=$(awk -F'\t' '!/^#/ && $1!="id" && NF>0 {print $1}' "$IN" | sort | uniq -d)
  [[ -z $dup ]] && pass "inputs.lock: ids are unique" || fail "inputs.lock: duplicate ids: $dup"
  nv=$(awk -F'\t' '!/^#/ && $1!="id" && NF>0 && $8=="no" && $11!~/^(fetch-nvidia|builder-private|docker)$/ {print $1}' "$IN")
  [[ -z $nv ]] && pass "inputs.lock: every non-redistributable input is fetched from NVIDIA's CDN, kept on builder or a local image (no blob lives in git)" || fail "non-redistributable rows with an unexpected 'where': $nv"
  n=$(awk -F'\t' '!/^#/ && $1!="id" && NF>0' "$IN" | wc -l | tr -d ' ')
  info "inputs.lock: $n rows; pin classes: $(awk -F'\t' '!/^#/ && $1!="id" && NF>0 {c[$10]++} END{for(k in c) printf "%s=%d ", k, c[k]}' "$IN")"
fi

# ---- 3. PKGBUILD cross-check (generated block == derived) ---------------------------------------------------------------------------
if ((BASH_VERSINFO[0] >= 4)); then
  tmp=$(mktemp); trap 'rm -f "$tmp"' EXIT
  if bash "$here/gen-inputs.sh" >"$tmp" 2>/dev/null; then
    a=$(awk '/^# BEGIN generated:pkgbuild/{f=1;next} /^# END generated:pkgbuild/{f=0} f' "$IN" | awk -F'\t' 'BEGIN{OFS="\t"} {$5=""; print}')
    b=$(awk -F'\t' 'BEGIN{OFS="\t"} {$5=""; print}' "$tmp")
    [[ $a = "$b" ]] && pass "inputs.lock: generated:pkgbuild block equals what the PKGBUILDs say now" \
      || fail "inputs.lock: generated:pkgbuild block differs from the PKGBUILDs (run: make lock-inputs, review, commit)"
  else
    fail "gen-inputs.sh could not source the PKGBUILDs"
  fi
else
  warn "bash ${BASH_VERSION%%(*} < 4: PKGBUILD cross-check skipped (run on the Linux builder)"
fi

# ---- 4. recipe pins vs the lock -----------------------------------------------------------------------------------------------------
ve=$xo/kernel-mainline/versions.env
if [[ -r $ve ]]; then
  oot=$(sed -n 's/^: "\${OOT_REV:=\([0-9a-f]\{40\}\)}"$/\1/p' "$ve")
  fw=$(sed -n 's/^: "\${XUSB_FW_SHA256:=\([0-9a-f]\{64\}\)}"$/\1/p' "$ve")
  kv=$(sed -n 's/^: "\${DEFAULT_KVER:=\([0-9.]*\)}"$/\1/p' "$ve")
  [[ -n $oot ]] && grep -q "git:$oot" "$IN" && pass "versions.env OOT_REV $oot is in inputs.lock" || fail "versions.env OOT_REV ($oot) not in inputs.lock"
  [[ -n $fw ]] && grep -q "sha256:$fw" "$IN" && pass "versions.env XUSB_FW_SHA256 is in inputs.lock" || fail "versions.env XUSB_FW_SHA256 ($fw) not in inputs.lock"
  [[ -n $kv ]] && grep -q "^linux-$kv.tar.xz	" "$IN" && pass "versions.env DEFAULT_KVER $kv has a kernel tarball row" || fail "versions.env DEFAULT_KVER ($kv) has no linux-$kv.tar.xz row in inputs.lock"
fi
kf=$xo/kernel/fetch.sh
if [[ -r $kf ]]; then
  for h in $(grep -oE '[0-9a-f]{64}' "$kf" | sort -u); do
    grep -q "sha256:$h" "$IN" && pass "kernel/fetch.sh pin ${h:0:12}... is in inputs.lock" || fail "kernel/fetch.sh pin $h is not in inputs.lock"
  done
fi

# ---- 5. caches ------------------------------------------------------------------------------------------------------------------------
if ((${#caches[@]})); then
  ok=0 miss=0 wrong=0
  while IFS=$'\t' read -r id kind ver hash size url dest rest; do
    [[ $hash = sha256:* && $dest != - ]] || continue
    found=
    for c in "${caches[@]}"; do [[ -f $c/$dest ]] && { found=$c/$dest; break; }; done
    if [[ -z $found ]]; then miss=$((miss + 1)); continue; fi
    if [[ $(sha256 "$found") = "${hash#sha256:}" ]]; then ok=$((ok + 1)); else wrong=$((wrong + 1)); fail "cache file $found does not match inputs.lock ($id)"; fi
  done < <(awk -F'\t' '!/^#/ && $1!="id" && NF>0' "$IN")
  ((wrong)) || pass "cache: $ok present files match their sha256"
  if ((miss)); then ((strict)) && fail "cache: $miss locked files are not in the cache (make fetch)" || info "cache: $miss locked files not present (make fetch)"; fi
fi

# ---- 6. packages-base.lock -------------------------------------------------------------------------------------------------------------
if [[ -s $PK ]]; then
  bad=$(awk -F'\t' '!/^#/ && $1!="name" && NF>0 {
      if (NF != 8) { print "line " NR ": " NF " columns"; next }
      if ($3 != "xavier-os" && $5 !~ /^[0-9a-f]{64}$/) print "line " NR ": " $1 " has no sha256"
      if ($3 !~ /^(core|extra|xavier-os)$/) print "line " NR ": " $1 " repo " $3
    }' "$PK")
  [[ -z $bad ]] && pass "packages-base.lock: 8 columns, every ALARM package has a sha256" || { fail "packages-base.lock structure:"; echo "$bad" | sed 's/^/        /'; }
  info "packages-base.lock: $(awk -F'\t' '!/^#/ && $1!="name" && NF>0' "$PK" | wc -l | tr -d ' ') packages ($(awk -F'\t' '!/^#/ && $3=="xavier-os"' "$PK" | wc -l | tr -d ' ') ours)"
  if [[ -n $rootfs ]]; then
    if command -v python3 >/dev/null; then
      got=$(python3 "$here/mkpkglock.py" --root "$rootfs" --sync "$rootfs/var/lib/pacman/sync" 2>/dev/null | awk -F'\t' 'NR>1{print $1" "$2}' | sort)
      want=$(awk -F'\t' '!/^#/ && $1!="name" && NF>0 {print $1" "$2}' "$PK" | sort)
      if [[ $got = "$want" ]]; then pass "rootfs $rootfs: installed package set equals packages-base.lock"
      else
        fail "rootfs $rootfs differs from packages-base.lock (< lock only, > rootfs only):"
        diff <(echo "$want") <(echo "$got") | sed -n '1,40p' | sed 's/^/        /' || true
      fi
    else warn "python3 missing: --rootfs check skipped"; fi
  fi
fi

# ---- 7. docker images (observed IDs) ---------------------------------------------------------------------------------------------------
if ((docker_chk)) && command -v docker >/dev/null && docker info >/dev/null 2>&1; then
  while IFS=$'\t' read -r id kind ver hash rest; do
    want=${hash#docker:}
    have=$(docker image inspect -f '{{.Id}}' "$id" 2>/dev/null || true)
    if [[ -z $have ]]; then info "docker image $id not present on this host"
    elif [[ $have = "$want" ]]; then pass "docker image $id has the locked ID"
    else warn "docker image $id is $have, lock observed $want (image was rebuilt: outputs may differ, see report 20)"; fi
  done < <(awk -F'\t' '!/^#/ && $2=="docker-built" {print}' "$IN")
fi

echo
((fails)) && { echo "verify-lock: $fails FAIL"; exit 1; } || echo "verify-lock: OK"
