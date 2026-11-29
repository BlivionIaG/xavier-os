#!/usr/bin/env bash
# run_gds_check.sh - on-board gate for the open-source GDS stack (xcufile over nvidia-fs), 64 KiB kernel only.
#
# Why: a correct read proves nothing about the data path - a POSIX bounce buffer looks identical. The pass rule is
#      therefore (1) every byte matches, (2) the nvfs DMA hooks fired (kprobe), (3) dmesg stayed clean. Evidence and
#      the design history: docs/research/omarchy-port/39-gds-port.md sections 10.1 - 10.5.
#
# Usage (on the board, from the repo root or anywhere; sudo is used only for modprobe/tracefs):
#   xavier_os/validate/gds/run_gds_check.sh [FILE] [--file-size MiB] [--skip-bench] [--bench-mib N]
#
# Needs: the 64 KiB kernel (`arch-mainline-L5` = 6.18.63-xavier4k-gpu) with nvidia_p2p + nvidia_fs from the gds64k
#        build (0409 nv-p2p included), gcc + CUDA headers (/usr/local/cuda-12.6), a writable ext4 path for FILE.
# Exit: 0 PASS, 2 setup, 3 data path worked but the kprobe never fired (POSIX fallback), 4 a check failed.
# Owner: GdsPort.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
SRC=$(cd "$HERE/../../gds/xcufile" && pwd)
TR=/sys/kernel/tracing
FILE=/var/tmp/gds-check.bin
SIZE_MIB=64
BENCH_MIB=128
BENCH=1

while (($#)); do
	case $1 in
	--file-size) SIZE_MIB=${2:?}; shift 2 ;;
	--bench-mib) BENCH_MIB=${2:?}; shift 2 ;;
	--skip-bench) BENCH=0; shift ;;
	-h | --help) sed -n '2,16p' "$0"; exit 0 ;;
	*) FILE=$1; shift ;;
	esac
done

fail() { echo "FAIL: $*" >&2; exit 4; }
setup() { echo "SETUP: $*" >&2; exit 2; }

page=$(getconf PAGESIZE)
krel=$(uname -r)
echo "kernel $krel, page size $page"
[[ $page == 65536 ]] || setup "needs the 64 KiB kernel (arch-mainline-L5); this one has $page byte pages"

echo "== modules"
sudo modprobe nvidia_p2p || setup "modprobe nvidia_p2p"
sudo modprobe nvidia_fs || setup "modprobe nvidia_fs (module built for $krel?)"
grep -qw nvfs_blk_rq_dma_map_iter_start /proc/kallsyms || setup "nvidia_fs is not the 0409-capable build"

echo "== build the library and the checks"
make -C "$SRC" all apitest writetest >/dev/null || fail "make in $SRC"

if [[ ! -f $FILE ]]; then
	echo "== test file $FILE (${SIZE_MIB} MiB)"
	mkdir -p "$(dirname "$FILE")"
	head -c $((SIZE_MIB * 1024 * 1024)) /dev/urandom >"$FILE" || setup "cannot create $FILE"
fi
WFILE="$(dirname "$FILE")/gds-check-write.bin"

echo "== kprobes on the nvfs DMA path"
sudo sh -c "
for d in $TR/events/kprobes/*; do [ -d \"\$d\" ] && echo 0 > \"\$d/enable\"; done
grep '^p:' $TR/kprobe_events | cut -d' ' -f1 | sed 's/^p://' | while read -r n; do echo \"-:\$n\" >> $TR/kprobe_events; done
echo 'p:nvfsiter nvfs_blk_rq_dma_map_iter_start' >> $TR/kprobe_events || exit 1
echo 'p:nvfsisgpu nvfs_is_gpu_page' >> $TR/kprobe_events || exit 1
echo 1 > $TR/events/kprobes/nvfsiter/enable || exit 1
echo 1 > $TR/events/kprobes/nvfsisgpu/enable || exit 1
echo > $TR/trace
" || setup "cannot arm the nvfs kprobes"
trap 'sudo sh -c "echo 0 > $TR/events/kprobes/nvfsiter/enable; echo 0 > $TR/events/kprobes/nvfsisgpu/enable" 2>/dev/null || true; rm -f "$WFILE"' EXIT

dmesg_before=$(sudo dmesg | wc -l)

echo "== checks (M1/M2: read through the cuFile API, M3: write + teardown, M4: throughput)"
"$SRC/build/xcufile_apitest" "$FILE" 1048576 0 4096 || fail "apitest 1 MiB at buffer offset 4096"
"$SRC/build/xcufile_apitest" "$FILE" 4194304 0 0 || fail "apitest 4 MiB"
"$SRC/build/xcufile_writetest" write "$WFILE" 4194304 || fail "write 4 MiB"
"$SRC/build/xcufile_writetest" cycles 100 "$FILE" || fail "100 register/read/deregister cycles"
if ((BENCH)); then
	fsize=$(stat -c %s "$FILE")
	bench_bytes=$((BENCH_MIB * 1024 * 1024))
	((bench_bytes > fsize)) && bench_bytes=$((fsize & ~0xFFFFF))
	if ((bench_bytes >= 16 * 1024 * 1024)); then
		"$SRC/build/xcufile_writetest" bench "$FILE" "$bench_bytes" 4194304 || fail "bench"
	else
		echo "skip bench: $FILE is smaller than 16 MiB"
	fi
fi

hits_iter=$(sudo grep -c nvfsiter "$TR/trace" || true)
hits_gpu=$(sudo grep -c nvfsisgpu "$TR/trace" || true)
echo "kprobe hits: nvfs_blk_rq_dma_map_iter_start=$hits_iter nvfs_is_gpu_page=$hits_gpu"

dmesg_errs=$(sudo dmesg | tail -n +$((dmesg_before + 1)) |
	grep -cE "I/O error|timeout|decode error|invalid size|chunks|read IO failed|write IO failed" || true)
echo "dmesg errors during the run: $dmesg_errs"

((hits_iter > 0 && hits_gpu > 0)) || { echo "FAIL: data matched but nvfs never saw the request (POSIX path)" >&2; exit 3; }
((dmesg_errs == 0)) || fail "$dmesg_errs kernel errors during the run"
echo "PASS: xcufile reads/writes through nvfs, byte-exact, kprobe fired, dmesg clean"
