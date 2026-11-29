#!/usr/bin/env bash
# shellcheck disable=SC2319,SC2016,SC2013,SC2034
# selftest.sh - off-board test of the CUDA extended suite itself (no GPU, no nvcc, no board): stub nvcc/compute-sanitizer/tegrastats + a fixture /proc,/sys.
# Purpose: prove that run.sh turns every kind of tool behaviour into the right status: golden fixtures PASS, one mutation per check goes FAIL/WARN,
#   safety guards (temperature, RAM, GPU cap, kernel log) trip, exit codes, JSON/TSV output, --dry-run, --list, catalogue consistency.
# Why: the suite is only trustworthy if a broken CUDA stack is shown to produce a FAIL; the board is precious, so this runs on a Mac/Linux host or in a container.
# Usage: tests/selftest.sh [--keep]      Exit 0 all assertions held, 1 an assertion failed. Needs bash >= 4.4, coreutils, awk, grep; python3 optional (JSON check).
# Owner: FeatureMatrix. How the stubs work: the stub "nvcc" copies a tiny shell program to the -o path; that program prints the RESULT line the real
#   data/t_*.cu would print, steered by STUB_* environment variables (STUB_FAIL=t_cufft, STUB_WARN=..., STUB_NORESULT=..., STUB_SLEEP=N, STUB_KLOG=text).
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SUITE=$(cd "$HERE/.." && pwd)
KEEP=0; [[ ${1:-} == --keep ]] && KEEP=1
T=$(mktemp -d "${TMPDIR:-/tmp}/cudx-selftest.XXXXXX")
trap '((KEEP)) || rm -rf "$T"' EXIT
n_ok=0 n_bad=0
t_ok() { n_ok=$((n_ok + 1)); }
t_bad() { n_bad=$((n_bad + 1)); printf 'FAIL-TEST %s\n' "$*"; }
assert() { if (($2 == 0)); then t_ok; else t_bad "$1"; fi; }

# ---- stub toolchain ---------------------------------------------------------------------------------------------------------------------
CUDA=$T/cuda STUBBIN=$T/bin
mkdir -p "$CUDA/bin" "$CUDA/lib64" "$STUBBIN"
cat >"$CUDA/bin/nvcc" <<'EOF'
#!/bin/sh
# stub nvcc: --version prints a 12.2 banner; otherwise copy the program template to the -o path
touch "${STUB_MARK:-/dev/null}" 2>/dev/null
case "$1" in --version) echo "Cuda compilation tools, release ${STUB_NVCC_RELEASE:-12.2}, V${STUB_NVCC_RELEASE:-12.2}.140"; exit 0;; esac
out=; src=
while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift;; *.cu) src=$1;; esac; shift; done
name=$(basename "$src" .cu)
case ",${STUB_NVCC_FAIL:-}," in *,"$name",*) echo "$src(1): error: stubbed compile failure" >&2; exit 1;; esac
cp "$STUB_PROG" "$out"; chmod +x "$out"
EOF
cat >"$T/prog.sh" <<'EOF'
#!/bin/sh
# stub CUDA test program: the name is derived from the file name (t_x.<hash>)
name=$(basename "$0" | sed 's/\..*//')
touch "${STUB_MARK:-/dev/null}.run" 2>/dev/null
secs=0; while [ $# -gt 0 ]; do [ "$1" = --seconds ] && secs=$2; shift; done
[ -n "${STUB_SLEEP:-}" ] && sleep "$STUB_SLEEP"
[ "$secs" -gt 6 ] 2>/dev/null && secs=6
[ "$secs" -gt 0 ] 2>/dev/null && sleep "$secs"
[ -n "${STUB_KLOG:-}" ] && echo "$STUB_KLOG" >>"$CUDX_ROOT/klog"
case ",${STUB_CMA_DROP:-}," in *,"$name",*) awk -v k="${STUB_CMA_KB:-100000}" '/^CmaFree:/{printf "CmaFree:        %d kB\n", $2 - k; next} {print}' "$CUDX_ROOT/proc/meminfo" >"$CUDX_ROOT/proc/meminfo.new" && mv "$CUDX_ROOT/proc/meminfo.new" "$CUDX_ROOT/proc/meminfo";; esac
short=${name#t_}
case ",${STUB_NORESULT:-}," in *,"$name",*) echo "segfault"; exit 139;; esac
case ",${STUB_FAIL:-}," in *,"$name",*) echo "RESULT $short FAIL stub failure cudaError 700 (an illegal memory access was encountered)"; exit 1;; esac
if [ "$name" = t_props ]; then
  echo "DEVICE name=\"Xavier\" sm=${STUB_SM:-7.2} sms=${STUB_SMS:-8} driver=${STUB_DRIVER:-12060} runtime=12020 integrated=1"
  echo "INFO memory total_mib=31120 free_mib=25000"
