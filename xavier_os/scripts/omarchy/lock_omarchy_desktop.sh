#!/usr/bin/env bash
# lock_omarchy_desktop.sh - write the exact package set and managed-file hashes of the installed Omarchy desktop (a lock file).
# Purpose: report 18 / reproducibility: after install_omarchy_desktop.sh, record every installed package with its version and the
#   repository it came from, and the sha256 of every config file the install scripts placed, so a later rebuild can be compared line by
#   line. Read-only on the board; writes only --out (default: stdout).
# Usage (ON THE BOARD): sudo bash lock_omarchy_desktop.sh [--out FILE]
# Format: "# ..." header lines, then one "name version repo" line per `pacman -Q` entry, sorted by name, then "sha256  path" lines.
#   repo = the first sync database (pacman.conf order) that lists exactly the installed version; "<repo>:db-differs" when no database lists
#   that version but one lists the name (a rolling repository moved on after the install: the origin is known, the exact version is not
#   installable from it any more); "foreign" when no database lists the name (a package built locally, not in any database).
# The header holds no date or host name, so two locks of the same install are identical except for the "kernel running at lock time" line.
# Owner: OmarchyInstall. (The file lives in xavier_os/lock/, which ReproPipeline owns; Main asked for this one file there.)
set -euo pipefail
export LC_ALL=C
PROG=lock_omarchy_desktop.sh
STATE_DIR=/var/lib/xavier-omarchy
OUT=

while (($#)); do
  case $1 in
    --out) OUT=${2:?}; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "$PROG: unknown option $1" >&2; exit 2 ;;
  esac
done
die() { echo "$PROG: $*" >&2; exit 1; }
[[ -d $STATE_DIR && -s $STATE_DIR/files.manifest ]] || die "$STATE_DIR/files.manifest is missing: run install_omarchy_desktop.sh first"
command -v pacman >/dev/null || die "pacman not found"

generate() {
  echo "# Omarchy desktop lock (lock_omarchy_desktop.sh): installed packages, then the sha256 of the files the install scripts placed."
  echo "# kernel running at lock time: $(uname -r)"
  echo "# omarchy-desktop: $(pacman -Q omarchy-desktop | cut -d' ' -f2), hyprland: $(pacman -Q hyprland | cut -d' ' -f2), packages: $(pacman -Q | wc -l)"
  echo "# columns: name version repo"
  # pacman -Sl lists "repo name version [installed]" in pacman.conf order: the first line whose version is the installed one wins; the
  # first line with the name at any version is the fallback origin.
  awk 'NR == FNR { inst[$1] = $2; next }
       { name = $2; if (!(name in inst)) next
         if (!(name in any)) any[name] = $1
         if (inst[name] == $3 && !(name in src)) src[name] = $1 }
       END { for (n in inst) printf "%s %s %s\n", n, inst[n], (n in src) ? src[n] : ((n in any) ? any[n] ":db-differs" : "foreign") }' <(pacman -Q) <(pacman -Sl) | sort
  echo "# sha256 of the config files the install scripts placed (files.manifest) and of /etc/pacman.conf"
  { cat "$STATE_DIR/files.manifest"; sha256sum /etc/pacman.conf; } | sort -k2
}

if [[ -n $OUT ]]; then generate >"$OUT"; echo "$PROG: wrote $OUT ($(grep -vc '^#\|^[0-9a-f]\{64\}  ' "$OUT") packages)"; else generate; fi
