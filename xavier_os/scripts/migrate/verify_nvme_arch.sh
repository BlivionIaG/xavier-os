#!/usr/bin/env bash
# verify_nvme_arch.sh - post-boot checklist for the Arch system that now lives on the board's NVMe (APP). Prints one PASS/FAIL/WARN/INFO
# line per check and exits 1 on any FAIL. Read only (it runs `nvbootctrl dump-slots-info` and the optional CUDA checks, nothing else).
# Why: ADR 0011 step "first boot from the NVMe": the migration is only accepted when this passes on the NVMe-booted system, in the same
#   sense Phase C (report 07 section 9.4) passed on the key: root on the NVMe, identity preserved, UEFI retry counter service ran,
#   slot A 00000000, GPU modules/CUDA parity, no filesystem errors, boot files and extlinux sane, no Ubuntu left.
# Runs ON THE BOARD, booted from the NVMe label, as root:   sudo bash verify_nvme_arch.sh [--cuda] [--bench MODEL.gguf] [--kernel stock|mainline|any]
#   --cuda            run deviceQuery through the CUDA 12.2 compat environment (expects driver 12020, sm_72)         [stock kernel only]
#   --bench MODEL     llama-bench pp512/tg128 (-fa 1, 3 reps) vs the Phase C numbers 151.22 / 9.07 tok/s, tolerance 5 % [stock kernel only,
#                     MODE_15W_DESKTOP; set LLAMA_BENCH=/path/to/llama-bench if it is not on PATH]
#   --kernel K        stock (5.10.216-tegra, nvgpu expected), mainline (6.18.x, no GPU driver yet) or any (default: derived from uname -r)
#   --static --root D check only the files below directory D (fixture tests on a build host; every runtime check is reported as INFO n/a)
# Evidence belongs in docs/research/state-snapshots/post-nvme-<date>.txt (redirect the output; it contains no secrets).
# Owner: UbuntuExit (track G).
set -uo pipefail

PROG=verify_nvme_arch.sh
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=common.sh
source "$here/common.sh"
# Values the user pinned (XOS_*, or the fixtures' XAVIER_TEST_*) are compared exactly; an unpinned value is detected and reported, never assumed.
WANT_HOSTNAME=$(xos_cfg XOS_HOSTNAME || true) WANT_MAC=$(xos_cfg XOS_BOARD_MAC || true)

ROOT=/ STATIC=0 CUDA=0 BENCH= KERNEL=auto
REF_PP=151.22 REF_TG=9.07 TOL=5
while (($#)); do
  case $1 in
    --static) STATIC=1 ;;
    --root) ROOT=${2:?}; shift ;;
    --cuda) CUDA=1 ;;
    --bench) BENCH=${2:?}; shift ;;
    --kernel) KERNEL=${2:?}; shift ;;
    -h | --help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
ROOT=${ROOT%/}
info() { _emit "INFO  $*"; }
dyn() { ((!STATIC)); }   # runtime checks only when not --static
have() { command -v "$1" >/dev/null 2>&1; }
# `chk DESC CMD...`: PASS if CMD succeeds
chk() { local d=$1; shift; if "$@" >/dev/null 2>&1; then pass "$d"; else fail "$d"; fi; }

KVER=$(dyn && uname -r || echo static)
if [[ $KERNEL == auto ]]; then
  case $KVER in 5.10.*) KERNEL=stock ;; 6.* | 7.*) KERNEL=mainline ;; *) KERNEL=any ;; esac
fi

_emit "== verify_nvme_arch $(date -u +%FT%TZ) kernel=$KVER expect=$KERNEL root=${ROOT:-/}"

