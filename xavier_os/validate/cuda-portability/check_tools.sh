#!/usr/bin/env bash
# check_tools.sh - parameterized, non-mutating validation of the CUDA toolkit's developer tools against a generated workload.
# Purpose: prove that the tools of ONE explicitly selected toolkit (CUDA_HOME) work on this GPU, so the same script validates the installed
#   experimental CUDA 12.6 today and a CUDA 12.9 tree later (12.9 is NOT installed or claimed supported on the Xavier; point --cuda-home at it
#   only after a separate, evidenced install). It compiles one small generated CUDA program (axpy, a C++ template kernel, a synchronized
#   shared-memory kernel, atomics) and checks every tool's OUTPUT against values derived from that source: exact numerics, exact shared-memory
#   bytes, instruction counts, a demangled symbol, hazards the program plants on purpose, profiler kernel counts. No mocks, no stubs.
# Overlap with xavier_os/validate/cuda-extended (reused, not repeated): CUDX-14 owns memcheck out-of-bounds detection (t_oob) and CUDX-15 owns
#   "cuda-gdb --version runs, nvdisasm exists, HMMA count in t_wmma". Neither executes nvdisasm, a cuda-gdb session, cu++filt, ptxas, nvprune,
#   racecheck/initcheck/synccheck, memcheck leak checking, Nsight Systems or Nsight Compute; those are TOOL-02..16 here. Not covered anywhere yet:
#   fatbinary, nvlink, nvprof (not shipped in 12.x for sm_72 workflows), CUPTI, Nsight GUIs, cuda-gdb core dumps, NVTX trace.
# Usage:
#   check_tools.sh --cuda-home DIR [--env-cmd 'CMD [ARG..]'] [--arch sm_72] [--expect-release 12.6]
#                  [--expect-nsys VERSION_PREFIX] [--expect-ncu VERSION_PREFIX] [--nsys PATH] [--ncu PATH] [--nvcc-flags 'FLAGS']
#                  [--only ID[,..]] [--skip ID[,..]] [--require TOOL[,..]] [--launches N] [--timeout SECS] [--tsv FILE] [--keep]
#   check_tools.sh --list | --help
#   Run it ON the board as the normal user. Example for the opt-in 12.6 stack (use the wrapper so nvcc finds g++-12 and the R36 libraries):
#     check_tools.sh --cuda-home /usr/local/cuda-12.6 --env-cmd xavier-cuda-12.6-env --expect-release 12.6 --expect-nsys 2024.5 --expect-ncu 2024.3
#   --cuda-home (or an exported CUDA_HOME) is REQUIRED: tools are only ever taken from DIR/bin, never from PATH or /usr/local/cuda. nsys and ncu
#   live outside the toolkit on some installs: DIR/bin/{nsys,ncu} (the Xavier PKGBUILDs symlink them there) or --nsys/--ncu with an explicit path.
#   --cuda-gdb PATH selects an explicit debugger launcher for TOOL-14 only; TOOL-02 still checks the toolkit binary's version.
#   CUDX_CUDA_GDB is the environment form of --cuda-gdb (an explicit option wins); use it for the packaged
#   xavier-cuda-12.6-gdb launcher, which supplies the CUDA debugger backend the plain toolkit binary cannot find.
#   --env-cmd is a wrapper that runs its arguments in the toolkit environment (xavier-cuda-12.6-env, xavier-cuda-env); its CUDA_HOME must equal
#   --cuda-home or the run stops (mixed toolkits would make every result meaningless). Without it only LD_LIBRARY_PATH=DIR/lib64 is added and
#   the host compiler is whatever nvcc finds, add -ccbin etc. via --nvcc-flags.
#   --arch sets the validated target (default sm_72, Xavier GV11B); the workload refuses to run (UNSUPPORTED) on a device of another
#   compute capability, because the sm_72 cubin would then be JIT-compiled from PTX and the SASS tools would validate a different image.
#   --require lists tools whose absence is a FAIL instead of SKIP: compute-sanitizer cuda-gdb cuobjdump nvdisasm nvprune ptxas cu++filt nsys ncu.
#   --launches N (default 5) is the number of times the profiled axpy kernel runs; --timeout is the per-command limit (default 120 s, compiles 300 s).
# Status and exit codes: each check ends PASS | FAIL | SKIP | UNSUPPORTED.
#   SKIP = optional tool absent, or a prerequisite check failed/was unavailable (never counted as support);
#   UNSUPPORTED = the tool/version/hardware/permission combination documented or reported as unable to do this (never counted as support).
#   Exit 0 only when every selected check PASSed | 1 at least one FAIL | 3 no FAIL but at least one SKIP/UNSUPPORTED | 2 usage error.
#   A final "full support NOT established" line names the gaps; exit 0 is the only state that means every selected tool was exercised.
# Ownership and side effects: owner xavier_os/validate/cuda-portability (CUDA portability validation; independent of cuda-extended/run.sh and
#   its catalogue). Writes ONLY inside one fresh `mktemp -d` directory under $TMPDIR (default /tmp), removed on exit (--keep keeps it) after a
#   safety check that the path is that directory (owner marker file, not a symlink, not empty/"/"), plus --tsv FILE when given. TMPDIR,
#   XDG_CACHE_HOME, XDG_CONFIG_HOME and the CUDA JIT cache are redirected into it (HOME is not, so a profiler that insists on ~/ state is not
#   hidden from you). It reads DIR and /proc-style
#   identity files only; it installs nothing, never uses sudo, never touches sysfs/clocks/power modes (ncu runs with --clock-control none
#   --cache-control none), never loads the GPU beyond tiny kernels (1024 elements, a few launches).
# Primary documentation behind the version/hardware rules (checked 2026-11-16):
#   Nsight Compute GPU support: 2024.3 (CUDA 12.6) Volta GV11b = Yes  https://docs.nvidia.com/nsight-compute/2024.3/ReleaseNotes/topics/gpu-support.html
#     2025.2 (CUDA 12.9) Volta GV100/GV11b = Deprecated  https://docs.nvidia.com/nsight-compute/2025.2/ReleaseNotes/topics/gpu-support.html
#     2025.3 (CUDA 13.0) Volta removed  https://developer.nvidia.com/nsight-compute-2025_3-new-features
#   CUDA 13.0 removed offline compilation/library support for Maxwell, Pascal and Volta (sm_72 included); 12.x still has it, 12.9 warns
#     https://docs.nvidia.com/cuda/cuda-features-archive/index.html (section Deprecated Architectures); nvcc --list-gpu-code is the live oracle used here.
#   Nsight Systems 2025.3 (CUDA 12.9) release notes: "On Tegra platforms, CUDA trace requires root privileges" (the 2024.5.4 Tegra CLI traced as an
#     ordinary user on this board: docs/research/omarchy-port/37-cuda-126-native.md; a failure that names privileges is UNSUPPORTED, any other is FAIL)
#     https://docs.nvidia.com/nsight-systems/2025.3/ReleaseNotes/index.html ; only the Jetson (target-linux-tegra) edition works on Xavier.
#   CUDA-GDB 12.9 section 3.1.2: on Jetson/Drive Tegra GPU debugging needs root or membership of the `debug` group, and $TMPDIR must be user-writable
#     https://docs.nvidia.com/cuda/archive/12.9.0/cuda-gdb/index.html
#   Compute Sanitizer manual (tools memcheck/racecheck/initcheck/synccheck, --leak-check, --racecheck-report, exit codes)
#     https://docs.nvidia.com/compute-sanitizer/ComputeSanitizer/index.html
#   CUDA for Tegra application note (Tegra-specific CUDA limits)  https://docs.nvidia.com/cuda/cuda-for-tegra-appnote/
# No `set -e` on purpose: a failing tool must be recorded, not abort the run; every status is derived explicitly.
set -uo pipefail

if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  echo "check_tools.sh: bash >= 4.4 required (have $BASH_VERSION)" >&2; exit 2
fi

