#!/usr/bin/env bash
# collect.sh - page-size and memory facts for one boot, written to a directory and diffable between kernels.
# Why: the 64 KiB vs 4 KiB decision (docs/research/omarchy-port/39-gds-port.md section 6.4) is settled by
#      measurement. This collects the facts that differ structurally between the two kernels - host page size,
#      CMA before and after drop_caches (clean page cache is NOT a leak, see report 31 section 5c), slab, page
#      tables, THP settings - so the numbers in the report come from a rerun, not from memory.
# Usage (on the board): xavier_os/validate/page-size/collect.sh [--out DIR]   default DIR=/var/tmp/page-size-$(uname -r)
# Needs sudo for drop_caches; everything else is unprivileged. Read-only apart from drop_caches (no reboot, no config).
# Owner: GdsPort.
set -euo pipefail

OUT=/var/tmp/page-size-$(uname -r)
while (($#)); do
	case $1 in
	--out) OUT=${2:?}; shift 2 ;;
	-h | --help) sed -n '2,10p' "$0"; exit 0 ;;
	*) echo "unknown argument: $1" >&2; exit 2 ;;
	esac
done
mkdir -p "$OUT"

cma_free() { awk '/^CmaFree:/ {print $2" "$3}' /proc/meminfo; }
mem_kv() { awk -v k="$1" '$1 == k":" {print k" "$2" "$3}' /proc/meminfo; }

{
	echo "kernel $(uname -r)"
	echo "page_size $(getconf PAGESIZE)"
	echo "cmdline $(cat /proc/cmdline)"
	getconf -a 2>/dev/null | awk '$1 == "PAGESIZE" || $1 == "PAGESIZES" {print "getconf "$1" "$2}' || true
} >"$OUT/facts.txt"

{
	for k in MemTotal MemFree MemAvailable Cached Slab SReclaimable PageTables Mlocked CmaTotal CmaFree; do mem_kv "$k"; done
} >"$OUT/meminfo-before.txt"
before=$(cma_free)

sudo sh -c 'sync; echo 1 > /proc/sys/vm/drop_caches'
{
	for k in MemFree MemAvailable Cached Slab PageTables CmaTotal CmaFree; do mem_kv "$k"; done
} >"$OUT/meminfo-after-drop.txt"

{
	echo "thp_enabled $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo n/a)"
	echo "thp_shmem $(cat /sys/kernel/mm/transparent_hugepage/shmem_enabled 2>/dev/null || echo n/a)"
	echo "overcommit $(cat /proc/sys/vm/overcommit_memory 2>/dev/null || echo n/a)"
	ls /sys/kernel/mm/transparent_hugepage/hpage_pmd_size 2>/dev/null && echo "hpage_pmd_size_bytes $(cat /sys/kernel/mm/transparent_hugepage/hpage_pmd_size)"
} >"$OUT/thp.txt"

dmesg 2>/dev/null | grep -iE 'nvfs|nvidia-p2p|tegra-mc|CmaTotal|swap' >"$OUT/dmesg-relevant.txt" || true

echo "wrote $OUT"
echo "CmaFree before drop_caches: $before"
echo "CmaFree after  drop_caches: $(cma_free)"
