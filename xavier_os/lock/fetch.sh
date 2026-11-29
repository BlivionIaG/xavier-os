#!/usr/bin/env bash
# fetch.sh - download every pinned input of inputs.lock into the cache directory and verify its sha256.
# Why   : "from a clean host to a booted board" must not depend on what happens to be lying in ~/xavier-build. Everything fetchable is
#         named, with URL and sha256, in inputs.lock; a file that does not match is deleted, never used.
# Usage : fetch.sh [--lock FILE] [--dest DIR] [--group build|kernel|bsp|all] [--id REGEX] [--dry-run] [--check]
#           --dest DIR    cache (default $XB/dl, the SRCDEST of build_packages.sh)
#           --group G     build  = what `make packages` + `make rootfs` consume (PKGBUILD sources, ALARM generic tarball)   [default]
#                         kernel = stock-5.10 + mainline kernel sources/toolchain/firmware (the recipes' own fetch.sh is what the kernel
#                                  builds actually use; this group only pre-checks/mirrors them into the cache)
#                         bsp    = L4T R35.6.5 flash BSP + sample rootfs (1.4 + 0.8 GB), for `make flash-plan` hosts
#                         all    = everything above
#           --id REGEX    only rows whose id matches
#           --dry-run     print what would be downloaded (id, size, url), write nothing
#           --check       verify files that are present, download nothing; exit 1 on a missing/wrong file
# Env   : XB (default ~/xavier-build/rootfs). Needs curl, sha256sum (or shasum).
# Idempotent: present and verified files are kept; a wrong file is removed and fetched again; interrupted downloads resume (.part).
# NVIDIA files come from public CDN URLs (no login) and are NOT redistributable: keep the cache private. Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOCK=$here/inputs.lock
XB=${XB:-$HOME/xavier-build/rootfs}
DEST= group=build idre= dry=0 check=0

while (($#)); do
  case $1 in
    --lock) LOCK=${2:?}; shift ;;
    --dest) DEST=${2:?}; shift ;;
    --group) group=${2:?}; shift ;;
    --id) idre=${2:?}; shift ;;
    --dry-run) dry=1 ;;
    --check) check=1 ;;
    -h|--help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "fetch: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
DEST=${DEST:-$XB/dl}
case $group in build|kernel|bsp|all) ;; *) echo "fetch: unknown group $group" >&2; exit 2 ;; esac
[[ -r $LOCK ]] || { echo "fetch: cannot read $LOCK" >&2; exit 2; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
in_group() { # kind
  case $group:$1 in
    all:*) return 0 ;;
    build:deb-nvidia|build:deb-ubuntu|build:tarball-*|build:file|build:alarm-tarball|build:alarm-package) return 0 ;;
    kernel:kernel-src|kernel:toolchain|kernel:firmware) return 0 ;;
    bsp:bsp) return 0 ;;
  esac
  return 1
}

mkdir -p "$DEST"
n=0 have=0 got=0 bad=0 skipped=0
while IFS=$'\t' read -r id kind ver hash size url dest red lic pin where note; do
  [[ $id = id || $id = \#* || -z $id ]] && continue
  in_group "$kind" || continue
  [[ -z $idre || $id =~ $idre ]] || continue
  [[ $hash = sha256:* && $url = http* ]] || { skipped=$((skipped + 1)); continue; }
  want=${hash#sha256:}
  n=$((n + 1))
  f=$DEST/$dest
  if [[ -s $f && $(sha256 "$f") = "$want" ]]; then have=$((have + 1)); continue; fi
  if ((check)); then echo "MISSING/WRONG: $dest"; bad=$((bad + 1)); continue; fi
  if ((dry)); then echo "would fetch $dest ($size B) <- $url"; got=$((got + 1)); continue; fi
  [[ ! -s $f ]] || { echo "fetch: $dest has the wrong sha256, removing"; rm -f "$f"; }
  echo "fetch: $dest"
  curl -fLsS --retry 4 --retry-all-errors --retry-delay 3 --connect-timeout 20 -C - -o "$f.part" "$url" || { echo "fetch: download of $url failed" >&2; bad=$((bad + 1)); continue; }
  if [[ $(sha256 "$f.part") = "$want" ]]; then
    mv "$f.part" "$f"; got=$((got + 1))
  else
    echo "fetch: sha256 MISMATCH for $dest (got $(sha256 "$f.part"), lock $want); pin=$pin where=$where" >&2
    [[ $pin = hashed ]] || echo "fetch: this input is pinned '$pin': upstream changed under the same URL; restore the cached copy (see inputs.lock note)" >&2
    rm -f "$f.part"; bad=$((bad + 1))
  fi
done <"$LOCK"

echo "fetch: group=$group: $n pinned downloads in the lock: $have already verified, $got $( ((dry)) && echo 'to fetch' || echo fetched), $bad failed; $skipped rows without sha256+URL skipped -> $DEST"
((!bad)) || exit 1
