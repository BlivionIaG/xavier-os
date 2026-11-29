#!/bin/bash
# Bounded board probe: why does Chromium's sandboxed GPU process fail on the Xavier's NVIDIA R36.5.2 userland, and does a candidate fix work?
# Report 33 §16. Runs ON the board (scp it to /tmp, run it over ssh) inside the live GPU session, ONE Chromium for at most --secs seconds
# (default 60, hard cap 170), throw-away profile under /tmp, everything it started is killed and removed on exit (trap). No package, no
# module, no service, no /etc, no nvpmodel is touched. Prints the exact UTC window of the run (the soak adjudication needs it).
#
#   chromium_sandbox_probe.sh <label> [--gpu-sandbox on|off] [--strace] [--preload SO] [--secs N] [--url URL] [--outdir DIR] [-- extra chromium flags]
#
#   --gpu-sandbox off   adds --disable-gpu-sandbox (the working reference); default on (the question under test)
#   --strace            runs the whole browser under strace -f -ttt -y (--gpu-launcher does not work: the GPU process is forked from the zygote)
#   --preload SO        LD_PRELOAD=SO for this Chromium only (the candidate fix, tests/ and the package build it)
#   --url URL           page to load (default: a tiny WebGL page written next to the profile; its title reports the result)
#
# Output (in --outdir, default /tmp/gpuc-sbxprobe-<label>): window.txt, chromium.log, cdp.txt, gpu-proc.txt (status/ns/fds/maps of the GPU
# process), all.strace (with --strace: the whole browser, -f), webgl.txt. The directory is the evidence; copy it off and delete it.
set -euo pipefail

die() { echo "FAIL: $*" >&2; exit 1; }
label=${1:?label}; shift
gpu_sandbox=on strace=0 preload='' secs=60 url='' outdir='' extra=()
while (($#)); do
  case $1 in
    --gpu-sandbox) gpu_sandbox=$2; shift ;;
    --strace) strace=1 ;;
    --preload) preload=$2; shift ;;
    --secs) secs=$2; shift ;;
    --url) url=$2; shift ;;
    --outdir) outdir=$2; shift ;;
    --) shift; extra=("$@"); break ;;
    *) die "unknown argument $1" ;;
  esac
  shift
done
[[ $gpu_sandbox == on || $gpu_sandbox == off ]] || die "--gpu-sandbox on|off"
[[ $secs =~ ^[0-9]+$ ]] || die "--secs is a number"
((secs >= 20 && secs <= 170)) || die "--secs 20..170"
outdir=${outdir:-/tmp/gpuc-sbxprobe-$label}
env_sh=${GPUC_ENV_SH:-/opt/xavier-gpu/session/env.sh}
tests=${GPUC_TESTS:-$HOME/gpuc/repo/tests}
[[ -r $env_sh ]] || die "no $env_sh"
# shellcheck disable=SC1090
. "$env_sh"
command -v chromium >/dev/null || die "chromium missing"

XDG_RUNTIME_DIR=/run/user/$(id -u)
export XDG_RUNTIME_DIR
export WAYLAND_DISPLAY=${WAYLAND_DISPLAY:-wayland-1}
[[ -S $XDG_RUNTIME_DIR/$WAYLAND_DISPLAY ]] || die "no Wayland socket (is the GPU session up?)"
hp=$(pgrep -u "$(id -u)" -x Hyprland | head -1) || die "Hyprland not running"
tr '\0' '\n' <"/proc/$hp/environ" | grep -q '^XAVIER_GPU_SESSION=1$' || die "Hyprland is not the GPU session"

rm -rf "$outdir"; mkdir -p "$outdir"
prof=$(mktemp -d /tmp/gpuc-cr.XXXXXX)
cpid=
cleanup() {
  pkill -f -- "--user-data-dir=$prof" 2>/dev/null || true
  [[ -n $cpid ]] && { wait "$cpid" 2>/dev/null || true; }
  rm -rf "$prof"
}
trap cleanup EXIT

if [[ -z $url ]]; then
  cat >"$prof/webgl.html" <<'HTML'
