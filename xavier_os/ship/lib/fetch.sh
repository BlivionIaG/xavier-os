#!/usr/bin/env bash
# fetch.sh - `xavier-os fetch`: download the pinned third-party inputs from their ORIGINAL vendors into a local cache and verify sha256. SOURCED.
# Purpose: NVIDIA's L4T/CUDA files, the Arch Linux ARM base tarball, kernel.org sources, Ubuntu's gcc-12 debs, mise and Omarchy are never part of
#   what we share; each user's machine fetches them itself, from the vendor, against the pins in xavier_os/lock/inputs.lock.
# Why: NVIDIA's files are covered by NVIDIA's licence terms; the user must acknowledge them (interactively or with --accept-nvidia-eula) before the
#   first NVIDIA byte is downloaded, and that acknowledgement is recorded next to the files. The cache layout equals the Makefile's $(DL)
#   (BUILD_ROOT=$XOS_WORK, XB=$BUILD_ROOT/rootfs, DL=$XB/dl), so `make packages|rootfs` and `xavier-os build` find the files without copying.
# Never uploads: the only network operations are HTTP(S) GETs of the URLs in the lock file.
# Owner: ShipInstaller.

help_fetch() {
  cat <<EOF
Usage: $XOS_PROG fetch [--group build|kernel|bsp|all] [--id REGEX] [--check] [--accept-nvidia-eula] [--cache DIR] [--dry-run]

Download every pinned input of the chosen group from its vendor into the cache ($XOS_CACHE) and verify its sha256 against
xavier_os/lock/inputs.lock. Present, verified files are kept; a wrong file is removed and fetched again; an interrupted download resumes (.part).

  --group build   (default) what 'build' consumes: NVIDIA L4T + CUDA 12.6/12.2 debs, Ubuntu gcc-12/glibc-dev debs, the Arch Linux ARM base tarball, mise, the Omarchy source
  --group bsp     NVIDIA Jetson Linux R35.6.5 BSP + sample root filesystem (2.3 GB), only needed to flash a bare board
  --group kernel  kernel sources, cross toolchain and the XUSB firmware pins (only for '--kernel build')
  --group all     everything above
  --id REGEX      only rows whose id matches
  --check         verify what is in the cache, download nothing, exit 1 on a missing/wrong file
  --accept-nvidia-eula   record that you read and accept NVIDIA's licence terms for the NVIDIA downloads (otherwise an interactive prompt asks)
  --cache DIR     cache directory (default \$XOS_WORK/rootfs/dl)
  --dry-run       list what would be downloaded (id, size, vendor URL), write nothing

NVIDIA files are never redistributed by this project: they come from developer.nvidia.com / developer.download.nvidia.com / repo.download.nvidia.com.
The acknowledgement is recorded in <cache>/.xavier-os/nvidia-eula-accepted (date, user, how, hash of the pin file). Exit: 0 ok | 1 download/verify failed | 3 consent missing.
EOF
}

fetch_kinds() { # GROUP -> regex over inputs.lock kinds (same sets as lock/fetch.sh)
  case $1 in
    build) echo '^(deb-nvidia|deb-ubuntu|tarball-.*|file|alarm-tarball|alarm-package)$' ;;
    kernel) echo '^(kernel-src|toolchain|firmware)$' ;;
    bsp) echo '^bsp$' ;;
    all) echo '^(deb-nvidia|deb-ubuntu|tarball-.*|file|alarm-tarball|alarm-package|kernel-src|toolchain|firmware|bsp)$' ;;
    *) return 1 ;;
  esac
}

# The agreements the NVIDIA downloads fall under (URLs and the date the authors last saw them answer 200; docs/ship/LICENSES.md is the reference).
FETCH_EULA_LAST_SEEN=2026-11-13
FETCH_EULA_URLS=(
  "https://developer.download.nvidia.com/embedded/L4T/r35_Release_v6.5/release/Tegra_Software_License_Agreement-Tegra-Linux.txt"
  "https://developer.download.nvidia.com/embedded/L4T/r36_Release_v5.0/release/Tegra_Software_License_Agreement-Tegra-Linux.txt"
  "https://docs.nvidia.com/cuda/archive/12.2.2/eula/index.html"
  "https://docs.nvidia.com/cuda/archive/12.6.3/eula/index.html"
  "https://docs.nvidia.com/deeplearning/cudnn/backend/v9.10.2/reference/eula.html"
  "https://archive.docs.nvidia.com/nsight-compute/2024.3/CopyrightAndLicenses/index.html"
  "https://archive.docs.nvidia.com/nsight-systems/2024.5/CopyrightAndLicenses/index.html"
)

