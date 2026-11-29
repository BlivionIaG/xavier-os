#!/usr/bin/env bash
# rootfs-manifest.sh - content manifest of a rootfs tree (or tarball): one sorted line per entry, WITHOUT mtimes.
# Why   : two rootfs builds from the same pins are "the same" when every path has the same type, mode, owner, size and content hash; mtimes are
#         the one attribute tar clamps (SOURCE_DATE_EPOCH) and everything else must not move. The diff of two manifests names exactly what
#         breaks bit-for-bit reproducibility (report 20, `make repro-check WHAT=rootfs`).
# Usage : rootfs-manifest.sh TREE            (needs root to read every file: re-runs itself with `sudo -n` if it is not root)
#         rootfs-manifest.sh --tar FILE.tar.zst   (extracts to a temp dir first; needs root, zstd)
#         rootfs-manifest.sh --diff A B [--ignore FILE]   compare two manifests; with --ignore: paths matching a regex line of FILE are masked
# Output: TAB columns: path  type  mode  uid:gid  size  hash-or-link-target   (type: f d l c b p s; hash = sha256 for files, target for symlinks)
# Idempotent, read only. Owner: ReproPipeline.
set -euo pipefail

mode=tree
case ${1:-} in
  --diff)
    a=${2:?}; b=${3:?}; ign=
    [[ ${4:-} != --ignore ]] || ign=${5:?}
    mask() { if [[ -n $ign ]]; then awk -F'\t' -v ign="$ign" 'BEGIN{while((getline l<ign)>0){ if(l!~/^#/ && l!=""){n++; re[n]=l}}} {m=0; for(i=1;i<=n;i++) if($1~re[i]){m=1;break} if(m){$5="*"; $6="*"} print}' OFS='\t' "$1"; else cat "$1"; fi; }
    diff <(mask "$a") <(mask "$b") | awk '/^[<>]/{print}' | awk -F'\t' '{sub(/^[<>] /,"",$1); print $1}' | LC_ALL=C sort -u
    exit 0 ;;
  --tar) mode=tar; tarf=${2:?} ;;
  -h|--help) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) tree=${1:?usage: rootfs-manifest.sh TREE} ;;
esac

if [[ $EUID -ne 0 ]]; then exec sudo -n "$0" "$@"; fi

if [[ $mode = tar ]]; then
  tree=$(mktemp -d); trap 'rm -rf "$tree"' EXIT
  zstd -dc "$tarf" | tar --numeric-owner -xpf - -C "$tree"
fi
[[ -d $tree ]] || { echo "rootfs-manifest: $tree is not a directory" >&2; exit 1; }

cd "$tree"
sums=$(mktemp); trap 'rm -f "$sums"; [[ ${mode} != tar ]] || rm -rf "$tree"' EXIT
find . -xdev -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum > "$sums"
find . -xdev -printf '%p\t%y\t%m\t%U:%G\t%s\t%l\n' | LC_ALL=C sort | awk -F'\t' -v OFS='\t' -v sums="$sums" '
  BEGIN { while ((getline line < sums) > 0) { h = substr(line, 1, 64); p = substr(line, 67); H[p] = h } }
  { if ($2 == "f") $6 = H[$1]; print }'