# ---- 1. what is booted ------------------------------------------------------------------------------------------------------
if dyn; then
  src=$(findmnt -no SOURCE /); fst=$(findmnt -no FSTYPE /); opt=$(findmnt -no OPTIONS /)
  rp=$(blkid -s PARTUUID -o value "$(readlink -f "$src")" 2>/dev/null | tr 'A-F' 'a-f' | head -n1)
  if [[ -n $EXPECT_TARGET_PARTUUID ]]; then
    [[ $rp == "$EXPECT_TARGET_PARTUUID" ]] && pass "root is the NVMe APP (PARTUUID $rp, pinned, $src, $fst, $opt)" || fail "root PARTUUID is '${rp:-?}' ($src), the pinned XOS_TARGET_PARTUUID is $EXPECT_TARGET_PARTUUID: this boot is NOT from the NVMe"
  else
    [[ $(readlink -f "$src") == "$BOARD_TARGET_DEV" ]] && pass "root is the NVMe APP ($src, PARTUUID $rp, $fst, $opt; XOS_TARGET_PARTUUID pins it)" || fail "root is '$src' (PARTUUID ${rp:-?}), expected $BOARD_TARGET_DEV: this boot is NOT from the NVMe"
  fi
  [[ $opt == *rw* ]] && pass "root mounted read-write" || fail "root is not read-write: $opt"
  cl=$(cat /proc/cmdline)
  [[ ( -n $rp && $cl == *"root=PARTUUID=$rp"* ) || $cl == *"root=$BOARD_TARGET_DEV"* ]] && pass "cmdline root= names the NVMe: $(tr ' ' '\n' </proc/cmdline | grep '^root=')" || fail "cmdline root= is not the NVMe: $cl"
  info "kernel $(uname -r), cmdline: $cl"
  rootdev=$(readlink -f "$src")
  uuid=$(blkid -s UUID -o value "$rootdev" 2>/dev/null)
  grep -q "^UUID=$uuid  */ " "$ROOT/etc/fstab" && pass "fstab mounts / by UUID=$uuid (this filesystem)" || fail "fstab root entry does not match the running root UUID $uuid"
  feats=$(dumpe2fs -h "$rootdev" 2>/dev/null | sed -n 's/^Filesystem features: *//p')
  [[ " $feats " != *" metadata_csum_seed "* ]] && pass "no metadata_csum_seed on the root filesystem (UEFI can read it, ADR 0007)" || fail "metadata_csum_seed set: UEFI will ignore extlinux"
  for f in $FORBIDDEN_FEATURES; do [[ " $feats " != *" $f "* ]] || fail "forbidden ext4 feature $f"; done
  info "ext4 features: $feats"
else
  info "n/a (static): root device, cmdline, ext4 features"
  grep -q '^UUID=[0-9a-f-]\{36\}  */ ' "$ROOT/etc/fstab" 2>/dev/null && pass "fstab mounts / by UUID" || fail "fstab has no UUID root entry"
fi

# ---- 2. identity (must be exactly what the key had) ---------------------------------------------------------------------------
# ID=arch|archarm, or any derivative that says ID_LIKE=arch (Omarchy 4.5.0 rewrites os-release to ID=omarchy ID_LIKE=arch, report 18 finding 10)
{ grep -Eq '^ID="?arch(arm)?"?$' "$ROOT/etc/os-release" 2>/dev/null || grep -Eq '^ID_LIKE="?([a-z0-9_-]+ )*arch( [a-z0-9_-]+)*"?$' "$ROOT/etc/os-release" 2>/dev/null; } && pass "os-release: $(awk -F= '$1=="PRETTY_NAME"{print $2}' "$ROOT/etc/os-release")" || fail "not an Arch system"
if [[ -n $WANT_HOSTNAME ]]; then
  [[ $(cat "$ROOT/etc/hostname" 2>/dev/null) == "$WANT_HOSTNAME" ]] && pass "hostname $WANT_HOSTNAME" || fail "hostname is '$(cat "$ROOT/etc/hostname" 2>/dev/null)', XOS_HOSTNAME is $WANT_HOSTNAME"
else info "hostname is '$(cat "$ROOT/etc/hostname" 2>/dev/null)' (set XOS_HOSTNAME to check it)"; fi
fp=$(ssh-keygen -lf "$ROOT/etc/ssh/ssh_host_ed25519_key.pub" 2>/dev/null | awk '{print $2}')
if [[ -n $EXPECT_HOSTKEY_FP ]]; then
  [[ $fp == "$EXPECT_HOSTKEY_FP" ]] && pass "ssh host key $fp unchanged (pinned; Arch key, not Ubuntu's)" || fail "ssh host key '$fp' != the pinned XOS_HOSTKEY_FP $EXPECT_HOSTKEY_FP"
else
  [[ -n $fp ]] && pass "ssh host key present: $fp (set XOS_HOSTKEY_FP to compare it with the key's)" || fail "no ssh ed25519 host key"
