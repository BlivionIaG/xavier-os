#!/usr/bin/env bash
# check_manifest.sh - validate xavier_os/ship/manifest/components.tsv (the licence/redistribution manifest) and optionally cross-check
# it against xavier_os/lock/inputs.lock.
#
# Why : the manifest is the single list of every component the project touches, with its licence, where it comes from, how it is pinned, and
#       what we may do with it (verdict). A row that silently lacks a verdict, or an NVIDIA file marked SHIP-OK, must fail loudly before an export.
# What: pure shell + awk (POSIX awk; runs with BSD awk and gawk). Reads files, writes nothing except in --self-test (a mktemp dir, removed).
#
# Columns (tab separated, first line is the header, no comment lines, no empty cells; use "-" for "none"):
#   id name version licence source_url sha256 delivery verdict notes
# verdict  : SHIP-OK | FETCH-ONLY | DO-NOT-SHIP | UNKNOWN
# delivery : ship fetch-nvidia fetch-mirror fetch-registry build metadata not-delivered user-fetch-optional display-only
# sha256   : 64 hex | git:<40 hex> | "-"   ("-" on a FETCH-ONLY row needs the text NO-SHA: <reason> in notes)
# Rules    : - ids unique; every cell non-empty; verdict and delivery in their sets
#            - FETCH-ONLY: source_url is an http(s)/docker.io URL, sha256 present or NO-SHA reason in notes
#            - UNKNOWN: notes say how it is resolved (the word "Resolve")
#            - a LicenseRef-NVIDIA-* row is never SHIP-OK
#            - delivery "ship" is only allowed on SHIP-OK rows; a DO-NOT-SHIP row never has delivery "ship"
#
# Usage: check_manifest.sh [--manifest FILE] [--lock FILE] [--verify-lock] [--summary] [--self-test]
#   default manifest: components.tsv next to this script; default lock: ../../lock/inputs.lock
#   --verify-lock  every inputs.lock row with pin=hashed has its hash in the manifest sha256 column, and no lock row with redistributable=no
#                  is SHIP-OK in the manifest
#   --summary      print the verdict counts
# Exit: 0 ok | 1 problems found | 2 usage error
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
manifest=$here/components.tsv
lock=$here/../../lock/inputs.lock
verify_lock=0
summary=0
selftest=0

usage() { sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d' | sed 's/^# \{0,1\}//' >&2; }

while [[ $# -gt 0 ]]; do
  case $1 in
    --manifest) manifest=${2:?--manifest needs a file}; shift ;;
    --lock) lock=${2:?--lock needs a file}; shift ;;
    --verify-lock) verify_lock=1 ;;
    --summary) summary=1 ;;
    --self-test) selftest=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "check_manifest: unknown argument: $1" >&2; usage; exit 2 ;;
  esac
  shift
done

HEADER=$'id\tname\tversion\tlicence\tsource_url\tsha256\tdelivery\tverdict\tnotes'

# check_rows FILE -> prints one line per problem, exit status 1 when any
check_rows() {
  local f=$1
  [[ -r $f ]] || { echo "check_manifest: cannot read $f" >&2; return 2; }
  local first
  IFS= read -r first <"$f" || true
  if [[ $first != "$HEADER" ]]; then
    echo "$f:1: header is not exactly: $HEADER"
    return 1
  fi
  awk -F'\t' -v OFS='\t' '
    function bad(msg) { printf "%s:%d: %s: %s\n", FILENAME, NR, id, msg; n++ }
    BEGIN {
      split("SHIP-OK FETCH-ONLY DO-NOT-SHIP UNKNOWN", v, " "); for (k in v) okv[v[k]] = 1
      split("ship fetch-nvidia fetch-mirror fetch-registry build metadata not-delivered user-fetch-optional display-only", d, " "); for (k in d) okd[d[k]] = 1
    }
    NR == 1 { next }
    {
      id = $1
      if (NF != 9) { bad("expected 9 columns, found " NF); next }
      if (id == "") id = "(no id)"
      for (i = 1; i <= 9; i++) if ($i == "") bad("column " i " is empty (use - for none)")
      if (seen[id]++) bad("duplicate id")
      verdict = $8; delivery = $7; sha = $6; url = $5; notes = $9; lic = $4
      if (!(verdict in okv)) bad("verdict \"" verdict "\" is not SHIP-OK|FETCH-ONLY|DO-NOT-SHIP|UNKNOWN")
      if (!(delivery in okd)) bad("delivery \"" delivery "\" is not an allowed value")
      shaok = (sha ~ /^[0-9a-fA-F]{64}$/) || (sha ~ /^git:[0-9a-f]{40}$/) || (sha == "-")
      if (!shaok) bad("sha256 is neither 64 hex, git:<40 hex> nor -")
      if (verdict == "FETCH-ONLY") {
        if (url !~ /^(https?:\/\/|docker\.io\/)/) bad("FETCH-ONLY needs a source_url (http(s) or docker.io), got \"" url "\"")
        if (sha == "-" && notes !~ /NO-SHA: ./) bad("FETCH-ONLY with sha256 - needs \"NO-SHA: <reason>\" in notes")
      }
      if (verdict == "UNKNOWN" && notes !~ /[Rr]esolve/) bad("UNKNOWN row must say how it is resolved (the word Resolve) in notes")
      if (lic ~ /LicenseRef-NVIDIA-/ && verdict == "SHIP-OK") bad("an NVIDIA-licensed component must never be SHIP-OK")
      if (delivery == "ship" && verdict != "SHIP-OK") bad("delivery ship requires verdict SHIP-OK")
      if (verdict == "DO-NOT-SHIP" && delivery == "ship") bad("DO-NOT-SHIP with delivery ship")
    }
    END {
      if (NR < 2) { printf "%s: no data rows\n", FILENAME; n++ }
      exit (n > 0)
    }' "$f"
}

