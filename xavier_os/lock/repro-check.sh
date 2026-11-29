#!/usr/bin/env bash
# repro-check.sh - build the same artifacts twice from the same pinned inputs and compare them (`make repro-check`).
# Why   : "reproducible" is a claim until two builds are compared. This records, per artifact class, whether the sha256 is identical and,
#         when it is not, exactly which paths differ (report 20 reproducibility table).
# Usage : repro-check.sh packages            build $PKGS twice (fresh repos), compare every package file
#         repro-check.sh rootfs              assemble the rootfs twice (pinned ALARM snapshot, same local repo, same epoch), compare the
#                                            tarballs and the content manifests (lock/rootfs-manifest.sh), name every differing path
#         repro-check.sh kernel-meta KVER PROFILE   compare config + System.map generation only is NOT done here (28+ min builds): see report 20
# Env   : XB (the pipeline workspace holding dl/ repo/ alarm-snapshot/; read, never modified), SNAP, BUILDER, PKGS, SOURCE_DATE_EPOCH, KEEP=1 (keep the work dirs)
#         CHK (work dir, default $XB/repro-check). Both runs use the SAME builder image, the same epoch and the same inputs; only the run directory differs.
# Output: a table on stdout and $CHK/report-<what>.txt. Exit 0 identical, 1 differences found (not an error of the tool), 2 usage/setup error.
# Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
xo=$(cd "$here/.." && pwd)
XB=${XB:-$HOME/xavier-build/rootfs}
SNAP=${SNAP:-$XB/alarm-snapshot}
BUILDER=${BUILDER:-xavier-alarm-builder}
CHK=${CHK:-$XB/repro-check}
SDE=${SOURCE_DATE_EPOCH:-$(cat "$here/SOURCE_DATE_EPOCH")}
PKGS=${PKGS:-l4t cuda/cuda-compat-12-2 cuda/gcc12 omarchy/mise-bin omarchy/omarchy-jetson-platform}
what=${1:-}
[[ $what = packages || $what = rootfs ]] || { sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
export SOURCE_DATE_EPOCH=$SDE

mkdir -p "$CHK"
rep=$CHK/report-$what.txt
: >"$rep"
say() { echo "$*" | tee -a "$rep"; }
dock_rm() { [[ ! -d $1 ]] || docker run --rm --platform linux/arm64 --security-opt label=disable -v "$(dirname "$1"):/x" "$BUILDER:latest" rm -rf "/x/$(basename "$1")"; }

# hard-link the sources both runs need (no copy of 4 GB, and the container mounts real files, not symlinks)
prep_run() { # run-name
  local r=$CHK/$1
  dock_rm "$r"
  mkdir -p "$r/dl" "$r/repo"
  # shellcheck disable=SC2046
  cp -al "$XB"/dl/. "$r/dl/"
}

say "repro-check $what  epoch=$SDE ($(date -u -d "@$SDE" +%FT%TZ))  builder=$BUILDER ($(docker image inspect -f '{{.Id}}' "$BUILDER:latest" | cut -c1-19))  host=$(hostname)"

case $what in
packages)
  for run in A B; do
    prep_run $run
    say "== run $run: build $PKGS"
    for p in $PKGS; do XB=$CHK/$run SOURCE_DATE_EPOCH=$SDE "$xo/scripts/build_packages.sh" build "$p" >"$CHK/$run/build-${p//\//_}.log" 2>&1 || { say "build of $p failed in run $run, see $CHK/$run/build-${p//\//_}.log"; exit 2; }; done
  done
  same=0 diffc=0
  say
  printf '%-58s %-16s %-16s %s\n' package sha256-A sha256-B result | tee -a "$rep"
  for f in $(cd "$CHK/A/repo" && ls -1 *.pkg.tar.zst); do
    a=$(sha256sum "$CHK/A/repo/$f" | cut -d' ' -f1); b=$(sha256sum "$CHK/B/repo/$f" | cut -d' ' -f1)
    if [[ $a = "$b" ]]; then r=IDENTICAL; same=$((same + 1)); else r=DIFFERENT; diffc=$((diffc + 1)); fi
    printf '%-58s %-16s %-16s %s\n' "$f" "${a:0:16}" "${b:0:16}" "$r" | tee -a "$rep"
    if [[ $r = DIFFERENT ]]; then
      ta=$(mktemp -d); tb=$(mktemp -d)
      tar --zstd -xpf "$CHK/A/repo/$f" -C "$ta" 2>/dev/null || true; tar --zstd -xpf "$CHK/B/repo/$f" -C "$tb" 2>/dev/null || true
      say "   differing members: $(diff -rq "$ta" "$tb" 2>&1 | sed "s#$ta/##;s#$tb/##" | head -8 | tr '\n' ';')"
      diff <(cat "$ta/.PKGINFO" 2>/dev/null) <(cat "$tb/.PKGINFO" 2>/dev/null) | head -6 | sed 's/^/   PKGINFO /' | tee -a "$rep" || true
      rm -rf "$ta" "$tb"
    fi
  done
  say; say "packages: $same identical, $diffc different"
  [[ ${KEEP:-0} = 1 ]] || { dock_rm "$CHK/A"; dock_rm "$CHK/B"; }
  ((diffc == 0)) ;;

