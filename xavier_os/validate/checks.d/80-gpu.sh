# shellcheck shell=bash
# 80-gpu.sh - GPU/CUDA group (stock-kernel entries; the mainline L3 variants GPU-20..23 are 'planned' in the catalogue).
# The workloads (GPU-03..06) run only on the live board (kind bench): fixtures answer through cuda_sanity / llama_bench_run below.

# every CUDA command gets a timeout (xrun's own timeout does not apply to shell functions); XV_TIMEOUT overrides the 300 s default
CUDA_ENV() {
  local root compat
  if command -v xavier-cuda-env >/dev/null 2>&1; then
    timeout "${XV_TIMEOUT:-300}" xavier-cuda-env "$@"
  elif command -v cuda-12.2-env >/dev/null 2>&1; then
    timeout "${XV_TIMEOUT:-300}" cuda-12.2-env "$@"
  else
    root=$(bl cuda.root 2>/dev/null) || root=/usr/local/cuda-12.6
    compat=
    [[ -d $root/compat ]] && compat="$root/compat:"
    timeout "${XV_TIMEOUT:-300}" env "LD_LIBRARY_PATH=${compat}$root/lib64" "$@"
  fi
}

# cuda_sanity: build (once per boot, cached under /var/tmp) and run data/cuda_sanity.cu; prints DEVICE/VECADD/SGEMM lines
cuda_sanity() {
  local exe out cc=()
  exe=/var/tmp/xavier-validate-cuda_sanity-$(sha_of "$DATA_DIR/cuda_sanity.cu" | cut -c1-12)
  if [[ ! -x $exe ]]; then
    # CUDA 12.x refuses gcc > 12 (Arch ships gcc 16): the packaged gcc12 is the host compiler
    command -v g++-12 >/dev/null 2>&1 && cc=(-ccbin g++-12)
    out=$(CUDA_ENV nvcc "${cc[@]}" -arch=sm_72 -O2 -o "$exe.tmp" "$DATA_DIR/cuda_sanity.cu" -lcublas 2>&1) ||
      { echo "BUILD FAILED: $(printf '%s' "$out" | grep -m1 -E 'error' | cut -c1-220)"; return 125; }
    mv -f "$exe.tmp" "$exe"
  fi
  CUDA_ENV "$exe"
}
# llama_bench_run: llama-bench with the baseline flags on $XV_BENCH_MODEL
llama_bench_run() {
  local lb=${LLAMA_BENCH:-$(command -v llama-bench || true)} d root compat
  [[ -x $lb ]] || { echo "llama-bench not found (set LLAMA_BENCH=/path/to/llama-bench)"; return 127; }
  d=$(dirname "$lb")
  root=$(bl cuda.root 2>/dev/null) || root=/usr/local/cuda-12.6
  compat=
  [[ -d $root/compat ]] && compat="$root/compat:"
  # shellcheck disable=SC2046
  CUDA_ENV env "LD_LIBRARY_PATH=$d:${compat}$root/lib64" "$lb" -m "$XV_BENCH_MODEL" $(bl bench.args)
}
# _sanity VAR: cached cuda_sanity output (checks run in subshells: the cache is a file)
# rc: 0 = the program ran (its output says PASS/FAIL per test); 1 = could not build/run it at all
_sanity() {
  local f=$XV_WORK/cuda_sanity.out
  if [[ ! -e $f ]]; then
    local _so _src
    XV_TIMEOUT=400 xrun _so cuda_sanity
    _src=$?
    printf '%s\n' "$_so" >"$f"
    printf '%s' "$_src" >"$f.rc"
  fi
  printf -v "$1" '%s' "$(<"$f")"
  case $(<"$f.rc") in 0 | 1 | 2) return 0 ;; *) return 1 ;; esac
}

chk_GPU_01() {
  local m
  for m in nvgpu nvmap; do awk -v m="$m" '$1==m{f=1} END{exit !f}' "$R/proc/modules" 2>/dev/null && ok "$m loaded" || bad "$m not loaded"; done
}

chk_GPU_02() {
  local n
  for n in /dev/nvmap /dev/nvhost-gpu /dev/nvhost-ctrl-gpu /dev/nvhost-as-gpu /dev/nvgpu/igpu0/ctrl; do
    have_path "$n" && ok "$n" || bad "$n missing"
  done
}

chk_GPU_03() {
  local o rc dq= root cver
  ((XV_GPU)) || { na "GPU workloads disabled (--no-gpu)"; return 0; }
  root=$(bl cuda.root 2>/dev/null) || root=/usr/local/cuda-12.6
  cver=$(bl cuda.version 2>/dev/null) || cver=12.6
  if ((!FIXTURE)); then
    dq=${XAVIER_DEVICEQUERY:-$(command -v deviceQuery || find "$root/extras/demo_suite" /usr/local/bin -maxdepth 1 -name deviceQuery 2>/dev/null | head -n1)}
    if [[ -n $dq && -x $dq ]]; then
      XV_TIMEOUT=120 xrun o CUDA_ENV "$dq"
      rc=$?
      [[ $o == *"Result = PASS"* ]] && ok "deviceQuery PASS" || bad "deviceQuery did not pass (rc $rc): $(printf '%s' "$o" | tail -2 | tr '\n' ' ')"
      [[ $o == *"Major/Minor version number:    7.2"* ]] && ok "sm_72 (7.2)" || bad "no 7.2 device in deviceQuery"
      [[ $o == *"$cver / $cver"* ]] && ok "driver/runtime $cver / $cver" || bad "driver/runtime is not $cver / $cver"
      return 0
    fi
  fi
  _sanity o || { na "no deviceQuery and the built-in cuda_sanity could not run ($(printf '%s' "$o" | tail -1))"; return 0; }
  local line sm drv rt
  line=$(printf '%s\n' "$o" | grep '^DEVICE ' | head -1)
  sm=$(printf '%s' "$line" | sed -n 's/.* sm=\([0-9.]*\).*/\1/p'); drv=$(printf '%s' "$line" | sed -n 's/.* driver=\([0-9]*\).*/\1/p'); rt=$(printf '%s' "$line" | sed -n 's/.* runtime=\([0-9]*\).*/\1/p')
  [[ $sm == "$(bl cuda.sm)" ]] && ok "device sm_$sm" || bad "device sm '$sm' != $(bl cuda.sm)"
  [[ $drv == "$(bl cuda.driver_version)" ]] && ok "driver version $drv ($cver)" || bad "driver version '$drv' != $(bl cuda.driver_version)"
  [[ $rt == "$(bl cuda.driver_version)" ]] && ok "runtime version $rt" || bad "runtime version '$rt'"
}

