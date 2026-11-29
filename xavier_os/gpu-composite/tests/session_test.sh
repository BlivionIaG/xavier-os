#!/bin/bash
# Hardware-free test of session/xavier-gpu-session: the GPU environment is only applied when every guard passes, every failure
# lands on the unmodified (software) environment, and a crash loop switches itself off. Runs anywhere with bash.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
sess=$here/../session
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail=0
check() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }

# a fake private NVIDIA tree, package prefix and meminfo
nv=$t/nv R=$t/nv/usr/lib/aarch64-linux-gnu
mkdir -p "$R/tegra-egl" "$R/gbm" "$R/nvidia" "$t/prefix/lib" "$t/state/egl_vendor.d" "$t/home"
touch "$R/tegra-egl/libEGL_nvidia.so.0" "$R/gbm/tegra_gbm.so" "$t/prefix/lib/libaquamarine.so.15" "$t/state/egl_vendor.d/10_nvidia.json"
printf 'MemTotal: 1 kB\nCmaFree:  409600 kB\n' >"$t/meminfo.ok"
printf 'MemTotal: 1 kB\nCmaFree:  102400 kB\nCached: 307200 kB\n' >"$t/meminfo.low"
printf 'MemTotal: 1 kB\nCmaFree:  12288 kB\nCached: 2097152 kB\n' >"$t/meminfo.cache"

run() { # run <meminfo> <cmd...>: prints the env the child saw
  local mi=$1; shift
  env -i PATH="$PATH" HOME="$t/home" XDG_STATE_HOME="$t/xstate" GPUC_NO_DROP=1 GPUC_NV_ROOT="$nv" GPUC_PREFIX="$t/prefix" GPUC_STATE="$t/state" GPUC_MEMINFO="$mi" \
    bash "$sess/xavier-gpu-session" "$@" 2>/dev/null
}
probe=(bash -c 'g=unset; [ -n "${GBM_BACKENDS_PATH:-}" ] && g=gbm; echo "${AQ_SCANOUT_COPY:-unset}|${XAVIER_GPU_SESSION:-unset}|$g|${__EGL_VENDOR_LIBRARY_DIRS:-unset}|${AQ_SCOPE_GBM_BACKENDS_PATH:+scoped}"')

check "all guards pass: GPU env (direct scanout, GBM backend path for Hyprland's own EGL, vendor dirs scoped)" "$(run "$t/meminfo.ok" "${probe[@]}")" "off|1|gbm|unset|scoped"
rm -f "$t/xstate/xavier-gpu/failcount"

check "CmaFree below 256 MiB with a small cache: software fallback" "$(run "$t/meminfo.low" "${probe[@]}")" "unset|unset|unset|unset|"
check "CmaFree 12 MiB but 2 GiB page cache and no drop right: GPU session (it is the cache)" "$(run "$t/meminfo.cache" "${probe[@]}")" "off|1|gbm|unset|scoped"
rm -f "$t/xstate/xavier-gpu/failcount"

mkdir -p "$t/xstate/xavier-gpu"; touch "$t/xstate/xavier-gpu/disable"
check "kill switch: software fallback" "$(run "$t/meminfo.ok" "${probe[@]}")" "unset|unset|unset|unset|"
rm -f "$t/xstate/xavier-gpu/disable"

mv "$t/prefix/lib/libaquamarine.so.15" "$t/prefix/lib/x"
check "patched aquamarine missing: software fallback" "$(run "$t/meminfo.ok" "${probe[@]}")" "unset|unset|unset|unset|"
mv "$t/prefix/lib/x" "$t/prefix/lib/libaquamarine.so.15"

mv "$t/state/egl_vendor.d/10_nvidia.json" "$t/state/egl_vendor.d/x"
check "vendor JSON missing: software fallback" "$(run "$t/meminfo.ok" "${probe[@]}")" "unset|unset|unset|unset|"
mv "$t/state/egl_vendor.d/x" "$t/state/egl_vendor.d/10_nvidia.json"

# crash loop: the session command exits at once, twice; the third start must be software
rm -f "$t/xstate/xavier-gpu/failcount"
run "$t/meminfo.ok" true; run "$t/meminfo.ok" true
check "two early exits are counted" "$(cat "$t/xstate/xavier-gpu/failcount")" "2"
check "after two early exits the next start falls back to software" "$(run "$t/meminfo.ok" "${probe[@]}")" "unset|unset|unset|unset|"
rm -f "$t/xstate/xavier-gpu/failcount"

# the child's own exit code is passed through
env -i PATH="$PATH" HOME="$t/home" XDG_STATE_HOME="$t/xstate" GPUC_NO_DROP=1 GPUC_NV_ROOT="$nv" GPUC_PREFIX="$t/prefix" GPUC_STATE="$t/state" GPUC_MEMINFO="$t/meminfo.ok" bash "$sess/xavier-gpu-session" bash -c 'exit 7' 2>/dev/null
check "exit code passthrough" "$?" "7"

exit $fail