PROG=${0##*/}
IDS=(TOOL-01 TOOL-02 TOOL-03 TOOL-04 TOOL-05 TOOL-06 TOOL-07 TOOL-08 TOOL-09 TOOL-10 TOOL-11 TOOL-12 TOOL-13 TOOL-14 TOOL-15 TOOL-16)
declare -A DESC=(
  [TOOL-01]='toolkit identity: nvcc release/V string, version.json agreement, expected release, target arch in nvcc --list-gpu-code'
  [TOOL-02]='cuobjdump/nvdisasm/nvprune/ptxas/cu++filt/cuda-gdb report the same release as nvcc (mixed-toolkit detector)'
  [TOOL-03]='the generated workload builds: release, -G debug, sm cubin, PTX, two-arch object'
  [TOOL-04]='the workload runs on the GPU and its kernels are exact; device compute capability matches --arch'
  [TOOL-05]='cuobjdump: embedded ELF/PTX listing, resource usage (shared bytes), SASS contains FFMA and a global atomic'
  [TOOL-06]='nvdisasm: instruction count equals cuobjdump on the same cubin, control-flow graph emitted'
  [TOOL-07]='cu++filt demangles the template and plain kernel symbols to the signatures written in the source'
  [TOOL-08]='ptxas assembles the PTX for --arch directly; its cubin has the source-declared shared memory'
  [TOOL-09]='nvprune removes the second arch from a two-arch object; the pruned binary still runs'
  [TOOL-10]='compute-sanitizer memcheck --leak-check: clean run 0 errors, planted 4096-byte leak reported, exit code 99'
  [TOOL-11]='compute-sanitizer racecheck: synchronized kernel 0 hazards, planted cross-warp shared race detected'
  [TOOL-12]='compute-sanitizer initcheck: initialized run 0 errors, planted uninitialized global read detected'
  [TOOL-13]='compute-sanitizer synccheck: valid synchronization 0 errors (no negative control: a planted divergent barrier can hang a Volta warp)'
  [TOOL-14]='cuda-gdb: breakpoint in a kernel of a -G build, focus switch to block 1 thread 3, expressions evaluate'
  [TOOL-15]='Nsight Systems: nsys profile + stats report exactly the launched kernels (instance counts)'
  [TOOL-16]='Nsight Compute: ncu reports launch grid/block size and a positive duration for each launched kernel'
)
KNOWN_TOOLS=(compute-sanitizer cuda-gdb cuobjdump nvdisasm nvprune ptxas cu++filt nsys ncu)

usage() { sed -n '2,53p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }
die() { echo "$PROG: $*" >&2; exit 2; }

CUDA_HOME_ARG=${CUDA_HOME:-} ENV_CMD='' ARCH=sm_72 EXPECT_RELEASE='' EXPECT_NSYS='' EXPECT_NCU='' NSYS_ARG='' NCU_ARG='' GDB_ARG='' NVCC_FLAGS_ARG=''
ONLY='' SKIPS='' REQUIRE='' LAUNCHES=5 T_RUN=120 TSV_OUT='' KEEP=0 LIST=0
while (($#)); do
  case $1 in
    --cuda-home) CUDA_HOME_ARG=${2:?--cuda-home needs a directory}; shift ;;
    --env-cmd) ENV_CMD=${2:?--env-cmd needs a command}; shift ;;
    --arch) ARCH=${2:?--arch needs sm_NN}; shift ;;
    --expect-release) EXPECT_RELEASE=${2:?--expect-release needs X.Y}; shift ;;
    --expect-nsys) EXPECT_NSYS=${2:?--expect-nsys needs a version prefix}; shift ;;
    --expect-ncu) EXPECT_NCU=${2:?--expect-ncu needs a version prefix}; shift ;;
    --nsys) NSYS_ARG=${2:?--nsys needs a path}; shift ;;
    --ncu) NCU_ARG=${2:?--ncu needs a path}; shift ;;
    --cuda-gdb) GDB_ARG=${2:?--cuda-gdb needs a path}; shift ;;
    --nvcc-flags) NVCC_FLAGS_ARG=${2:?--nvcc-flags needs a string}; shift ;;
    --only) ONLY="$ONLY,${2:?--only needs an ID}"; shift ;;
    --skip) SKIPS="$SKIPS,${2:?--skip needs an ID}"; shift ;;
    --require) REQUIRE="$REQUIRE,${2:?--require needs a tool}"; shift ;;
    --launches) LAUNCHES=${2:?--launches needs a number}; shift ;;
    --timeout) T_RUN=${2:?--timeout needs seconds}; shift ;;
    --tsv) TSV_OUT=${2:?--tsv needs a file}; shift ;;
    --keep) KEEP=1 ;;
    --list) LIST=1 ;;
    -h | --help) usage; exit 0 ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
  shift
done

# The packaged debugger launcher carries the CUDA debugger backend; an explicit --cuda-gdb still wins.
[[ -z $GDB_ARG && -n ${CUDX_CUDA_GDB:-} ]] && GDB_ARG=$CUDX_CUDA_GDB

if ((LIST)); then
  for id in "${IDS[@]}"; do printf '%s\t%s\n' "$id" "${DESC[$id]}"; done
  exit 0
fi

# ---- argument validation (usage errors are exit 2 and happen before anything is created) -------------------------------------------------------
[[ -n $CUDA_HOME_ARG ]] || die "--cuda-home DIR (or an exported CUDA_HOME) is required: tools are only taken from an explicit toolkit"
[[ -d $CUDA_HOME_ARG ]] || die "CUDA_HOME is not a directory: $CUDA_HOME_ARG"
CUDA_HOME=$(cd "$CUDA_HOME_ARG" && pwd -P) || die "cannot resolve $CUDA_HOME_ARG"
[[ $ARCH =~ ^sm_([0-9]{2,3})$ ]] || die "--arch must look like sm_72, got: $ARCH"
CCNUM=${BASH_REMATCH[1]}
[[ -z $EXPECT_RELEASE || $EXPECT_RELEASE =~ ^[0-9]+\.[0-9]+$ ]] || die "--expect-release must be X.Y, got: $EXPECT_RELEASE"
[[ $LAUNCHES =~ ^[0-9]+$ ]] && ((LAUNCHES >= 1 && LAUNCHES <= 50)) || die "--launches must be 1..50, got: $LAUNCHES"
[[ $T_RUN =~ ^[0-9]+$ ]] && ((T_RUN >= 5)) || die "--timeout must be >= 5 seconds, got: $T_RUN"
for v in "$ONLY" "$SKIPS"; do
  IFS=, read -ra _l <<<"$v"
  for i in "${_l[@]}"; do
    [[ -z $i ]] && continue
    [[ " ${IDS[*]} " == *" $i "* ]] || die "unknown check id: $i (see --list)"
  done
done
IFS=, read -ra _l <<<"$REQUIRE"
for i in "${_l[@]}"; do
  [[ -z $i ]] && continue
  [[ " ${KNOWN_TOOLS[*]} " == *" $i "* ]] || die "--require: unknown tool: $i (${KNOWN_TOOLS[*]})"
done
command -v timeout >/dev/null || die "coreutils timeout is required"
command -v mktemp >/dev/null || die "mktemp is required"
ENVWORDS=()
if [[ -n $ENV_CMD ]]; then
  read -ra ENVWORDS <<<"$ENV_CMD"
  command -v "${ENVWORDS[0]}" >/dev/null || die "--env-cmd: ${ENVWORDS[0]} not found"
fi
NVCC_EXTRA=()
[[ -z $NVCC_FLAGS_ARG ]] || read -ra NVCC_EXTRA <<<"$NVCC_FLAGS_ARG"

# ---- sizes of the generated workload: one source of truth, passed to nvcc as -D and used in the assertions below -------------------------------
N_ELEM=1024 BLOCK=128
GRID=$((N_ELEM / BLOCK))
SMEM_BYTES=$((BLOCK * 4))
LEAK_BYTES=4096