fi
[ "$name" = t_streams ] && echo "INFO passes=3 total_event_ms=10 wall_s=1"
case ",${STUB_WARN:-}," in *,"$name",*) echo "RESULT $short WARN stub warning"; exit 0;; esac
echo "RESULT $short PASS stub ok"
EOF
cat >"$CUDA/bin/compute-sanitizer" <<'EOF'
#!/bin/sh
# stub sanitizer: the last argument is the program; t_oob has one error unless STUB_SAN_BLIND is set
for a; do last=$a; done
case "$last" in *t_oob*) [ -n "${STUB_SAN_BLIND:-}" ] && n=0 || n=1; [ -n "${STUB_SAN_KLOG_OOB:-}" ] && echo "$STUB_SAN_KLOG_OOB" >>"$CUDX_ROOT/klog";; *) n=${STUB_SAN_ERRORS:-0}; [ -n "${STUB_SAN_KLOG_OK:-}" ] && echo "$STUB_SAN_KLOG_OK" >>"$CUDX_ROOT/klog";; esac
echo "========= COMPUTE-SANITIZER"; echo "========= ERROR SUMMARY: $n errors"
EOF
printf '#!/bin/sh\necho "NVIDIA (R) CUDA Debugger"\necho "CUDA Toolkit 12.2 release"\n' >"$CUDA/bin/cuda-gdb"
printf '#!/bin/sh\necho nvdisasm\n' >"$CUDA/bin/nvdisasm"
cat >"$CUDA/bin/cuobjdump" <<'EOF'
#!/bin/sh
case "$1" in -lelf) echo "ELF file    1: t_props.1.sm_72.cubin";; -sass) for i in 1 2 3; do echo "        /*0210*/  HMMA.884.F32.F32.STEP0 R4, R2.reuse.T, R8.reuse.T, R4 ;";done;; esac
EOF
printf '#!/bin/sh\necho "11-12-2026 22:05:35 RAM 2689/31120MB SWAP 0/31120MB CPU [7%%@192] GR3D_FREQ 0%% CPU@42C GPU@42C"\nsleep 30\n' >"$STUBBIN/tegrastats"
cat >"$STUBBIN/llama-bench" <<'EOF'
#!/bin/sh
echo "| model | size | params | backend | ngl | fa | test | t/s |"
echo "| qwen3 8B Q4_K - Medium | 4.68 GiB | 8.19 B | CUDA | -1 | 1 | pp512 | ${STUB_PP:-150.10} ± 0.20 |"
echo "| qwen3 8B Q4_K - Medium | 4.68 GiB | 8.19 B | CUDA | -1 | 1 | tg128 | ${STUB_TG:-8.70} ± 0.01 |"
EOF
printf '#!/bin/sh\n[ -n "${STUB_NOHYPR:-}" ] && exit 1\necho "${STUB_PID:-1}"\n' >"$STUBBIN/pgrep"
printf '#!/bin/sh\n[ -n "${STUB_HYPRCTL_FAIL:-}" ] && exit 1\ncase "$1" in monitors) echo "[{\"name\":\"HDMI-A-1\",\"dpmsStatus\": ${STUB_DPMS:-true}}]"; exit 0;; eval) exit 0;; dispatch) exit 0;; esac\necho "Hyprland 0.57.2"\n' >"$STUBBIN/hyprctl"
printf '#!/bin/sh\nhead -c 4000 /dev/zero | tr "\\0" "x"\n' >"$STUBBIN/grim"
chmod +x "$CUDA"/bin/* "$STUBBIN"/*
touch "$T/model.gguf"

# ---- fixture root -------------------------------------------------------------------------------------------------------------------------
mkfix() { # mkfix DIR KERNEL CMDLINE
  local d=$1
  rm -rf "$d"; mkdir -p "$d/proc/sys/kernel" "$d/sys/class/thermal/thermal_zone0" "$d/sys/class/thermal/thermal_zone1" "$d/sys/class/devfreq/17000000.gpu" "$d/etc"
  echo "$2" >"$d/proc/sys/kernel/osrelease"; echo "$3" >"$d/proc/cmdline"
  echo xavier-board >"$d/etc/hostname"; echo a0000000-0000-4000-8000-0000000000ff >"$d/proc/sys/kernel/random_boot_id" 2>/dev/null
  printf 'MemTotal:       31867088 kB\nMemFree:        20000000 kB\nMemAvailable:   26000000 kB\nCmaTotal:         524288 kB\nCmaFree:          400000 kB\n' >"$d/proc/meminfo"
  echo 42500 >"$d/sys/class/thermal/thermal_zone0/temp"; echo 42000 >"$d/sys/class/thermal/thermal_zone1/temp"
  echo 318750000 >"$d/sys/class/devfreq/17000000.gpu/min_freq"; echo 675750000 >"$d/sys/class/devfreq/17000000.gpu/max_freq"; echo 318750000 >"$d/sys/class/devfreq/17000000.gpu/cur_freq"
  : >"$d/klog"; echo "[    1.0] normal boot line" >"$d/klog"
}
FIX_L4=$T/fix-l4 FIX_PRI=$T/fix-primary
mkfix "$FIX_L4" 6.18.63-xavier1-gpu "root=PARTUUID=0622fda8 rw modprobe.blacklist=host1x,nvgpu,tegra_drm video=HDMI-A-1:e"
mkfix "$FIX_PRI" 5.10.216-tegra "root=/dev/nvme0n1p1 rw"
mkdir -p "$T/ro"

# per-board benchmark references: synthetic numbers in the format capture_baseline.sh writes (the production ones live in ~/.config/xavier-os/baselines, never read here)
mkdir -p "$T/baselines"
printf 'bench.pp512=149.25\nbench.tg128=8.68\n' >"$T/baselines/mainline-l4.env"
printf 'bench.pp512=151.22\nbench.tg128=9.07\n' >"$T/baselines/primary.env"

# ---- runner -------------------------------------------------------------------------------------------------------------------------------
RC=0 OUT=''
suite() { # suite FIXTURE ARGS...: runs run.sh against the fixture + stubs; output in $OUT, exit code in $RC; env assignments before the call are inherited
  local fx=$1; shift
  : >"$T/mark"; rm -f "$T/mark.run"
  OUT=$(CUDX_ROOT=$fx XAVIER_BOARD_BASELINES=${XAVIER_BOARD_BASELINES:-$T/baselines} CUDX_CUDA_HOME=$CUDA CUDX_ENV_CMD=env CUDX_NVCC="$CUDA/bin/nvcc" CUDX_SANITIZER="$CUDA/bin/compute-sanitizer" CUDX_TEGRASTATS="$STUBBIN/tegrastats" \
    CUDX_CUOBJDUMP="$CUDA/bin/cuobjdump" CUDX_CUDAGDB="$CUDA/bin/cuda-gdb" CUDX_NVDISASM="$CUDA/bin/nvdisasm" CUDX_WORKROOT=$T STUB_PROG=$T/prog.sh STUB_MARK=$T/mark \
    PATH="$STUBBIN:$PATH" MULTI_SECONDS=2 SESSION_SECONDS=4 "$SUITE/run.sh" "$@" 2>&1)
  RC=$?
}
st() { awk -v id="$1" '$2 == id { print $1; exit }' <<<"$OUT"; } # status of one check id in the last run
expect() { # expect ID STATUS [what]
  local got; got=$(st "$1")
  [[ $got == "$2" ]]; assert "$1: expected $2, got '${got:-none}' ${3:-} :: $(awk -v id="$1" '$2==id' <<<"$OUT" | cut -c1-200)" $?
}

echo "== static"
bash -n "$SUITE/run.sh"; assert "bash -n run.sh" $?
bash -n "$0"; assert "bash -n selftest.sh" $?
if command -v shellcheck >/dev/null; then shellcheck -x "$SUITE/run.sh" >/dev/null 2>&1; assert "shellcheck run.sh" $?; fi
# Catalogue invariants: tab-separated records and unique IDs.
awk -F'\t' '!/^#/ && NF != 8 { bad = 1 } END { exit bad }' "$SUITE/catalogue.tsv"; assert "catalogue rows have 8 tab-separated fields" $?
dups=$(grep -v '^#' "$SUITE/catalogue.tsv" | cut -f1 | sort | uniq -d); [[ -z $dups ]]; assert "catalogue ids unique ($dups)" $?

echo "== golden mainline-l4"
suite "$FIX_L4" --profile mainline-l4 --no-session --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench" --json "$T/g.json" --tsv "$T/g.tsv"
assert "golden exit code 0 (got $RC)" "$RC"
for id in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20 22 23 24 25; do expect "CUDX-$id" PASS; done
expect CUDX-21 SKIP "(--no-session)"
expect CUDX-26 SKIP "(cuDNN absent)"
expect CUDX-28 PASS
expect CUDX-29 SKIP "(cuDNN absent)"
expect CUDX-30 PASS
if command -v python3 >/dev/null; then python3 -c "import json; d=json.load(open('$T/g.json')); assert d['schema']==1 and d['tool']=='xavier-cuda-extended' and d['profile']=='mainline-l4' and d['results'][1]['cma_free_before_kb']==400000"; assert "JSON schema and CmaFree fields" $?; fi
head -1 "$T/g.tsv" | grep -q $'^id\tgroup\tseverity\tstatus\tseconds\tdetail'; assert "TSV header" $?
ls -d "$T"/cuda-extended.* >/dev/null 2>&1 && t_bad "work directory not removed on exit" || t_ok

echo "== selected compiler version"
STUB_NVCC_RELEASE=12.6 CUDX_EXPECT_NVCC_RELEASE=12.6 suite "$FIX_L4" --profile mainline-l4 --only CUDX-01
expect CUDX-01 PASS "matching requested compiler"
STUB_NVCC_RELEASE=12.2 CUDX_EXPECT_NVCC_RELEASE=12.6 suite "$FIX_L4" --profile mainline-l4 --only CUDX-01
expect CUDX-01 WARN "mismatched requested compiler"
STUB_NVCC_FAIL=t_cudnn suite "$FIX_L4" --profile mainline-l4 --only CUDX-01
expect CUDX-01 PASS "optional cuDNN is absent"

echo "== golden primary (driver 12020)"
STUB_DRIVER=12020 suite "$FIX_PRI" --profile primary --no-session
assert "primary exit code 0 (got $RC)" "$RC"; expect CUDX-02 PASS
STUB_DRIVER=12060 suite "$FIX_PRI" --profile primary --no-session --only CUDX-02
expect CUDX-02 WARN "(driver 12060 is not the R35 value)"; [[ $RC == 0 ]]; assert "a driver-version deviation is a WARN, exit 0" $?

echo "== profile handling"
mkfix "$T/fix-l1" 6.18.63-xavier1 "root=PARTUUID=x modprobe.blacklist=tegra_drm,host1x"
suite "$T/fix-l1" --profile auto; [[ $RC == 0 && $OUT == *"no NVIDIA GPU driver"* ]]; assert "L1 prints the no-GPU note and exits 0" $?
suite "$FIX_L4" --profile bogus; [[ $RC == 2 ]]; assert "unknown profile exits 2 (got $RC)" $?
suite "$FIX_L4" --profile mainline-l4 --only CUDX-99; [[ $RC == 2 ]]; assert "unknown --only id exits 2" $?
suite "$FIX_L4" --bogus-flag; [[ $RC == 2 ]]; assert "unknown option exits 2" $?
suite "$FIX_L4" --profile mainline-l4 --dry-run; [[ $RC == 0 && $OUT == *"would run CUDX-19"* && ! -e $T/mark.run ]]; assert "--dry-run plans and runs nothing" $?

echo "== one mutation per test: the program fails, the check must FAIL (blocker) or WARN (warn rows)"
declare -A PROGID=([t_props]=02 [t_streams]=03 [t_managed]=04 [t_graphs]=05 [t_coop]=06 [t_nvrtc]=07 [t_wmma]=08 [t_cufft]=09 [t_curand]=10 [t_cusparse]=11 [t_cusolver]=12 [t_cublas]=13 [t_memstress]=19)
for p in "${!PROGID[@]}"; do
  id=CUDX-${PROGID[$p]}
  STUB_FAIL=$p suite "$FIX_L4" --profile mainline-l4 --no-session --only "$id"
  expect "$id" FAIL "(STUB_FAIL=$p)"; [[ $RC == 1 ]]; assert "$id failing exits 1 (got $RC)" $?
  grep -q 'cudaError 700' <<<"$OUT"; assert "$id keeps the CUDA error code in its detail" $?
  STUB_NORESULT=$p suite "$FIX_L4" --profile mainline-l4 --no-session --only "$id"
  expect "$id" FAIL "(crash without RESULT)"
done
STUB_WARN=t_managed suite "$FIX_L4" --profile mainline-l4 --only CUDX-04; expect CUDX-04 WARN; [[ $RC == 0 ]]; assert "a WARN result exits 0" $?
STUB_WARN=t_managed suite "$FIX_L4" --profile mainline-l4 --only CUDX-04 --strict; [[ $RC == 1 ]]; assert "--strict turns a WARN into exit 1" $?
STUB_NVCC_FAIL=t_cufft suite "$FIX_L4" --profile mainline-l4 --only CUDX-01,CUDX-09; expect CUDX-01 FAIL "(nvcc fails on t_cufft)"; expect CUDX-09 FAIL "(cannot build)"
STUB_SAN_BLIND=1 suite "$FIX_L4" --profile mainline-l4 --only CUDX-14; expect CUDX-14 WARN "(blind sanitizer)"
STUB_SAN_ERRORS=3 suite "$FIX_L4" --profile mainline-l4 --only CUDX-14; expect CUDX-14 WARN "(errors on t_streams)"
SANLINE='[ 2518.6] kernel: nvgpu: 17000000.gpu gv11b_gr_intr_record_sm_error_state:1949 [ERR]  sm err state gpc_id(0), tpc_id(0), offset(0), sm_id(6), hww_global_esr 32'
cp "$FIX_L4/klog" "$T/klog.keep"
STUB_SAN_KLOG_OOB=$SANLINE suite "$FIX_L4" --profile mainline-l4 --only CUDX-14,CUDX-24; expect CUDX-14 PASS "(OOB window)"; expect CUDX-24 PASS "(OOB window excluded)"
cp "$T/klog.keep" "$FIX_L4/klog"
STUB_SAN_KLOG_OK=$SANLINE suite "$FIX_L4" --profile mainline-l4 --only CUDX-14,CUDX-24; expect CUDX-14 WARN "(error while the clean program ran)"; expect CUDX-24 FAIL "(clean-run window not excluded)"
cp "$T/klog.keep" "$FIX_L4/klog"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-14 --skip CUDX-14; [[ -z $(st CUDX-14) ]]; assert "--skip removes a check" $?
touch "$CUDA/lib64/libcudnn.so.8"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-16; expect CUDX-16 WARN "(cuDNN appeared)"; rm -f "$CUDA/lib64/libcudnn.so.8"
EXPECT_TENSORRT=present suite "$FIX_L4" --profile mainline-l4 --only CUDX-16; expect CUDX-16 WARN "(expectation changed)"

echo "== llama-bench thresholds"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-20; expect CUDX-20 SKIP "(no --bench)"
STUB_PP=100 suite "$FIX_L4" --profile mainline-l4 --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 FAIL "(pp512 100 < 95 % of 149.25)"
STUB_TG=8.0 suite "$FIX_L4" --profile mainline-l4 --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 FAIL "(tg128 8.0 < 95 % of 8.68)"
STUB_PP=143 STUB_TG=8.9 suite "$FIX_L4" --profile primary --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 FAIL "(primary baseline 151.22: 143 is < 143.66)"
STUB_PP=144 STUB_TG=8.7 suite "$FIX_L4" --profile primary --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 PASS "(primary: 144 >= 143.66, 8.7 >= 8.62)"
BENCH_MIN_PCT=99 suite "$FIX_L4" --profile mainline-l4 --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 FAIL "(threshold override via environment)"
XAVIER_BOARD_BASELINES=$T/no-baselines suite "$FIX_L4" --profile mainline-l4 --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 SKIP "(no per-board reference: SKIP, never a built-in number)"
BENCH_PP_mainline_l4=100 BENCH_TG_mainline_l4=5 XAVIER_BOARD_BASELINES=$T/no-baselines suite "$FIX_L4" --profile mainline-l4 --only CUDX-20 --bench "$T/model.gguf" --llama-bench "$STUBBIN/llama-bench"; expect CUDX-20 PASS "(reference from BENCH_PP_*/BENCH_TG_* in the environment)"

