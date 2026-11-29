#!/usr/bin/env bash
# container_test.sh - run tests/run_tests.sh inside throw-away ubuntu and archlinux containers (docker), to prove the suite on the userlands it targets.
# Purpose: Ubuntu's default awk is mawk and Arch's is gawk; the checks must behave identically on both (and on the board's Arch ARM: gawk, bash 5).
# Why: the board is precious and busy; this is the pre-board gate for report 19. Runs on any docker host, preferably a spare machine (nice -n 19, --cpus 2).
# Usage: tests/container_test.sh [--image IMG]... [--log-dir DIR] [--cpus N]     default images: ubuntu:22.04 archlinux:latest
#   The repo tree is mounted read-only; nothing is written outside the container except the log file in --log-dir (default ./xv-container-logs).
#   Exit 0 only when every image is green. Owner: BaseValidation.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
VAL=$(cd "$HERE/.." && pwd)
IMAGES=() LOGDIR=./xv-container-logs CPUS=2
while (($#)); do
  case $1 in
    --image) IMAGES+=("$2"); shift ;;
    --log-dir) LOGDIR=$2; shift ;;
    --cpus) CPUS=$2; shift ;;
    -h | --help) sed -n '2,8p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
((${#IMAGES[@]})) || IMAGES=(ubuntu:22.04 archlinux:latest)
mkdir -p "$LOGDIR"
rc=0
for img in "${IMAGES[@]}"; do
  log=$LOGDIR/$(printf '%s' "$img" | tr -c 'A-Za-z0-9.\n' '_').log
  case $img in
    ubuntu* | debian*) prep='apt-get update -qq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq shellcheck jq >/dev/null' ;;
    archlinux*) prep='pacman -Sy --noconfirm --needed shellcheck jq >/dev/null 2>&1' ;;
    *) prep=':' ;;
  esac
  echo "== $img (log $log)"
  # shellcheck disable=SC2016  # the single quotes are intentional: the container's shell expands $() and $VAR
  # :z relabels the mounted tree for SELinux hosts (Fedora); it is a no-op elsewhere
  if nice -n 19 docker run --rm --cpus "$CPUS" -v "$VAL:/validate:ro,z" "$img" bash -c "$prep || echo 'note: tool install failed, continuing'; echo awk=\$(readlink -f \$(command -v awk)) bash=\$BASH_VERSION; /validate/tests/run_tests.sh --out /tmp/xvt" >"$log" 2>&1; then
    echo "   GREEN: $(grep '^== result' "$log")"
  else
    echo "   RED: see $log"; tail -n 25 "$log"; rc=1
  fi
done
exit "$rc"