rootfs)
  [[ -s $SNAP/aarch64/core/core.db ]] || { echo "repro-check: no ALARM snapshot at $SNAP (make alarm-snapshot)" >&2; exit 2; }
  [[ -s $XB/repo/xavier-os.db.tar.zst ]] || { echo "repro-check: no local repo at $XB/repo (make packages)" >&2; exit 2; }
  for run in A B; do
    r=$CHK/$run
    dock_rm "$r"; mkdir -p "$r/dl"
    ln -f "$XB/dl/ArchLinuxARM-aarch64-latest.tar.gz" "$r/dl/" 2>/dev/null || cp "$XB/dl/ArchLinuxARM-aarch64-latest.tar.gz" "$r/dl/"
    cp -al "$XB/repo" "$r/repo"
    say "== run $run: build_rootfs.sh (snapshot pinned, epoch $SDE)"
    XB=$r OUT=$r/rootfs-tree ALARM_SNAPSHOT=$SNAP SOURCE_DATE_EPOCH=$SDE BUILDER=$BUILDER "$xo/scripts/build_rootfs.sh" --tar >"$r/build.log" 2>&1 || { say "rootfs build failed in run $run: tail of $r/build.log:"; tail -20 "$r/build.log" | tee -a "$rep"; exit 2; }
    "$here/rootfs-manifest.sh" "$r/rootfs-tree" > "$CHK/manifest-$run.tsv"
    say "   run $run: tar sha256 $(sha256sum "$r"/rootfs-*.tar.zst | cut -d' ' -f1)  entries $(wc -l <"$CHK/manifest-$run.tsv")"
  done
  ta=$(sha256sum "$CHK"/A/rootfs-*.tar.zst | cut -d' ' -f1); tb=$(sha256sum "$CHK"/B/rootfs-*.tar.zst | cut -d' ' -f1)
  say; say "tarball  A $ta"; say "tarball  B $tb"
  [[ $ta = "$tb" ]] && say "RESULT tarball: IDENTICAL (bit-for-bit)" || say "RESULT tarball: DIFFERENT"
  say "== manifest diff (paths whose type/mode/owner/size/hash differ between A and B)"
  "$here/rootfs-manifest.sh" --diff "$CHK/manifest-A.tsv" "$CHK/manifest-B.tsv" | tee "$CHK/manifest-diff.txt" | head -100 | tee -a "$rep" >/dev/null
  n=$(wc -l <"$CHK/manifest-diff.txt")
  say "differing paths: $n (full list $CHK/manifest-diff.txt)"
  if ((n)); then say "by top-level area:"; awk -F/ '{print "  " $2 "/" $3 "/" $4}' "$CHK/manifest-diff.txt" | sort | uniq -c | sort -rn | head -25 | tee -a "$rep"; fi
  [[ ${KEEP:-0} = 1 ]] || { dock_rm "$CHK/A/rootfs-tree"; dock_rm "$CHK/B/rootfs-tree"; }
  [[ $ta = "$tb" ]] ;;
esac