echo "== safety: temperature, RAM guard, GPU cap, kernel log"
echo 71000 >"$FIX_L4/sys/class/thermal/thermal_zone1/temp"
suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-23
expect CUDX-03 SKIP "(a hot board must not start a test)"; expect CUDX-23 FAIL "(71 C >= 70 C)"; [[ ! -e $T/mark.run ]]; assert "no test program ran on the hot board" $?
echo 42000 >"$FIX_L4/sys/class/thermal/thermal_zone1/temp"
printf 'MemTotal:       31867088 kB\nMemFree:        1000000 kB\nMemAvailable:   1000000 kB\nCmaTotal:         524288 kB\nCmaFree:          400000 kB\n' >"$FIX_L4/proc/meminfo"
STUB_SLEEP=8 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03
expect CUDX-03 FAIL "(RAM guard kills the running test)"; grep -q 'killed by the safety guard: RAM use' <<<"$OUT"; assert "the guard names the reason" $?
printf 'MemTotal:       31867088 kB\nMemFree:        20000000 kB\nMemAvailable:   26000000 kB\nCmaTotal:         524288 kB\nCmaFree:          400000 kB\n' >"$FIX_L4/proc/meminfo"
echo 1377000000 >"$FIX_L4/sys/class/devfreq/17000000.gpu/max_freq"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-22; expect CUDX-22 FAIL "(devfreq max above the MODE_15W_DESKTOP cap)"
echo 675750000 >"$FIX_L4/sys/class/devfreq/17000000.gpu/max_freq"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-22; expect CUDX-22 PASS
rm -rf "$FIX_L4/sys/class/devfreq"; suite "$FIX_L4" --profile mainline-l4 --only CUDX-22; expect CUDX-22 SKIP "(no devfreq node)"
mkdir -p "$FIX_L4/sys/class/devfreq/17000000.gpu"; echo 318750000 >"$FIX_L4/sys/class/devfreq/17000000.gpu/min_freq"; echo 675750000 >"$FIX_L4/sys/class/devfreq/17000000.gpu/max_freq"; echo 318750000 >"$FIX_L4/sys/class/devfreq/17000000.gpu/cur_freq"
STUB_KLOG='[   99.0] nvgpu: 17000000.gpu  gk20a_fifo_handle_mmu_fault:1234 [ERR]  mmu fault on engine 0' suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-24
expect CUDX-24 FAIL "(nvgpu [ERR] line during the run)"; expect CUDX-03 PASS "(the test itself passed; the kernel log is judged by CUDX-24)"
STUB_KLOG='[   99.0] nvgpu: 17000000.gpu  gk20a_scale_init:541  [INFO]  enabled scaling for GPU' suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-24
expect CUDX-24 PASS "([INFO] nvgpu lines are not errors)"
STUB_KLOG='[   99.0] Out of memory: Killed process 1234 (t_memstress)' suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-24; expect CUDX-24 FAIL "(OOM kill)"

