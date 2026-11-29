#!/usr/bin/env bash
# build.sh - `xavier-os build`: build the packages and the rootfs from the pinned inputs by wrapping the existing make targets. SOURCED.
# Purpose: one command from "inputs fetched" to "rootfs tarball + package repo", with the user's own hostname/user/ssh key in the image and no path of ours.
# Why: xavier_os/Makefile is the pipeline (ADR 0012); this file only (1) refuses early when a prerequisite is missing, (2) maps the user's config onto
#   the Makefile/script variables, (3) handles the one package that cannot be built from the pinned snapshot (omarchy-desktop, report 20 G13).
# The kernel step follows docs/decisions/0017-distribution-model.md D2: every user builds their own kernel with their own module-signing key (--kernel build);
# --kernel prebuilt is gated (needs the licence audit and a user decision) and exits 4.
# Owner: ShipInstaller.

help_build() {
  cat <<EOF
Usage: $XOS_PROG build [--target all|packages|rootfs|verify|kernel] [--kernel prebuilt|build] [--profile boot|gpu] [--no-snapshot] [--dry-run]

Build from the pinned inputs in the cache ($XOS_CACHE). Runs on a Linux builder with docker (and qemu-user binfmt on x86_64): see '$XOS_PROG doctor'.

  --target packages  all PKGBUILDs except omarchy-desktop (make packages: pinned Arch Linux ARM snapshot, SOURCE_DATE_EPOCH from lock/)
  --target rootfs    rootfs tree + deterministic tarball with YOUR hostname ($XOS_HOSTNAME), user ($XOS_USER) and ssh public key (XOS_SSH_PUBKEY)
  --target verify    make verify-lock against the rootfs tree
  --target all       (default) desktop package, packages, rootfs, verify; the kernel is a separate decision: --target kernel
  --target kernel    --kernel build (also XOS_KERNEL): the recipe of the running kernel with YOUR module-signing key (ADR 0017 D2), about 70 min at 4 CPUs, 40 GB;
                     --kernel prebuilt is gated and exits 4 (nothing is distributed)
  --profile P        kernel profile boot|gpu (default \$XOS_PROFILE=$XOS_PROFILE)
  --no-snapshot      build against the live Arch Linux ARM mirror instead of the pinned snapshot (unpinned: results are not comparable to the lock)

omarchy-desktop needs imagemagick, which is not in the pinned snapshot, so it is built separately against the live mirror (LIVE_UPGRADE=1): its icons depend on the
imagemagick version of the day (report 20 G13). Everything runs niced where the recipes say so and writes only below \$XOS_WORK ($XOS_WORK).
Refuses to start when the NVIDIA inputs are not in the cache or their licence acknowledgement is missing ('$XOS_PROG fetch').
Time: 1.5 h for the packages under qemu-user on x86_64 and 5-10 min for the rootfs (project measurements on one 8-core x86_64 host; yours will differ).
[UNTESTED] by the authors on any machine other than their own builder: container runs and the Makefile path are theirs, not a second person's.
EOF
}

build_make() { # build_make VAR=... TARGET...  (all Makefile variables come from the user's config)
  local sde
  local -a envv=(TARGET_USER="$XOS_USER" CPUS="$XOS_CPUS")
  sde=$(tr -d '[:space:]' <"$XOS_LOCK/SOURCE_DATE_EPOCH")
  envv+=(SOURCE_DATE_EPOCH="$sde")
  [[ -z $XOS_SSH_PUBKEY ]] || envv+=(SSH_PUBKEY_FILE="$XOS_SSH_PUBKEY")
  xos_run env "${envv[@]}" make -C "$XOS_DIR" BUILD_ROOT="$XOS_WORK" HOSTNAME_="$XOS_HOSTNAME" L4T_DIR="$XOS_L4T_DIR" "$@"
}