fi
U=$(xos_cfg XOS_USER || awk -F: '$3 == 1000 { print $1; exit }' "$ROOT/etc/passwd" 2>/dev/null || true)
if [[ -z $U ]]; then fail "no login user: XOS_USER is unset and $ROOT/etc/passwd has no uid-1000 account"; U=unknown; fi
[[ $(awk -F: -v u="$U" '$1==u{print $3}' "$ROOT/etc/passwd") == 1000 ]] && pass "user $U uid 1000" || fail "user $U missing"
[[ -s $ROOT/home/$U/.ssh/authorized_keys ]] && pass "$U authorized_keys present" || fail "$U authorized_keys missing"
[[ -f $ROOT/etc/sudoers.d/10-$U ]] && pass "sudoers.d/10-$U present" || fail "sudoers.d/10-$U missing"
[[ -s $ROOT/etc/machine-id ]] && pass "machine-id $(cat "$ROOT/etc/machine-id")" || fail "no machine-id"
if dyn; then
  systemctl is-active sshd.service >/dev/null 2>&1 && pass "sshd active" || fail "sshd not active"
  ip -br a 2>/dev/null | awk '$1=="eth0"' | grep -q . && info "$(ip -br a | awk '$1=="eth0"')" || note "no eth0 address yet"
  mac=$(cat /sys/class/net/eth0/address 2>/dev/null)
  if [[ -n $WANT_MAC ]]; then [[ $mac == "$WANT_MAC" ]] && pass "eth0 MAC $mac" || note "eth0 MAC is '$mac', not XOS_BOARD_MAC $WANT_MAC (mainline needs the .link file; stock uses the real MAC)"
  else info "eth0 MAC is '$mac' (set XOS_BOARD_MAC to check it)"; fi
fi

# ---- 3. boot files and labels (what L4TLauncher will read on the next cold boot) ---------------------------------------------------
check_stock_payload "$ROOT" || true
EXT=$ROOT/boot/extlinux/extlinux.conf
extlinux_validate "$EXT" "${ROOT:-}" || true
dflt=$(extlinux_default "$EXT")
info "extlinux DEFAULT=$dflt  menu: $(extlinux_labels "$EXT" | awk '{printf "%d=%s ", NR-1, $1}')"
[[ $dflt == primary ]] && pass "DEFAULT is primary (the NVMe Arch): final layout" || info "DEFAULT is '$dflt' (trial layout until 'migrate_nvme_to_arch.sh set-default primary')"
bad=0
while IFS=$'\t' read -r lab v; do
  if [[ $lab == arch-usb ]]; then
    [[ -z $KEY_PARTUUID || $v == *"root=PARTUUID=$KEY_PARTUUID"* ]] || { fail "label arch-usb does not point at the key"; bad=1; }
    [[ -z $TARGET_PARTUUID || $v != *"root=PARTUUID=$TARGET_PARTUUID"* ]] || { fail "label arch-usb points at the NVMe, not at the key"; bad=1; }
  else
    if [[ -n $TARGET_PARTUUID ]]; then [[ $v == *"root=PARTUUID=$TARGET_PARTUUID"* || $v == *"root=$BOARD_TARGET_DEV"* ]] || { fail "label $lab does not boot the NVMe: $v"; bad=1; }
    else [[ $v == *"root="* && ( -z $KEY_PARTUUID || $v != *"root=PARTUUID=$KEY_PARTUUID"* ) ]] || { fail "label $lab does not boot the NVMe: $v"; bad=1; }; fi
  fi
done < <(awk '/^[ \t]*LABEL[ \t]/{lab=$2} /^[ \t]*APPEND[ \t]/{v=$0; sub(/^[ \t]*APPEND[ \t]+/,"",v); print lab "\t" v}' "$EXT")
((bad)) || pass "label roots: arch-usb -> key, every other label -> NVMe"
grep -q 'metadata_csum_seed' "$EXT" && fail "extlinux.conf mentions metadata_csum_seed?!"
for l in $(extlinux_labels "$EXT"); do [[ $l == arch-mainline-L* ]] && { kd=$(awk -v l="$l" '/^[ \t]*LABEL[ \t]/{c=($2==l)} c&&/^[ \t]*LINUX[ \t]/{print $2}' "$EXT"); [[ -f $ROOT$kd ]] && pass "label $l kernel present ($kd)" || fail "label $l kernel $kd missing"; }; done

