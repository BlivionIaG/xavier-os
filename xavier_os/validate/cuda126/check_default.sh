#!/usr/bin/env bash
# Purpose: prove the default CUDA toolkit follows the userland decision (ADR 0024).
#   On an R36 boot (*-gpu kernel): xavier-cuda-env --print, a login shell and /usr/local/cuda resolve to 12.6;
#   `xavier-cuda-env --cuda 12.2 --print` still resolves to 12.2. On an R35 boot: 12.2.
# Why: the flip is only real if the shell, the helper and the symlink agree; each one is checked separately.
# Usage: xavier_os/validate/cuda126/check_default.sh [--quiet]
# Exit: 0 PASS, 1 FAIL, 2 cannot run (missing helper or userland decision).
# Safety: read-only; runs `nvcc --version` and `--print`, writes nothing.
# Owner: Xavier OS validation.
set -uo pipefail

QUIET=0
[[ ${1:-} == --quiet ]] && QUIET=1
say() { ((QUIET)) || printf '%s\n' "$*"; }
pass=0 fail=0
ok() { pass=$((pass + 1)); say "PASS $*"; }
bad() { fail=$((fail + 1)); say "FAIL $*"; }

u=
if [[ -r /run/xavier/userland ]]; then read -r u </run/xavier/userland || u=; fi
case $u in
  r36) want=12.6 ;;
  r35) want=12.2 ;;
  *) echo "check_default: no userland decision in /run/xavier/userland (got '${u:-empty}')" >&2; exit 2 ;;
esac
command -v xavier-cuda-env >/dev/null 2>&1 || { echo "check_default: xavier-cuda-env not on PATH" >&2; exit 2; }

say "userland: $u  expected default: CUDA $want  kernel: $(uname -r)"

# 1. the helper's own environment
out=$(xavier-cuda-env --print 2>&1) || { bad "xavier-cuda-env --print exited $?"; out=; }
case $out in
  *"CUDA_HOME=/usr/local/cuda-$want"*) ok "xavier-cuda-env --print selects CUDA_HOME=/usr/local/cuda-$want" ;;
  *) bad "xavier-cuda-env --print does not select CUDA $want: $(printf '%s' "$out" | head -2 | tr '\n' ' ')" ;;
esac
case $out in
  *"LD_LIBRARY_PATH=/usr/local/cuda-$want/"*) ok "xavier-cuda-env --print puts CUDA $want on LD_LIBRARY_PATH" ;;
  *) bad "xavier-cuda-env --print LD_LIBRARY_PATH is not CUDA $want" ;;
esac

# 2. the symlink tools look in
link=$(readlink -f /usr/local/cuda 2>/dev/null || true)
if [[ $link == "/usr/local/cuda-$want" ]]; then ok "/usr/local/cuda -> /usr/local/cuda-$want"; else bad "/usr/local/cuda -> ${link:-absent}, want /usr/local/cuda-$want"; fi

# 3. the compiler a login shell would run
ver=$(xavier-cuda-env nvcc --version 2>&1 | grep -o 'release [0-9][0-9.]*' | head -1)
case $ver in
  "release $want") ok "xavier-cuda-env nvcc --version: $ver" ;;
  *) bad "xavier-cuda-env nvcc --version is not $want: ${ver:-no output}" ;;
esac

# 3b. interactive/login shell agrees with the default and has no stale 12.2 PATH when removed
if [[ $u == r36 ]]; then
  lsh=$(bash -lc 'printf "CUDA_HOME=%s\nNVCC=%s\nPATH=%s\n" "${CUDA_HOME:-}" "$(command -v nvcc || true)" "${PATH:-}"' 2>/dev/null || true)
  [[ $lsh == *"CUDA_HOME=/usr/local/cuda-$want"* ]] && ok "login shell sets CUDA_HOME=/usr/local/cuda-$want" || bad "login shell CUDA_HOME mismatch"
  [[ $lsh == *"NVCC=/usr/local/cuda-$want/bin/nvcc"* ]] && ok "login shell nvcc resolves to /usr/local/cuda-$want/bin/nvcc" || bad "login shell nvcc mismatch"
  if [[ ! -x /usr/local/cuda-12.2/bin/nvcc ]]; then
    [[ $lsh != *"cuda-12.2"* ]] && ok "login shell PATH has no cuda-12.2 entries" || bad "login shell PATH still references cuda-12.2"
  fi
fi

# 4. the escape hatch stays on 12.2 when installed; otherwise verify clean 12.6-only removal
if [[ $u == r36 ]]; then
  if [[ -x /usr/local/cuda-12.2/bin/nvcc ]]; then
    esc=$(xavier-cuda-env --cuda 12.2 --print 2>&1) || esc=
    case $esc in
      *"CUDA_HOME=/usr/local/cuda-12.2"*) ok "xavier-cuda-env --cuda 12.2 --print still selects 12.2" ;;
      *) bad "xavier-cuda-env --cuda 12.2 --print does not select 12.2" ;;
    esac
    escver=$(xavier-cuda-env --cuda 12.2 nvcc --version 2>&1 | grep -o 'release [0-9][0-9.]*' | head -1)
    case $escver in
      "release 12.2") ok "xavier-cuda-env --cuda 12.2 nvcc --version: $escver" ;;
      *) bad "xavier-cuda-env --cuda 12.2 nvcc --version is not 12.2: ${escver:-no output}" ;;
    esac
  else
    [[ ! -e /usr/local/cuda-12.2 ]] && ok "CUDA 12.2 removed (CUDA 12.6-only R36 rootfs)" || bad "/usr/local/cuda-12.2 remnants still exist"
  fi
fi

say "result: $pass passed, $fail failed"
((fail == 0)) && exit 0 || exit 1
