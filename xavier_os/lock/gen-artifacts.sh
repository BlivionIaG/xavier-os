#!/usr/bin/env bash
# gen-artifacts.sh - (re)generate the package and rootfs rows of lock/artifacts.lock from what the builder produced (`make lock-artifacts`).
# Why   : the sha256 of every package in the local repo and of the rootfs tarball are outputs; typing them by hand invites mistakes. The kernel rows stay
#         manual (their source of truth is kernel-mainline/MANIFEST.md and the recipes' out/ directories).
# Usage : gen-artifacts.sh [--repo DIR] [--rootfs-tar FILE] [--class bit|content|pinned|reference] [--tar-class CLASS] [--write]
#           --repo DIR         local repo with *.pkg.tar.zst          (default $XB/repo, XB=$HOME/xavier-build/rootfs)
#           --rootfs-tar FILE  rootfs tarball                          (default $XB/rootfs-${XOS_HOSTNAME:-xavier}.tar.zst; skipped when absent)
#           --class C          determinism class for the package rows (default pinned: set bit only after `make repro-check WHAT=packages` says so)
#           --tar-class C      class for the rootfs tarball           (default content)
#           --write            merge the rows (by id) into the block between "# BEGIN generated:packages" and "# END generated:packages" in artifacts.lock; other rows stay (default: print)
#                              `--rootfs-tar none` leaves the rootfs row alone
# Output: TSV rows in the artifacts.lock column order (id kind sha256 size file determinism built_with where note), sorted by file name.
# Idempotent; reads the repo, writes only artifacts.lock (atomically) with --write. Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
XB=${XB:-$HOME/xavier-build/rootfs}
repo=$XB/repo tarf=$XB/rootfs-${XOS_HOSTNAME:-xavier}.tar.zst class=pinned tclass=content write=0
while (($#)); do
  case $1 in
    --repo) repo=${2:?}; shift ;;
    --rootfs-tar) tarf=${2:?}; shift ;;
    --class) class=${2:?}; shift ;;
    --tar-class) tclass=${2:?}; shift ;;
    --write) write=1 ;;
    -h|--help) sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "gen-artifacts: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[[ -d $repo ]] || { echo "gen-artifacts: no repo directory $repo" >&2; exit 1; }
sha() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
size() { stat -c %s "$1" 2>/dev/null || stat -f %z "$1"; }

rows=$(mktemp); trap 'rm -f "$rows" "$rows.new"' EXIT
for f in $(cd "$repo" && ls -1 *.pkg.tar.zst 2>/dev/null | LC_ALL=C sort); do
  id=${f%.pkg.tar.zst}
  printf 'pkg-%s\tpackage\t%s\t%s\t%s\t%s\tmake packages (build_packages.sh, SOURCE_DATE_EPOCH=%s)\treport 20 section 5\t\n' \
    "$id" "$(sha "$repo/$f")" "$(size "$repo/$f")" "$f" "$class" "$(cat "$here/SOURCE_DATE_EPOCH")" >>"$rows"
done
if [[ -s $tarf ]]; then
  # the row names the file generically: the tarball name carries the builder's hostname, which is not committed
  printf 'rootfs-<hostname>\trootfs\t%s\t%s\trootfs-<hostname>.tar.zst\t%s\tmake rootfs (build_rootfs.sh --tar, ALARM_SNAPSHOT, SOURCE_DATE_EPOCH)\treport 20 section 5\tsame package set and file content on every build; the tarball bytes differ through the random local pacman keyring (gap G5)\n' \
    "$(sha "$tarf")" "$(size "$tarf")" "$tclass" >>"$rows"
fi
if ((!write)); then cat "$rows"; exit 0; fi

lock=$here/artifacts.lock
grep -q '^# BEGIN generated:packages$' "$lock" && grep -q '^# END generated:packages$' "$lock" || { echo "gen-artifacts: markers missing in $lock" >&2; exit 1; }
# merge by id: rows of the block whose id is regenerated are replaced, every other row (e.g. the `reference` rows of the 2026-11-11 reference rootfs) stays
awk -F'\t' -v rows="$rows" '
  BEGIN { while ((getline l < rows) > 0) { split(l, a, "\t"); isnew[a[1]] = 1; nr[++n] = l } }
  /^# BEGIN generated:packages$/ { print; inb = 1; next }
  /^# END generated:packages$/ { for (i = 1; i <= n; i++) print nr[i]; inb = 0 }
  inb { if (!($1 in isnew)) print; next }
  { print }' "$lock" >"$rows.new"
mv "$rows.new" "$lock"
echo "gen-artifacts: $(grep -c . "$rows") rows merged into $lock"
