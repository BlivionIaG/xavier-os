#!/usr/bin/env bash
# run_tests.sh - tests of the export-scrub tool chain (scrub_check.sh) and of the component manifest validator.
# Why   : the scrub gate protects every export; it must be proven on synthetic fixtures (every class caught, values masked, allowlist
#         honoured, exit codes) before anyone trusts a "PASS". No board, no network, no secret: fixtures are built at run time.
# Usage : run_tests.sh            (exit 0 = all passed, 1 = at least one failure)
# Needs : bash >= 4, grep, awk, find, od; git for the ignored-file and history tests (they are skipped, and said so, without git).
# Owner : ShipLicense.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
scrub=$(cd "$here/.." && pwd)
manifest=$(cd "$scrub/../manifest" && pwd)
fails=0
pass() { echo "PASS  $*"; }
fail() { echo "FAIL  $*"; fails=$((fails + 1)); }

echo "== syntax"
for f in "$scrub/scrub_check.sh" "$here/run_tests.sh" "$manifest/check_manifest.sh"; do
  bash -n "$f" && pass "bash -n ${f#"$scrub/../../"}" || fail "bash -n $f"
done

echo "== scrub_check.sh --self-test"
if out=$("$scrub/scrub_check.sh" --self-test 2>&1); then pass "scrub_check.sh --self-test"; else fail "scrub_check.sh --self-test"; echo "$out" | sed 's/^/    /'; fi
echo "$out" | grep -E '^\s+(ok|FAIL|skip)' | sed 's/^/    /' | head -n 120

echo "== allowlist"
if "$scrub/scrub_check.sh" --check-allowlist >/dev/null 2>&1; then pass "allowlist.txt validates"; else fail "allowlist.txt does not validate"; fi

echo "== the scrub directory is clean"
if "$scrub/scrub_check.sh" "$scrub" >/dev/null 2>&1; then pass "scrub_check.sh finds nothing in xavier_os/ship/scrub"; else fail "findings inside xavier_os/ship/scrub"; "$scrub/scrub_check.sh" "$scrub" | sed 's/^/    /' | head -n 30; fi
for d in "$manifest" "$scrub/../../../docs/ship"; do
  if [[ -d $d ]]; then
    if "$scrub/scrub_check.sh" "$d" >/dev/null 2>&1; then pass "scrub_check.sh finds nothing in ${d#$scrub/../../../}"; else fail "findings inside $d"; "$scrub/scrub_check.sh" "$d" | sed 's/^/    /' | head -n 30; fi
  fi
done

echo "== manifest validator self-test"
if out=$("$manifest/check_manifest.sh" --self-test 2>&1); then pass "check_manifest.sh --self-test"; else fail "check_manifest.sh --self-test"; echo "$out" | sed 's/^/    /'; fi

echo "== manifest is valid"
if out=$("$manifest/check_manifest.sh" 2>&1); then pass "components.tsv passes check_manifest.sh"; else fail "components.tsv fails check_manifest.sh"; echo "$out" | sed 's/^/    /' | head -n 30; fi

echo
((fails == 0)) && { echo "ALL PASSED"; exit 0; }
echo "$fails FAILED"
exit 1