fetch_ack_text() {
  local u
  cat <<EOF

NVIDIA licence acknowledgement
------------------------------
$1 of the files about to be downloaded are NVIDIA software (Jetson Linux / L4T BSP, L4T userland debs, CUDA libraries, public sources) served from
NVIDIA's own servers:
    $2
They are NOT part of this project and are never redistributed by it. They are covered by NVIDIA's licence terms. Read them first:
EOF
  for u in "${FETCH_EULA_URLS[@]}"; do printf '    %s\n' "$u"; done
  cat <<EOF
(the first two are the NVIDIA Driver License Agreement shipped with L4T R35.6.5 and R36.5; the remaining links are CUDA, cuDNN and Nsight EULAs; URLs last seen working
 $FETCH_EULA_LAST_SEEN by the authors; if one has moved, find the agreement on developer.nvidia.com)
docs/ship/LICENSES.md of this tree says what each downloaded file is and under which terms it is used.
By continuing you confirm that you have read those terms and accept them on your own behalf. The acknowledgement is stored in
    $XOS_ACK_FILE
EOF
}

fetch_record_ack() { # VIA VENDOR-HOSTS
  local u
  mkdir -p "$(dirname "$XOS_ACK_FILE")"
  {
    echo "# NVIDIA licence acknowledgement recorded by $XOS_PROG fetch (local file; nothing is sent anywhere)"
    echo "accepted_utc=$(xos_utc)"
    echo "accepted_by=$(id -un)"
    echo "via=$1"
    echo "tool_version=$XOS_VERSION"
    echo "inputs_lock_sha256=$(xos_sha256 "$(xos_lock_file)")"
    echo "vendor_hosts=${2:-}"
    for u in "${FETCH_EULA_URLS[@]}"; do echo "eula_url=$u last_seen_by_authors=$FETCH_EULA_LAST_SEEN"; done
  } >"$XOS_ACK_FILE"
}

fetch_ack_current() {
  local u
  xos_nvidia_ack_ok || return 1
  for u in "${FETCH_EULA_URLS[@]}"; do
    grep -Fq "eula_url=$u " "$XOS_ACK_FILE" || return 1
  done
}