chk_GPU_04() {
  local o
  ((XV_GPU)) || { na "GPU workloads disabled (--no-gpu)"; return 0; }
  _sanity o || { na "cuda_sanity could not run: $(printf '%s' "$o" | tail -1)"; return 0; }
  [[ $o == *"VECADD PASS"* ]] && ok "vector add PASS: $(printf '%s\n' "$o" | grep '^VECADD')" || bad "vector add failed: $(printf '%s\n' "$o" | grep -E 'VECADD|FAIL' | head -2 | tr '\n' ' ')"
}

chk_GPU_05() {
  local o lib real n want root
  ((XV_GPU)) || { na "GPU workloads disabled (--no-gpu)"; return 0; }
  want=$(blr cuda.cublas_version) || return 0
  root=$(bl cuda.root 2>/dev/null) || root=/usr/local/cuda-12.6
  lib=$R$root/targets/aarch64-linux/lib/libcublas.so.12
  real=$(readlink -f "$lib" 2>/dev/null)
  [[ ${real##*/} == "libcublas.so.$want" ]] && ok "libcublas $want" || bad "libcublas resolves to '${real##*/}', expected libcublas.so.$want"
  XV_ERR=0 xrun o cuobjdump --list-elf "$lib"
  case $? in
    127) na "cuobjdump not installed (cuda-toolkit)" ;;
    *) n=$(count_matches "$o" 'sm_72'); ((n > 0)) && ok "libcublas has $n sm_72 ELF members" || bad "libcublas has no sm_72 ELF" ;;
  esac
  _sanity o || { na "cuda_sanity could not run"; return 0; }
  [[ $o == *"SGEMM PASS"* ]] && ok "SGEMM PASS: $(printf '%s\n' "$o" | grep '^SGEMM')" || bad "SGEMM failed: $(printf '%s\n' "$o" | grep -E 'SGEMM|FAIL' | head -2 | tr '\n' ' ')"
}

chk_GPU_06() {
  local o rc pp tg rpp rtg tol
  [[ -n ${XV_BENCH_MODEL:-} ]] || { na "no --bench MODEL given (llama-bench takes ~3 min, so it is opt-in)"; return 0; }
  ((XV_GPU)) || { na "GPU workloads disabled (--no-gpu)"; return 0; }
  rpp=$(blr bench.pp512) || return 0; rtg=$(blr bench.tg128) || return 0; tol=$(blr bench.tolerance_pct) || return 0
  XV_TIMEOUT=900 xrun o llama_bench_run
  rc=$?
  ((rc == 127)) && { na "$o"; return 0; }
  pp=$(printf '%s\n' "$o" | awk -F'|' '/pp512/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
  tg=$(printf '%s\n' "$o" | awk -F'|' '/tg128/{v=$(NF-1); sub(/ ±.*/,"",v); print v+0; exit}')
  [[ -n $pp && -n $tg ]] || { bad "could not parse llama-bench output (rc $rc): $(printf '%s' "$o" | tail -3 | tr '\n' ' ')"; return 0; }
  pct_within "$pp" "$rpp" "$tol" && ok "pp512 $pp tok/s within ${tol}% of $rpp" || bad "pp512 $pp tok/s is below $rpp -${tol}%"
  pct_within "$tg" "$rtg" "$tol" && ok "tg128 $tg tok/s within ${tol}% of $rtg" || bad "tg128 $tg tok/s is below $rtg -${tol}%"
  info "llama-bench: pp512=$pp tg128=$tg (baseline $rpp / $rtg, MODE_15W_DESKTOP, Qwen3-8B Q4_K_M)"
}

chk_GPU_07() {
  local d n
  need_root || return 0
  xcache d dmesg || { na "dmesg unreadable"; return 0; }
  n=$(count_matches "$d" 'NVRM: Xid|nvgpu: .*(mmu fault|sched error|fifo error|gr exception|error)|nvmap.*(error|fail)')
  ((n == 0)) && ok "no Xid-like GPU errors in dmesg" || bad "$n GPU error lines: $(printf '%s\n' "$d" | grep -E 'NVRM: Xid|nvgpu: |nvmap' | head -2 | tr '\n' ' ')"
}

chk_GPU_08() {
  local o root want
  root=$(bl cuda.root) || root=/usr/local/cuda-12.6
  want=$(blr cuda.nvcc_release) || return 0
  XV_ERR=0 xrun o "$root/bin/nvcc" --version
  case $? in
    127) bad "$root/bin/nvcc missing (cuda nvcc package not installed)" ;;
    *) [[ $o == *"release $(bl cuda.version)"* && $o == *"$want"* ]] && ok "nvcc $want" || bad "nvcc is not $want: $(printf '%s' "$o" | tail -1)" ;;
  esac
}
