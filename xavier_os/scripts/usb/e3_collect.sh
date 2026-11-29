#!/usr/bin/env bash
# e3_collect.sh - collect the E3 (out-of-tree nvgpu + R36.5 userland + CUDA) evidence on the NVMe Arch booted with arch-mainline-L3.
# Runs ON THE BOARD (Arch side, root). Owner: E3Prep. Why: one reproducible, secret-free evidence dump for report 21/16 and the decision tree
# (16 section 9); pass criteria L3-a..d are in 16 section 8. Complements e1_collect.sh (identity, storage, nvbootctrl: run it with --verify too).
#
#   sudo bash e3_collect.sh                          snapshot + automatic checklist, read only (no module load, no GPU use)
#   sudo bash e3_collect.sh --cuda                   + cuda_sanity (device, vector add, SGEMM) as root and as the unprivileged video user,
#                                                      library-origin proof (LD_DEBUG), strace summary of the first failing ioctl/open
#   sudo bash e3_collect.sh --cuda --bench MODEL.gguf [--llama-bench PATH]      + llama-bench Qwen3-8B Q4_K_M -fa 1 (~3 min)
#   sudo bash e3_collect.sh --cuda --x2              + X2: sanity without nvidia.ko, then (only if that failed, or --x2-both) with it
#                                                      (CHANGES STATE: `xavier-gpu-load nvidia` loads nvidia.ko and creates /dev/nvidia{ctl,0})
#   sudo bash e3_collect.sh --cuda --soak SECS [INTERVAL]    + a sampler while cuda_sanity runs in a loop (default interval 30 s)
#   sudo bash e3_collect.sh --dry-run ...            print what would run, run nothing
# Env: E3_SANITY_SRC (cuda_sanity.cu, default /tmp/e3/cuda_sanity.cu, then xavier_os/validate/data next to this script)
#      E3_SANITY_BIN (prebuilt binary, default: newest /var/tmp/xavier-validate-cuda_sanity-* or /var/tmp/e3-cuda_sanity built with nvcc)
#      E3_ENV "A=1 B=2" extra environment for the CUDA runs (decision-tree experiments, e.g. NVRM_GPU_NVGPU_NO_BIG_PAGES=1)
#      EXPECT_EMC (Hz; default from /etc/xavier/emc-pin.conf), LLAMA_BENCH
# Missing tools are "n/a", never an error; nothing is written except /var/tmp/e3-* and /tmp/e3-*; no password, key or token is read.
# Reference: llama-bench Qwen3-8B Q4_K_M -fa 1 on the stock kernel: pp512 151.22 / tg128 9.07 tok/s (MODE_15W_DESKTOP, EMC pinned);
# pass >= 95 % (pp >= 143.7, tg >= 8.62); stop and fix below tg 8.2 (report 09 section 8).
set -euo pipefail

CUDA=0 BENCH= LB=${LLAMA_BENCH:-} X2=0 X2BOTH=0 SOAK=0 INTERVAL=30 DRY=0
while (($#)); do
  case $1 in
    --cuda) CUDA=1 ;;
    --bench) BENCH=${2:?--bench MODEL}; shift ;;
    --llama-bench) LB=${2:?--llama-bench PATH}; shift ;;
    --x2) X2=1 ;;
    --x2-both) X2=1 X2BOTH=1 ;;
    --soak) SOAK=${2:?--soak SECS}; shift; if [[ ${2:-} =~ ^[0-9]+$ ]]; then INTERVAL=$2; shift; fi ;;
    --dry-run) DRY=1 ;;
    -h | --help) sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "e3_collect.sh: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
