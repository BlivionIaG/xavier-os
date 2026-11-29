#!/usr/bin/env bash
# pkg-content-diff.sh - compare the CONTENT of two pacman package files (path, type, mode, size, sha256, link target), ignoring owner and mtime.
# Purpose: decide whether a rebuilt package of the same (or a bumped) version changes anything on the machine that has the old one installed.
# Why   : a SOURCE_DATE_EPOCH rebuild of an already deployed package differs in bytes (mtimes, .BUILDINFO, .PKGINFO builddate) but usually not in
#         content; deploying identical content again is churn, deploying a content change needs `pacman -U`. ADR 0012 / report 20.
# Usage : pkg-content-diff.sh OLD.pkg.tar.* NEW.pkg.tar.*      prints the differing paths (one per line, "-" old only, "+" new only, "~" changed)
#         Exit 0 = identical content (apart from .PKGINFO/.BUILDINFO/.MTREE), 1 = differences, 2 = usage.
# Idempotent, read-only (extracts into a temp dir that is removed). Needs GNU tar with zstd/xz support, sha256sum. Owner: ReproPipeline.
set -euo pipefail
export LC_ALL=C
(($# == 2)) || { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
t=$(mktemp -d); trap 'chmod -R u+rwX "$t" 2>/dev/null; rm -rf "$t"' EXIT
manifest() { # $1 package, $2 out
  local d=$t/x.$RANDOM; mkdir -p "$d"
  tar -xf "$1" -C "$d" --no-same-owner --no-same-permissions --delay-directory-restore 2>/dev/null || tar -xf "$1" -C "$d" --no-same-owner
  ( cd "$d" && find . -mindepth 1 -not -name .PKGINFO -not -name .BUILDINFO -not -name .MTREE -not -name .INSTALL -print0 | sort -z |
      while IFS= read -r -d '' p; do
        if [[ -L $p ]]; then printf '%s\tl\t%s\n' "$p" "$(readlink "$p")"
        elif [[ -d $p ]]; then printf '%s\td\n' "$p"
        else printf '%s\tf\t%s\t%s\n' "$p" "$(stat -c %s "$p")" "$(sha256sum "$p" | cut -d' ' -f1)"; fi
      done ) >"$2"
  # modes come from the archive listing (extraction under a umask would hide them)
  tar -tvf "$1" 2>/dev/null | awk '{ m = substr($1, 1, 10); $1 = $2 = $3 = $4 = $5 = ""; sub(/^ +/, ""); sub(/ -> .*/, ""); print "./" $0 "\t" m }' | sed 's#^\./\./#./#; s#/\t#\t#' | sort >"$2.modes"
  # the install script is content too: hash it separately
  tar -xOf "$1" .INSTALL 2>/dev/null | sha256sum | cut -d' ' -f1 | sed 's/^/.INSTALL\t/' >>"$2" || true
}
manifest "$1" "$t/old"; manifest "$2" "$t/new"
join -t $'\t' -j1 -a1 -a2 -e MISSING -o 0,1.2,2.2 <(cut -f1,2- "$t/old.modes" | sort) <(cut -f1,2- "$t/new.modes" | sort) | awk -F'\t' '$2 != $3 && $2 != "MISSING" && $3 != "MISSING" { print "~ " $1 " mode " $2 " -> " $3 }' >"$t/modes.diff" || true
diff <(sort "$t/old") <(sort "$t/new") | awk '/^</ { print "- " substr($0, 3) } /^>/ { print "+ " substr($0, 3) }' >"$t/content.diff" || true
cat "$t/content.diff" "$t/modes.diff"
[[ ! -s $t/content.diff && ! -s $t/modes.diff ]]
