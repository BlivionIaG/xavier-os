#!/usr/bin/env bash
# retry_probe.sh - READ-ONLY snapshot of every observable that bears on the UEFI rootfs retry counter; appends to a log file.
# Runs ON THE BOARD (primary: everything is readable; on an efi=noruntime mainline label most of it is not, and the log says so).
# Why: docs/research/omarchy-port/26-retry-counter.md. The counter itself (SR_RF, PMC scratch word) is not exposed by any interface
# this script may use; what IS observable is listed there (variables, slot status, variable-store hash, verifier unit state, dmesg)
# and is captured before/after every step of the evidence protocol (report 26 section 6) so that the sequence can be audited.
#
#   retry_probe.sh LOGFILE [--label TEXT] [--note TEXT] [--store-dev DEV] [--store-save FILE] [--vars-script PY] [--extlinux FILE]
#
#   LOGFILE            appended to (created if missing); the same text is printed. Refused under /dev, /proc, /sys.
#   --label TEXT       a tag for this snapshot, e.g. pre-L4, post-L4, primary-after (default: unlabelled)
#   --note TEXT        free text copied into the header (e.g. "cold power cycle at 19:02, verifier masked")
#   --store-dev DEV    the UEFI variable-store partition, read with a plain read-only dd (default /dev/mmcblk0p39, report 14 section 7.4)
#   --store-save FILE  also keep the 128 KiB image there (offline `uefi_vars_dump.py` later)
#   --vars-script PY   scripts/hacks/uefi_vars_dump.py (default: next to the repo layout, else not used: only the hash is logged)
#   --extlinux FILE    extlinux.conf to summarise (default /boot/extlinux/extlinux.conf)
#
# What it runs (all read-only): uname, /proc/cmdline, efivarfs reads of the Rootfs*/BootChain*/L4T* variables that exist,
# `nvbootctrl get-current-slot|dump-slots-info|-t rootfs dump-slots-info` (nvbootctrl itself reads its scratch words; this script opens none
# of the physical-memory device nodes and never will: ADR 0013, report 26 section 2), `dd if=<store partition>` + sha256, systemctl/journalctl
# state of nv-update-verifier and nv-l4t-bootloader-config, dmesg lines about EFI/watchdog/pmc, extlinux DEFAULT/TIMEOUT/labels.
# It writes nothing but LOGFILE (and --store-save) and a temp dir under /tmp. Exit status 0 even when individual probes fail (they are
# data); 2 for a usage error.
set -uo pipefail

PROG=retry_probe.sh
die() { echo "$PROG: $*" >&2; exit 2; }

