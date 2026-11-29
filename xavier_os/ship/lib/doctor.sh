#!/usr/bin/env bash
# doctor.sh - `xavier-os doctor`: prerequisites of the workstation and (read-only, over ssh) the state of the board. SOURCED by xavier-os.
# Purpose: say, before anything is downloaded, built or flashed, what is missing and what to do about it.
# Why: the pipeline is long (a 3.5 GB fetch, ~1.5 h of package builds under qemu, a physical flash); failing early with a hint is cheaper.
# Read-only everywhere: the board probe (lib/board-probe.sh) is a reviewed, read-only script, `--dry-run` prints the ssh command instead of running it.
# Owner: ShipInstaller.

help_doctor() {
  cat <<EOF
Usage: $XOS_PROG doctor [--scope workstation|flash|board|all] [--no-board] [--dry-run]

Check the prerequisites of this machine and, when XOS_BOARD_HOST is set, the state of the board. Nothing is modified.

  workstation  OS/arch, bash, disk space, container engine, qemu-user binfmt (x86_64 hosts), make/GNU tar/zstd/curl/rsync, config
  flash        what flashing needs: Linux x86_64, qemu-aarch64-static, lsusb, bzip2/xz/python3, the BSP under XOS_L4T_DIR, a board in recovery mode
  board        read-only ssh probe: L4T release, model/memory, root device and ext4 features, free space, serial console, kernel,
               boot slot (UEFI RootfsStatusSlotA, nvbootctrl), extlinux DEFAULT, power mode
  all          (default) the three above; the board part is skipped with a note when XOS_BOARD_HOST is not configured

  --no-board   skip the ssh probe
  --dry-run    print the ssh command that would be run instead of connecting

Exit: 0 no FAIL (WARN is allowed) | 1 at least one FAIL | 2 usage.
macOS is reported honestly: it is not a supported build or flash host (Docker Desktop has no qemu binfmt registration we can verify, and USB flashing needs a
real Linux host, flash-playbook 6b); doctor, export, validate and install-onboard (over ssh) are the parts that make sense there.
EOF
}