# ---- private work directory with a safe cleanup -------------------------------------------------------------------------------------------------
WORK=$(mktemp -d "${TMPDIR:-/tmp}/cuda-tools.XXXXXX") || die "cannot create a temp directory under ${TMPDIR:-/tmp}"
: >"$WORK/.cuda-tools-owned"
cleanup() {
  if ((KEEP)); then echo "kept work directory: $WORK" >&2; return; fi
  if [[ -n ${WORK:-} && $WORK != / && -d $WORK && ! -L $WORK && -f $WORK/.cuda-tools-owned ]]; then rm -rf -- "$WORK"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
mkdir -p "$WORK"/{src,bin,log,tmp,cache,xdg-cache,xdg-config,nsys,ncu} || die "cannot create work subdirectories"
export TMPDIR=$WORK/tmp XDG_CACHE_HOME=$WORK/xdg-cache XDG_CONFIG_HOME=$WORK/xdg-config CUDA_CACHE_PATH=$WORK/cache CUDA_CACHE_DISABLE=1
SRC=$WORK/src BIN=$WORK/bin LOG=$WORK/log

# ---- environment prefix: every tool runs through it, under a timeout --------------------------------------------------------------------------
if ((${#ENVWORDS[@]})); then PFX=("${ENVWORDS[@]}"); else PFX=(env "LD_LIBRARY_PATH=$CUDA_HOME/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"); fi
xrun() { local s=$1; shift; timeout -k 5 "$s" "${PFX[@]}" "$@"; }

# ---- result bookkeeping ------------------------------------------------------------------------------------------------------------------------
N_PASS=0 N_FAIL=0 N_SKIP=0 N_UNS=0 GAPS=()
TSV_TMP=$WORK/results.tsv
printf 'id\tstatus\tseconds\tdetail\n' >"$TSV_TMP"
CUR_ID='' T0=$SECONDS LAST_ID=''
record() { # id status detail
  local id=$1 st=$2 detail=${3//$'\t'/ }
  detail=${detail//$'\n'/ }
  case $st in
    PASS) N_PASS=$((N_PASS + 1)) ;;
    FAIL) N_FAIL=$((N_FAIL + 1)) ;;
    SKIP) N_SKIP=$((N_SKIP + 1)); GAPS+=("$id SKIP: $detail") ;;
    UNSUPPORTED) N_UNS=$((N_UNS + 1)); GAPS+=("$id UNSUPPORTED: $detail") ;;
  esac
  printf '%-11s %s  %s\n' "$st" "$id" "$detail"
  printf '%s\t%s\t%s\t%s\n' "$id" "$st" "$((SECONDS - T0))" "$detail" >>"$TSV_TMP"
  LAST_ID=$id
}
ev() { # file [lines]: indented evidence tail for a failure
  [[ -s $1 ]] || return 0
  tail -n "${2:-12}" "$1" | cut -c1-220 | sed 's/^/    | /'
}
is_required() { [[ ",$REQUIRE," == *",$1,"* ]]; }
selected() {
  [[ -z $ONLY || ",$ONLY," == *",$1,"* ]] || return 1
  [[ ",$SKIPS," != *",$1,"* ]]
}
have_tool() { # name path -> 0 present; else records SKIP/FAIL for CUR_ID and returns 1
  if [[ -x $2 && -f $2 ]]; then return 0; fi
  if is_required "$1"; then record "$CUR_ID" FAIL "required tool $1 is absent: $2"
  else record "$CUR_ID" SKIP "optional tool $1 not installed at $2 (this checks nothing about it; --require $1 makes it a FAIL)"; fi
  return 1
}
# 1 = permission class, 2 = unsupported class, 0 = neither
fail_class() { # logfile
  if grep -Eqi 'insufficient privileges|ERR_NVGPUCTRPERM|requires root|must be (run as )?root|permission denied|run as root' "$1"; then return 1; fi
  if grep -Eqi 'unsupported gpu|device is not supported|is not supported on|architecture is not supported|no supported device' "$1"; then return 2; fi
  return 0
}
san_errors() { sed -n 's/.*ERROR SUMMARY: \([0-9][0-9]*\) error.*/\1/p' "$1" | tail -n1; }
san_hazards() { sed -n 's/.*RACECHECK SUMMARY: \([0-9][0-9]*\) hazard.*/\1/p' "$1" | tail -n1; }
count_sass() { grep -cE '^[[:space:]]*/\*[0-9a-f]{4,}\*/[[:space:]]+[A-Z@!]' "$1"; }
first_release() { grep -Eio '(release|cuda-gdb|toolkit)[[:space:]]+[0-9]+\.[0-9]+' | head -n1 | grep -Eo '[0-9]+\.[0-9]+'; }

# ---- generated workload ------------------------------------------------------------------------------------------------------------------------
write_source() {
  cat >"$SRC/ctw.cu" <<'CUDA_SRC'
// ctw.cu - workload generated by check_tools.sh (xavier_os/validate/cuda-portability). One file, modes: clean | leak | race | uninit.
// Contract: `INFO ...` lines, one final `RESULT ctw:<mode> PASS|FAIL|SKIP <detail>`; exit 0 PASS, 1 FAIL, 3 SKIP (no device / device is not --expect-cc).
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cuda_runtime.h>
#ifndef N_ELEM
#define N_ELEM 1024
#endif
#ifndef BLOCK
#define BLOCK 128
#endif
#ifndef LEAK_BYTES
#define LEAK_BYTES 4096
#endif
#define GRID (N_ELEM / BLOCK)

static const char* g_mode = "?";
#define RES(st, ...) do { printf("RESULT ctw:%s %s ", g_mode, st); printf(__VA_ARGS__); printf("\n"); fflush(stdout); } while (0)
#define FAIL(...) do { RES("FAIL", __VA_ARGS__); exit(1); } while (0)
#define CK(x) do { cudaError_t e_ = (x); if (e_ != cudaSuccess) FAIL("%s -> cudaError %d (%s) line %d", #x, (int)e_, cudaGetErrorString(e_), __LINE__); } while (0)

__global__ void axpy_k(float a, const float* x, float* y, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) y[i] = a * x[i] + y[i];
}
template <int K> __global__ void scale_k(const float* in, float* out, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) out[i] = in[i] * K;
}
template __global__ void scale_k<4>(const float*, float*, int);
__global__ void smem_rev_synced(const int* in, int* out) {
  __shared__ int s[BLOCK];
  int t = threadIdx.x, g = blockIdx.x * BLOCK + t;
  s[t] = in[g];
  __syncthreads();
  out[g] = s[BLOCK - 1 - t];
}
__global__ void smem_race(const int* in, int* out) {  // planted bug: reads another warp's element without a barrier
  __shared__ int s[BLOCK];
  int t = threadIdx.x, g = blockIdx.x * BLOCK + t;
  s[t] = in[g];
  out[g] = s[(t + 32) % BLOCK];
}
__global__ void hist_k(const int* in, int* bins, int n) {
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) atomicAdd(&bins[in[i] & 15], 1);
}
__global__ void copy_k(const int* p, int* out, int n) {  // reads p as-is: uninitialized in mode `uninit`
  int i = blockIdx.x * blockDim.x + threadIdx.x;
  if (i < n) out[i] = p[i];
}

static float hx[N_ELEM], hy0[N_ELEM], hy[N_ELEM], hsi[N_ELEM], hso[N_ELEM];
static int hi[N_ELEM], ho[N_ELEM], hh[N_ELEM], hbins[16], ebins[16];

static void run_clean(int launches, const char* devname, int major, int minor) {
  const size_t nf = N_ELEM * sizeof(float), ni = N_ELEM * sizeof(int);
  for (int i = 0; i < N_ELEM; i++) { hx[i] = (float)(i % 7); hy0[i] = (float)(i % 5); hsi[i] = i * 0.5f; hi[i] = i * 3 + 1; hh[i] = i * 7 + 3; }
  float *dx, *dy, *dsi, *dso; int *di, *dout, *dh, *dbins;
  CK(cudaMalloc(&dx, nf)); CK(cudaMalloc(&dy, nf)); CK(cudaMalloc(&dsi, nf)); CK(cudaMalloc(&dso, nf));
  CK(cudaMalloc(&di, ni)); CK(cudaMalloc(&dout, ni)); CK(cudaMalloc(&dh, ni)); CK(cudaMalloc(&dbins, sizeof(hbins)));
  CK(cudaMemcpy(dx, hx, nf, cudaMemcpyHostToDevice)); CK(cudaMemcpy(dy, hy0, nf, cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dsi, hsi, nf, cudaMemcpyHostToDevice)); CK(cudaMemcpy(di, hi, ni, cudaMemcpyHostToDevice));
  CK(cudaMemcpy(dh, hh, ni, cudaMemcpyHostToDevice)); CK(cudaMemset(dbins, 0, sizeof(hbins)));
  for (int l = 0; l < launches; l++) { axpy_k<<<GRID, BLOCK>>>(2.0f, dx, dy, N_ELEM); CK(cudaGetLastError()); }
  scale_k<4><<<GRID, BLOCK>>>(dsi, dso, N_ELEM); CK(cudaGetLastError());
  smem_rev_synced<<<GRID, BLOCK>>>(di, dout); CK(cudaGetLastError());
  hist_k<<<GRID, BLOCK>>>(dh, dbins, N_ELEM); CK(cudaGetLastError());
  CK(cudaDeviceSynchronize());
  CK(cudaMemcpy(hy, dy, nf, cudaMemcpyDeviceToHost)); CK(cudaMemcpy(hso, dso, nf, cudaMemcpyDeviceToHost));
  CK(cudaMemcpy(ho, dout, ni, cudaMemcpyDeviceToHost)); CK(cudaMemcpy(hbins, dbins, sizeof(hbins), cudaMemcpyDeviceToHost));
  int bad = 0, first = -1;
  for (int i = 0; i < N_ELEM; i++) {  // all values are small integers: float arithmetic is exact, so equality is the right test
    float e = hy0[i]; for (int l = 0; l < launches; l++) e = 2.0f * hx[i] + e;
    if (hy[i] != e) { if (first < 0) first = i; bad++; }
  }
  if (bad) FAIL("axpy_k: %d of %d elements wrong (first at %d: got %g)", bad, N_ELEM, first, hy[first]);
  for (int i = 0; i < N_ELEM; i++) if (hso[i] != hsi[i] * 4.0f) FAIL("scale_k<4>: element %d is %g, want %g", i, hso[i], hsi[i] * 4.0f);
  for (int b = 0; b < GRID; b++) for (int t = 0; t < BLOCK; t++)
    if (ho[b * BLOCK + t] != hi[b * BLOCK + BLOCK - 1 - t]) FAIL("smem_rev_synced: block %d thread %d is %d", b, t, ho[b * BLOCK + t]);
  for (int i = 0; i < N_ELEM; i++) ebins[hh[i] & 15]++;
  for (int k = 0; k < 16; k++) if (hbins[k] != ebins[k]) FAIL("hist_k: bin %d is %d, want %d", k, hbins[k], ebins[k]);
  CK(cudaFree(dx)); CK(cudaFree(dy)); CK(cudaFree(dsi)); CK(cudaFree(dso));
  CK(cudaFree(di)); CK(cudaFree(dout)); CK(cudaFree(dh)); CK(cudaFree(dbins));
  CK(cudaDeviceReset());
  RES("PASS", "axpy_k x%d, scale_k<4>, smem_rev_synced, hist_k exact on %s (cc %d.%d)", launches, devname, major, minor);
}