LOG= LABEL=unlabelled NOTE= STORE_DEV=${STORE_DEV:-/dev/mmcblk0p39} STORE_SAVE= VARS_SCRIPT= EXTLINUX=/boot/extlinux/extlinux.conf
EFIVARS=${RETRY_PROBE_EFIVARS:-/sys/firmware/efi/efivars}   # test hook: a fixture directory
GUID=781e084c-a330-417c-b678-38e696380cb9                    # gNVIDIAPublicVariableGuid (edk2-nvidia, report 26 section 1)
while (($#)); do
  case $1 in
    --label) (($# >= 2)) || die "--label needs a value"; LABEL=$2; shift 2 ;;
    --note) (($# >= 2)) || die "--note needs a value"; NOTE=$2; shift 2 ;;
    --store-dev) (($# >= 2)) || die "--store-dev needs a device"; STORE_DEV=$2; shift 2 ;;
    --store-save) (($# >= 2)) || die "--store-save needs a file"; STORE_SAVE=$2; shift 2 ;;
    --vars-script) (($# >= 2)) || die "--vars-script needs a file"; VARS_SCRIPT=$2; shift 2 ;;
    --extlinux) (($# >= 2)) || die "--extlinux needs a file"; EXTLINUX=$2; shift 2 ;;
    -h | --help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) [[ -z $LOG ]] || die "one LOGFILE only (got '$LOG' and '$1')"; LOG=$1; shift ;;
  esac
done
[[ -n $LOG ]] || { sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
case $LOG in /dev/* | /proc/* | /sys/*) die "refusing to log into $LOG" ;; esac
[[ $LOG != "$STORE_DEV" ]] || die "LOGFILE equals the store device"
[[ -z $STORE_SAVE ]] || case $STORE_SAVE in /dev/* | /proc/* | /sys/*) die "refusing --store-save into $STORE_SAVE" ;; esac

# root is needed for dmesg, the partition and nvbootctrl; the board user has NOPASSWD sudo
if ((EUID != 0)); then
  command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null || die "needs root (or NOPASSWD sudo)"
  exec sudo -n env "PATH=$PATH" "RETRY_PROBE_EFIVARS=$EFIVARS" "STORE_DEV=$STORE_DEV" bash "$0" "$@"
fi

if [[ -z $VARS_SCRIPT ]]; then
  here=$(cd "$(dirname "$0")" && pwd)
  for c in "$here/../../../scripts/hacks/uefi_vars_dump.py" "$here/uefi_vars_dump.py" /tmp/uefi_vars_dump.py; do
    [[ -f $c ]] && { VARS_SCRIPT=$c; break; }
  done
fi

T=$(mktemp -d "${TMPDIR:-/tmp}/retryprobe.XXXXXX")
trap 'rm -rf "$T"' EXIT
mkdir -p "$(dirname "$LOG")"
touch "$LOG" || die "cannot write $LOG"

out() { printf '%s\n' "$*" | tee -a "$LOG"; }
# run DESC CMD...: print the command, its output (stdout+stderr, at most 60 lines) and the exit status
run() {
  local d=$1 rc; shift
  out "\$ $d"
  "$@" >"$T/run.out" 2>&1; rc=$?
  head -n 60 "$T/run.out" | tr -d '\r' | sed 's/^/  | /' | tee -a "$LOG"
  out "  rc=$rc"
  return 0
}
le32() { # little-endian u32 from four hex bytes "aa bb cc dd"
  set -- $1
  printf '0x%02x%02x%02x%02x' $((16#${4:-0})) $((16#${3:-0})) $((16#${2:-0})) $((16#${1:-0}))
}

now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
out ""
out "================================================================================"
out "retry_probe: $LABEL   $now   host $(hostname 2>/dev/null)   kernel $(uname -r)"
[[ -z $NOTE ]] || out "note: $NOTE"
out "boot_id: $(cat /proc/sys/kernel/random/boot_id 2>/dev/null)   uptime: $(cut -d' ' -f1 /proc/uptime 2>/dev/null) s"
out "cmdline: $(cat /proc/cmdline 2>/dev/null)"
case " $(cat /proc/cmdline 2>/dev/null) " in *" efi=noruntime "*) NORT=yes ;; *) NORT=no ;; esac
out "efi=noruntime: $NORT   (yes: efivarfs is empty and nvbootctrl cannot read variables)"

# ---- 1. UEFI variables visible through efivarfs (runtime services GetVariable; read only) ------------------
out ""
out "--- 1. efivarfs (Rootfs*, BootChain*, L4T* variables that exist)"
evA="" evB=""
if [[ -d $EFIVARS ]]; then
  nvars=$(find "$EFIVARS" -maxdepth 1 -type f 2>/dev/null | wc -l)
  out "efivars dir: $EFIVARS, $nvars variables"
  for n in RootfsStatusSlotA RootfsStatusSlotB RootfsRedundancyLevel RootfsRetryCountMax BootChainFwCurrent BootChainFwNext BootChainFwStatus BootChainOsCurrent L4TDefaultBootMode; do
    f=$EFIVARS/$n-$GUID
    if [[ -r $f ]]; then
      hex=$(od -An -v -tx1 "$f" | tr -d '\n' | sed 's/^ *//')
      attr=$(le32 "$(cut -d' ' -f1-4 <<<"$hex")")
      data=$(cut -d' ' -f5- <<<"$hex")
      val=; [[ $(wc -w <<<"$data") -eq 4 ]] && val=" value=$(le32 "$data")"
      out "  $n: attr=$attr data=[$data]$val"
      [[ $n == RootfsStatusSlotA ]] && evA=${data// /}
      [[ $n == RootfsStatusSlotB ]] && evB=${data// /}
    else
      out "  $n: absent"
    fi
  done
  out "  (there is no RootfsRetryCountA/B variable: the count is a PMC scratch word, see report 26 section 1)"
else
  out "no efivars directory"
fi

# ---- 2. nvbootctrl (supported interface; reads its own scratch words, this script does not) ---------------
out ""
out "--- 2. nvbootctrl"
if command -v nvbootctrl >/dev/null 2>&1; then
  run "nvbootctrl get-current-slot" nvbootctrl get-current-slot
  run "nvbootctrl dump-slots-info" nvbootctrl dump-slots-info
  run "nvbootctrl -t rootfs dump-slots-info" nvbootctrl -t rootfs dump-slots-info
else
  out "nvbootctrl not installed"
fi

# ---- 3. the variable store partition (read-only dd, as E1Boot did) --------------------------------------
out ""
out "--- 3. UEFI variable store ($STORE_DEV)"
mtc=n/a sa=${evA:-n/a} sb=${evB:-n/a}
if [[ -e $STORE_DEV ]]; then
  if dd if="$STORE_DEV" of="$T/store.bin" bs=512 count=256 status=none 2>"$T/dd.err"; then
    out "sha256 $(sha256sum "$T/store.bin" | cut -d' ' -f1)  size $(wc -c <"$T/store.bin") B  (first 128 KiB)"
    [[ -z $STORE_SAVE ]] || { cp -- "$T/store.bin" "$STORE_SAVE" && out "saved to $STORE_SAVE"; }
    if [[ -n $VARS_SCRIPT && -f $VARS_SCRIPT ]] && command -v python3 >/dev/null 2>&1; then
      python3 "$VARS_SCRIPT" "$T/store.bin" >"$T/vars.txt" 2>&1
      grep -E "Rootfs|Retry|L4TDefault|VarErrorFlag|BootChain| MTC |KernelCommandLine" "$T/vars.txt" | sed 's/^/  | /' | tee -a "$LOG"
      mtc=$(awk '$3=="MTC"{print $5}' "$T/vars.txt" | tail -1)
      sa=$(awk '$3=="RootfsStatusSlotA"{print $5}' "$T/vars.txt" | tail -1)
      sb=$(awk '$3=="RootfsStatusSlotB"{print $5}' "$T/vars.txt" | tail -1)
      : "${mtc:=n/a}" "${sa:=n/a}" "${sb:=n/a}"
    else
      out "  (no uefi_vars_dump.py available: hash only)"
    fi
  else
    out "dd failed: $(cat "$T/dd.err")"
  fi
else
  out "$STORE_DEV absent"
fi

# ---- 4. the units that run `nvbootctrl verify` ---------------------------------------------------------
out ""
out "--- 4. verifier units"
for u in nv-update-verifier.service nv-l4t-bootloader-config.service; do
  out "$u: enabled=$(systemctl is-enabled "$u" 2>&1 | head -1) active=$(systemctl is-active "$u" 2>&1 | head -1) $(systemctl show -p Result,ExecMainStatus,ActiveEnterTimestamp "$u" 2>/dev/null | tr '\n' ' ')"
done
run "journalctl -b (verifier units, last 12)" bash -c 'journalctl -b --no-pager -o short-iso -u nv-update-verifier.service -u nv-l4t-bootloader-config.service 2>&1 | tail -n 12'
out "system: $(systemctl is-system-running 2>&1 | head -1)"

# ---- 5. kernel log ------------------------------------------------------------------------------------
out ""
out "--- 5. dmesg (efi / watchdog / pmc / mmc / reset lines, first 40)"
dmesg 2>&1 | grep -i -E 'efi|noruntime|watchdog|pmc|reset|mmcblk0p39|rootfs|nvbootctrl' | head -n 40 | sed 's/^/  | /' | tee -a "$LOG"

# ---- 6. the boot menu --------------------------------------------------------------------------------
out ""
out "--- 6. extlinux ($EXTLINUX)"
if [[ -f $EXTLINUX ]]; then
  out "sha256 $(sha256sum "$EXTLINUX" | cut -d' ' -f1)"
  digit=0
  while IFS= read -r line; do
    case $line in
      DEFAULT* | TIMEOUT*) out "  $line" ;;
      LABEL\ *) out "  $digit = ${line#LABEL }"; digit=$((digit + 1)) ;;
    esac
  done <"$EXTLINUX"
  out "  backups: $(find "$(dirname "$EXTLINUX")" -maxdepth 1 -name "$(basename "$EXTLINUX").xavier-*" 2>/dev/null | wc -l) xavier-* files"
else
  out "no $EXTLINUX"
fi

# ---- ledger line (one per snapshot, grep-able) ---------------------------------------------------------
out ""
out "LEDGER|$now|$LABEL|kernel=$(uname -r)|noruntime=$NORT|store_MTC=$mtc|RootfsStatusSlotA=$sa|RootfsStatusSlotB=$sb|boot_id=$(cut -c1-8 /proc/sys/kernel/random/boot_id 2>/dev/null)"
out "================================================================================"
exit 0