doctor_workstation() {
  local os arch free need
  echo "== workstation"
  os=$(uname -s) arch=$(uname -m)
  case $os in
    Linux) chk_pass "OS Linux ($arch)" ;;
    Darwin)
      chk_warn "OS macOS ($arch): not a supported build/flash host"
      chk_hint "use a Linux machine (x86_64 recommended) for 'build' and 'flash-plan'; this machine can run doctor, export, validate and install-onboard"
      ;;
    *) chk_fail "OS $os is not supported" ;;
  esac
  case $arch in
    x86_64 | amd64) chk_pass "architecture x86_64 (flash tools and qemu-user cross-build path both verified here by the project)" ;;
    aarch64 | arm64) chk_warn "architecture $arch: package builds run natively in an aarch64 container, but NVIDIA's flash tools are x86_64 binaries [INFERENCE, not exercised]: flash from an x86_64 Linux machine" ;;
    *) chk_warn "architecture $arch is untested" ;;
  esac

  if ((BASH_VERSINFO[0] >= 4)); then chk_pass "bash $BASH_VERSION"; else chk_fail "bash $BASH_VERSION: the lock/ scripts need bash >= 4"; fi

  need=$XOS_MIN_FREE_GB
  free=$(xos_free_gb "$XOS_WORK")
  if [[ -z $free ]]; then chk_warn "cannot determine free space below $XOS_WORK"
  elif ((free >= need)); then chk_pass "$free GiB free below $XOS_WORK (>= $need GiB: downloads, package repo, rootfs; kernel builds need about 40 GiB more)"
  else chk_fail "only $free GiB free below $XOS_WORK (need $need GiB); set XOS_WORK to a bigger disk"; fi

  # container engine (the Makefile calls `docker`)
  if xos_have docker; then
    if xos_timeout 20 docker info >/dev/null 2>&1; then chk_pass "docker usable ($(docker --version 2>/dev/null | cut -d, -f1))"
    else chk_fail "docker is installed but 'docker info' fails (daemon not running, or $USER not in the docker group)"; fi
  elif xos_have podman; then
    chk_warn "podman found but no docker command: the Makefile calls docker; install podman-docker (the shim) [UNTESTED: our builds ran on docker]"
  else
    chk_fail "no container engine (docker); needed for 'build' (aarch64 Arch container)"
    chk_hint "Debian/Ubuntu: apt install docker.io | Fedora: dnf install docker (or moby-engine)"
  fi
  # qemu-user for aarch64 containers on an x86_64 host
  case $arch in
    x86_64 | amd64)
      if [[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then chk_pass "qemu-user binfmt for aarch64 registered"
      elif [[ $os == Linux ]]; then
        chk_fail "no qemu-aarch64 binfmt registration (aarch64 containers cannot run)"
        chk_hint "Debian/Ubuntu: apt install qemu-user-static binfmt-support | Fedora: dnf install qemu-user-static"
      else chk_skip "qemu binfmt (only meaningful on a Linux host)"; fi
      ;;
    *) chk_skip "qemu-user binfmt (native $arch host)" ;;
  esac

  local t miss=''
  for t in make curl zstd rsync git awk; do xos_have "$t" || miss="$miss $t"; done
  if [[ -z $miss ]]; then chk_pass "make curl zstd rsync git awk present"; else chk_fail "missing tools:$miss"; fi
  if xos_have sha256sum || xos_have shasum || xos_have openssl; then chk_pass "sha256 tool present"; else chk_fail "no sha256sum/shasum/openssl"; fi
  if tar --version 2>/dev/null | head -n1 | grep -q 'GNU tar'; then chk_pass "GNU tar (deterministic tarballs: --sort/--clamp-mtime)"
  elif xos_have gtar; then chk_pass "GNU tar as gtar"
  else
    chk_warn "tar is not GNU tar: 'export' falls back to bsdtar (still deterministic), but 'build' (make rootfs) needs GNU tar"
  fi
  if xos_have ssh; then chk_pass "ssh client ($(ssh -V 2>&1 | head -n1))"; else chk_fail "no ssh client"; fi
  if [[ $os == Linux ]]; then
    if xos_have sudo && sudo -n true 2>/dev/null; then chk_pass "sudo without a password (make rootfs runs 'sudo -n tar')"
    else chk_warn "no passwordless sudo here: 'build' (make rootfs) needs 'sudo -n'; flash-plan uses sudo interactively"; fi
  fi

  if [[ -f $XOS_CONFIG_FILE ]]; then chk_pass "config $XOS_CONFIG_FILE"
  else chk_warn "no config file $XOS_CONFIG_FILE (defaults in use); '$XOS_PROG init' writes a template"; fi
  chk_info "work area $XOS_WORK; hostname '$XOS_HOSTNAME', user '$XOS_USER' (rootfs identity)"
  if [[ -n $XOS_SSH_PUBKEY ]]; then
    if [[ -s $XOS_SSH_PUBKEY ]]; then chk_pass "ssh public key for the board user: $XOS_SSH_PUBKEY"; else chk_fail "XOS_SSH_PUBKEY=$XOS_SSH_PUBKEY is not a readable file"; fi
  else chk_warn "XOS_SSH_PUBKEY not set: the rootfs would get a placeholder authorized_keys (you could not log in over ssh)"; fi
  if xos_nvidia_ack_ok; then chk_pass "NVIDIA licence acknowledgement recorded ($XOS_ACK_FILE)"
  else chk_info "NVIDIA licence not acknowledged yet ('$XOS_PROG fetch' asks)"; fi
}