build_pkgs_without_desktop() {
  local all
  all=$(make -C "$XOS_DIR" -pqn 2>/dev/null | sed -n 's/^PKGS *[:?]*= *//p' | sed -n 1p) || true
  [[ -n $all ]] || xos_die -c 1 "could not read PKGS from $XOS_DIR/Makefile"
  local p out=''
  for p in $all; do [[ $p == omarchy-desktop ]] || out="$out $p"; done
  printf '%s\n' "${out# }"
}

# The release string is your own (XOS_LOCALVERSION, default -xavier1; on 7.3.6 the authors boot 7.3.6-xavier1-gpu, with 6.18.63-xavier3-gpu as L4-prev). The gpu profile uses the display OOT set (OOT_DISPLAY=1): the recipe of
# kernel-mainline/MANIFEST.md 5f / ADR 0017 D2, the same as `make kernel-mainline-gpu`. NOT `make kernel-mainline`, which builds the compute-only OOT set.
build_kernel() { # KERNEL PROFILE
  local mode=$1 profile=$2
  [[ -n $mode ]] || xos_die -c 2 "build --target kernel needs --kernel build (or XOS_KERNEL=build); --kernel prebuilt is gated"
  case $mode in prebuilt | build) ;; *) xos_usage_err "build: --kernel must be build or prebuilt" ;; esac
  if [[ $mode == prebuilt ]]; then
    cat >&2 <<EOF
$XOS_PROG: BLOCKED (exit 4): '--kernel prebuilt' is gated, not implemented.
  The kernel binary is not distributed until the licence audit (docs/ship/LICENSES.md) and a user decision allow it. Use '--kernel build'.
EOF
    exit 4
  fi
  local kdir=$XOS_DIR/kernel-mainline work=$XOS_WORK/mainline kver sde
  # shellcheck disable=SC2016
  kver=$(sed -n 's/^: "\${DEFAULT_KVER:=\([^}]*\)}".*/\1/p' "$kdir/versions.env")
  [[ -n $kver ]] || xos_die -c 1 "cannot read DEFAULT_KVER from $kdir/versions.env"
  sde=$(tr -d '[:space:]' <"$XOS_LOCK/SOURCE_DATE_EPOCH")
  local -a kenv=(WORK="$work" KVER="$kver" PROFILE="$profile" CPUS="$XOS_CPUS" SOURCE_DATE_EPOCH="$sde" XAVIER_LOCALVERSION="$XOS_LOCALVERSION")
  [[ $profile != gpu ]] || kenv+=(OOT_DISPLAY=1)
  xos_note "kernel $kver profile $profile: builds in docker (amd64 container, aarch64 cross compiler), writes only below $work; first use creates YOUR module-signing key in $work/keys/modsign (mode 0600): back it up, never commit or share it"
  xos_note "modules of one key do not load into a kernel of another key: always stage a kernel and its modules together; the artifact hashes differ from the authors' (kernel-mainline/MANIFEST.md): stage_mainline_e*.sh verifies against SHA256SUMS.kernel / SHA256SUMS.oot that this build leaves next to the artifacts"
  [[ $profile != gpu ]] || xos_note "the gpu profile is the only one with the display + CUDA module set; [UNTESTED] by the authors on a second builder"
  (
    cd "$kdir" || exit 1
    xos_run env "${kenv[@]}" ./build.sh image
    xos_run env "${kenv[@]}" ./fetch.sh
    if ((DRY)) || [[ ! -e $work/keys/modsign/xavier-module-signing.pem ]]; then xos_run env "${kenv[@]}" ./build.sh keygen; fi
    xos_run env "${kenv[@]}" ./build.sh all
    if [[ $profile == gpu ]]; then
      xos_run env "${kenv[@]}" ./build.sh oot
      xos_run env "${kenv[@]}" ./build.sh ootpackage
    fi
  )
  xos_info "kernel artifacts: $work/out/$kver-$profile/ (SHA256SUMS.* files hold the hashes to give the stage scripts)"
}

