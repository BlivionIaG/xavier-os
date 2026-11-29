#!/bin/bash
# Hardware-free test of the chromium-gpu wrapper's switch logic (report 33 §15/§16): which flags and which LD_PRELOAD the stock `chromium` binary
# gets for every combination of the opt-in switch files. A fake `chromium` records its argv and LD_PRELOAD. Runs anywhere with bash.
# The invariants that matter: nothing is on by default; --disable-gpu-sandbox only appears for chromium-no-gpu-sandbox WITHOUT chromium-gpu-sandbox;
# a missing shim never turns the sandbox off.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pkg=$here/../../packages/gpu-session/xavier-gpu-session
t=$(mktemp -d)
trap 'rm -rf "$t"' EXIT
fail=0
check() { if [[ $2 == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; fail=1; fi; }

# the installed layout: <prefix>/bin/chromium-gpu sources <prefix>/session/env.sh
mkdir -p "$t/prefix/bin" "$t/prefix/session" "$t/prefix/lib" "$t/conf" "$t/state" "$t/fakebin"
cp "$pkg/chromium-gpu" "$t/prefix/bin/chromium-gpu"
cp "$pkg/env.sh" "$t/prefix/session/env.sh"
cp "$pkg/chromium-gpu-session.conf" "$t/conf/gpu-session.conf"
cp "$pkg/chromium-NO-GPU-SANDBOX.conf" "$t/conf/NO-GPU-SANDBOX.conf"
touch "$t/prefix/lib/libgpuc-fdbroker.so"
cat >"$t/fakebin/chromium" <<'EOF'
#!/bin/bash
printf 'ARGS=%s\nPRELOAD=%s\n' "$*" "${LD_PRELOAD:-}"
EOF
chmod +x "$t/fakebin/chromium"

run() { # run <extra env...> -- <args...>
  local envs=()
  while [[ $1 != -- ]]; do envs+=("$1"); shift; done
  shift
  env -i PATH="$t/fakebin:$PATH" HOME="$t/home" GPUC_PREFIX="$t/prefix" GPUC_STATE="$t/state" GPUC_NV_ROOT="$t/nv" GPUC_CHROMIUM_CONF_DIR="$t/conf" \
    "${envs[@]}" bash "$t/prefix/bin/chromium-gpu" "$@" 2>"$t/stderr"
}
sw() { rm -f "$t/state"/chromium-*; for f in "$@"; do touch "$t/state/$f"; done; }
args_of() { sed -n 's/^ARGS=//p' <<<"$1"; }
pre_of() { sed -n 's/^PRELOAD=//p' <<<"$1"; }
has() { [[ " $1 " == *" $2 "* ]] && echo yes || echo no; }

sw
o=$(run -- --new-window)
check "no switch file: arguments pass through untouched" "$(args_of "$o")" "--new-window"
check "no switch file: no LD_PRELOAD" "$(pre_of "$o")" ""

sw chromium-gpu
o=$(run -- x)
check "chromium-gpu: ANGLE flags present" "$(has "$(args_of "$o")" --use-angle=gles-egl)" yes
check "chromium-gpu: the sandbox is NOT disabled" "$(has "$(args_of "$o")" --disable-gpu-sandbox)" no
check "chromium-gpu: no shim" "$(pre_of "$o")" ""

sw chromium-gpu chromium-gpu-sandbox
o=$(run -- x)
check "chromium-gpu-sandbox: the fd-broker shim is preloaded" "$(pre_of "$o")" "$t/prefix/lib/libgpuc-fdbroker.so"
check "chromium-gpu-sandbox: the sandbox is NOT disabled" "$(has "$(args_of "$o")" --disable-gpu-sandbox)" no
check "chromium-gpu-sandbox: ANGLE flags present" "$(has "$(args_of "$o")" --ozone-platform=wayland)" yes
check "chromium-gpu-sandbox: user arguments still last" "$(args_of "$o" | awk '{print $NF}')" "x"

o=$(run LD_PRELOAD=/opt/other.so -- x)
check "with the switch an existing LD_PRELOAD is kept behind the shim" "$(pre_of "$o")" "$t/prefix/lib/libgpuc-fdbroker.so:/opt/other.so"

sw chromium-gpu chromium-no-gpu-sandbox
o=$(run -- x)
check "chromium-no-gpu-sandbox: --disable-gpu-sandbox is passed" "$(has "$(args_of "$o")" --disable-gpu-sandbox)" yes
check "chromium-no-gpu-sandbox: no shim" "$(pre_of "$o")" ""

sw chromium-gpu chromium-gpu-sandbox chromium-no-gpu-sandbox
o=$(run -- x)
check "both: the sandboxed mode wins (no --disable-gpu-sandbox)" "$(has "$(args_of "$o")" --disable-gpu-sandbox)" no
check "both: the shim is preloaded" "$(pre_of "$o")" "$t/prefix/lib/libgpuc-fdbroker.so"
check "both: the wrapper says why" "$(grep -c 'SANDBOXED mode wins' "$t/stderr")" "1"

rm "$t/prefix/lib/libgpuc-fdbroker.so"
o=$(run -- x)
check "shim missing: fail closed, the sandbox stays ON" "$(has "$(args_of "$o")" --disable-gpu-sandbox)" no
check "shim missing: nothing preloaded" "$(pre_of "$o")" ""
check "shim missing: the wrapper warns" "$(grep -c 'running with the GPU sandbox ON' "$t/stderr")" "1"
touch "$t/prefix/lib/libgpuc-fdbroker.so"

sw chromium-gpu-sandbox chromium-no-gpu-sandbox
o=$(run -- x)
check "sandbox/no-sandbox switches without chromium-gpu: wrapper does nothing" "$(args_of "$o")|$(pre_of "$o")" "x|"

exit $fail