doctor_flash() { # strict (1 = explicit --scope flash: unmet = FAIL; 0 = part of 'all': unmet = WARN)
  local strict=${1:-1} fk=chk_fail
  ((strict)) || fk=chk_warn
  echo "== flash host (only needed once, for a board that has no L4T R35.6.5 yet)"
  local os arch t
  os=$(uname -s) arch=$(uname -m)
  if [[ $os != Linux ]]; then "$fk" "flashing needs a real Linux host with USB (not WSL, not macOS); this is $os"; return; fi
  [[ $arch == x86_64 || $arch == amd64 ]] || chk_warn "flash host is $arch; NVIDIA's flash tools are x86_64 [INFERENCE]"
  for t in qemu-aarch64-static bzip2 xz python3 lsusb sudo; do
    if xos_have "$t"; then chk_pass "$t"; else "$fk" "$t missing (see scripts/flash/preflight_host.sh for the package names)"; fi
  done
  if xos_have mkbootimg; then chk_pass "mkbootimg"; else chk_warn "mkbootimg missing (scripts/flash/preflight_host.sh lists it; the BSP may carry its own copy [INFERENCE])"; fi
  if [[ -x $XOS_L4T_DIR/Linux_for_Tegra/tools/kernel_flash/l4t_initrd_flash.sh ]]; then chk_pass "BSP extracted at $XOS_L4T_DIR/Linux_for_Tegra"
  else chk_info "BSP not extracted at $XOS_L4T_DIR yet ('$XOS_PROG fetch --group bsp', then '$XOS_PROG flash-plan')"; fi
  if xos_have lsusb; then
    if lsusb 2>/dev/null | grep -qiE '0955:(7019|7023|7418|7723|7e18)'; then chk_pass "a Jetson is visible in USB recovery mode (0955:xxxx)"
    else chk_info "no Jetson in USB recovery mode right now (needed only at flash time: power off, hold RECOVERY, press and release POWER, release RECOVERY)"; fi
  fi
}

