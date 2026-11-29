#!/usr/bin/env bash
# Symbol-level diff of two kernel .config files.
# Usage: compare-config.sh <A.config> <B.config>
# Output: lines "only-A", "only-B" (symbol exists in one file only; "n" = '# ... is not set'),
#         "changed" (value differs) and a summary. Ignores comments/headers.
awk '
function load(file, arr,   line, sym, val) {
  while ((getline line < file) > 0) {
    if (line ~ /^# CONFIG_[A-Za-z0-9_]+ is not set$/) { sym = line; sub(/^# /, "", sym); sub(/ is not set$/, "", sym); arr[sym] = "n" }
    else if (line ~ /^CONFIG_[A-Za-z0-9_]+=/) { sym = line; sub(/=.*/, "", sym); val = line; sub(/^[^=]*=/, "", val); arr[sym] = val }
  }
  close(file)
}
BEGIN {
  load(ARGV[1], A); load(ARGV[2], B)
  for (s in A) { if (!(s in B)) { oa++; print "only-A\t" s "=" A[s] } else if (A[s] != B[s]) { ch++; print "changed\t" s "\tA=" A[s] "\tB=" B[s] } }
  for (s in B) if (!(s in A)) { ob++; print "only-B\t" s "=" B[s] }
  na = 0; for (s in A) na++; nb = 0; for (s in B) nb++
  printf "# summary: A=%d symbols, B=%d symbols, only-A=%d only-B=%d changed=%d\n", na, nb, oa+0, ob+0, ch+0
}' "$1" "$2" | sort
