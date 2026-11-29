#!/usr/bin/env bash
# label_l6.sh - add / remove ONE managed extlinux label block `arch-mainline-L6` (report 28): the L4 kernel Image + cmdline with the L6 DTB
# (ISO SMMU for the display, built by build_l6_dtb.sh). Runs ON THE BOARD, as root. It only EDITS THE FILE; nothing is booted by it.
# Why a separate script: scripts/usb/apply_extlinux_label.sh has targets up to mainline-l5 (the xavier2 kernel); L6 differs from L4 in ONE
# thing (FDT, plus optional extra args), so the block is derived from the L4 block that is in the file (cmdline token for token) instead of
# duplicating the L4 cmdline here.
#
#   label_l6.sh status  [--extlinux FILE]
#   label_l6.sh render  [--fdt PATH] [--extra-args 'STR'] [--extlinux FILE]    print the block `add` would write
#   label_l6.sh add     [--fdt PATH] [--extra-args 'STR'] [--extlinux FILE] [--dry-run]
#   label_l6.sh remove  [--extlinux FILE] [--dry-run]
#
#   --fdt PATH        the L6 DTB on the extlinux filesystem (default /boot/omarchy/mainline-6.18.63-l6/tegra194-p2972-0000.dtb); `add` checks it exists
#                     unless --extlinux/--dry-run is used
#   --extra-args STR  appended to the L4 cmdline, e.g. 'trace_event=cma:cma_alloc_finish,cma:cma_release trace_buf_size=16M' (boot-time CMA owner trace)
#   --extlinux FILE   operate on FILE (default /boot/extlinux/extlinux.conf; fixture tests need no root)
#
# Guarantees (checked on the written file, previous file restored on failure): DEFAULT/TIMEOUT lines and every other label (L4 included) stay byte
# for byte; the L6 block is delimited by its own BEGIN/END markers; backups .xavier-prev-<UTC ts> next to the file; atomic write (temp + mv);
# the block is appended after the L4 END marker and NEVER becomes DEFAULT (set_default_label.sh owns DEFAULT). Boot discipline: ADR 0013 (serial
# attached with e1_serial.sh, retry_counter_read.sh guard, never more than 3 starts without a verified reset). Rollback = `remove` (or select
# another label at the menu; nothing else on the system is touched).
set -euo pipefail

EXTLINUX=${EXTLINUX:-/boot/extlinux/extlinux.conf}
FDT=/boot/omarchy/mainline-6.18.63-l6/tegra194-p2972-0000.dtb
EXTRA=""; DRY=0; CHECK=1
BEGIN='# BEGIN xavier-arch-mainline-L6 (managed by label_l6.sh; undo with: label_l6.sh remove)'
END='# END xavier-arch-mainline-L6'
die() { echo "label_l6.sh: $*" >&2; exit 1; }

cmd=${1:-}; [ -n "$cmd" ] || { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }; shift
while [ $# -gt 0 ]; do
  case "$1" in
    --fdt) FDT=$2; shift 2 ;;
    --extra-args) EXTRA=$2; shift 2 ;;
    --extlinux) EXTLINUX=$2; CHECK=0; shift 2 ;;
    --dry-run) DRY=1; CHECK=0; shift ;;
    *) die "unknown option $1" ;;
  esac
done
[ -r "$EXTLINUX" ] || die "cannot read $EXTLINUX"

# the L4 block (between its markers) -> the L6 block
render() {
  local l4
  l4=$(awk '/^# BEGIN xavier-arch-mainline-L4 /{f=1;next} /^# END xavier-arch-mainline-L4/{f=0} f' "$EXTLINUX")
  [ -n "$l4" ] || die "no xavier-arch-mainline-L4 block in $EXTLINUX (run apply_extlinux_label.sh --target mainline-l4 add first)"
  printf '%s\n' "$BEGIN"
  printf '%s\n' "$l4" | awk -v fdt="$FDT" -v extra="$EXTRA" '
    /^LABEL /      { print "LABEL arch-mainline-L6"; next }
    /MENU LABEL/   { print "      MENU LABEL Arch Linux ARM (NVMe, 6.18.63-xavier1-gpu + ISO-SMMU DTB, L6 test)"; next }
    /^ *FDT /      { print "      FDT " fdt; next }
    /^ *APPEND /   { line=$0; if (extra != "") line = line " " extra; print line; next }
                   { print }'
  printf '%s\n' "$END"
}

# the file without the L6 block (and without the one blank line `add` puts in front of it)
strip() {
  awk -v b="$BEGIN" -v e="$END" '
    $0==b { skip=1; held=0; next }
    skip  { if ($0==e) skip=0; next }
    { if (held) print ""; held=0; if ($0=="") { held=1; next } print }
    END   { if (held) print "" }' "$1"
}

case "$cmd" in
  status)
    grep -n -E '^(DEFAULT|TIMEOUT)|^LABEL |xavier-arch-mainline-L[46]' "$EXTLINUX" || true
    if grep -q "^$END" "$EXTLINUX"; then echo "L6 block: PRESENT"; else echo "L6 block: absent"; fi ;;
  render) render ;;
  add|remove)
    new=$(mktemp "$EXTLINUX.XXXXXX"); new2=$(mktemp "$EXTLINUX.XXXXXX"); trap 'rm -f "$new" "$new2"' EXIT
    cp -p "$EXTLINUX" "$new"            # the temp file takes the owner and mode of the real one; the redirects below keep them
    # drop an existing L6 block first (add refreshes it)
    strip "$EXTLINUX" > "$new"
    if [ "$cmd" = add ]; then
      [ "$CHECK" = 0 ] || [ -r "$FDT" ] || die "$FDT does not exist on this filesystem (stage the L6 DTB first)"
      block=$(mktemp); render > "$block"
      # append right after the L4 END marker (so the labels stay in order)
      awk -v blk="$block" '{print} /^# END xavier-arch-mainline-L4/{print ""; while ((getline l < blk) > 0) print l}' "$new" > "$new2" && cat "$new2" > "$new"; rm -f "$block"
    fi
    # checks: DEFAULT/TIMEOUT unchanged; every line outside the L6 block unchanged
    [ "$(grep -E '^(DEFAULT|TIMEOUT)' "$EXTLINUX")" = "$(grep -E '^(DEFAULT|TIMEOUT)' "$new")" ] || die "DEFAULT/TIMEOUT changed: refusing"
    out_old=$(strip "$EXTLINUX" | grep -v '^$' || true)
    out_new=$(strip "$new" | grep -v '^$' || true)
    [ "$out_old" = "$out_new" ] || die "lines outside the L6 block changed: refusing"
    if [ "$DRY" = 1 ]; then diff -u "$EXTLINUX" "$new" || true; exit 0; fi
    cp -p "$EXTLINUX" "$EXTLINUX.xavier-prev-$(date -u +%Y%m%dT%H%M%SZ)"
    sync; mv "$new" "$EXTLINUX"; rm -f "$new2"; trap - EXIT
    echo "$cmd done: $EXTLINUX" ;;
  *) die "unknown command $cmd" ;;
esac