if ((X2 || SOAK > 0 || ${#BENCH} > 0)) && ((!CUDA)); then CUDA=1; fi

DBG=/sys/kernel/debug
KREL=$(uname -r)
PASSN=0 FAILN=0
sec() { printf '\n===== %s =====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
sh_() { printf '$ %s\n' "$1"; if ((DRY)); then return 0; fi; bash -c "$1" 2>&1 || true; }
pf() { # pf NAME PASS|FAIL|INFO DETAIL
  printf 'CHECK %-34s %-4s %s\n' "$1" "$2" "$3"
  case $2 in PASS) PASSN=$((PASSN + 1)) ;; FAIL) FAILN=$((FAILN + 1)) ;; esac
}
dm_lines() { dmesg 2>/dev/null | wc -l; }
dm_since() { dmesg 2>/dev/null | tail -n +"$(($1 + 1))"; }
emc_rate() { local r; r=$(cat "$DBG/bpmp/debug/clk/emc/rate" 2>/dev/null || true); [[ $r =~ ^[0-9]+$ ]] || r=$(awk '$1 == "emc" { print $5; exit }' "$DBG/clk/clk_summary" 2>/dev/null || true); echo "${r:-n/a}"; }
max_temp() { local m=0 t z; for z in /sys/class/thermal/thermal_zone*/temp; do t=$(cat "$z" 2>/dev/null) || continue; if [[ $t =~ ^-?[0-9]+$ ]] && ((t > m)); then m=$t; fi; done; echo "$m"; }
gpu_dev() { local d; for d in /sys/class/devfreq/*gpu* /sys/devices/platform/17000000.gpu/devfreq/*; do [[ -e $d/cur_freq ]] && { echo "$d"; return 0; }; done; return 0; }   # nvgpu registers devfreq under the platform device
gpu_freq() { local d; d=$(gpu_dev); if [[ -n $d ]]; then cat "$d/cur_freq" 2>/dev/null || echo n/a; else echo n/a; fi; }
expect_emc() { # Hz expected from the pin config, "" if not pinned
  if [[ -n ${EXPECT_EMC:-} ]]; then echo "$EXPECT_EMC"; return 0; fi
  if [[ -r /etc/xavier/emc-pin.conf ]]; then (EMC_PIN_HZ= EMC_PIN_MHZ=; . /etc/xavier/emc-pin.conf 2>/dev/null; if [[ -n ${EMC_PIN_HZ:-} ]]; then echo "$EMC_PIN_HZ"; elif [[ -n ${EMC_PIN_MHZ:-} ]]; then echo "$((EMC_PIN_MHZ * 1000000))"; fi) || true; fi
}
taint_decode() { # taint_decode N: letters of /proc/sys/kernel/tainted bits (linux/panic.h order)
  local n=$1 i out= L=(P F S R M B U D A W C I O E L K X T)
  for i in "${!L[@]}"; do if (((n >> i) & 1)); then out+=${L[i]}; fi; done
  echo "${out:--}"
}
cuda_env() { # cuda_env CMD...: the userland-selected CUDA environment (+ E3_ENV)
  local e=()
  # shellcheck disable=SC2206
  e=(${E3_ENV:-})
  if have xavier-cuda-env; then timeout "${E3_TIMEOUT:-300}" xavier-cuda-env env "${e[@]}" "$@"
  else timeout "${E3_TIMEOUT:-300}" env "LD_LIBRARY_PATH=/usr/local/cuda-12.2/lib64" "${e[@]}" "$@"; fi
}
vid_user() { # the unprivileged user that runs the second sanity: SUDO_USER, else any uid>=1000 member of video
  local u=${SUDO_USER:-}
  if [[ -z $u || $u == root ]]; then u=$(getent group video | awk -F: '{print $4}' | cut -d, -f1 || true); fi
  echo "$u"
}

sec "identity"
sh_ 'date -u; uname -a'
sh_ 'cat /proc/cmdline'
sh_ 't=$(cat /proc/sys/kernel/tainted); echo "tainted $t"'
sh_ 'systemctl is-system-running; systemctl --failed --no-legend --no-pager'
sh_ 'uptime'
sh_ 'cat /etc/xavier/gpu.conf 2>&1; /usr/local/sbin/xavier-gpu-load status 2>&1 | head -40'
sh_ 'systemctl status xavier-gpu-load.service --no-pager -l 2>&1 | head -12'

sec "modules (GPU stack)"
sh_ 'lsmod | grep -E "^(Module|nvgpu|nvmap|host1x|host1x_nvhost|host1x_fence|nvsciipc|mc_utils|tegra_dce|nvhwpm|tsecriscv|governor_pod_scaling|nvidia|tegra_drm|drm)"'
sh_ 'for m in host1x host1x_fence host1x_nvhost nvmap nvgpu nvhwpm nvidia tegra_dce tsecriscv nvsciipc mc_utils; do printf "%-14s " $m; cat /sys/module/$m/initstate 2>&1; done'
sh_ 'cat /sys/module/nvgpu/parameters/devfreq_timer 2>&1; modinfo -F vermagic nvgpu 2>&1; modinfo -F signer nvgpu 2>&1; modinfo -F sig_hashalgo nvgpu 2>&1'
sh_ 'cat /proc/devices | grep -E "nvidia|nvmap|host1x|nvgpu|nvhost"'

sec "kernel log: GPU stack"
sh_ 'dmesg | grep -iE "nvgpu|nvmap|host1x|nvhost|nvidia|nvhwpm|tegra-dce|tsec|nvsciipc|mc-utils|NVRM|gv11b|gpu@|17000000" | head -150'
sh_ 'dmesg | grep -iE "firmware|request_firmware|Direct firmware" | head -40'
sh_ 'dmesg | grep -iE "mmu fault|mmu_fault|fifo|sched error|pbdma|gr_exception|gr exception|intr|pmu|acr|secure boot|falcon|watchdog|timeout|smmu|iommu|DECERR|decode error" | head -60'
sh_ 'dmesg -l err,crit,alert,emerg'
sh_ 'dmesg -l warn | head -60'
sh_ 'echo "Oops/BUG/Call trace/WARNING lines: $(dmesg | grep -ciE "Oops|BUG:|Call trace|WARNING:|RIP:|Internal error")"; dmesg | grep -iE -B2 -A25 "Oops|BUG:|Internal error" | head -80'

sec "device nodes (udev rules from l4t-init: nvidia-gpu-v2 -> group video 0660)"
sh_ 'ls -l /dev/nvmap /dev/host1x-fence /dev/nvidiactl /dev/nvidia0 /dev/nvidia-uvm /dev/nvhost-ctrl 2>&1'
sh_ 'ls -l /dev/nvgpu/igpu0/ 2>&1'
sh_ 'ls -l /dev/nvhost* /dev/nvsciipc* /dev/tegra* 2>&1 | head -30'
sh_ 'getent group video; id'
sh_ 'udevadm info -q property -n /dev/nvgpu/igpu0/ctrl 2>&1 | head -12'
sh_ 'for d in /sys/class/devfreq/*; do echo "$d: $(cat $d/name 2>&1) gov=$(cat $d/governor 2>&1) cur=$(cat $d/cur_freq 2>&1) min=$(cat $d/min_freq 2>&1) max=$(cat $d/max_freq 2>&1) avail=$(cat $d/available_frequencies 2>&1)"; done'
sh_ 'for g in /sys/devices/platform/17000000.gpu /sys/devices/platform/17000000.gpu/power; do cat $g/runtime_status 2>/dev/null; done; ls /sys/devices/platform/17000000.gpu 2>&1 | head -30'
sh_ 'cat /sys/kernel/debug/devices_deferred 2>&1 | head -20'

sec "userland: R35 or R36, library origin"
sh_ 'cat /run/xavier/userland 2>&1; xavier-userland-select status 2>&1; ls -l /etc/ld.so.conf.d/ | grep -E "xavier|nvidia|tegra|cuda"'
sh_ 'ldconfig -p | grep -E "libcuda\.so|libnvrm_gpu|libnvrm_mem|libnvrm_host1x|libnvos|libnvcucompat|libnvdla_runtime|libnvcudla"'
sh_ 'for l in libcuda.so.1 libnvrm_gpu.so libnvrm_mem.so libnvrm_host1x.so; do p=$(ldconfig -p | awk -v l=$l "\$1 == l {print \$NF; exit}"); echo "$l -> ${p:-none} -> $(readlink -f ${p:-/nonexistent} 2>&1) sha256 $(sha256sum ${p:-/nonexistent} 2>&1 | cut -c1-16)"; done'
sh_ 'echo "(R36.5.2 libcuda.so.1.1 sha256 starts f53ca40c; compat 12.6 3592b490; compat 12.9 2a57c6d3; R35 libcuda lives under .../tegra/)"'
sh_ 'pacman -Q l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select cuda-compat-12-6 cuda-compat-12-9 l4t-core l4t-firmware cuda-cublas-12-2 cuda-runtime-12-2 2>&1'
sh_ 'ls -l /usr/local/cuda-12.2/lib64/libcublas.so.12* 2>&1 | head -4; readlink -f /usr/local/cuda-12.2/lib64/libcublas.so.12'
sh_ 'ls /usr/lib/firmware/gv11b 2>&1 | wc -l; ls /usr/lib/firmware/gv11b 2>&1 | head -30; ls -l /usr/lib/firmware/tegra19x 2>&1 | head'
sh_ 'echo "profile.d LD_LIBRARY_PATH of a login shell: $(bash -lc "echo \$LD_LIBRARY_PATH")"; xavier-cuda-env --print 2>&1'

sec "EMC, thermal, cpu, display manager"
sh_ 'ls /sys/kernel/debug/emc 2>&1; for f in available_rates min_rate max_rate; do echo "debug/emc/$f: $(cat /sys/kernel/debug/emc/$f 2>&1)"; done'
sh_ 'for f in rate min_rate max_rate state; do echo "bpmp emc/$f: $(cat /sys/kernel/debug/bpmp/debug/clk/emc/$f 2>&1)"; done'
sh_ 'systemctl status xavier-emc-pin.service --no-pager -l 2>&1 | head -12; /usr/local/sbin/xavier-emc-pin status 2>&1'
sh_ 'for z in /sys/class/thermal/thermal_zone*; do echo "$(cat $z/type) $(cat $z/temp 2>&1)"; done'
sh_ 'nproc; for c in /sys/devices/system/cpu/cpu0 /sys/devices/system/cpu/cpu4; do echo "$(basename $c) $(cat $c/cpufreq/scaling_cur_freq 2>&1) $(cat $c/cpufreq/scaling_governor 2>&1)"; done'
sh_ 'systemctl is-active sddm.service 2>&1; systemctl is-enabled sddm.service 2>&1; ls /etc/systemd/system/sddm.service.d/ 2>&1'
sh_ 'systemctl status nv-update-verifier.service --no-pager 2>&1 | head -8'

sec "E3 checklist (automatic part)"
checklist() {
[[ $KREL == *-gpu ]] && pf "kernel release" PASS "$KREL" || pf "kernel release" FAIL "$KREL (not the -gpu kernel: wrong label?)"
grep -q 'efi=noruntime' /proc/cmdline && pf "cmdline efi=noruntime" PASS "present" || pf "cmdline efi=noruntime" FAIL "missing"
if grep -q 'modprobe.blacklist=' /proc/cmdline; then pf "cmdline GPU blacklist" INFO "present: the GPU modules were not autoloaded (first boot design); loaded by hand or by xavier-gpu-load"; else pf "cmdline GPU blacklist" INFO "absent (autoload label?)"; fi
miss=
for m in host1x host1x_fence host1x_nvhost nvmap nvgpu nvsciipc mc_utils; do lsmod | awk -v m="$m" '$1 == m {f = 1} END {exit !f}' || miss+="$m "; done
[[ -z $miss ]] && pf "L3-a modules loaded" PASS "host1x host1x_fence host1x_nvhost nvmap nvgpu nvsciipc mc_utils" || pf "L3-a modules loaded" FAIL "not loaded: $miss"
lsmod | awk '$1 == "nvidia" {f = 1} END {exit !f}' && pf "module nvidia (NVRM-only)" INFO "loaded (X2b state)" || pf "module nvidia (NVRM-only)" INFO "not loaded (X2a state)"
t=$(cat /proc/sys/kernel/tainted 2>/dev/null || echo 0)
if (((t & ~(1 | 4096)) == 0)); then pf "taint" PASS "$t ($(taint_decode "$t"); P/O = out-of-tree modules are expected)"; else pf "taint" FAIL "$t ($(taint_decode "$t")): beyond P/O (E = unsigned module?)"; fi
n=$(dmesg | grep -cE "Oops|BUG:|Call [Tt]race|WARNING:|RIP:|Internal error" || true)   # case sensitive: a userspace "Warning:" (zram generator) is not a kernel WARNING
[[ $n == 0 ]] && pf "no Oops/BUG/WARN" PASS "0 lines" || pf "no Oops/BUG/WARN" FAIL "$n lines (see the section above)"
n=$(dmesg | grep -ciE "nvgpu.*(fail|error|timed out|timeout)|mmu fault|sched error|pbdma intr|gr exception" || true)
[[ $n == 0 ]] && pf "nvgpu error lines" PASS "0" || pf "nvgpu error lines" FAIL "$n (first: $(dmesg | grep -iE 'nvgpu.*(fail|error|timed out|timeout)|mmu fault|sched error|pbdma intr|gr exception' | head -1))"
n=$(dmesg | grep -ciE "Direct firmware load for .* failed|firmware: failed|failed to load firmware" || true)
[[ $n == 0 ]] && pf "firmware load failures" PASS "0 (gv11b blobs from l4t-firmware 35.6.5)" || pf "firmware load failures" FAIL "$n (first: $(dmesg | grep -iE 'Direct firmware load for .* failed|failed to load firmware' | head -1))"
for nd in /dev/nvmap /dev/host1x-fence /dev/nvgpu/igpu0/ctrl /dev/nvgpu/igpu0/as /dev/nvgpu/igpu0/tsg /dev/nvgpu/igpu0/channel; do
  if [[ -c $nd ]]; then pf "node ${nd#/dev/}" PASS "$(stat -c '%A %U:%G %t:%T' "$nd")"; else pf "node ${nd#/dev/}" FAIL "missing"; fi
done
g=$(stat -c '%G %a' /dev/nvgpu/igpu0/ctrl 2>/dev/null || echo none); [[ $g == "video 660" ]] && pf "ctrl node group/mode" PASS "$g" || pf "ctrl node group/mode" INFO "$g (expected video 660 from the l4t-init rules)"
if [[ -c /dev/nvhost-ctrl ]]; then
  s=$(stat -c '%A %U:%G' /dev/nvhost-ctrl); [[ $s == "crw-rw---- root:video" ]] && pf "/dev/nvhost-ctrl" PASS "$s" || pf "/dev/nvhost-ctrl" FAIL "$s (expected crw-rw---- root:video)"
  NT=${E3_NVHOST_TEST:-}
  if [[ -z $NT ]]; then for c in /home/*/e3/nvhost_ctrl_test /tmp/e3/nvhost_ctrl_test "$(dirname "$0")/nvhost_ctrl_test"; do if [[ -x $c ]]; then NT=$c; break; fi; done; fi
  if [[ -x ${NT:-/nonexistent} ]]; then
    echo "-- nvhost_ctrl_test -v ($NT, $(sha256sum "$NT" | cut -c1-16))"
    tv=$("$NT" -v 2>&1) && trc=0 || trc=$?; printf '%s\n' "$tv"
    tp=$(printf '%s\n' "$tv" | grep -c 'PASS' || true); tf=$(printf '%s\n' "$tv" | grep -c 'FAIL' || true)
    ((trc == 0)) && pf "nvhost_ctrl_test -v" PASS "rc 0, $tp PASS lines, $tf FAIL lines" || pf "nvhost_ctrl_test -v" FAIL "rc $trc, $tp PASS lines, $tf FAIL lines"
    echo "-- nvhost_ctrl_test -m (request-code matrix)"; "$NT" -m 2>&1 || true
  else pf "nvhost_ctrl_test" INFO "binary not found (E3_NVHOST_TEST or /home/*/e3/nvhost_ctrl_test)"; fi
else pf "/dev/nvhost-ctrl" FAIL "absent (R36.5 libnvrm_host1x needs it; served by host1x-nvhost.ko of the -nvhost1 OOT tarball, report 23)"; fi
d=$(gpu_dev); [[ -n $d ]] && pf "devfreq gpu" PASS "$d cur=$(gpu_freq)" || pf "devfreq gpu" FAIL "no /sys/class/devfreq/*gpu*"
u=$(cat /run/xavier/userland 2>/dev/null || echo none)
[[ $u == r36 ]] && pf "userland selector" PASS "r36" || pf "userland selector" FAIL "'$u' (xavier-userland-select did not pick r36 on this kernel)"
for l in libcuda.so.1 libnvrm_gpu.so libnvrm_mem.so libnvrm_host1x.so; do
  p=$(ldconfig -p 2>/dev/null | awk -v l="$l" '$1 == l && !d {print $NF; d = 1}')
  if [[ $p == */aarch64-linux-gnu/nvidia/* ]]; then pf "ld.so $l" PASS "$p"; else pf "ld.so $l" FAIL "${p:-none} (must be the R36 .../nvidia/ copy)"; fi
done
c=$(readlink -f /usr/local/cuda-12.2/lib64/libcublas.so.12 2>/dev/null || true)
[[ $c == *12.2.5.6* ]] && pf "cuBLAS" PASS "$c" || pf "cuBLAS" FAIL "${c:-none} (only 12.2.5.6 has sm_72 kernels)"
n=$(ls /usr/lib/firmware/gv11b 2>/dev/null | wc -l || true); ((n > 0)) && pf "gv11b firmware" PASS "$n files" || pf "gv11b firmware" FAIL "none in /usr/lib/firmware/gv11b"
fp=$(cat /sys/module/firmware_class/parameters/path 2>/dev/null || echo n/a)
n=$(dmesg | grep -cE "loading .* failed with error" || true)
[[ $n == 0 ]] && pf "firmware 'loading ... failed' lines" PASS "0 (firmware_class.path='$fp')" || pf "firmware 'loading ... failed' lines" FAIL "$n (firmware_class.path='$fp'; error -40 = report 22 symlink budget; first: $(dmesg | grep -E 'loading .* failed with error' | head -1))"
want=$(expect_emc); got=$(emc_rate)
if [[ -z $want ]]; then pf "EMC rate" INFO "reads $got Hz (no pin configured / EXPECT_EMC empty)"
elif awk -v g="$got" -v w="$want" 'BEGIN {d = g - w; if (d < 0) d = -d; exit !(w > 0 && d / w < 0.001)}'; then pf "EMC rate" PASS "$got Hz (pin $want Hz, +-0.1 %: 1331 MHz is really 1331.2 MHz)"; else pf "EMC rate" FAIL "reads $got Hz, expected $want"; fi
systemctl is-active --quiet sddm.service 2>/dev/null && pf "sddm" INFO "active (L3 has no display driver: the L3 drop-in should have stopped it)" || pf "sddm" INFO "not active (expected on L3)"
}
if ((DRY)); then echo "(dry run) checklist skipped"; else checklist; fi

# ---------------------------------------------------------------- CUDA runs
SRC=${E3_SANITY_SRC:-}
if [[ -z $SRC ]]; then for c in /home/*/e3/cuda_sanity.cu /tmp/e3/cuda_sanity.cu "$(dirname "$0")/cuda_sanity.cu" "$(dirname "$0")/../../validate/data/cuda_sanity.cu"; do if [[ -r $c ]]; then SRC=$c; break; fi; done; fi
BIN=${E3_SANITY_BIN:-}
if [[ -z $BIN ]]; then BIN=$(ls -t /var/tmp/xavier-validate-cuda_sanity-* /var/tmp/e3-cuda_sanity 2>/dev/null | grep -v '\.tmp$' | head -n1 || true); fi
sanity_build() { # builds /var/tmp/e3-cuda_sanity from $SRC when no binary exists (CPU only; gcc-12 is the host compiler CUDA 12.2 accepts)
  [[ -n $SRC && -r $SRC ]] || return 1
  have xavier-cuda-env || return 1
  local cc=(); have g++-12 && cc=(-ccbin g++-12)
  xavier-cuda-env nvcc "${cc[@]}" -arch=sm_72 -O2 -o /var/tmp/e3-cuda_sanity.tmp "$SRC" -lcublas 2>&1 | tail -5
  mv -f /var/tmp/e3-cuda_sanity.tmp /var/tmp/e3-cuda_sanity && BIN=/var/tmp/e3-cuda_sanity
}
run_sanity() { # run_sanity TAG [USER]: prints the program output; rc 0 = ran and exited 0
  local tag=$1 u=${2:-} rc=0
  if [[ -n $u ]]; then
    have runuser || { echo "runuser n/a"; return 1; }
    cuda_env runuser -u "$u" -- "$BIN" || rc=$?
  else cuda_env "$BIN" || rc=$?; fi
  echo "(rc $rc, $tag)"; return "$rc"
}

if ((CUDA)); then
  sec "CUDA: cuda_sanity (device, vector add, SGEMM) with the R36 userland"
  if ((DRY)); then
    echo "(dry run) would build/locate cuda_sanity (E3_SANITY_BIN/E3_SANITY_SRC), run it as root and as the video user, LD_DEBUG, strace, X2, bench, soak as requested"
  else
    [[ -x ${BIN:-/nonexistent} ]] || { echo "no prebuilt cuda_sanity: building from ${SRC:-<none>}"; sanity_build || true; }
    if [[ ! -x ${BIN:-/nonexistent} ]]; then
      echo "n/a: no cuda_sanity binary (build it on the primary boot first: xavier-validate --only GPU-03, or scp xavier_os/validate/data/cuda_sanity.cu to /tmp/e3/)"
    else
      echo "binary: $BIN ($(sha256sum "$BIN" | cut -c1-16))   extra env: ${E3_ENV:-none}"
      dm0=$(dm_lines)
      out=$(run_sanity root 2>&1) || true
      printf '%s\n' "$out"
      dev=$(printf '%s\n' "$out" | grep '^DEVICE ' | head -1 || true)
      [[ $dev == *"sm=7.2"* ]] && pf "L3-b device sm_72" PASS "$dev" || pf "L3-b device sm_72" FAIL "${dev:-no DEVICE line}: $(printf '%s' "$out" | tail -2 | tr '\n' ' ')"
      [[ $out == *"VECADD PASS"* ]] && pf "L3-c vector add" PASS "$(printf '%s\n' "$out" | grep '^VECADD')" || pf "L3-c vector add" FAIL "$(printf '%s' "$out" | grep -E 'VECADD|FAIL|rror' | head -2 | tr '\n' ' ')"
      [[ $out == *"SGEMM PASS"* ]] && pf "L3-c SGEMM (cuBLAS)" PASS "$(printf '%s\n' "$out" | grep '^SGEMM')" || pf "L3-c SGEMM (cuBLAS)" FAIL "$(printf '%s' "$out" | grep -E 'SGEMM|ARCH_MISMATCH|FAIL' | head -2 | tr '\n' ' ')"
      nf=$(dm_since "$dm0" | grep -ciE "mmu fault|mmu_fault|sched error|fifo|pbdma|gr_exception|gr exception|nvgpu.*(fail|error)|Oops|BUG:|WARNING:" || true)
      [[ $nf == 0 ]] && pf "no new GPU faults after the run" PASS "0 lines" || { pf "no new GPU faults after the run" FAIL "$nf lines"; dm_since "$dm0" | tail -30; }

      echo "-- as the unprivileged video user"
      vu=$(vid_user)
      if [[ -n $vu ]]; then
        echo "user $vu: $(id "$vu" 2>&1)"
        uo=$(run_sanity "user $vu" "$vu" 2>&1) || true
        printf '%s\n' "$uo"
        [[ $uo == *"VECADD PASS"* && $uo == *"SGEMM PASS"* ]] && pf "CUDA as unprivileged user" PASS "$vu" || pf "CUDA as unprivileged user" FAIL "$vu: $(printf '%s' "$uo" | tail -2 | tr '\n' ' ') (group video / node modes?)"
      else echo "n/a: no non-root user in group video"; fi

      echo "-- library origin (LD_DEBUG=libs: which libcuda/libnvrm_* files were opened)"
      cuda_env env LD_DEBUG=libs LD_DEBUG_OUTPUT=/tmp/e3-ld "$BIN" >/dev/null 2>&1 || true
      cat /tmp/e3-ld.* 2>/dev/null | grep -E "calling init: .*(libcuda|libnvrm|libcublas|libcudart|libnvos|libnvidia)" | sed 's/^ *[0-9]*:\s*//' | sort -u | head -40 || true
      lo=$(cat /tmp/e3-ld.* 2>/dev/null | grep -E "calling init: .*libcuda\.so" | head -1 || true); rm -f /tmp/e3-ld.*
      if [[ $lo == *"/nvidia/"* || $lo == *"cuda-12.6/compat"* || $lo == *"cuda-12.9/compat"* ]]; then pf "libcuda origin" PASS "${lo##* }"; elif [[ -z $lo ]]; then pf "libcuda origin" INFO "libcuda not seen (the run failed before loading it?)"; else pf "libcuda origin" FAIL "${lo##* } (R35 tegra/ or 12.2 compat copy)"; fi
      cb=$(cuda_env ldd /usr/local/cuda-12.2/lib64/libcublas.so.12 2>/dev/null | grep -c "not found" || true); echo "libcublas unresolved NEEDED: $cb"

      echo "-- strace summary (first failing ioctl/open on the GPU nodes)"
      if have strace; then
        cuda_env strace -f -tt -e trace=openat,ioctl,access -o /tmp/e3-strace.txt "$BIN" >/dev/null 2>&1 || true
        echo "strace lines: $(wc -l </tmp/e3-strace.txt)"
        { grep -E '/dev/(nvmap|nvgpu|nvhost|host1x|nvidia)' /tmp/e3-strace.txt | sed -E 's/^[0-9]+ +[0-9:.]+ //; s/= [0-9]+$/= fd/' | sort | uniq -c | sort -rn | head -25; } || true
        echo "first failing GPU ioctls/opens:"; { grep -E '= -1 ' /tmp/e3-strace.txt | grep -E '/dev/|ioctl\(' | head -12; } || true
        echo "distinct failing ioctls (request encoded as _IOC(dir, type 0x47=nvgpu 0x4e=nvmap, nr, size), count, errno):"; { grep -E 'ioctl\(.*= -1 ' /tmp/e3-strace.txt | sed -E 's/^[0-9]+ +[0-9:.]+ //; s/, 0x[0-9a-f]{6,}\)/, PTR)/; s/\) += -1 /) = -1 /' | sort | uniq -c | sort -rn | head -15; } || true
        echo "(strace kept: /tmp/e3-strace.txt; compare the ioctl numbers with docs/research/omarchy-port/21-e3-prep.md section 4)"
      else echo "n/a: strace not installed (pacman -S strace; not an error)"; fi
    fi

    if ((X2)); then
      sec "X2: does libcuda need nvidia.ko? (CHANGES STATE: loads nvidia.ko in step b)"
      nv=0; lsmod | awk '$1 == "nvidia" {f = 1} END {exit !f}' && nv=1 || true
      if ((nv)); then echo "nvidia is already loaded: X2a (without) is not measurable in this boot; unload it (rmmod nvidia) or reboot"; else
        xa=$(run_sanity "X2a no nvidia.ko" 2>&1) || true; printf '%s\n' "$xa"
        [[ $xa == *"VECADD PASS"* ]] && { pf "X2a without nvidia.ko" PASS "CUDA works: drop nvidia.ko from the default set"; xa_ok=1; } || { pf "X2a without nvidia.ko" FAIL "see output"; xa_ok=0; }
        if ((!xa_ok || X2BOTH)); then
          dm1=$(dm_lines)
          sh_ '/usr/local/sbin/xavier-gpu-load nvidia 2>&1 | tail -15'
          echo "dmesg from the nvidia load:"; dm_since "$dm1" | head -40
          sh_ 'ls -l /dev/nvidiactl /dev/nvidia0 2>&1; grep -E "nvidia" /proc/devices'
          xb=$(run_sanity "X2b with nvidia.ko" 2>&1) || true; printf '%s\n' "$xb"
          if [[ $xb == *"VECADD PASS"* ]]; then
            ((xa_ok)) && pf "X2b with nvidia.ko" PASS "CUDA also works with nvidia.ko loaded (X2a passed without it: nvidia.ko is not needed)" || pf "X2b with nvidia.ko" PASS "CUDA works only with nvidia.ko: keep it in the set"
          else pf "X2b with nvidia.ko" FAIL "fails with nvidia.ko too: kernel side is not the cause, see decision tree (16 section 9)"; fi
        fi
      fi
    fi

    if [[ -n $BENCH ]]; then
      sec "llama-bench Qwen3-8B Q4_K_M -fa 1 (reference pp512 151.22 / tg128 9.07; pass >= 95 %)"
      [[ -n $LB ]] || LB=$(command -v llama-bench || ls /home/*/llama.cpp-cuda122/build-default/bin/llama-bench 2>/dev/null | head -n1 || true)
      if [[ ! -x $LB || ! -r $BENCH ]]; then echo "n/a: llama-bench '${LB:-none}' or model '$BENCH' not found (--llama-bench PATH, --bench MODEL)"; else
        echo "EMC $(emc_rate) Hz (expected $(expect_emc)), gpu $(gpu_freq) Hz, max temp $(max_temp) mC before"
        bo=$(cuda_env env "LD_LIBRARY_PATH=$(dirname "$LB"):${LD_LIBRARY_PATH:-}" "$LB" -m "$BENCH" -fa 1 -p 512 -n 128 -r 3 2>&1) || true
        printf '%s\n' "$bo"
        pp=$(printf '%s\n' "$bo" | awk -F'|' '/pp512/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}'); tg=$(printf '%s\n' "$bo" | awk -F'|' '/tg128/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
        if [[ -n $pp && -n $tg ]]; then
          awk -v v="$pp" 'BEGIN{exit !(v >= 143.7)}' && pf "L3-d pp512" PASS "$pp tok/s (>= 143.7)" || pf "L3-d pp512" FAIL "$pp tok/s (< 143.7 = 95 % of 151.22)"
          awk -v v="$tg" 'BEGIN{exit !(v >= 8.62)}' && pf "L3-d tg128" PASS "$tg tok/s (>= 8.62)" || { awk -v v="$tg" 'BEGIN{exit !(v < 8.2)}' && pf "L3-d tg128" FAIL "$tg tok/s (< 8.2: abort/fix, 09 section 8)" || pf "L3-d tg128" FAIL "$tg tok/s (< 8.62 = 95 % of 9.07)"; }
        else pf "L3-d llama-bench" FAIL "could not parse the output"; fi
        echo "EMC $(emc_rate) Hz, gpu $(gpu_freq) Hz, max temp $(max_temp) mC after"
      fi
    fi

    if ((SOAK > 0)); then
      sec "soak $SOAK s, every $INTERVAL s, cuda_sanity in a loop"
      if [[ ! -x ${BIN:-/nonexistent} ]]; then echo "n/a: no cuda_sanity binary"; else
        end=$((SECONDS + SOAK)); dms=$(dm_lines); runs=0 fails=0
        while ((SECONDS < end)); do
          so=$(run_sanity soak 2>&1) || true; runs=$((runs + 1)); [[ $so == *"VECADD PASS"* && $so == *"SGEMM PASS"* ]] || fails=$((fails + 1))
          printf '%s up=%s gpu=%s emc=%s maxtemp=%s runs=%d fails=%d dmesg_new=%d\n' "$(date -u +%H:%M:%S)" "$(cut -d' ' -f1 /proc/uptime)" "$(gpu_freq)" "$(emc_rate)" "$(max_temp)" "$runs" "$fails" "$(($(dm_lines) - dms))"
          sleep "$INTERVAL"
        done
        [[ $fails == 0 ]] && pf "soak" PASS "$runs runs, no failure" || pf "soak" FAIL "$fails of $runs runs failed"
        n=$(dm_since "$dms" | grep -ciE "mmu fault|sched error|fifo|pbdma|gr_exception|Oops|BUG:|WARNING:" || true); [[ $n == 0 ]] && pf "soak: no GPU faults" PASS "0 lines" || pf "soak: no GPU faults" FAIL "$n lines"
      fi
    fi
  fi
fi

sec "end"
printf 'RESULT %d PASS, %d FAIL (INFO lines are not scored). Kernel %s, userland %s, uptime %s s\n' "$PASSN" "$FAILN" "$KREL" "$(cat /run/xavier/userland 2>/dev/null || echo n/a)" "$(cut -d' ' -f1 /proc/uptime)"