build_preflight() {
  local rc=0
  [[ $(uname -s) == Linux ]] || xos_die -c 3 "build needs a Linux host with docker (this is $(uname -s)); '$XOS_PROG doctor' says what is missing. Use --dry-run to see the plan."
  xos_have docker || xos_die -c 3 "docker not found ('$XOS_PROG doctor')"
  xos_have make || xos_die -c 3 "make not found ('$XOS_PROG doctor')"
  # the fetch check below runs with the same row selection that `make` will use
  cmd_fetch --check --group build >/dev/null || rc=1
  if ((rc)); then xos_die -c 3 "the pinned inputs are not (all) in $XOS_CACHE: run '$XOS_PROG fetch' first ('$XOS_PROG fetch --check' lists what is missing)"; fi
  xos_nvidia_ack_ok || xos_die -c 3 "no recorded NVIDIA licence acknowledgement in $XOS_ACK_FILE: run '$XOS_PROG fetch'"
  [[ -z $XOS_SSH_PUBKEY || -s $XOS_SSH_PUBKEY ]] || xos_die -c 3 "XOS_SSH_PUBKEY=$XOS_SSH_PUBKEY is not a readable file"
  [[ -n $XOS_SSH_PUBKEY ]] || xos_warn "XOS_SSH_PUBKEY is not set: the rootfs gets a PLACEHOLDER authorized_keys and you cannot log in over ssh until you edit it"
}

cmd_build() {
  local target=all kernel=$XOS_KERNEL snapshot=1 profile=$XOS_PROFILE
  while (($#)); do
    case $1 in
      -h | --help) help_build; return 0 ;;
      --target) target=${2:?--target needs a value}; shift ;;
      --kernel) kernel=${2:?--kernel needs prebuilt|build}; shift ;;
      --profile) profile=${2:?--profile needs boot|gpu}; shift ;;
      --no-snapshot) snapshot=0 ;;
      *) xos_usage_err "build: unknown argument $1" ;;
    esac
    shift
  done
  case $target in all | packages | rootfs | verify | kernel) ;; *) xos_usage_err "build: --target must be all, packages, rootfs, verify or kernel" ;; esac
  case $profile in boot | gpu) ;; *) xos_usage_err "build: --profile must be boot or gpu" ;; esac

  if [[ $target == kernel ]]; then build_kernel "$kernel" "$profile"; return; fi
  if ((DRY)); then
    xos_note "(dry-run: preflight checks are skipped; the commands below are what would run)"
  else
    build_preflight
  fi
  local pkgs
  pkgs=$(build_pkgs_without_desktop)
  local rootfs_tree=$XOS_XB/rootfs-tree
  local sde
  sde=$(tr -d '[:space:]' <"$XOS_LOCK/SOURCE_DATE_EPOCH")

  case $target in
    all | packages)
      build_make PKGS="$pkgs" SNAPSHOT="$snapshot" packages
      ;;
  esac
  case $target in
    all)
      xos_note "omarchy-desktop is built against the live Arch Linux ARM mirror (imagemagick is not in the pinned snapshot; same-day reproducible only, report 20 G13)"
      xos_run env XB="$XOS_XB" CPUS="$XOS_CPUS" SOURCE_DATE_EPOCH="$sde" LIVE_UPGRADE=1 "$XOS_DIR/scripts/build_packages.sh" build omarchy-desktop
      ;;
  esac
  case $target in
    all | rootfs)
      # PKGS without omarchy-desktop on purpose: its stamp does not exist and `make rootfs` would try to build it from the snapshot
      build_make PKGS="$pkgs" SNAPSHOT="$snapshot" rootfs
      ;;
  esac
  case $target in
    all | verify)
      build_make PKGS="$pkgs" verify-lock ROOTFS="$rootfs_tree"
      ;;
  esac
  if [[ $target == all ]]; then
    xos_info "build: done (or planned). Artifacts: repo $XOS_REPO, rootfs $XOS_XB/rootfs-$XOS_HOSTNAME.tar.zst (+ .sha256). Kernel: '$XOS_PROG build --target kernel' (pending ADR 0017)."
  fi
}