# verify_lock MANIFEST LOCK -> problems on stdout
verify_lock_rows() {
  local mf=$1 lk=$2
  [[ -r $lk ]] || { echo "check_manifest: cannot read lock $lk" >&2; return 2; }
  awk -F'\t' '
    FNR == NR { if (FNR > 1) { h = $6; sub(/^.*:/, "", h); sha[h] = 1; verd[$1] = $8 } ; next }
    FNR == 1 || /^#/ || NF < 12 { next }
    {
      id = $1; hash = $4; pin = $10; redis = $8
      hex = hash; sub(/^.*:/, "", hex)
      if (pin == "hashed" && !(hex in sha)) { printf "lock row %s (pin hashed): hash %s.. not in the manifest sha256 column\n", id, substr(hex, 1, 12); n++ }
      if (redis == "no" && (id in verd) && verd[id] == "SHIP-OK") { printf "lock row %s is redistributable=no but SHIP-OK in the manifest\n", id; n++ }
      if (redis == "no" && !(id in verd)) { printf "lock row %s is redistributable=no and has no manifest row of the same id\n", id; n++ }
    }
    END { exit (n > 0) }' "$mf" "$lk"
}

run_checks() {
  local rc=0
  check_rows "$manifest" || rc=1
  if ((verify_lock)); then verify_lock_rows "$manifest" "$lock" || rc=1; fi
  if ((summary)) && [[ -r $manifest ]]; then
    awk -F'\t' 'NR > 1 { c[$8]++; t++ } END { for (k in c) printf "%-12s %d\n", k, c[k]; printf "%-12s %d\n", "total", t }' "$manifest" | sort
  fi
  return $rc
}