echo "== CMA: CmaFree before/after every test (display dumb buffers come from CMA; incident 2026-11-12)"
cma_mem() { printf 'MemTotal:       31867088 kB\nMemFree:        20000000 kB\nMemAvailable:   26000000 kB\nCmaTotal:         524288 kB\nCmaFree:        %s kB\n' "${1:-400000}" >"$FIX_L4/proc/meminfo"; }
cma_mem; STUB_CMA_DROP=t_streams STUB_CMA_KB=100000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25
expect CUDX-25 FAIL "(CmaFree lost 97 MiB and was not returned)"; expect CUDX-03 PASS "(the program itself is judged on its own)"
grep -q 'CUDX-03 lost 97 MiB' <<<"$OUT"; assert "CUDX-25 names the test and the amount" $?
cma_mem; STUB_CMA_DROP=t_streams STUB_CMA_KB=8000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25; expect CUDX-25 PASS "(a 7 MiB drop is within 16 MiB)"
cma_mem; CMA_DRIFT_MIB=200 STUB_CMA_DROP=t_streams STUB_CMA_KB=100000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25; expect CUDX-25 PASS "(threshold overridable from the environment)"
cma_mem; STUB_CMA_DROP=t_props STUB_CMA_KB=40000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-02,CUDX-03,CUDX-25 --json "$T/cma.json"; expect CUDX-25 PASS "(first GPU context may take 39 MiB once)"
grep -q 'first GPU test CUDX-02 took 39 MiB' "$T/cma.json"; assert "the one-time first-open cost is shown in the JSON notes" $?
cma_mem; STUB_CMA_DROP=t_streams STUB_CMA_KB=40000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-02,CUDX-03,CUDX-25; expect CUDX-25 FAIL "(a later test losing 39 MiB is not allowed)"
cma_mem 7068; suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25; expect CUDX-25 WARN "(CmaFree 6 MiB at the start: leak undetectable)"
cma_mem; suite "$FIX_L4" --profile mainline-l4 --only CUDX-25; expect CUDX-25 SKIP "(no earlier test)"
# page cache in the CMA pool: readings are taken after `drop_caches` (CUDX_DROP_CMD stands in for it; the stub restores the pool the cache had filled)
DROPCMD='printf "MemTotal: 31867088 kB\nMemFree: 20000000 kB\nMemAvailable: 26000000 kB\nCmaTotal: 524288 kB\nCmaFree: 400000 kB\n" >"$CUDX_ROOT/proc/meminfo"'
cma_mem; CUDX_DROP_CMD=$DROPCMD STUB_CMA_DROP=t_streams STUB_CMA_KB=100000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25
expect CUDX-25 PASS "(a 97 MiB drop that drop_caches gives back was page cache, not a leak)"
cma_mem 7068; CUDX_DROP_CMD=$DROPCMD suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25; expect CUDX-25 PASS "(CmaFree 6 MiB only because of cache: no WARN after the drop)"
cma_mem; CUDX_DROP_CMD=true STUB_CMA_DROP=t_streams STUB_CMA_KB=100000 suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-25
expect CUDX-25 FAIL "(a drift that survives the drop is still a failure)"
STUB_KLOG='[   99.0] drm drm: failed to allocate buffer of size 35651584' suite "$FIX_L4" --profile mainline-l4 --no-session --only CUDX-03,CUDX-24; expect CUDX-24 FAIL "(display starved: drm failed to allocate buffer)"
rm -f "$FIX_L4/proc/meminfo.new"

