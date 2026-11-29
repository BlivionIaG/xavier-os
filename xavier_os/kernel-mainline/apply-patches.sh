#!/usr/bin/env bash
# apply-patches.sh <tree> <series-file> : series lines are "<subdir> <patch>" (OOT) or "<patch>" (kernel; subdir ".").
# Patch paths are relative to the series file. Zero fuzz; stops at the first failure and leaves the .rej files. NOT idempotent: start from a clean tree.

set -euo pipefail
tree=$1; series=$2; dir=$(dirname "$series")
while read -r a b; do
  case $a in ''|'#'*) continue;; esac
  if [ -n "${b:-}" ]; then sub=$a; p=$b; else sub=.; p=$a; fi
  full=$dir/$p
  echo "apply [$sub] $p"
  patch -p1 -F0 --no-backup-if-mismatch -d "$tree/$sub" < "$full" || { echo "FAILED: $p" >&2; exit 1; }
done < "$series"
