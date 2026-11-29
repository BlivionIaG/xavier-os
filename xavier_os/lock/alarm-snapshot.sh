#!/usr/bin/env bash
# alarm-snapshot.sh - mirror the EXACT Arch Linux ARM package files named in packages-base.lock into a local, pacman-usable snapshot.
# Why   : Arch Linux ARM is rolling and keeps no dated archive (the community archive tardis.tiny-vps.com/aarm/repos/ answers with a
#         redirect to index.html for 2026 dates, probed 2026-11-12; ADR 0012). The mirror only serves the newest build of each
#         package, so a pinned rootfs needs a private copy of the files while the mirror still has them. Each file is verified against
#         the sha256 recorded from the sync databases the reference rootfs was built from.
# Usage : alarm-snapshot.sh [--lock FILE] [--dest DIR] [--dry-run] [--check] [--dbs] [--allow-missing]
#           --dest DIR   snapshot root (default $XB/alarm-snapshot): DIR/aarch64/<repo>/<file> and <file>.sig
#           --dry-run    print what would be downloaded, write nothing
#           --check      verify what is there (sha256), download nothing; exit 1 if anything is missing or wrong
#           --dbs        after downloading, (re)create DIR/aarch64/<repo>/<repo>.db with repo-add inside $BUILDER (docker)
#           --allow-missing  a file that the mirrors no longer serve is reported (and listed in DIR/MISSING) but is not an error
# Env   : XB (default ~/xavier-build/rootfs), MIRRORS (space separated base URLs, default http://mirror.archlinuxarm.org;
#         the path is <base>/aarch64/<repo>/<file>), BUILDER (default xavier-alarm-builder)
# Idempotent: present+verified files are skipped; a wrong file is deleted and fetched again. Rows of repo xavier-os are ignored
# (they are built by `make packages`, not downloaded). Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LOCK=$here/packages-base.lock
XB=${XB:-$HOME/xavier-build/rootfs}
DEST=
MIRRORS=${MIRRORS:-http://mirror.archlinuxarm.org}
BUILDER=${BUILDER:-xavier-alarm-builder}
dry=0 check=0 dbs=0 allow_missing=0

while (($#)); do
  case $1 in
    --lock) LOCK=${2:?}; shift ;;
    --dest) DEST=${2:?}; shift ;;
    --dry-run) dry=1 ;;
    --check) check=1 ;;
    --dbs) dbs=1 ;;
    --allow-missing) allow_missing=1 ;;
    -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "alarm-snapshot: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
DEST=${DEST:-$XB/alarm-snapshot}
[[ -r $LOCK ]] || { echo "alarm-snapshot: cannot read $LOCK" >&2; exit 2; }

sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

n=0 have=0 got=0 bad=0 miss=0 bytes=0
missing_list=()
while IFS=$'\t' read -r name ver repo file sha csize rest; do
  [[ $name = name || $name = \#* || -z $name ]] && continue
  [[ $repo = xavier-os ]] && continue
  n=$((n + 1))
  d=$DEST/aarch64/$repo
  f=$d/$file
  if [[ -s $f && -s $f.sig && $(sha256 "$f") = "$sha" ]]; then have=$((have + 1)); continue; fi
  if ((check)); then echo "MISSING/WRONG: $repo/$file"; bad=$((bad + 1)); continue; fi
  if ((dry)); then echo "would fetch $repo/$file ($csize B)"; got=$((got + 1)); continue; fi
  mkdir -p "$d"; rm -f "$f" "$f.sig"
  ok=0
  for m in $MIRRORS; do
    if curl -fsSL --retry 3 --connect-timeout 15 -o "$f.part" "$m/aarch64/$repo/$file" \
       && [[ $(sha256 "$f.part") = "$sha" ]] \
       && curl -fsSL --retry 3 --connect-timeout 15 -o "$f.sig.part" "$m/aarch64/$repo/$file.sig"; then
      mv "$f.part" "$f"; mv "$f.sig.part" "$f.sig"; ok=1; got=$((got + 1)); bytes=$((bytes + csize)); break
    fi
    rm -f "$f.part" "$f.sig.part"
  done
  if ((!ok)); then
    echo "GONE: $repo/$file (not served by $MIRRORS, or sha256 differs from the lock)" >&2
    miss=$((miss + 1)); missing_list+=("$repo/$file")
  fi
done <"$LOCK"

echo "alarm-snapshot: $n ALARM packages in the lock: $have already present, $got $( ((dry)) && echo 'to fetch' || echo fetched), $miss gone, $bad wrong/missing (--check) -> $DEST"
if ((miss)); then
  mkdir -p "$DEST"; printf '%s\n' "${missing_list[@]}" > "$DEST/MISSING"
  ((allow_missing)) || { echo "alarm-snapshot: $miss files are no longer on the mirror (list: $DEST/MISSING); the pin cannot be reproduced from the mirror" >&2; exit 1; }
fi
((!bad)) || exit 1

if ((dbs && !dry && !check)); then
  command -v docker >/dev/null || { echo "alarm-snapshot: --dbs needs docker" >&2; exit 1; }
  for r in $(awk -F'\t' '$1!="name" && $1!~/^#/ && $3!="xavier-os"{print $3}' "$LOCK" | sort -u); do
    d=$DEST/aarch64/$r
    if [[ -s $d/$r.db.tar.zst && -z $(find "$d" -maxdepth 1 -name '*.pkg.tar.*' -newer "$d/$r.db.tar.zst" -print -quit) ]]; then
      echo "alarm-snapshot: $r.db is current (no package newer than it)"; continue
    fi
    docker run --rm --platform linux/arm64 --security-opt label=disable -v "$DEST/aarch64/$r:/r" "$BUILDER:latest" \
      bash -euc "cd /r && rm -f $r.db* $r.files* && repo-add -q $r.db.tar.zst \$(ls -1 | grep -E '\\.pkg\\.tar\\.(xz|zst)\$') && ln -sf $r.db.tar.zst $r.db && ln -sf $r.files.tar.zst $r.files && chown -R 1000:1000 /r"
  done
  echo "alarm-snapshot: databases written below $DEST/aarch64/*/"
fi