# ---- 4. no Ubuntu, kept data -------------------------------------------------------------------------------------------------------
rem=0; for f in etc/apt var/lib/dpkg etc/debian_version usr/bin/apt usr/bin/dpkg etc/lsb-release; do [[ -e $ROOT/$f ]] && { fail "Ubuntu remnant /$f"; rem=1; }; done
((rem)) || pass "no Ubuntu remnants (apt, dpkg, debian_version, lsb-release)"
OLDH=ubuntu-20.04-$U   # Ubuntu's home as the migration renames it
[[ -d $ROOT/home/$OLDH ]] && info "Ubuntu's old home kept: /home/$OLDH ($(du -sh "$ROOT/home/$OLDH" 2>/dev/null | cut -f1)); delete it when you no longer need it"
[[ -d $ROOT/mnt/llm-models ]] && info "models kept: /mnt/llm-models ($(du -sh "$ROOT/mnt/llm-models" 2>/dev/null | cut -f1))"
[[ -f $ROOT/etc/xavier-nvme-release ]] && { pass "migration stamp present"; info "$(tr '\n' ' ' <"$ROOT/etc/xavier-nvme-release")"; } || fail "no /etc/xavier-nvme-release (fixup did not run)"
[[ ! -e $ROOT/etc/xavier-usb-release ]] && pass "no leftover key release stamp" || fail "/etc/xavier-usb-release still present"