static void run_leak() {
  void* p = 0;
  CK(cudaMalloc(&p, LEAK_BYTES)); CK(cudaMemset(p, 0, LEAK_BYTES));  // initialized, never freed: only the leak is planted
  CK(cudaDeviceReset());
  RES("PASS", "planted leak of %d bytes executed (only memcheck --leak-check sees it)", LEAK_BYTES);
}

static void run_race() {
  const size_t ni = N_ELEM * sizeof(int);
  for (int i = 0; i < N_ELEM; i++) hi[i] = i;
  int *di, *dout;
  CK(cudaMalloc(&di, ni)); CK(cudaMalloc(&dout, ni)); CK(cudaMemcpy(di, hi, ni, cudaMemcpyHostToDevice));
  smem_race<<<GRID, BLOCK>>>(di, dout); CK(cudaGetLastError()); CK(cudaDeviceSynchronize());
  CK(cudaFree(di)); CK(cudaFree(dout)); CK(cudaDeviceReset());
  RES("PASS", "planted shared-memory race executed (only racecheck sees it)");
}

static void run_uninit() {
  const size_t ni = N_ELEM * sizeof(int);
  int *p, *dout;
  CK(cudaMalloc(&p, ni));  // deliberately NOT initialized
  CK(cudaMalloc(&dout, ni)); CK(cudaMemset(dout, 0, ni));
  copy_k<<<GRID, BLOCK>>>(p, dout, N_ELEM); CK(cudaGetLastError()); CK(cudaDeviceSynchronize());
  CK(cudaFree(p)); CK(cudaFree(dout)); CK(cudaDeviceReset());
  RES("PASS", "planted uninitialized global read executed (only initcheck sees it)");
}

int main(int argc, char** argv) {
  const char* mode = argc > 1 ? argv[1] : "clean";
  g_mode = mode;
  int launches = 5, expect_cc = 0;
  for (int i = 2; i + 1 < argc; i++) {
    if (!strcmp(argv[i], "--launches")) launches = atoi(argv[i + 1]);
    else if (!strcmp(argv[i], "--expect-cc")) expect_cc = atoi(argv[i + 1]);
  }
  if (launches < 1) launches = 1;
  int n = 0;
  cudaError_t e = cudaGetDeviceCount(&n);
  if (e == cudaErrorNoDevice || e == cudaErrorInsufficientDriver || (e == cudaSuccess && n < 1)) {
    RES("SKIP", "no usable CUDA device (cudaGetDeviceCount: %d %s, count %d)", (int)e, cudaGetErrorString(e), n); return 3;
  }
  if (e != cudaSuccess) FAIL("cudaGetDeviceCount -> %d (%s)", (int)e, cudaGetErrorString(e));
  CK(cudaSetDevice(0));
  cudaDeviceProp prop;
  CK(cudaGetDeviceProperties(&prop, 0));
  int rt = 0, drv = 0; CK(cudaRuntimeGetVersion(&rt)); CK(cudaDriverGetVersion(&drv));
  printf("INFO device=%s cc=%d.%d sms=%d runtime=%d driver=%d\n", prop.name, prop.major, prop.minor, prop.multiProcessorCount, rt, drv);
  if (expect_cc && prop.major * 10 + prop.minor != expect_cc) {
    RES("SKIP", "device is sm_%d%d, built for sm_%d: its SASS would not be the validated image", prop.major, prop.minor, expect_cc); return 3;
  }
  if (!strcmp(mode, "clean")) run_clean(launches, prop.name, prop.major, prop.minor);
  else if (!strcmp(mode, "leak")) run_leak();
  else if (!strcmp(mode, "race")) run_race();
  else if (!strcmp(mode, "uninit")) run_uninit();
  else FAIL("unknown mode %s", mode);
  return 0;
}
CUDA_SRC
}

