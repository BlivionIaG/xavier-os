#!/usr/bin/env bash
# onboard.sh - `xavier-os install-onboard`: the on-board half, driven from the workstation over ssh. SOURCED.
# Purpose: after the board runs the Arch system (xavier-os image), install the Omarchy desktop, switch the firewall on without locking ssh out, and install the
#   GPU service units, by uploading the repository's own scripts and the packages built by `xavier-os build` and running them as root on the board.
# Why: these steps are the existing, board-tested scripts (install_omarchy_desktop.sh, enable_ufw.sh, stage_mainline_e4.sh); this file only supplies the user's
#   host/user and the upload. Without --yes (or with --dry-run) it prints the commands and touches nothing, not even over ssh.
# Owner: ShipInstaller.

ONB_REMOTE=/tmp/xavier-onboard
ONB_SCRIPTS=$XOS_DIR/scripts

help_install_onboard() {
  cat <<EOF
Usage: $XOS_PROG install-onboard [--step desktop|firewall|gpu|all] [--autostart off|l2] [--monitor-mode MODE] [--yes] [--dry-run] [--force]

Install the on-board software on the board $XOS_BOARD_HOST (XOS_BOARD_HOST), as user '$XOS_USER' for the desktop session. Prints the plan; --yes runs it.

  desktop   upload install_omarchy_desktop.sh and the omarchy-desktop / omarchy-jetson-platform packages from $XOS_REPO, run it with --dry-run (read-only
            preflight + dependency resolution), then for real: Omarchy 4.5 desktop (Hyprland, CPU rendering), --autostart off or l2 (default off)
  firewall  scripts/omarchy/enable_ufw.sh plan, then apply: ufw with ssh allowed FIRST, a lockout guard timer, verification over fresh ssh connections, automatic rollback
  gpu       upload stage_mainline_e4.sh, install the R36 userland packages (pacman -U of the l4t-r36-* and xavier-userland-select packages from $XOS_REPO) and the
            overlay that holds xavier-gpu-load.service / xavier-dockerd (stage_mainline_e4.sh pkgs, config). Kernel staging and the boot label are NOT done here:
            they wait for the kernel distribution decision (docs/ship/SUPPORT-MATRIX.md)
  all       (default) desktop, firewall, gpu in that order

  --autostart l2|off   SDDM autologin into the desktop on mainline kernels (default off; install_omarchy_desktop.sh --autostart)
  --monitor-mode MODE  desktop monitor mode (default 1920x1080@60; '4K@60 on the CPU renderer keeps all 8 cores busy')
  --yes                execute (needs ssh key login, passwordless sudo on the board, a Linux or macOS workstation)
  --force              continue although the board probe reports a FAIL (not recommended)

The scripts are the authors' board-tested ones; their results on a second board are [UNTESTED]. Each is idempotent and has its own rollback
(remove_omarchy_desktop.sh, enable_ufw.sh rollback, stage_mainline_e4.sh unconfig/unpkgs). Exit: 0 ok | 1 a step failed | 2 usage | 3 refused | 4 blocked.
EOF
}

onb_pkg_files() { # PATTERN... -> existing files of the repo, one per line
  local pat f
  for pat in "$@"; do
    for f in "$XOS_REPO"/$pat; do [[ -e $f ]] && printf '%s\n' "$f"; done
  done
}

# onb_upload SRC... : stream files into $ONB_REMOTE on the board (flat), no scp needed
onb_upload() {
  local -a files=("$@")
  local d f
  if ((DRY)); then
    printf '[dry-run] (tar -C <dir> -cf - <file> | ssh %s %q) for:' "$XOS_BOARD_HOST" "mkdir -p $ONB_REMOTE && tar -C $ONB_REMOTE -xf -"
    for f in "${files[@]}"; do printf ' %s' "$f"; done
    printf '\n'
    return 0
  fi
  xos_ssh_build
  for f in "${files[@]}"; do
    d=$(dirname "$f")
    tar -C "$d" -cf - "$(basename "$f")" | "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" "mkdir -p $ONB_REMOTE && tar -C $ONB_REMOTE -xf -"
  done
}

