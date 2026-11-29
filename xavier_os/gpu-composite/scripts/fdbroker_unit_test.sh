#!/bin/bash
# Off-board unit test of the Chromium GPU-sandbox fd broker shim (report 33 §16). Needs only gcc and a Linux kernel with seccomp; it touches a
# private temp dir and starts nothing but the test binary and the shim's own helper (which must be gone when the test process ends).
#
#   fdbroker_unit_test.sh [srcdir-with-fdbroker-shim.c-and-fdbroker_test.c]     (default: the repo layout next to this script)
#
# Builds three things: the shim with test paths (gate open), the same with the production gate string (gate closed), and the test binary;
# runs tests/fdbroker_test.c in both modes under LD_PRELOAD. Exit 0 = all checks passed. Idempotent; leaves nothing behind.
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
src=${1:-}
if [[ -z $src ]]; then
  shim_c=$here/../../packages/gpu-session/xavier-gpu-session/fdbroker-shim.c
  test_c=$here/../tests/fdbroker_test.c
else
  shim_c=$src/fdbroker-shim.c
  test_c=$src/fdbroker_test.c
fi
[[ -r $shim_c && -r $test_c ]] || { echo "FAIL: missing $shim_c or $test_c" >&2; exit 1; }
command -v gcc >/dev/null || { echo "FAIL: no gcc" >&2; exit 1; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/fdbroker-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
t=$tmp/t
cc_shim=(gcc -O2 -fPIC -shared -Wall -Wextra -Werror -DGPUC_FDB_TEST -DGPUC_FDB_PATH_DIR="\"$t/dir\"" -DGPUC_FDB_PATH_NODE="\"$t/node\""
  -DGPUC_FDB_PATH_FENCE="\"$t/fence\"")
"${cc_shim[@]}" -DGPUC_FDB_REQUIRE_MARK='""' -o "$tmp/libfdb-open.so" "$shim_c" -ldl -lpthread
"${cc_shim[@]}" -o "$tmp/libfdb-closed.so" "$shim_c" -ldl -lpthread
gcc -O2 -Wall -Wextra -Werror -o "$tmp/fdbroker_test" "$test_c"
# the package build (no test hooks, no overrides) must also compile warning-free
gcc -O2 -fPIC -shared -Wall -Wextra -Werror -o "$tmp/libfdb-prod.so" "$shim_c" -ldl -lpthread
! nm -D "$tmp/libfdb-prod.so" | grep -q gpuc_fdb_test || { echo "FAIL: test hooks leaked into the production build" >&2; exit 1; }

rc=0
echo "== gate open (helper starts)"
LD_PRELOAD=$tmp/libfdb-open.so "$tmp/fdbroker_test" "$t" gate-open || rc=1
sleep 1
if pgrep -x gpuc-fdbroker >/dev/null 2>&1; then echo "FAIL  helper still running after the test process exited"; pkill -x gpuc-fdbroker || true; rc=1
else echo "PASS  helper exited with the client (socket EOF)"; fi
echo "== gate closed (production mark, this process is not a GPU process)"
LD_PRELOAD=$tmp/libfdb-closed.so "$tmp/fdbroker_test" "$t" gate-closed || rc=1
echo "== exported symbols of the production shim"
nm -D --defined-only "$tmp/libfdb-prod.so" | awk '{print $3}' | grep -E '^(open|open64|openat|openat64|__open|__open64|__openat|__openat64_2|__open_2|__open64_2|__openat_2|opendir)' | sort | tr '\n' ' '; echo
((rc == 0)) && echo "ALL PASS" || echo "SOME FAILED"
exit "$rc"