echo "== session coexistence (stub pgrep/hyprctl/grim)"
STUB_PID=$$ suite "$FIX_L4" --profile mainline-l4 --only CUDX-21; expect CUDX-21 PASS "(compositor answers)"
STUB_NOHYPR=1 suite "$FIX_L4" --profile mainline-l4 --only CUDX-21; expect CUDX-21 SKIP "(no Hyprland)"
STUB_PID=$$ STUB_HYPRCTL_FAIL=1 suite "$FIX_L4" --profile mainline-l4 --only CUDX-21; expect CUDX-21 FAIL "(hyprctl does not answer)"
STUB_PID=999999 suite "$FIX_L4" --profile mainline-l4 --only CUDX-21; expect CUDX-21 FAIL "(session owner unreadable / gone)"
STUB_PID=$$ STUB_DPMS=false suite "$FIX_L4" --profile mainline-l4 --only CUDX-21; expect CUDX-21 SKIP "(a blanked output cannot be screencopied)"

echo "== multi-process"
STUB_FAIL=t_streams suite "$FIX_L4" --profile mainline-l4 --only CUDX-18; expect CUDX-18 FAIL "(both processes fail)"
STUB_FAIL=t_api suite "$FIX_L4" --profile mainline-l4 --only CUDX-28; expect CUDX-28 FAIL "(a failing feature program is a FAIL)"; [[ $RC == 1 ]]; assert "CUDX-28 failure exits 1" $?
STUB_FAIL=t_driver suite "$FIX_L4" --profile mainline-l4 --only CUDX-30; expect CUDX-30 FAIL "(driver API failure)"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-18; expect CUDX-18 PASS

echo "== memory stress arguments"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-19 --no-stress; expect CUDX-19 SKIP "(--no-stress)"

echo "== tegrastats"
suite "$FIX_L4" --profile mainline-l4 --only CUDX-17; expect CUDX-17 PASS

echo "selftest: $n_ok assertions held, $n_bad failed"
((n_bad == 0))