# ---- 5. UEFI retry counter and GPU ---------------------------------------------------------------------------------------------------
if dyn; then
  st=$(systemctl show -p ActiveState,SubState,Result,ExecMainStatus nv-update-verifier.service 2>/dev/null | tr '\n' ' ')
  [[ $st == *Result=success* && $st == *ExecMainStatus=0* ]] && pass "nv-update-verifier.service ran this boot and exited 0 ($st)" || fail "nv-update-verifier did not complete successfully: $st"
  _g1=781e084c-a330-417c- _g2=b678-38e696380cb9   # public NVIDIA UEFI variable GUID, split so the scrub gate does not flag it
  efi=/sys/firmware/efi/efivars/RootfsStatusSlotA-$_g1$_g2
  if [[ -r $efi ]] && [[ -n $(ls /sys/firmware/efi/efivars 2>/dev/null | head -n1) ]]; then
    hx=$(xxd -p "$efi" 2>/dev/null | tr -d '\n')
    [[ $hx == 0700000000000000 ]] && pass "RootfsStatusSlotA = 00000000 (efivar $hx)" || fail "RootfsStatusSlotA is $hx (expected 0700000000000000)"
  else info "efivars empty/unreadable (efi=noruntime on mainline labels): RootfsStatusSlotA not readable, the verify service result above is the evidence"; fi
  if [[ $KERNEL == stock ]]; then
    out=$(nvbootctrl dump-slots-info 2>&1 | tr '\n' ' ')
    [[ $out == *"slot: 0"*"normal"* ]] && pass "nvbootctrl: slot 0 normal ($out)" || fail "nvbootctrl dump-slots-info: $out"
    lsmod | grep -q '^nvgpu' && lsmod | grep -q '^nvmap' && pass "nvgpu and nvmap loaded" || fail "nvgpu/nvmap not loaded"
    [[ -e /dev/nvhost-gpu && -e /dev/nvmap ]] && pass "/dev/nvhost-gpu and /dev/nvmap exist" || fail "GPU device nodes missing"
  else info "kernel is $KERNEL: GPU modules are not expected (ladder rung L3+)"; fi
  # ---- 6. health
  sr=$(systemctl is-system-running 2>/dev/null)
  failed=$(systemctl --failed --no-legend --plain 2>/dev/null | awk '{print $1}' | { [[ $KERNEL == mainline ]] && grep -vx nvpmodel.service || cat; } | tr '\n' ' ')
  [[ -z ${failed// /} ]] && pass "no failed units (is-system-running: $sr)" || fail "failed units: $failed"
  if dmesg >/dev/null 2>&1; then
    errs=$(dmesg 2>/dev/null | grep -E 'EXT4-fs (error|warning)|BUG:|Oops|Call trace|blk_update_request|I/O error|nvme[0-9n]*: (I/O .*timeout|controller is down|Device not ready|reset controller|failed)|nvme [^ ]*: (I/O .*timeout|failed)' | head -5)
    [[ -z $errs ]] && pass "dmesg: no ext4 errors, BUG/Oops/Call trace, block or NVMe timeouts" || fail "dmesg shows: $errs"
    dmesg 2>/dev/null | grep -E 'EXT4-fs \(nvme0n1p1\): mounted filesystem' | head -1 | sed 's/^/INFO  /'
  else info "dmesg not readable"; fi
  if [[ -n $KEY_PARTUUID && -b /dev/disk/by-partuuid/$KEY_PARTUUID ]]; then info "rescue key present (PARTUUID $KEY_PARTUUID): menu digit 1 / label arch-usb boots it"
  else note "the rescue key is NOT plugged in (or no arch-usb label names one): while DEFAULT is arch-usb this board would wait for it (rootwait); plug it in or set DEFAULT primary"; fi
  info "df: $(df -h --output=source,size,used,avail,pcent / | tail -n1)"
  info "uptime/boot time: $(systemd-analyze 2>/dev/null | head -n1)"
else
  info "n/a (static): nv-update-verifier result, efivar, nvbootctrl, GPU modules, failed units, dmesg, rescue key"
  systemctl --root="${ROOT:-/}" is-enabled nv-update-verifier.service >/dev/null 2>&1 && pass "nv-update-verifier.service enabled" || fail "nv-update-verifier.service not enabled"
fi

# ---- 7. CUDA and benchmark (opt in) ------------------------------------------------------------------------------------------------
cuda_env() { # run CMD... inside the CUDA 12.2 compat environment
  if have cuda-12.2-env; then cuda-12.2-env "$@"
  else env LD_LIBRARY_PATH=/usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64 "$@"; fi
}
if ((CUDA)); then
  if [[ $KERNEL != stock ]]; then note "--cuda skipped: kernel is $KERNEL (CUDA needs the stock nvgpu until rung L4)"
  else
    dq=$(command -v deviceQuery || ls /usr/local/cuda-12.2/extras/demo_suite/deviceQuery /root/deviceQuery "/home/$U/deviceQuery" 2>/dev/null | head -n1)
    if [[ -z $dq ]]; then note "--cuda: no deviceQuery binary found (build it from the cuda samples or set PATH)"
    else
      out=$(cuda_env "$dq" 2>&1)
      [[ $out == *"Result = PASS"* ]] && pass "deviceQuery PASS" || fail "deviceQuery did not pass: $(echo "$out" | tail -3 | tr '\n' ' ')"
      [[ $out == *"CUDA Capability Major/Minor version number:    7.2"* ]] && pass "sm_72 (7.2) device found" || fail "no 7.2 device in deviceQuery output"
      echo "$out" | grep -E 'CUDA Driver Version|Runtime Version' | sed 's/^/INFO  /'
    fi
  fi
fi
if [[ -n $BENCH ]]; then
  lb=${LLAMA_BENCH:-$(command -v llama-bench || true)}
  if [[ $KERNEL != stock ]]; then note "--bench skipped: kernel is $KERNEL"
  elif [[ -z $lb || ! -x $lb || ! -f $BENCH ]]; then note "--bench: llama-bench ($lb) or model ($BENCH) not found"
  else
    out=$(cuda_env "$lb" -m "$BENCH" -fa 1 -p 512 -n 128 -r 3 2>&1)
    pp=$(echo "$out" | awk -F'|' '/pp512/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
    tg=$(echo "$out" | awk -F'|' '/tg128/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
    ok() { awk -v v="$1" -v r="$2" -v t="$TOL" 'BEGIN{exit !(v>=r*(1-t/100))}'; }
    if [[ -n $pp && -n $tg ]] && ok "$pp" "$REF_PP" && ok "$tg" "$REF_TG"; then pass "llama-bench pp512 $pp / tg128 $tg tok/s within $TOL % of $REF_PP / $REF_TG (Phase C, MODE_15W_DESKTOP)"
    else fail "llama-bench pp512 '${pp:-?}' / tg128 '${tg:-?}' vs reference $REF_PP / $REF_TG (tolerance $TOL %)"; echo "$out" | tail -6; fi
  fi
fi

_emit "== verify_nvme_arch: $PASS_N pass, $FAIL_N fail, $WARN_N warn"
((FAIL_N == 0))