<!doctype html><meta charset=utf-8><title>pending</title><canvas id=c width=512 height=512></canvas>
<script>
// WebGL2 smoke + a 5 s throughput loop: the title carries {ctx, renderer, pixel (clear colour 1,0,0.5 must read back 255,0,127), fps, glFinish ms}
const out = {};
function done() { document.title = 'webgl ' + JSON.stringify(out); }
try {
  const cv = document.getElementById('c');
  const gl = cv.getContext('webgl2') || cv.getContext('webgl');
  out.ctx = gl ? (gl instanceof WebGL2RenderingContext ? 'webgl2' : 'webgl') : 'none';
  if (!gl) { done(); } else {
    const e = gl.getExtension('WEBGL_debug_renderer_info');
    out.renderer = e ? gl.getParameter(e.UNMASKED_RENDERER_WEBGL) : gl.getParameter(gl.RENDERER);
    gl.clearColor(1, 0, 0.5, 1); gl.clear(gl.COLOR_BUFFER_BIT);
    const p = new Uint8Array(4); gl.readPixels(256, 256, 1, 1, gl.RGBA, gl.UNSIGNED_BYTE, p);
    out.pixel = Array.from(p).join(',');
    const sh = (t, src) => { const s = gl.createShader(t); gl.shaderSource(s, src); gl.compileShader(s); return s; };
    const pr = gl.createProgram();
    gl.attachShader(pr, sh(gl.VERTEX_SHADER, '#version 300 es\nin vec2 p; out vec2 uv; void main(){ uv = p; gl_Position = vec4(p, 0., 1.); }'));
    gl.attachShader(pr, sh(gl.FRAGMENT_SHADER, '#version 300 es\nprecision highp float; in vec2 uv; uniform float t; out vec4 o; void main(){ float a = 0.; for (int i = 0; i < 48; i++) a += sin(uv.x * float(i) + t) * cos(uv.y * float(i) - t); o = vec4(0.5 + 0.5 * sin(a), 0.5, 0.5 + 0.5 * cos(a), 1.); }'));
    gl.linkProgram(pr); gl.useProgram(pr);
    const b = gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER, b);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1,-1, 1,-1, -1,1, 1,1]), gl.STATIC_DRAW);
    const loc = gl.getAttribLocation(pr, 'p'); gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    const tu = gl.getUniformLocation(pr, 't');
    let n = 0; const t0 = performance.now(); let fin = 0;
    const frame = (now) => {
      gl.uniform1f(tu, now / 1000);
      for (let k = 0; k < 6; k++) gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
      const f0 = performance.now(); gl.finish(); fin += performance.now() - f0;
      n++;
      if (now - t0 < 5000) requestAnimationFrame(frame);
      else { out.fps = +(n / ((now - t0) / 1000)).toFixed(1); out.finish_ms = +(fin / n).toFixed(2); done(); }
    };
    requestAnimationFrame(frame);
  }
} catch (x) { out.error = String(x); done(); }
</script>
HTML
  url=file://$prof/webgl.html
fi

# the GPU launcher: strace only the GPU process (the Chromium sandbox stays on; strace is a tracer of an already-sandboxed process)
flags=(--user-data-dir="$prof" --no-first-run --no-default-browser-check --ozone-platform=wayland --use-gl=angle --use-angle=gles-egl
  --ignore-gpu-blocklist --enable-gpu-rasterization --enable-zero-copy --disable-features=Vulkan
  --remote-debugging-port=9222 --enable-logging=stderr --v=1)
[[ $gpu_sandbox == off ]] && flags+=(--disable-gpu-sandbox)
wrap=()
if ((strace)); then
  # --gpu-launcher does NOT work here: the GPU process is forked from the unsandboxed zygote (content/browser/gpu/gpu_process_host.cc), not
  # exec'd, so a wrapper only mangles its argv (measured). strace therefore follows the WHOLE browser (-f); the GPU process is picked out
  # of the trace by its pid afterwards. The sandbox stays on: strace only traces the processes.
  command -v strace >/dev/null || die "strace missing"
  wrap=(strace -f -ttt -y -s 200 -o "$outdir/all.strace" -e 'trace=openat,open,openat2,access,faccessat,faccessat2,stat,newfstatat,statx,readlink,readlinkat,ioctl,mmap,mprotect,socket,socketpair,connect,sendmsg,recvmsg,prctl,seccomp,unshare,clone,clone3,execve,memfd_create,mknodat,unlinkat,renameat,renameat2,fcntl')
fi