cmd_fetch() {
  local group=build idre='' check=0 accept=0 cache=''
  while (($#)); do
    case $1 in
      -h | --help) help_fetch; return 0 ;;
      --group) group=${2:?--group needs a value}; shift ;;
      --id) idre=${2:?--id needs a value}; shift ;;
      --check) check=1 ;;
      --accept-nvidia-eula) accept=1 ;;
      --cache) cache=${2:?--cache needs a directory}; shift ;;
      *) xos_usage_err "fetch: unknown argument $1" ;;
    esac
    shift
  done
  local kinds
  kinds=$(fetch_kinds "$group") || xos_usage_err "fetch: --group must be build, kernel, bsp or all"
  if [[ -n $cache ]]; then
    XOS_CACHE=$(xos_abspath "$cache")
    XOS_ACK_FILE=$XOS_CACHE/.xavier-os/nvidia-eula-accepted
  fi

  # 1. select the rows and decide what has to be downloaded
  local -a rows=() todo=()
  local row id sha size url dest pin n_nv=0 n_have=0 n_bad=0 n_new=0 hosts=''
  while IFS= read -r row; do rows+=("$row"); done < <(xos_lock_rows "$kinds")
  for row in "${rows[@]}"; do
    IFS=$'\t' read -r id _ _ sha size url dest _ _ pin _ _ <<<"$row"
    [[ -z $idre || $id =~ $idre ]] || continue
    if [[ -s $XOS_CACHE/$dest && $(xos_sha256 "$XOS_CACHE/$dest") == "$sha" ]]; then n_have=$((n_have + 1)); continue; fi
    todo+=("$row")
    if xos_is_nvidia_url "$url"; then
      n_nv=$((n_nv + 1))
      local h=${url#*://}
      h=${h%%/*}
      [[ " $hosts " == *" $h "* ]] || hosts="$hosts $h"
    fi
  done

  if ((check)); then
    for row in "${todo[@]}"; do
      IFS=$'\t' read -r id _ _ _ _ _ dest _ <<<"$row"
      echo "MISSING/WRONG: $dest"
    done
    echo "fetch --check: group=$group: ${#rows[@]} pinned rows, $n_have verified, ${#todo[@]} missing or wrong -> $XOS_CACHE"
    ((${#todo[@]} == 0)) || return 1
    return 0
  fi

  # 2. consent for NVIDIA bytes (before the first download)
  if ((n_nv > 0)) && ! fetch_ack_current; then
    if ((DRY)); then
      xos_info "(dry-run) $n_nv NVIDIA file(s) would need your licence acknowledgement first (--accept-nvidia-eula or the interactive prompt)"
    else
      fetch_ack_text "$n_nv" "${hosts# }"
      if ((accept)); then
        fetch_record_ack flag "${hosts# }"
        xos_info "NVIDIA licence acknowledged via --accept-nvidia-eula (recorded)."
      elif xos_confirm_phrase 'I ACCEPT' "Type I ACCEPT to continue, anything else aborts:"; then
        fetch_record_ack interactive "${hosts# }"
        xos_info "NVIDIA licence acknowledged (recorded)."
      else
        xos_die -c 3 "NVIDIA licence not acknowledged: nothing downloaded. Re-run interactively, or pass --accept-nvidia-eula after reading the terms."
      fi
    fi
  fi

  # 3. download + verify (resumable; a wrong file never stays)
  if ((DRY)); then
    for row in "${todo[@]}"; do
      IFS=$'\t' read -r id _ _ _ size url dest _ <<<"$row"
      printf '[dry-run] would fetch %s (%s B) <- %s%s\n' "$dest" "$size" "$url" "$(xos_is_nvidia_url "$url" && echo '  [NVIDIA]')"
    done
    echo "fetch: group=$group: ${#rows[@]} pinned rows, $n_have already verified, ${#todo[@]} to fetch -> $XOS_CACHE"
    return 0
  fi
  mkdir -p "$XOS_CACHE"
  local f part got
  local -a copts=(-fLsS)
  [[ -t 2 ]] && copts=(-fL --progress-bar)
  for row in "${todo[@]}"; do
    IFS=$'\t' read -r id _ _ sha size url dest _ _ pin _ _ <<<"$row"
    f=$XOS_CACHE/$dest part=$f.part
    mkdir -p "$(dirname "$f")"
    if [[ -s $f ]]; then echo "fetch: $dest has the wrong sha256, removing"; rm -f "$f"; fi
    # a complete .part from an interrupted move/verify
    if [[ -s $part && $(xos_sha256 "$part") == "$sha" ]]; then mv "$part" "$f"; n_new=$((n_new + 1)); echo "fetch: $dest (completed from .part)"; continue; fi
    # An unknown-size partial cannot be distinguished from a complete corrupt file.
    if [[ -s $part ]] && { [[ ! $size =~ ^[0-9]+$ ]] || (($(wc -c <"$part") >= size)); }; then rm -f "$part"; fi
    if [[ $size =~ ^[0-9]+$ ]]; then
      echo "fetch: $dest ($((size / 1048576 + 1)) MiB) <- ${url%%\?*}"
    else
      echo "fetch: $dest (size unknown) <- ${url%%\?*}"
    fi
    if ! curl "${copts[@]}" --retry 4 --retry-all-errors --retry-delay 3 --connect-timeout 20 -C - -o "$part" "$url"; then
      echo "fetch: download of $url failed (the partial file is kept, re-run to resume)" >&2
      n_bad=$((n_bad + 1))
      continue
    fi
    got=$(xos_sha256 "$part")
    if [[ $got == "$sha" ]]; then
      mv "$part" "$f"
      n_new=$((n_new + 1))
    else
      echo "fetch: sha256 MISMATCH for $dest (got $got, lock $sha); pin=$pin" >&2
      [[ $pin == hashed ]] || echo "fetch: this input is pinned '$pin': the upstream may have changed under the same URL (see the notes in xavier_os/lock/inputs.lock)" >&2
      rm -f "$part"
      n_bad=$((n_bad + 1))
    fi
  done
  echo "fetch: group=$group: ${#rows[@]} pinned rows: $n_have already verified, $n_new fetched, $n_bad failed -> $XOS_CACHE"
  ((n_bad == 0)) || return 1
}