doctor_serial_host() {
  local found=''
  local d
  for d in /dev/serial/by-id/* /dev/ttyUSB* /dev/cu.usbserial*; do [[ -e $d ]] && found="$found $d"; done
  if [[ -n $found ]]; then chk_pass "serial adapter(s) on this workstation:$found (the board's micro-USB debug port is a 4-port FTDI)"
  else
    chk_warn "no USB serial adapter seen on this workstation"
    chk_hint "a serial console (115200 8N1 on the board's micro-USB port) is optional for the happy path but is the only recovery route for a boot hang or the UEFI RootfsStatus lockout"
  fi
}

# doctor_board: one read-only ssh round trip, then interpret
doctor_board() {
  echo "== board"
  if [[ -z $XOS_BOARD_HOST ]]; then
    chk_skip "no board address (XOS_BOARD_HOST); set it to an ssh alias or user@host to check the board"
    return
  fi
  xos_ssh_build
  if ((DRY)); then
    printf '[dry-run] '
    printf '%q ' "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" 'sh -s'
    printf '< %s\n' "$XOS_SHIP/lib/board-probe.sh"
    chk_skip "board probe not run (--dry-run)"
    return
  fi
  local out rc=0
  out=$(xos_timeout 60 "${XOS_SSH_ARGV[@]}" "$XOS_BOARD_HOST" 'sh -s' <"$XOS_SHIP/lib/board-probe.sh" 2>&1) || rc=$?
  if ((rc != 0)) && ! grep -q '^probe_version=' <<<"$out"; then
    chk_fail "cannot run the probe on $XOS_BOARD_HOST over ssh (exit $rc): $(tail -n1 <<<"$out")"
    chk_hint "key-based login must work non-interactively: 'ssh $XOS_BOARD_HOST true'; connect once by hand to accept the host key; set XOS_SSH_KEY / XOS_SSH_OPTS if needed"
    return
  fi
  board_interpret "$out"
}

board_interpret() {
  local -A B=()
  local line k
  while IFS= read -r line; do
    [[ $line == *=* ]] || continue
    k=${line%%=*}
    B[$k]=${line#*=}
  done <<<"$1"
  b() { printf '%s' "${B[$1]:-}"; }

  chk_pass "ssh to $XOS_BOARD_HOST works (user $(b whoami), sudo without password: $(b sudo_nopasswd))"
  [[ $(b sudo_nopasswd) != no ]] || { chk_warn "no passwordless sudo for $(b whoami): install-onboard and the on-board scripts need root"; chk_hint "grant it once on the board: echo '$(b whoami) ALL=(ALL) NOPASSWD: ALL' | sudo tee /etc/sudoers.d/90-$(b whoami)"; }

  local model mem l4t rootsrc feat free cmd pm rs
  model=$(b model)
  case $model in
    *Jetson*AGX* | *p2972*) chk_pass "model: $model" ;;
    '') chk_warn "model unreadable (/proc/device-tree/model)" ;;
    *) chk_fail "model '$model' is not an AGX Xavier devkit"; chk_hint "this project targets the AGX Xavier (Tegra194, p2972-0000)" ;;
  esac
  mem=$(b mem_total_kb)
  if [[ $mem =~ ^[0-9]+$ ]]; then
    if ((mem > 29 * 1048576 && mem < 34 * 1048576)); then chk_pass "memory $((mem / 1048576)) GiB (32 GB devkit, the only SKU the project tested)"
    else chk_warn "memory $((mem / 1048576)) GiB: other SKUs are untested [INFERENCE: should work]"; fi
  fi

  l4t=$(b l4t_release)
  if [[ $l4t == *"R35"*"REVISION: 6.5"* ]]; then chk_pass "L4T $l4t"
  elif [[ $l4t == *R35* ]]; then chk_warn "L4T is R35 but not 6.5 (${l4t%%,*}${l4t#*,}): the pins and the UEFI firmware are R35.6.5; flash-plan reflashes to it"
  elif [[ $l4t == *R36* ]]; then chk_warn "L4T R36 ($l4t): not the tested bootloader generation (R35.6.5)"
  elif [[ -z $l4t ]]; then chk_warn "no /etc/nv_tegra_release: a bare/non-NVIDIA system or already our Arch image without the l4t packages"
  else chk_warn "L4T release '$l4t'"; fi
  chk_info "OS: $(b os); kernel $(b kernel); hostname $(b hostname)${B[xavier_os_release]:+; xavier-os release file: ${B[xavier_os_release]}}"
  case $(b kernel) in
    *xavier*) chk_info "running a project (mainline) kernel" ;;
    *-tegra) chk_info "running NVIDIA's stock kernel (the safe fallback entry)" ;;
  esac

  rootsrc=$(b root_source)
  case $rootsrc in
    /dev/nvme0n1p1) chk_pass "root is on the NVMe ($rootsrc, $(b root_fstype))" ;;
    /dev/mmcblk0p1) chk_warn "root is on the eMMC ($rootsrc): the flow expects the NVMe (docs/ship/INSTALL.md)" ;;
    '') chk_warn "root device unknown" ;;
    *) chk_info "root on $rootsrc ($(b root_fstype))" ;;
  esac
  if [[ $(b nvme_block) == yes ]]; then chk_pass "NVMe present: $(b nvme_model)"
  else chk_warn "no /dev/nvme0n1 (M.2 Key M SSD not seen)"; chk_hint "an NVMe is required for the full install (docs/ship/INSTALL.md)"; fi
  feat=$(b root_ext4_features)
  if [[ -n $feat ]]; then
    if [[ " $feat " == *" metadata_csum_seed "* ]]; then
      chk_fail "root filesystem has ext4 metadata_csum_seed: UEFI will ignore extlinux and boot the kernel partition instead"
      chk_hint "re-flash with MKE2FS_CONFIG from scripts/flash/make_mke2fs_conf.sh (flash-plan does); see docs/ship/TROUBLESHOOTING.md"
    else chk_pass "root ext4 features have no metadata_csum_seed"; fi
  else chk_skip "ext4 features unreadable (needs sudo dumpe2fs)"; fi

  free=$(b root_free_kb)
  if [[ $free =~ ^[0-9]+$ ]]; then
    free=$((free / 1048576))
    if ((free >= 30)); then chk_pass "$free GiB free on /"
    elif ((free >= 14)); then chk_warn "$free GiB free on /: the Omarchy install needs >= 14 GiB, models and builds more"
    else chk_fail "$free GiB free on /: install_omarchy_desktop.sh needs >= 14 GiB"; fi
  fi

  cmd=$(b cmdline)
  if [[ $(b serial_tty) == yes && $cmd == *console=ttyTCU0* ]]; then chk_pass "serial console ttyTCU0 present and on the kernel command line"
  elif [[ $(b serial_tty) == yes ]]; then chk_warn "ttyTCU0 exists but console=ttyTCU0 is not on the kernel command line"
  else chk_warn "no /dev/ttyTCU0 on the board"; fi
  doctor_serial_host

  # power mode (read-only)
  pm=$(b nvpmodel_query)
  if [[ -n $pm ]]; then chk_info "power mode: $pm (default ID in /etc/nvpmodel.conf: $(b nvpmodel_default)); the project never changes it. GPU/EMC clocks are capped in 15 W modes (docs/ship/SUPPORT-MATRIX.md)"
  else chk_info "power mode unreadable (nvpmodel needs root)"; fi

  # boot slot / UEFI guidance
  rs=$(b rootfs_status_slot_a)
  case $rs in
    00000000) chk_pass "UEFI RootfsStatusSlotA = 0 (Normal)" ;;
    ff000000) chk_fail "UEFI RootfsStatusSlotA = 0xFF (Unbootable): L4TLauncher forces a recovery boot and never loads your kernel"
      chk_hint "reset it: UEFI menu (ESC) > Device Manager > NVIDIA Configuration > L4T Configuration > OS chain A status = Normal; see docs/ship/TROUBLESHOOTING.md" ;;
    '') chk_info "RootfsStatusSlotA not readable (efivarfs absent: kernel booted with efi=noruntime, or no root)" ;;
    *) chk_warn "RootfsStatusSlotA = 0x$rs (unexpected; see docs/ship/TROUBLESHOOTING.md)" ;;
  esac
  if [[ -n $(b nvbootctrl_rootfs) || -n $(b nvbootctrl_bootloader) ]]; then
    chk_info "nvbootctrl bootloader: $(b nvbootctrl_bootloader)"
    chk_info "nvbootctrl rootfs: $(b nvbootctrl_rootfs)"
    chk_hint "a slot with a retry count that reaches 0 is locked: after 3 starts without 'nvbootctrl verify' (nv-update-verifier does it on a good boot) power-cycle instead of pressing reset"
  else chk_info "nvbootctrl gave no output (not installed, or needs root)"; fi
  if [[ -n $(b extlinux_default) ]]; then
    chk_info "extlinux DEFAULT '$(b extlinux_default)', TIMEOUT $(b extlinux_timeout) (units of 0.1 s), labels: $(b extlinux_labels)"
    [[ $(b extlinux_timeout) != 0 ]] || chk_warn "extlinux TIMEOUT 0: the boot menu is never shown, no key can select a rescue entry"
  else chk_info "no /boot/extlinux/extlinux.conf readable"; fi
  [[ -z $(b gpu_load_unit) ]] || chk_info "xavier-gpu-load.service: $(b gpu_load_unit); ufw: ${B[ufw_enabled]:-n/a}"
  if [[ $(b sshd_active) == active ]]; then chk_pass "sshd active"; else chk_warn "sshd state '$(b sshd_active)'"; fi
}

cmd_doctor() {
  local scope=all board=1
  while (($#)); do
    case $1 in
      -h | --help) help_doctor; return 0 ;;
      --scope) scope=${2:?--scope needs a value}; shift ;;
      --no-board) board=0 ;;
      *) xos_usage_err "doctor: unknown argument $1" ;;
    esac
    shift
  done
  case $scope in workstation | flash | board | all) ;; *) xos_usage_err "doctor: --scope must be workstation, flash, board or all" ;; esac
  CHK_PASS=0 CHK_WARN=0 CHK_FAIL=0 CHK_SKIP=0
  [[ $scope != workstation && $scope != all ]] || doctor_workstation
  if [[ $scope == flash ]]; then doctor_flash 1; elif [[ $scope == all ]]; then doctor_flash 0; fi
  if [[ $scope == board || ( $scope == all && $board == 1 ) ]]; then doctor_board; fi
  echo
  printf 'doctor: %d pass, %d warn, %d fail, %d skipped\n' "$CHK_PASS" "$CHK_WARN" "$CHK_FAIL" "$CHK_SKIP"
  ((CHK_FAIL == 0)) || return 1
}