onb_ssh() { # onb_ssh REMOTE-COMMAND-STRING
  if ((DRY)); then printf '[dry-run] ssh %s %q\n' "$XOS_BOARD_HOST" "$1"; return 0; fi
  printf '+ ssh %s %q\n' "$XOS_BOARD_HOST" "$1" >&2
  xos_board "$1"
}

onb_desktop() {
  local script=$ONB_SCRIPTS/omarchy/install_omarchy_desktop.sh
  [[ -r $script ]] || xos_die -c 3 "missing $script"
  local -a pk=()
  local f
  while IFS= read -r f; do [[ -z $f ]] || pk+=("$f"); done < <(onb_pkg_files 'omarchy-desktop-*.pkg.tar.*' 'omarchy-jetson-platform-*.pkg.tar.*' SHA256SUMS)
  if ((${#pk[@]} < 3)) && ! ((DRY)); then
    xos_die -c 3 "the omarchy-desktop and omarchy-jetson-platform packages are not in $XOS_REPO: run '$XOS_PROG build' first"
  fi
  xos_info "-- desktop: Omarchy via install_omarchy_desktop.sh (user $XOS_USER)"
  # upload into a pkgs/ subdirectory so the script's --pkg-dir sees only its own files
  onb_ssh "rm -rf $ONB_REMOTE/pkgs && mkdir -p $ONB_REMOTE/pkgs"
  if ((DRY)); then
    printf '[dry-run] upload %s -> %s/\n' "$script" "$ONB_REMOTE"
    printf '[dry-run] upload %s -> %s/pkgs/\n' "${pk[*]:-<omarchy-desktop-*.pkg.tar.* omarchy-jetson-platform-*.pkg.tar.* SHA256SUMS from $XOS_REPO>}" "$ONB_REMOTE"
  else
    onb_upload "$script"
    local d
    for f in "${pk[@]}"; do
      d=$(dirname "$f")
      tar -C "$d" -cf - "$(basename "$f")" | "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" "tar -C $ONB_REMOTE/pkgs -xf -"
    done
  fi
  local common="--pkg-dir $ONB_REMOTE/pkgs --user $XOS_USER --autostart ${ONB_AUTOSTART:-off} --monitor-mode ${ONB_MONITOR:-1920x1080@60}"
  onb_ssh "sudo bash $ONB_REMOTE/install_omarchy_desktop.sh --dry-run $common"
  onb_ssh "sudo bash $ONB_REMOTE/install_omarchy_desktop.sh $common"
}

onb_firewall() {
  local script=$ONB_SCRIPTS/omarchy/enable_ufw.sh
  xos_info "-- firewall: ufw with ssh allowed first (enable_ufw.sh, runs here, drives the board over ssh)"
  if [[ ! -r $script ]]; then
    xos_warn "$script not found in this tree: the firewall step is skipped"
    return 0
  fi
  # enable_ufw.sh has an optional 'second machine' reachability probe, an ssh command the user may configure (XOS_PEER_SSH). `false` makes it fail at once, which the script
  # reports as 'not exercised': nothing is contacted that the user did not name for this step.
  xos_note "the optional second-machine reachability check of enable_ufw.sh is disabled here (reported as 'not exercised'); verify TCP/22 from another machine yourself after the apply"
  xos_run env XAVIER_HOST="$XOS_BOARD_HOST" XOS_PEER_SSH=false bash "$script" plan
  xos_run env XAVIER_HOST="$XOS_BOARD_HOST" XOS_PEER_SSH=false bash "$script" apply
}

onb_gpu() {
  local script=$ONB_SCRIPTS/usb/stage_mainline_e4.sh
  [[ -r $script ]] || xos_die -c 3 "missing $script"
  local -a pk=()
  local f
  while IFS= read -r f; do [[ -z $f ]] || pk+=("$f"); done < <(onb_pkg_files 'l4t-r36-*.pkg.tar.*' 'xavier-userland-select-*.pkg.tar.*' 'cuda-compat-12-6-*.pkg.tar.*' 'cuda-compat-12-9-*.pkg.tar.*')
  xos_info "-- gpu: R36 userland packages + the loader/unit overlay (stage_mainline_e4.sh pkgs, config)"
  xos_note "kernel staging (stage_mainline_e4.sh stage) and the boot label are NOT part of this step: BLOCKED on the kernel distribution decision (docs/ship/SUPPORT-MATRIX.md); the overlay's units are inert on a kernel whose release does not end in -gpu (ConditionKernelVersion)"
  if ((${#pk[@]} == 0)) && ! ((DRY)); then
    xos_die -c 3 "no l4t-r36-*/xavier-userland-select packages in $XOS_REPO: run '$XOS_PROG build' first"
  fi
  onb_ssh "rm -rf $ONB_REMOTE/r36 && mkdir -p $ONB_REMOTE/r36"
  if ((DRY)); then
    printf '[dry-run] upload %s -> %s/\n' "$script" "$ONB_REMOTE"
    printf '[dry-run] upload %s -> %s/r36/\n' "${pk[*]:-<l4t-r36-*, xavier-userland-select-*, cuda-compat-12-6-*, cuda-compat-12-9-* from $XOS_REPO>}" "$ONB_REMOTE"
  else
    onb_upload "$script"
    xos_ssh_build
    local d
    for f in "${pk[@]}"; do
      d=$(dirname "$f")
      tar -C "$d" -cf - "$(basename "$f")" | "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" "tar -C $ONB_REMOTE/r36 -xf -"
    done
  fi
  onb_ssh "sudo bash $ONB_REMOTE/stage_mainline_e4.sh pkgs --pkgdir $ONB_REMOTE/r36 --compat both --dry-run"
  onb_ssh "sudo bash $ONB_REMOTE/stage_mainline_e4.sh pkgs --pkgdir $ONB_REMOTE/r36 --compat both"
  onb_ssh "sudo bash $ONB_REMOTE/stage_mainline_e4.sh config --dry-run"
  onb_ssh "sudo bash $ONB_REMOTE/stage_mainline_e4.sh config"
}

cmd_install_onboard() {
  local step=all force=0
  ONB_AUTOSTART='' ONB_MONITOR=''
  while (($#)); do
    case $1 in
      -h | --help) help_install_onboard; return 0 ;;
      --step) step=${2:?--step needs a value}; shift ;;
      --autostart) ONB_AUTOSTART=${2:?--autostart needs off|l2}; shift ;;
      --monitor-mode) ONB_MONITOR=${2:?--monitor-mode needs a value}; shift ;;
      --yes) YES=1 ;;
      --force) force=1 ;;
      *) xos_usage_err "install-onboard: unknown argument $1" ;;
    esac
    shift
  done
  case $step in desktop | firewall | gpu | all) ;; *) xos_usage_err "install-onboard: --step must be desktop, firewall, gpu or all" ;; esac
  case ${ONB_AUTOSTART:-off} in off | l2) ;; *) xos_usage_err "install-onboard: --autostart must be off or l2" ;; esac
  xos_need_board
  local execute=$YES
  if ((!execute)) && ((!DRY)); then
    DRY=1
    xos_note "plan only: nothing is run and the board is not contacted (add --yes to execute)"
  fi
  if ((execute)) && ! ((DRY)); then
    local out
    xos_ssh_build
    out=$(xos_timeout 60 "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" 'sh -s' <"$XOS_SHIP/lib/board-probe.sh" 2>&1) || true
    grep -q '^probe_version=' <<<"$out" || xos_die -c 3 "cannot reach $XOS_BOARD_HOST over ssh (key login, host key accepted?): $(tail -n1 <<<"$out")"
    CHK_FAIL=0
    board_interpret "$out" >/dev/null
    if ((CHK_FAIL > 0 && !force)); then
      board_interpret "$out" | grep -E 'FAIL|->' || true
      xos_die -c 3 "the board probe reports $CHK_FAIL FAIL; fix them ('$XOS_PROG doctor') or pass --force"
    fi
  fi
  case $step in desktop | all) onb_desktop ;; esac
  case $step in firewall | all) onb_firewall ;; esac
  case $step in gpu | all) onb_gpu ;; esac
}