# ---- toolkit resolution (silent; TOOL-01 reports the verdict) ---------------------------------------------------------------------------------
NVCC=$CUDA_HOME/bin/nvcc
TK_STATUS=FAIL TK_DETAIL='' NVCC_REL='' NVCC_V=''
resolve_toolkit() {
  local out line sj jv kv code_list
  if [[ ! -x $NVCC ]]; then TK_DETAIL="nvcc not found at $NVCC"; return; fi
  if ((${#ENVWORDS[@]})); then
    out=$(xrun 30 sh -c 'printf %s "${CUDA_HOME:-}"' 2>&1) || { TK_DETAIL="--env-cmd failed: ${out:0:160}"; return; }
    if [[ -n $out ]]; then
      line=$(cd "$out" 2>/dev/null && pwd -P || echo "$out")
      if [[ $line != "$CUDA_HOME" ]]; then TK_DETAIL="--env-cmd selects CUDA_HOME=$line but --cuda-home is $CUDA_HOME: mixed toolkits, nothing below would be meaningful"; return; fi
    fi
  fi
  out=$(xrun 30 "$NVCC" --version 2>&1) || { TK_DETAIL="nvcc --version failed: ${out:0:160}"; return; }
  NVCC_REL=$(sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\), V\([0-9.]*\).*/\1/p' <<<"$out" | head -n1)
  NVCC_V=$(sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\), V\([0-9.]*\).*/\2/p' <<<"$out" | head -n1)
  if [[ -z $NVCC_REL ]]; then TK_DETAIL="cannot parse a release from nvcc --version: ${out//$'\n'/ | }"; return; fi
  if [[ -n $EXPECT_RELEASE && $NVCC_REL != "$EXPECT_RELEASE" ]]; then TK_DETAIL="nvcc is release $NVCC_REL, expected $EXPECT_RELEASE"; return; fi
  sj=""
  if [[ -r $CUDA_HOME/version.json ]]; then
    sj=$(tr -d '\n\t ' <"$CUDA_HOME/version.json")
    kv=$(sed -n 's/.*"cuda_nvcc":{[^}]*"version":"\([^"]*\)".*/\1/p' <<<"$sj")
    jv=$(sed -n 's/.*"cuda":{[^}]*"version":"\([0-9]*\.[0-9]*\)[^"]*".*/\1/p' <<<"$sj")
    if [[ -n $kv && $kv != "$NVCC_V" ]]; then TK_DETAIL="version.json says nvcc $kv but nvcc reports V$NVCC_V (stale or mixed install)"; return; fi
    if [[ -n $jv && $jv != "$NVCC_REL" ]]; then TK_DETAIL="version.json says CUDA $jv but nvcc is release $NVCC_REL"; return; fi
    sj="; version.json agrees"
  else
    sj="; no version.json to cross-check"
  fi
  code_list=$(xrun 30 "$NVCC" --list-gpu-code 2>&1)
  if ! grep -qx "$ARCH" <<<"$code_list"; then
    TK_STATUS=UNSUPPORTED
    TK_DETAIL="nvcc $NVCC_REL (V$NVCC_V) cannot generate code for $ARCH (not in --list-gpu-code): the toolkit dropped this architecture (CUDA 13.0 removed Volta), later checks are skipped"
    return
  fi
  TK_STATUS=PASS
  TK_DETAIL="nvcc release $NVCC_REL V$NVCC_V under $CUDA_HOME generates $ARCH$sj"
}
need_toolkit() {
  [[ $TK_STATUS == PASS ]] && return 0
  record "$CUR_ID" SKIP "toolkit not usable for $ARCH (TOOL-01: $TK_STATUS: ${TK_DETAIL:0:150})"
  return 1
}

# ---- build (lazy, once) -------------------------------------------------------------------------------------------------------------------------
BUILD_STATE='' BUILD_FAIL='' BUILD_NOTE=''
build_step() { # name cmd...
  local name=$1; shift
  { printf '$ %s\n' "$*"; } >>"$LOG/build.txt"
  xrun 300 "$@" >>"$LOG/build.txt" 2>&1 </dev/null
  local rc=$?
  if ((rc != 0)); then BUILD_FAIL="$name failed (rc=$rc)"; return 1; fi
}
ensure_build() {
  if [[ -n $BUILD_STATE ]]; then [[ $BUILD_STATE == ok ]]; return; fi
  BUILD_STATE=failed
  need_toolkit || return 1
  write_source
  local gen="arch=compute_$CCNUM,code=[$ARCH,compute_$CCNUM]" other=sm_70 defs=(-DN_ELEM="$N_ELEM" -DBLOCK="$BLOCK" -DLEAK_BYTES="$LEAK_BYTES")
  [[ $ARCH != sm_70 ]] || other=sm_75
  local otherno=${other#sm_}
  : >"$LOG/build.txt"
  build_step release "$NVCC" "${NVCC_EXTRA[@]}" -std=c++14 -O2 -lineinfo "${defs[@]}" -gencode "$gen" "$SRC/ctw.cu" -o "$BIN/ctw" || { record TOOL-03 FAIL "$BUILD_FAIL"; ev "$LOG/build.txt"; return 1; }
  build_step debug "$NVCC" "${NVCC_EXTRA[@]}" -std=c++14 -G -g -O0 "${defs[@]}" -gencode "$gen" "$SRC/ctw.cu" -o "$BIN/ctw_dbg" || { record TOOL-03 FAIL "$BUILD_FAIL"; ev "$LOG/build.txt"; return 1; }
  build_step cubin "$NVCC" "${NVCC_EXTRA[@]}" -std=c++14 -O2 -lineinfo "${defs[@]}" -cubin -gencode "arch=compute_$CCNUM,code=$ARCH" "$SRC/ctw.cu" -o "$BIN/ctw.cubin" || { record TOOL-03 FAIL "$BUILD_FAIL"; ev "$LOG/build.txt"; return 1; }
  build_step ptx "$NVCC" "${NVCC_EXTRA[@]}" -std=c++14 -O2 "${defs[@]}" -ptx -arch="compute_$CCNUM" "$SRC/ctw.cu" -o "$BIN/ctw.ptx" || { record TOOL-03 FAIL "$BUILD_FAIL"; ev "$LOG/build.txt"; return 1; }
  build_step two-arch-object "$NVCC" "${NVCC_EXTRA[@]}" -std=c++14 -O2 "${defs[@]}" -c -gencode "arch=compute_$otherno,code=$other" -gencode "arch=compute_$CCNUM,code=$ARCH" "$SRC/ctw.cu" -o "$BIN/ctw_multi.o" || { record TOOL-03 FAIL "$BUILD_FAIL (needs $other too)"; ev "$LOG/build.txt"; return 1; }
  OTHER_ARCH=$other
  BUILD_NOTE=$(grep -i -m1 'deprecat' "$LOG/build.txt" | cut -c1-160)
  BUILD_STATE=ok
  return 0
}
WL_STATE='' WL_DETAIL=''
ensure_workload() { # 0 = ran on the device and verified
  if [[ -n $WL_STATE ]]; then [[ $WL_STATE == ok ]]; return; fi
  WL_STATE=failed
  ensure_build || { WL_STATE=nobuild; WL_DETAIL="workload build failed (TOOL-03)"; return 1; }
  local rc line
  xrun "$T_RUN" "$BIN/ctw" clean --launches "$LAUNCHES" --expect-cc "$CCNUM" >"$LOG/ctw-clean.txt" 2>&1 </dev/null
  rc=$?
  line=$(grep '^RESULT ' "$LOG/ctw-clean.txt" | tail -n1)
  if ((rc == 0)) && [[ $line == "RESULT ctw:clean PASS "* ]]; then WL_STATE=ok; WL_DETAIL=${line#RESULT ctw:clean PASS }; return 0; fi
  if ((rc == 3)); then WL_STATE=nodev; WL_DETAIL=${line#RESULT ctw:clean SKIP }; return 1; fi
  WL_DETAIL="workload rc=$rc: ${line:-$(tail -n1 "$LOG/ctw-clean.txt")}"
  return 1
}
need_build() { ensure_build && return 0; record "$CUR_ID" SKIP "workload build failed (see TOOL-03)"; return 1; }
need_run() { # build + working device
  ensure_workload && return 0
  case $WL_STATE in
    nodev) record "$CUR_ID" SKIP "needs a working CUDA device of $ARCH: $WL_DETAIL" ;;
    *) record "$CUR_ID" SKIP "the verified workload is not available (TOOL-04): $WL_DETAIL" ;;
  esac
  return 1
}

# ---- checks -------------------------------------------------------------------------------------------------------------------------------------
chk_01() { record TOOL-01 "$TK_STATUS" "$TK_DETAIL"; }

chk_02() {
  need_toolkit || return
  local t p out rc rel version_arg ok=0 absent='' noparse='' bad='' mism='' reltxt san='' sanv
  for t in cuobjdump nvdisasm nvprune ptxas cu++filt cuda-gdb; do
    p=$CUDA_HOME/bin/$t
    if [[ ! -x $p ]]; then
      absent+=" $t"
      is_required "$t" && bad+=" $t(required, absent)"
      continue
    fi
    version_arg=--version
    [[ $t != cu++filt ]] || version_arg=-v
    out=$(xrun 30 "$p" "$version_arg" 2>&1 </dev/null); rc=$?
    if ((rc != 0)); then bad+=" $t($version_arg rc=$rc: ${out:0:80})"; continue; fi
    rel=$(first_release <<<"$out")
    if [[ -z $rel ]]; then noparse+=" $t"; continue; fi
    if [[ $rel == "$NVCC_REL" ]]; then ok=$((ok + 1)); else mism+=" $t=$rel"; fi
  done
  p=$CUDA_HOME/bin/compute-sanitizer
  if [[ -x $p ]]; then
    sanv=$(xrun 30 "$p" --version 2>&1 </dev/null | grep -i version | head -n1)
    san="; compute-sanitizer ${sanv:-version unreadable}"
  else
    san="; compute-sanitizer absent"
    is_required compute-sanitizer && bad+=" compute-sanitizer(required, absent)"
  fi
  reltxt="release $NVCC_REL matched by $ok tool(s)${noparse:+; no release string in:$noparse}${absent:+; absent:$absent}$san"
  if [[ -n $bad ]]; then record TOOL-02 FAIL "tool problem:$bad; $reltxt"
  elif [[ -n $mism ]]; then record TOOL-02 FAIL "release differs from nvcc $NVCC_REL:$mism (mixed toolkit)"
  elif ((ok == 0)); then record TOOL-02 SKIP "no auxiliary tool printed a release string to compare; $reltxt"
  else record TOOL-02 PASS "$reltxt"; fi
}

chk_03() {
  need_toolkit || return
  if ensure_build; then
    record TOOL-03 PASS "release, -G debug, $ARCH cubin, PTX and a $OTHER_ARCH+$ARCH object built with nvcc $NVCC_REL${BUILD_NOTE:+; nvcc notice: $BUILD_NOTE}"
  elif [[ $LAST_ID != TOOL-03 ]]; then
    record TOOL-03 FAIL "${BUILD_FAIL:-workload build did not complete}"
  fi
}

chk_04() {
  need_toolkit || return
  if ensure_workload; then
    record TOOL-04 PASS "$WL_DETAIL ($(grep -m1 '^INFO device' "$LOG/ctw-clean.txt" | cut -c6-))"
    return
  fi
  case $WL_STATE in
    nobuild) record TOOL-04 SKIP "$WL_DETAIL" ;;
    nodev) record TOOL-04 UNSUPPORTED "$WL_DETAIL" ;;
    *) record TOOL-04 FAIL "$WL_DETAIL"; ev "$LOG/ctw-clean.txt" ;;
  esac
}

chk_05() {
  local co=$CUDA_HOME/bin/cuobjdump f fails='' regs shared
  need_toolkit || return
  have_tool cuobjdump "$co" || return
  need_build || return
  f=$LOG/cuobjdump
  xrun 60 "$co" -lelf "$BIN/ctw" >"$f.lelf" 2>&1 </dev/null || fails+=" -lelf-rc"
  grep -Eq "\.$ARCH\.cubin" "$f.lelf" || fails+=" no-$ARCH-ELF"
  xrun 60 "$co" -lptx "$BIN/ctw" >"$f.lptx" 2>&1 </dev/null
  grep -Eq "(sm|compute)_$CCNUM\.ptx" "$f.lptx" || fails+=" no-compute_$CCNUM-PTX"
  xrun 60 "$co" -res-usage "$BIN/ctw" >"$f.res" 2>&1 </dev/null
  shared=$(awk '/Function .*smem_rev_synced/ {on=1; next} on && /SHARED:/ {if (match($0, /SHARED:[0-9]+/)) {print substr($0, RSTART + 7, RLENGTH - 7)}; exit}' "$f.res")
  [[ $shared == "$SMEM_BYTES" ]] || fails+=" smem_rev_synced-SHARED=${shared:-none}(want $SMEM_BYTES)"
  regs=$(awk '/Function .*axpy_k/ {on=1; next} on && /REG:/ {if (match($0, /REG:[0-9]+/)) {print substr($0, RSTART + 4, RLENGTH - 4)}; exit}' "$f.res")
  [[ -n $regs && $regs -gt 0 ]] || fails+=" axpy_k-REG=${regs:-none}"
  xrun 60 "$co" -sass "$BIN/ctw" >"$f.sass" 2>&1 </dev/null
  awk '/Function :/ {on = ($0 ~ /axpy_k/)} on && /FFMA/ {f = 1} END {exit !f}' "$f.sass" || fails+=" no-FFMA-in-axpy_k"
  awk '/Function :/ {on = ($0 ~ /hist_k/)} on && /(RED|ATOM)/ {f = 1} END {exit !f}' "$f.sass" || fails+=" no-RED/ATOM-in-hist_k"
  for fn in axpy_k scale_k smem_rev_synced smem_race hist_k copy_k; do grep -Eq "Function : .*$fn" "$f.sass" || fails+=" no-function-$fn"; done
  if [[ -n $fails ]]; then record TOOL-05 FAIL "cuobjdump output contradicts the source:$fails"; ev "$f.sass" 6; return; fi
  record TOOL-05 PASS "$ARCH ELF + PTX listed; smem_rev_synced SHARED:$shared (= $BLOCK ints), axpy_k REG:$regs; FFMA in axpy_k, RED/ATOM in hist_k; all 6 kernels present in SASS"
}

chk_06() {
  local nd=$CUDA_HOME/bin/nvdisasm co=$CUDA_HOME/bin/cuobjdump n1 n2 g
  need_toolkit || return
  have_tool nvdisasm "$nd" || return
  need_build || return
  xrun 60 "$nd" "$BIN/ctw.cubin" >"$LOG/nvdisasm.txt" 2>&1 </dev/null
  local rc=$?
  n1=$(count_sass "$LOG/nvdisasm.txt")
  if ((rc != 0 || n1 == 0)); then record TOOL-06 FAIL "nvdisasm rc=$rc, $n1 instructions decoded from the $ARCH cubin"; ev "$LOG/nvdisasm.txt" 6; return; fi
  for g in axpy_k scale_k smem_rev_synced hist_k; do
    grep -q "$g" "$LOG/nvdisasm.txt" || { record TOOL-06 FAIL "nvdisasm output has no symbol for kernel $g"; return; }
  done
  xrun 60 "$nd" -cfg "$BIN/ctw.cubin" >"$LOG/nvdisasm-cfg.txt" 2>&1 </dev/null
  grep -q 'digraph' "$LOG/nvdisasm-cfg.txt" || { record TOOL-06 FAIL "nvdisasm -cfg produced no digraph"; ev "$LOG/nvdisasm-cfg.txt" 6; return; }
  if [[ -x $co ]]; then
    xrun 60 "$co" -sass "$BIN/ctw.cubin" >"$LOG/cuobjdump-cubin.txt" 2>&1 </dev/null
    n2=$(count_sass "$LOG/cuobjdump-cubin.txt")
    if ((n1 != n2)); then record TOOL-06 FAIL "nvdisasm decoded $n1 instructions, cuobjdump $n2, from the same cubin"; return; fi
    record TOOL-06 PASS "nvdisasm and cuobjdump agree: $n1 instructions in the $ARCH cubin; kernel symbols present; -cfg emits a digraph"
  else
    record TOOL-06 SKIP "nvdisasm decoded $n1 instructions and emitted a CFG, but the cross-check needs cuobjdump (absent at $co)"
  fi
}

chk_07() {
  local cf=$CUDA_HOME/bin/cu++filt co=$CUDA_HOME/bin/cuobjdump sym1 sym2 d1 d2 n1 n2
  need_toolkit || return
  have_tool cu++filt "$cf" || return
  have_tool cuobjdump "$co" || return
  need_build || return
  xrun 60 "$co" -sass "$BIN/ctw" >"$LOG/cuobjdump-sym.txt" 2>&1 </dev/null
  sym1=$(sed -n 's/^[[:space:]]*Function : \(_Z[^[:space:]]*scale_k[^[:space:]]*\).*/\1/p' "$LOG/cuobjdump-sym.txt" | head -n1)
  sym2=$(sed -n 's/^[[:space:]]*Function : \(_Z[^[:space:]]*axpy_k[^[:space:]]*\).*/\1/p' "$LOG/cuobjdump-sym.txt" | head -n1)
  [[ -n $sym1 && -n $sym2 ]] || { record TOOL-07 FAIL "no mangled scale_k/axpy_k symbol in the SASS listing"; return; }
  d1=$(xrun 30 "$cf" "$sym1" 2>&1 </dev/null); d2=$(xrun 30 "$cf" "$sym2" 2>&1 </dev/null)
  n1=${d1//[[:space:]]/}; n2=${d2//[[:space:]]/}
  n1=${n1//floatconst/constfloat}; n2=${n2//floatconst/constfloat}
  n1=${n1//\(int\)/}
  if [[ $n1 == 'voidscale_k<4>(constfloat*,float*,int)' && $n2 == 'axpy_k(float,constfloat*,float*,int)' ]]; then
    record TOOL-07 PASS "$sym1 -> '$d1'; $sym2 -> '$d2'"
  else
    record TOOL-07 FAIL "unexpected demangling: '$sym1' -> '$d1'; '$sym2' -> '$d2'"
  fi
}

chk_08() {
  local px=$CUDA_HOME/bin/ptxas co=$CUDA_HOME/bin/cuobjdump rc shared regs
  need_toolkit || return
  have_tool ptxas "$px" || return
  need_build || return
  grep -Eq "^\.target $ARCH([[:space:],]|\$)" "$BIN/ctw.ptx" || { record TOOL-08 FAIL "nvcc -ptx output lacks '.target $ARCH'"; ev "$BIN/ctw.ptx" 3; return; }
  xrun 120 "$px" "-arch=$ARCH" -v "$BIN/ctw.ptx" -o "$BIN/ptxas.cubin" >"$LOG/ptxas.txt" 2>&1 </dev/null
  rc=$?
  if ((rc != 0)) || [[ ! -s $BIN/ptxas.cubin ]]; then record TOOL-08 FAIL "ptxas -arch=$ARCH rc=$rc"; ev "$LOG/ptxas.txt"; return; fi
  grep -Eq "Compiling entry function '[^']*axpy_k[^']*' for '$ARCH'" "$LOG/ptxas.txt" || { record TOOL-08 FAIL "ptxas log has no 'Compiling entry function axpy_k for $ARCH'"; ev "$LOG/ptxas.txt"; return; }
  regs=$(sed -n 's/.*Used \([0-9][0-9]*\) registers.*/\1/p' "$LOG/ptxas.txt" | head -n1)
  [[ -n $regs && $regs -gt 0 ]] || { record TOOL-08 FAIL "ptxas -v printed no 'Used N registers'"; return; }
  if [[ -x $co ]]; then
    xrun 60 "$co" -res-usage "$BIN/ptxas.cubin" >"$LOG/ptxas-res.txt" 2>&1 </dev/null
    shared=$(awk '/Function .*smem_rev_synced/ {on=1; next} on && /SHARED:/ {if (match($0, /SHARED:[0-9]+/)) {print substr($0, RSTART + 7, RLENGTH - 7)}; exit}' "$LOG/ptxas-res.txt")
    [[ $shared == "$SMEM_BYTES" ]] || { record TOOL-08 FAIL "ptxas cubin smem_rev_synced SHARED:${shared:-none}, source declares $SMEM_BYTES bytes"; return; }
    record TOOL-08 PASS "PTX .target $ARCH assembled; axpy_k uses $regs registers; ptxas cubin has SHARED:$shared for smem_rev_synced"
  else
    record TOOL-08 SKIP "ptxas assembled the PTX ($regs registers) but the cubin cross-check needs cuobjdump (absent at $co)"
  fi
}

chk_09() {
  local np=$CUDA_HOME/bin/nvprune co=$CUDA_HOME/bin/cuobjdump rc
  need_toolkit || return
  have_tool nvprune "$np" || return
  have_tool cuobjdump "$co" || return
  need_build || return
  xrun 60 "$co" -lelf "$BIN/ctw_multi.o" >"$LOG/prune-before.txt" 2>&1 </dev/null
  if ! grep -q "\.$ARCH\.cubin" "$LOG/prune-before.txt" || ! grep -q "\.$OTHER_ARCH\.cubin" "$LOG/prune-before.txt"; then
    record TOOL-09 FAIL "the generated object does not hold both $OTHER_ARCH and $ARCH before pruning"; ev "$LOG/prune-before.txt" 6; return
  fi
  xrun 60 "$np" -arch "$ARCH" "$BIN/ctw_multi.o" -o "$BIN/ctw_pruned.o" >"$LOG/nvprune.txt" 2>&1 </dev/null
  rc=$?
  if ((rc != 0)) || [[ ! -s $BIN/ctw_pruned.o ]]; then record TOOL-09 FAIL "nvprune -arch $ARCH rc=$rc"; ev "$LOG/nvprune.txt"; return; fi
  xrun 60 "$co" -lelf "$BIN/ctw_pruned.o" >"$LOG/prune-after.txt" 2>&1 </dev/null
  if ! grep -q "\.$ARCH\.cubin" "$LOG/prune-after.txt" || grep -q "\.$OTHER_ARCH\.cubin" "$LOG/prune-after.txt"; then
    record TOOL-09 FAIL "after nvprune -arch $ARCH the object must hold only $ARCH"; ev "$LOG/prune-after.txt" 6; return
  fi
  if ! ensure_workload; then record TOOL-09 SKIP "$OTHER_ARCH was pruned from the object, but running the pruned binary needs a working $ARCH device: $WL_DETAIL"; return; fi
  build_step link-pruned "$NVCC" "${NVCC_EXTRA[@]}" "$BIN/ctw_pruned.o" -o "$BIN/ctw_pruned" || { record TOOL-09 FAIL "linking the pruned object: $BUILD_FAIL"; ev "$LOG/build.txt"; return; }
  xrun "$T_RUN" "$BIN/ctw_pruned" clean --launches 2 --expect-cc "$CCNUM" >"$LOG/ctw-pruned.txt" 2>&1 </dev/null
  rc=$?
  if ((rc == 0)) && grep -q '^RESULT ctw:clean PASS' "$LOG/ctw-pruned.txt"; then
    record TOOL-09 PASS "nvprune dropped $OTHER_ARCH and kept $ARCH; the linked pruned binary computes exact results on the device"
  else
    record TOOL-09 FAIL "the pruned binary rc=$rc: $(grep '^RESULT' "$LOG/ctw-pruned.txt" | tail -n1)"; ev "$LOG/ctw-pruned.txt" 6
  fi
}

san_prereq() { # sets SAN; 0 when the sanitizer can be used
  SAN=$CUDA_HOME/bin/compute-sanitizer
  need_toolkit || return 1
  have_tool compute-sanitizer "$SAN" || return 1
  need_run || return 1
}
san_run() { # logfile tool mode [extra sanitizer args...]; sets SAN_RC
  local log=$1 tool=$2 mode=$3; shift 3
  xrun "$T_RUN" "$SAN" --tool "$tool" "$@" "$BIN/ctw" "$mode" --launches 2 --expect-cc "$CCNUM" >"$log" 2>&1 </dev/null
  SAN_RC=$?
}
san_no_verdict() { # id logfile what: tool printed no summary
  fail_class "$2"; local c=$?
  if ((c == 2)); then record "$1" UNSUPPORTED "$3: compute-sanitizer reports the target as unsupported"; ev "$2" 4
  elif ((c == 1)); then record "$1" UNSUPPORTED "$3: insufficient privileges for compute-sanitizer here"; ev "$2" 4
  else record "$1" FAIL "$3: compute-sanitizer printed no summary (rc=$SAN_RC)"; ev "$2" 8; fi
}

chk_10() {
  local c=$LOG/san-leak-clean.txt l=$LOG/san-leak-planted.txt ec el
  san_prereq || return
  san_run "$c" memcheck clean --leak-check full --error-exitcode 99
  ec=$(san_errors "$c"); [[ -n $ec ]] || { san_no_verdict TOOL-10 "$c" "clean run"; return; }
  if ((ec != 0)) || ((SAN_RC != 0)) || ! grep -q '^RESULT ctw:clean PASS' "$c"; then
    record TOOL-10 FAIL "clean run under memcheck --leak-check full: $ec error(s), rc=$SAN_RC (want 0 and the workload PASS)"; ev "$c"; return
  fi
  san_run "$l" memcheck leak --leak-check full --error-exitcode 99
  el=$(san_errors "$l"); [[ -n $el ]] || { san_no_verdict TOOL-10 "$l" "planted leak run"; return; }
  if ! tr -d ',' <"$l" | grep -Eq "Leaked $LEAK_BYTES bytes"; then
    record TOOL-10 FAIL "memcheck missed the planted $LEAK_BYTES-byte leak ($el error(s)) although the program leaked it: the tool does not track allocations here"; ev "$l"; return
  fi
  if ((el < 1)) || ((SAN_RC != 99)); then record TOOL-10 FAIL "leak reported but ERROR SUMMARY=$el rc=$SAN_RC (want >=1 and 99 from --error-exitcode)"; ev "$l"; return; fi
  record TOOL-10 PASS "clean workload: 0 errors, rc 0; planted leak: 'Leaked $LEAK_BYTES bytes', $el error(s), rc 99"
}

chk_11() {
  local c=$LOG/san-race-clean.txt r=$LOG/san-race-planted.txt hc hr
  san_prereq || return
  san_run "$c" racecheck clean --racecheck-report hazard
  hc=$(san_hazards "$c"); [[ -n $hc ]] || { san_no_verdict TOOL-11 "$c" "synchronized run"; return; }
  if ((hc != 0)) || ! grep -q '^RESULT ctw:clean PASS' "$c"; then record TOOL-11 FAIL "synchronized kernels: $hc hazard(s) reported (want 0)"; ev "$c"; return; fi
  san_run "$r" racecheck race --racecheck-report hazard
  hr=$(san_hazards "$r"); [[ -n $hr ]] || { san_no_verdict TOOL-11 "$r" "planted race run"; return; }
  if ((hr < 1)); then record TOOL-11 FAIL "racecheck missed the planted cross-warp shared-memory race (0 hazards)"; ev "$r"; return; fi
  record TOOL-11 PASS "synchronized workload: 0 hazards; planted race: $hr hazard(s)"
}

chk_12() {
  local c=$LOG/san-init-clean.txt u=$LOG/san-init-planted.txt ec eu
  san_prereq || return
  san_run "$c" initcheck clean
  ec=$(san_errors "$c"); [[ -n $ec ]] || { san_no_verdict TOOL-12 "$c" "initialized run"; return; }
  if ((ec != 0)) || ! grep -q '^RESULT ctw:clean PASS' "$c"; then record TOOL-12 FAIL "initialized workload: $ec initcheck error(s) (want 0)"; ev "$c"; return; fi
  san_run "$u" initcheck uninit
  eu=$(san_errors "$u"); [[ -n $eu ]] || { san_no_verdict TOOL-12 "$u" "planted uninitialized run"; return; }
  if ((eu < 1)) || ! grep -qi 'uninitialized' "$u"; then record TOOL-12 FAIL "initcheck missed the planted uninitialized global read ($eu error(s))"; ev "$u"; return; fi
  record TOOL-12 PASS "initialized workload: 0 errors; planted read of uninitialized global memory: $eu error(s)"
}

chk_13() {
  local c=$LOG/san-sync-clean.txt ec
  san_prereq || return
  san_run "$c" synccheck clean
  ec=$(san_errors "$c"); [[ -n $ec ]] || { san_no_verdict TOOL-13 "$c" "valid-synchronization run"; return; }
  if ((ec != 0)) || ! grep -q '^RESULT ctw:clean PASS' "$c"; then record TOOL-13 FAIL "valid synchronization flagged: $ec synccheck error(s)"; ev "$c"; return; fi
  record TOOL-13 PASS "synccheck runs the instrumented workload with 0 errors (positive control only: detection of invalid barriers is NOT verified)"
}

chk_14() {
  local gdb=${GDB_ARG:-$CUDA_HOME/bin/cuda-gdb} log=$LOG/cuda-gdb.txt rc hit v1 v2
  need_toolkit || return
  have_tool cuda-gdb "$gdb" || return
  need_run || return
  need_build || return
  xrun "$T_RUN" "$gdb" -nx -batch -ex 'set breakpoint pending on' -ex 'break axpy_k' -ex run \
    -ex 'cuda block 1,0,0 thread 3,0,0' -ex 'print blockIdx.x * 1000 + threadIdx.x' -ex 'print n' \
    --args "$BIN/ctw_dbg" clean --launches 1 --expect-cc "$CCNUM" >"$log" 2>&1 </dev/null
  rc=$?
  grep -Eq 'hit Breakpoint 1(\.[0-9]+)?, +(void +)?axpy_k' "$log" && hit=1 || hit=0
  grep -Eq '^\$[0-9]+ = 1003[[:space:]]*$' "$log" && v1=1 || v1=0
  grep -Eq "^\\\$[0-9]+ = ${N_ELEM}[[:space:]]*\$" "$log" && v2=1 || v2=0
  if ((hit && v1 && v2)); then
    record TOOL-14 PASS "stopped in axpy_k, focus block (1,0,0) thread (3,0,0): blockIdx.x*1000+threadIdx.x = 1003, parameter n = $N_ELEM"
    return
  fi
  fail_class "$log"; local c=$?
  if ((c == 1)); then record TOOL-14 UNSUPPORTED "cuda-gdb reported a permission failure; inspect the log before attributing the cause"; ev "$log" 6; return; fi
  if ((c == 2)); then record TOOL-14 UNSUPPORTED "cuda-gdb reports the target as unsupported"; ev "$log" 6; return; fi
  record TOOL-14 FAIL "cuda-gdb session did not verify (breakpoint hit=$hit, focus expression=$v1, kernel parameter=$v2, rc=$rc)"; ev "$log" 14
}

profiler_fail() { # id tool logfile detail
  fail_class "$3"; local c=$?
  if ((c == 1)); then record "$1" UNSUPPORTED "$2 reports insufficient privileges for this user: $4 (rerun as root; the repo measured ncu only as root)"; ev "$3" 5; return; fi
  if ((c == 2)); then record "$1" UNSUPPORTED "$2 reports this GPU/target as unsupported: $4"; ev "$3" 5; return; fi
  record "$1" FAIL "$4"; ev "$3" 12
}

chk_15() {
  local nsys=${NSYS_ARG:-$CUDA_HOME/bin/nsys} ver ed rep=$WORK/nsys/trace.nsys-rep stats=$LOG/nsys-stats.txt rc a s
  need_toolkit || return
  have_tool nsys "$nsys" || return
  need_run || return
  ver=$(xrun 60 "$nsys" --version 2>&1 </dev/null | head -n1)
  if [[ -n $EXPECT_NSYS && $ver != *"$EXPECT_NSYS"* ]]; then record TOOL-15 FAIL "nsys version '$ver' does not contain expected '$EXPECT_NSYS'"; return; fi
  case $(readlink -f "$nsys" 2>/dev/null) in *tegra*) ed=tegra ;; *) ed=non-tegra ;; esac
  xrun 240 "$nsys" profile --trace=cuda --sample=none --cpuctxsw=none --force-overwrite=true --output "$WORK/nsys/trace" \
    "$BIN/ctw" clean --launches "$LAUNCHES" --expect-cc "$CCNUM" >"$LOG/nsys-profile.txt" 2>&1 </dev/null
  rc=$?
  if ((rc != 0)) || [[ ! -s $rep ]]; then
    if grep -q 'No GPU associated to the given UUID' "$LOG/nsys-profile.txt"; then
      record TOOL-15 FAIL "wrong Nsight Systems edition for Tegra (path edition: $ed): 'No GPU associated to the given UUID'; install the Jetson target-linux-tegra build"; ev "$LOG/nsys-profile.txt" 5; return
    fi
    profiler_fail TOOL-15 nsys "$LOG/nsys-profile.txt" "nsys profile rc=$rc, no report ($ver; edition $ed; Tegra CUDA trace may need root per the release notes)"; return
  fi
  grep -q '^RESULT ctw:clean PASS' "$LOG/nsys-profile.txt" || { record TOOL-15 FAIL "the traced workload did not pass under nsys"; ev "$LOG/nsys-profile.txt" 6; return; }
  xrun 240 "$nsys" stats --report cuda_gpu_kern_sum --format csv --force-export=true "$rep" >"$stats" 2>&1 </dev/null
  rc=$?
  a=$(awk 'function csv(s, a,   n, i, c, f, q) { n = 0; f = ""; q = 0
      for (i = 1; i <= length(s); i++) { c = substr(s, i, 1)
        if (q) { if (c == "\"") { if (substr(s, i + 1, 1) == "\"") { f = f "\""; i++ } else q = 0 } else f = f c }
        else if (c == "\"") q = 1; else if (c == ",") { a[++n] = f; f = "" } else f = f c }
      a[++n] = f; return n }
    { n = csv($0, F) }
    !col && n > 3 { for (i = 1; i <= n; i++) if (F[i] == "Instances") col = i; if (col) next }
    col && /axpy_k/ { print F[col]; exit }' "$stats")
  s=$(awk 'function csv(s, a,   n, i, c, f, q) { n = 0; f = ""; q = 0
      for (i = 1; i <= length(s); i++) { c = substr(s, i, 1)
        if (q) { if (c == "\"") { if (substr(s, i + 1, 1) == "\"") { f = f "\""; i++ } else q = 0 } else f = f c }
        else if (c == "\"") q = 1; else if (c == ",") { a[++n] = f; f = "" } else f = f c }
      a[++n] = f; return n }
    { n = csv($0, F) }
    !col && n > 3 { for (i = 1; i <= n; i++) if (F[i] == "Instances") col = i; if (col) next }
    col && /scale_k/ { print F[col]; exit }' "$stats")
  if ((rc != 0)) || [[ -z $a ]]; then record TOOL-15 FAIL "nsys stats rc=$rc has no axpy_k row in cuda_gpu_kern_sum"; ev "$stats" 10; return; fi
  if [[ $a != "$LAUNCHES" || $s != 1 ]]; then record TOOL-15 FAIL "kernel instances: axpy_k=$a (launched $LAUNCHES), scale_k<4>=${s:-none} (launched 1)"; ev "$stats" 10; return; fi
  record TOOL-15 PASS "$ver ($ed edition): cuda_gpu_kern_sum shows axpy_k x$a and scale_k<4> x$s, exactly what the program launched"
}

chk_16() {
  local ncu=${NCU_ARG:-$CUDA_HOME/bin/ncu} ver csvf=$WORK/ncu/report.csv rc res
  need_toolkit || return
  have_tool ncu "$ncu" || return
  need_run || return
  ver=$(xrun 60 "$ncu" --version 2>&1 </dev/null | grep -i '^Version' | head -n1)
  if [[ -n $EXPECT_NCU && $ver != *"$EXPECT_NCU"* ]]; then record TOOL-16 FAIL "ncu '$ver' does not contain expected version '$EXPECT_NCU'"; return; fi
  xrun 300 "$ncu" --target-processes all --clock-control none --cache-control none --kernel-name axpy_k \
    --metrics launch__grid_size,launch__block_size,gpu__time_duration.sum --csv --page raw --print-kernel-base function \
    --log-file "$csvf" "$BIN/ctw" clean --launches "$LAUNCHES" --expect-cc "$CCNUM" >"$LOG/ncu-app.txt" 2>&1 </dev/null
  rc=$?
  cat "$csvf" >>"$LOG/ncu-app.txt" 2>/dev/null
  if ((rc != 0)) || [[ ! -s $csvf ]]; then profiler_fail TOOL-16 ncu "$LOG/ncu-app.txt" "ncu rc=$rc, no metrics ($ver)"; return; fi
  res=$(awk -v want="$LAUNCHES" -v grid="$GRID" -v blk="$BLOCK" 'function csv(s, a,   n, i, c, f, q) { n = 0; f = ""; q = 0
      for (i = 1; i <= length(s); i++) { c = substr(s, i, 1)
        if (q) { if (c == "\"") { if (substr(s, i + 1, 1) == "\"") { f = f "\""; i++ } else q = 0 } else f = f c }
        else if (c == "\"") q = 1; else if (c == ",") { a[++n] = f; f = "" } else f = f c }
      a[++n] = f; return n }
    function num(v) { gsub(",", "", v); return v + 0 }
    { n = csv($0, F) }
    !k { for (i = 1; i <= n; i++) { if (F[i] == "Kernel Name") k = i; if (F[i] == "launch__grid_size") g = i; if (F[i] == "launch__block_size") b = i; if (F[i] == "gpu__time_duration.sum") t = i }
         if (k && g && b && t) next; k = 0; next }
    F[k] == "axpy_k" { rows++; if (num(F[g]) != grid || num(F[b]) != blk) bad++; if (num(F[t]) <= 0) slow++ }
    END { if (!k) print "NOHEADER"; else print rows + 0, bad + 0, slow + 0 }' "$csvf")
  if [[ $res == NOHEADER ]]; then record TOOL-16 FAIL "ncu CSV has no header with Kernel Name and the three requested metrics ($ver)"; ev "$csvf" 6; return; fi
  read -r rows bad slow <<<"$res"
  if ((rows != LAUNCHES || bad != 0 || slow != 0)); then
    record TOOL-16 FAIL "ncu profiled $rows axpy_k launch(es) (want $LAUNCHES); $bad with grid!=$GRID or block!=$BLOCK; $slow with duration<=0"; ev "$csvf" 6; return
  fi
  local dep=''
  grep -qi 'deprecat' "$csvf" "$LOG/ncu-app.txt" 2>/dev/null && dep="; ncu prints a deprecation notice: $(grep -hi -m1 'deprecat' "$csvf" "$LOG/ncu-app.txt" | cut -c1-120)"
  record TOOL-16 PASS "$ver: $rows axpy_k launches profiled, each grid $GRID x block $BLOCK with positive gpu__time_duration$dep"
}

# ---- run ----------------------------------------------------------------------------------------------------------------------------------------
resolve_toolkit
echo "== $PROG: CUDA_HOME=$CUDA_HOME arch=$ARCH env=${ENV_CMD:-<LD_LIBRARY_PATH only>} work=$WORK"
run_check() { # id func
  selected "$1" || return 0
  CUR_ID=$1 T0=$SECONDS LAST_ID=''
  "$2"
  if [[ $LAST_ID != "$1" ]]; then record "$1" FAIL "check ended without recording a verdict (script bug)"; fi
}
for n in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16; do run_check "TOOL-$n" "chk_$n"; done

echo "== summary: $N_PASS pass, $N_FAIL fail, $N_SKIP skip, $N_UNS unsupported"
if ((N_SKIP + N_UNS > 0)); then
  echo "== full support NOT established; unexercised or unsupported:"
  printf '   %s\n' "${GAPS[@]}"
fi
if [[ -n $TSV_OUT ]]; then cp -- "$TSV_TMP" "$TSV_OUT" || echo "$PROG: cannot write $TSV_OUT" >&2; fi
if ((N_FAIL > 0)); then exit 1; fi
if ((N_SKIP + N_UNS > 0)); then exit 3; fi
exit 0