self_test() {
  local tmp fails=0 t=0
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/check_manifest.XXXXXX")
  trap 'rm -rf "$tmp"' RETURN
  local sha64 sha40
  sha64=$(printf 'a%.0s' $(seq 1 64))
  sha40=$(printf 'b%.0s' $(seq 1 40))
  row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@"; }
  # expect_pass|expect_fail NAME FILE [extra args...]
  local self=$here/$(basename "${BASH_SOURCE[0]}")
  expect() {
    local want=$1 name=$2 file=$3; shift 3
    local rc=0
    t=$((t + 1))
    bash "$self" --manifest "$file" "$@" >"$tmp/out" 2>&1 || rc=$?
    if { [[ $want == pass ]] && ((rc == 0)); } || { [[ $want == fail ]] && ((rc == 1)); }; then
      echo "ok   $name"
    else
      echo "FAIL $name (want $want, exit $rc)"; sed 's/^/     /' "$tmp/out"; fails=$((fails + 1))
    fi
  }
  # good manifest
  {
    printf '%s\n' "$HEADER"
    row own-a "own a" 1 Apache-2.0 - - ship SHIP-OK "ours"
    row nv-a "nv a" 1 LicenseRef-NVIDIA-L4T https://example.invalid/a.deb "$sha64" fetch-nvidia FETCH-ONLY "fetch"
    row git-a "git a" 1 GPL-2.0-only https://example.invalid/g.git "git:$sha40" fetch-mirror FETCH-ONLY "pin"
    row nosha "x" 1 MIT https://example.invalid/m - fetch-mirror FETCH-ONLY "NO-SHA: moving target"
    row unk "u" 1 mixed - - not-delivered UNKNOWN "Resolve by legal review"
    row dns "d" 1 mixed - - not-delivered DO-NOT-SHIP "private"
  } >"$tmp/good.tsv"
  expect pass "good manifest" "$tmp/good.tsv"
  local good_body; good_body=$(cat "$tmp/good.tsv")
  # bad variants: each is the good manifest plus one broken row
  badrow() { local name=$1 line=$2; { printf '%s\n' "$good_body"; printf '%s\n' "$line"; } >"$tmp/$name.tsv"; expect fail "$name" "$tmp/$name.tsv"; }
  badrow empty-verdict "$(row v1 n 1 MIT - - ship '' notes)"
  badrow bad-verdict "$(row v2 n 1 MIT - - ship MAYBE notes)"
  badrow bad-delivery "$(row v3 n 1 MIT - - teleport SHIP-OK notes)"
  badrow fetch-no-url "$(row v4 n 1 MIT - "$sha64" fetch-mirror FETCH-ONLY notes)"
  badrow fetch-no-sha-no-reason "$(row v5 n 1 MIT https://example.invalid/x - fetch-mirror FETCH-ONLY notes)"
  badrow bad-sha "$(row v6 n 1 MIT https://example.invalid/x deadbeef fetch-mirror FETCH-ONLY notes)"
  badrow unknown-no-resolution "$(row v7 n 1 mixed - - not-delivered UNKNOWN 'just unknown')"
  badrow nvidia-ship-ok "$(row v8 n 1 LicenseRef-NVIDIA-CUDA - - ship SHIP-OK ours)"
  badrow ship-on-dns "$(row v9 n 1 mixed - - ship DO-NOT-SHIP private)"
  badrow dup-id "$(row own-a n 1 MIT - - ship SHIP-OK notes)"
  badrow too-few-columns "$(printf 'v10\tn\t1\tMIT\t-\t-\tship\tSHIP-OK')"
  badrow empty-cell "$(row v11 n '' MIT - - ship SHIP-OK notes)"
  { printf 'id\tname\n'; row own-a n 1 MIT - - ship SHIP-OK notes; } >"$tmp/hdr.tsv"; expect fail "wrong header" "$tmp/hdr.tsv"
  printf '%s\n' "$HEADER" >"$tmp/empty.tsv"; expect fail "no data rows" "$tmp/empty.tsv"
  expect fail "missing manifest" "$tmp/does-not-exist.tsv"
  # lock cross-check
  local lk=$tmp/lock.tsv
  {
    printf 'id\tkind\tversion\thash\tsize\turl\tdest\tredistributable\tlicense\tpin\twhere\tnote\n'
    printf 'nv-a\tdeb-nvidia\t1\tsha256:%s\t1\thttps://example.invalid/a.deb\tx\tno\tLicenseRef-NVIDIA-L4T\thashed\tfetch-nvidia\tn\n' "$sha64"
    printf 'git-a\toot-git\t1\tgit:%s\t-\thttps://example.invalid/g.git\t-\tyes\tGPL-2.0-only\thashed\tx\tn\n' "$sha40"
  } >"$lk"
  expect pass "lock cross-check ok" "$tmp/good.tsv" --verify-lock --lock "$lk"
  { cat "$lk"; printf 'zz\tdeb\t1\tsha256:%s\t1\thttps://example.invalid/z\tx\tyes\tMIT\thashed\tx\tn\n' "$(printf 'c%.0s' $(seq 1 64))"; } >"$tmp/lock-missing.tsv"
  expect fail "lock hash missing from manifest" "$tmp/good.tsv" --verify-lock --lock "$tmp/lock-missing.tsv"
  { cat "$lk"; printf 'own-a\tdeb\t1\tsha256:%s\t1\thttps://example.invalid/z\tx\tno\tMIT\tobserved\tx\tn\n' "$sha64"; } >"$tmp/lock-ship.tsv"
  expect fail "redistributable=no but SHIP-OK" "$tmp/good.tsv" --verify-lock --lock "$tmp/lock-ship.tsv"
  echo "self-test: $t checks, $fails failed"
  return $((fails > 0))
}

if ((selftest)); then self_test; exit $?; fi
rc=0
run_checks || rc=$?
if ((rc == 0)); then echo "check_manifest: OK ($manifest)"; elif ((rc == 1)); then echo "check_manifest: problems found" >&2; fi
exit $rc
