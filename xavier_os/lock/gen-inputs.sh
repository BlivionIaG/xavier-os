#!/usr/bin/env bash
# gen-inputs.sh - print the `generated:pkgbuild` block of inputs.lock: one row per remote source of every PKGBUILD under xavier_os/packages.
# Why   : the PKGBUILDs already pin each source by sha256 (the single source of truth). The lock must not become a second, drifting copy,
#         so this block is derived; `verify-lock.sh` regenerates it and fails when it differs from the committed inputs.lock.
# Usage : gen-inputs.sh [--cache DIR] [--write]
#           (no option)  rows to stdout
#           --cache DIR  fill the `size` column from files already downloaded there (else `-`); verify-lock ignores the size column
#           --write      rewrite the block between `# BEGIN generated:pkgbuild` and `# END generated:pkgbuild` in inputs.lock in place (`make lock-inputs`)
# Columns (TAB): id kind version hash size url dest redistributable license pin where note   (same as inputs.lock, see its header)
# Needs : bash >= 4 (it `source`s PKGBUILDs in a subshell; PKGBUILDs only declare variables/functions). Idempotent. Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pk=$(cd "$here/../packages" && pwd)
cache= write=0
while (($#)); do
  case $1 in
    --cache) cache=${2:?}; shift ;;
    --write) write=1 ;;
    -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "gen-inputs: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done

# Tracked PKGBUILDs, including opt-in CUDA 12.6 packages not built by the default pipeline.
dirs=(l4t cuda/cuda-compat-12-2 cuda/cuda-toolkit-12-2 cuda/cuda-host-headers-2-35 cuda/cuda-toolkit-12-6 cuda/cuda-toolkit-12-6-extra cuda/cudnn-9-cuda-12-6 cuda/nsight-compute-12-6 cuda/nsight-systems-12-6 cuda/gcc12 omarchy/mise-bin omarchy/omarchy-jetson-platform omarchy/omarchy-lite omarchy-desktop
      cuda/cuda-debugger-12-6
      l4t-r36/l4t-r36 l4t-r36/l4t-r36-multimedia l4t-r36/l4t-r36-vulkan l4t-r36/xavier-userland-select l4t-r36/cuda-compat-12-6 l4t-r36/cuda-compat-12-9
      gpu-session/egl-wayland-xavier gpu-session/egl-gbm-xavier gpu-session/xavier-gpu-session)

emit() ( # $1 = package dir under packages/
  cd "$pk/$1"
  # shellcheck disable=SC1091
  source ./PKGBUILD
  n=${#source[@]}
  for ((i = 0; i < n; i++)); do
    s=${source[$i]}
    [[ $s == *://* ]] || continue                       # local file: part of this repo, checked by makepkg --verifysource
    dest=${s%%::*}; url=${s#*::}
    [[ $s == *::* ]] || dest=${url##*/}
    sha=${sha256sums[$i]}
    [[ $sha =~ ^[0-9a-f]{64}$ ]] || { echo "gen-inputs: $1: source $dest has no sha256 pin" >&2; exit 1; }
    lic=${license[0]}
    case $url in
      *nvidia.com*) kind=deb-nvidia; red=no; where=fetch-nvidia ;;
      *ubuntu.com*) kind=deb-ubuntu; red=yes; where=fetch ;;
      *github.com/*/archive/*) kind=tarball-github-archive; red=yes; where=fetch ;;
      *github.com/*/releases/*) kind=tarball-release; red=yes; where=fetch ;;
      *) kind=file; red=yes; where=fetch ;;
    esac
    size=-
    [[ -n $cache && -f $cache/$dest ]] && size=$(wc -c <"$cache/$dest" | tr -d ' ')
    note="PKGBUILD $1"
    [[ $kind = tarball-github-archive ]] && note="$note; GitHub generates this archive on the fly: its sha256 is not a guaranteed-stable contract (cached copy on builder is the fallback)"
    printf '%s\t%s\t%s\tsha256:%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$dest" "$kind" "${pkgver}" "$sha" "$size" "$url" "$dest" "$red" "$lic" hashed "$where" "$note"
  done
)

rows() { for d in "${dirs[@]}"; do emit "$d"; done | LC_ALL=C sort -u -t$'\t' -k1,1; }

if ((write)); then
  lock=$here/inputs.lock
  grep -q '^# BEGIN generated:pkgbuild' "$lock" && grep -q '^# END generated:pkgbuild' "$lock" || { echo "gen-inputs: markers missing in $lock" >&2; exit 1; }
  new=$(mktemp "$lock.XXXXXX")
  { awk '{print} /^# BEGIN generated:pkgbuild/{exit}' "$lock"; rows; awk '/^# END generated:pkgbuild/{f=1} f{print}' "$lock"; } >"$new"
  mv "$new" "$lock"
  echo "gen-inputs: rewrote the generated block of $lock ($(rows | wc -l | tr -d ' ') rows)"
else
  rows
fi