t0=$(date -u +%FT%TZ)
{
  echo "label=$label gpu_sandbox=$gpu_sandbox strace=$strace preload=${preload:-none} secs=$secs"
  echo "start_utc=$t0"
  echo "kernel=$(uname -r) chromium=$(chromium --version 2>/dev/null)"
} >"$outdir/window.txt"

(
  gpuc_env_client "${C2_VARIANT:-shipped}"
  [[ -n $preload ]] && export LD_PRELOAD="$preload${LD_PRELOAD:+:$LD_PRELOAD}"
  exec timeout "$((secs + 10))" "${wrap[@]}" chromium "${flags[@]}" "${extra[@]}" "$url"
) >"$outdir/chromium.log" 2>&1 &
cpid=$!

# wait for the DevTools endpoint (bounded), then give the GPU process time to come up and settle
for _ in $(seq 1 60); do curl -sf "http://127.0.0.1:9222/json/version" >/dev/null 2>&1 && break; sleep 1; done
sleep $((secs > 45 ? 25 : 12))
{ node "$tests/cdp_gpu_info.mjs" 9222 2>&1 || echo "cdp failed"; } >"$outdir/cdp.txt"
{ curl -sf "http://127.0.0.1:9222/json/list" | grep -o '"title": *"[^"]*"' | head -3 || true; } >"$outdir/webgl.txt"

gpu_pids() {
  local p
  for p in $(pgrep -f -- "--user-data-dir=$prof" || true); do
    [[ $(readlink "/proc/$p/exe" 2>/dev/null) == */strace ]] && continue
    [[ $(cat "/proc/$p/comm" 2>/dev/null) == gpuc-fdbroker ]] && continue   # the shim's helper has the GPU cmdline too; reported separately
    grep -qa -- '--type=gpu-process' "/proc/$p/cmdline" 2>/dev/null && echo "$p"
  done
}
{
  for g in $(gpu_pids); do
    echo "=== gpu-process $g"
    grep -E '^(Name|State|PPid|NSpid|NSpgid|Uid|Gid|Groups|NoNewPrivs|Seccomp|Seccomp_filters|CapEff|CapBnd|Threads)' "/proc/$g/status" || true
    echo "--- ns"; for n in pid mnt net user ipc uts cgroup; do printf '%s %s (self: %s)\n' "$n" "$(readlink "/proc/$g/ns/$n" 2>/dev/null)" "$(readlink "/proc/self/ns/$n")"; done
    echo "--- fds"; for f in /proc/"$g"/fd/*; do readlink "$f" 2>/dev/null; done | sort | uniq -c | sort -rn | head -60
    echo "--- maps (nvidia/tegra/nvrm/nvos/nvgpu)"; grep -aoE '[^ ]*(nvidia|tegra|nvrm|nvos|nvgpu|nvdc|nvsci|gpuc-)[^ ]*\.so[^ ]*' "/proc/$g/maps" 2>/dev/null | sort -u || true
    echo "--- LD_PRELOAD in environ: $(tr '\0' '\n' <"/proc/$g/environ" 2>/dev/null | grep -a '^LD_PRELOAD=' || echo none)"
    for h in $(pgrep -x gpuc-fdbroker || true); do
      echo "--- shim helper $h (ppid $(awk '/^PPid:/ {print $2}' "/proc/$h/status")): $(grep -E '^(Seccomp|NoNewPrivs|CapEff):' "/proc/$h/status" | tr '\n\t' '  ')"
      echo "    fds: $(for f in /proc/"$h"/fd/*; do readlink "$f" 2>/dev/null; done | tr '\n' ' ')"
      echo "    maps readable by the owner (dumpable=0 expected to refuse): $(head -c 1 "/proc/$h/maps" >/dev/null 2>&1 && echo yes || echo no)"
    done
    echo "--- cmdline"; tr '\0' ' ' <"/proc/$g/cmdline" | cut -c1-600; echo
  done
} >"$outdir/gpu-proc.txt" 2>&1

# let the remaining window pass without extra load, then stop
sleep $((secs > 45 ? secs - 40 : 5))
t1=$(date -u +%FT%TZ)
echo "end_utc=$t1" >>"$outdir/window.txt"
cleanup; trap - EXIT
dmesg 2>/dev/null | grep -aiE 'seccomp|audit.*SECCOMP|nvmap|nvhost|nvgpu.*(fail|err)|oops|BUG' | tail -5 >"$outdir/dmesg-filtered.txt" || true
echo "window $t0 .. $t1  outdir=$outdir"
