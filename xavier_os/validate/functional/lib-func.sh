#!/usr/bin/env bash
# lib-func.sh - helpers for the tier 2 (functional) tests of xavier-validate (SOURCED after lib.sh, never run).
# Purpose: the few things every functional test needs: sleeping that fixtures skip, deferred cleanups, an artifact directory, running a command as the
#   desktop user inside the Hyprland/PipeWire session, and locating the helper scripts that run_on_board.sh ships next to the suite.
# Why: functional tests act on the system (switch a display mode, start a container, burn CPU). The runner guarantees the cleanups registered with
#   defer() run after the test even when it timed out, so a replay never leaves the board in a different state (see docs/status/REPLAY.md).
# Fixtures: every live action is wrapped in a small function the test calls through xrun; in fixture mode xrun answers from <root>/cmds/<key>.out, so
#   the wrapper is never executed off-board. Wrappers that would be called twice with different expected answers take a LABEL argument first
#   (ignored by the wrapper, part of the fixture key), e.g. `dsp_state restore HDMI-A-1` vs `dsp_state apply-3840x2160@30 HDMI-A-1`.
# Owner: ReplayTests.

# the CUDA helpers (CUDA_ENV, cuda_sanity) of the tier 1 GPU group are reused as they are
# shellcheck source=../checks.d/80-gpu.sh
source "$XV_DIR/checks.d/80-gpu.sh"
# cuda-12.2-env aborts with "double free or corruption" on the L4 userland (report 26 10.2; live run 2026-11-12: CUF-01/THM-03 core dumps): tier 2 prefers
# xavier-cuda-env (what cuda-extended uses) and falls back to the tier 1 wrapper
CUDA_ENV() {
  if command -v xavier-cuda-env >/dev/null 2>&1; then timeout "${XV_TIMEOUT:-300}" xavier-cuda-env "$@"
  elif command -v cuda-12.2-env >/dev/null 2>&1; then timeout "${XV_TIMEOUT:-300}" cuda-12.2-env "$@"
  else timeout "${XV_TIMEOUT:-300}" env "LD_LIBRARY_PATH=/usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64" "$@"; fi
}

# nap SECONDS: sleep on the board, no-op on a fixture tree
nap() { ((FIXTURE)) || sleep "$1"; }

# defer COMMAND...: run COMMAND (one line, evaluated by the runner in a subshell) after the current test, newest first, even after a timeout/kill
defer() { printf '%s\n' "$*" >>"$XV_WORK/defer.${XV_CUR:?defer called outside a test}"; }

# art NAME: path of a file in the per-run artifact directory (created on demand)
art() { mkdir -p "$XV_ART" 2>/dev/null; printf '%s/%s' "$XV_ART" "$1"; }

# xv_script NAME: a helper script of the repo (retry_counter_read.sh, sweep_desktop.sh ...): shipped in functional/bin by run_on_board.sh, else the
# checkout's scripts/ tree
xv_script() {
  local d
  for d in "$XV_DIR/functional/bin" "$XV_DIR/../scripts/usb" "$XV_DIR/../scripts/omarchy"; do
    [[ -f $d/$1 ]] && { printf '%s' "$d/$1"; return 0; }
  done
  printf '%s' "$XV_DIR/functional/bin/$1"
  return 1
}

# the desktop user: --user, else the baseline identity.user, else the login user (never a built-in name)
desk_user() {
  if [[ -n ${XV_USER:-} ]]; then printf '%s' "$XV_USER"; else bl identity.user || printf '%s' "${SUDO_USER:-$(id -un)}"; fi
}
desk_uid() { id -u "$(desk_user)" 2>/dev/null || printf '1000'; }

# as_user CMD ARGS...: run an EXECUTABLE (not a shell function) as the desktop user in his session environment (Wayland socket, Hyprland
# instance, runtime dir, D-Bus), under timeout $XV_TIMEOUT (default 30 s)
as_user() {
  local u uid home sig wd
  u=$(desk_user); uid=$(id -u "$u" 2>/dev/null) || { echo "as_user: no such user $u" >&2; return 127; }
  home=$(getent passwd "$u" | cut -d: -f6)
  # shellcheck disable=SC2012,SC2010 # newest entries of runtime dirs with plain names
  sig=$(ls -1t "/run/user/$uid/hypr" 2>/dev/null | head -n1)
  # shellcheck disable=SC2010
  wd=$(ls -1t "/run/user/$uid"/wayland-[0-9]* 2>/dev/null | grep -v '\.lock$' | head -n1)
  wd=${wd##*/}
  runuser -u "$u" -- env HOME="$home" XDG_RUNTIME_DIR="/run/user/$uid" WAYLAND_DISPLAY="${wd:-wayland-1}" HYPRLAND_INSTANCE_SIGNATURE="$sig" \
    DBUS_SESSION_BUS_ADDRESS="unix:path=/run/user/$uid/bus" OMARCHY_PATH=/usr/share/omarchy PATH="/usr/share/omarchy/bin:$PATH" LC_ALL=C \
    timeout "${XV_TIMEOUT:-30}" "$@"
}

# have_session: is the desktop user's Hyprland up? (sets nothing; records na and returns 1 when not)
have_session() {
  local o
  XV_ERR=0 xrun o pgrep -x Hyprland
  [[ -n $o ]] && return 0
  na "no Hyprland session (boot the desktop entry: mainline-l4 autologin)"
  return 1
}

# cpu_busy_pct SECONDS: whole-machine busy percentage over the interval (user+nice+system+irq+softirq of /proc/stat)
cpu_busy_pct() {
  local a b
  a=$(awk '/^cpu /{print $2 + $3 + $4 + $7 + $8, $2 + $3 + $4 + $5 + $6 + $7 + $8}' /proc/stat)
  sleep "$1"
  b=$(awk '/^cpu /{print $2 + $3 + $4 + $7 + $8, $2 + $3 + $4 + $5 + $6 + $7 + $8}' /proc/stat)
  awk -v a="$a" -v b="$b" 'BEGIN { split(a, x, " "); split(b, y, " "); d = y[2] - x[2]; printf "%d\n", (d > 0 ? 100 * (y[1] - x[1]) / d : 0) }'
}

# img_stats FILE: "geometry=WxH colors=N mean=M sd=S" of an image (ImageMagick)
img_stats() { magick identify -format 'geometry=%wx%h colors=%k mean=%[fx:mean] sd=%[fx:standard_deviation]' "$1" 2>&1; }

# stat_field TEXT KEY: value of KEY=value in a space separated "k=v k=v" line
stat_field() { printf '%s\n' "$1" | tr ' ' '\n' | awk -F= -v k="$2" '$1 == k { print substr($0, length(k) + 2); exit }'; }

# mbps_of NUMBER UNIT: MB/s from a dd style "1.3 GB/s" pair (kB/s, MB/s, GB/s)
mbps_of() { awk -v n="$1" -v u="$2" 'BEGIN { m = (u ~ /^[Gg]B/) ? 1000 : (u ~ /^[Kk]B/) ? 0.001 : 1; printf "%.1f\n", n * m }'; }
