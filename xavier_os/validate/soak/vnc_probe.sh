#!/usr/bin/env bash
# vnc_probe.sh - diagnose the DSK-10/R01 VNC flake: run the sweep's R01 handshake N times against the idle desktop and log, per attempt, the idle state
#   (Quickshell idle/lock status, DPMS), wayvnc start timing and how far the RFB handshake got, so a failure can be tied to the desktop state.
# Why   : DSK-10 (`sweep_desktop.sh --only AU,NW,R,H,U`) failed R01 once inside the functional tier while `vnc2.sh` passed by hand (report 30 section 11).
#         The hypotheses: idle lock / screensaver / DPMS (wayvnc gets no frame), the 8 s fixed sleep (wayvnc not up yet), or a stale socket.
# Usage : bash vnc_probe.sh [--runs N] [--gap-s S ...] [--out FILE] [--no-wake] [--fixed-sleep S] [--timeout S]
#           --runs N          attempts (default 5)
#           --gaps "a b c .." seconds to wait BEFORE each attempt, without any input (default "0 120 200 330 600": fresh, screensaver (150 s), locked (300 s))
#           --fixed-sleep S   the sweep's blind wait between `enable` and the connect (default 8, the sweep's value)
#           --timeout S       socket timeout of the client (default 10, the sweep's value)
#           --out FILE        TSV result file (default ~/vnc-probe-<UTC>.tsv)
#           --poll            instead of the blind sleep, poll for the socket (up to 30 s) and a listening wayvnc: shows the real start latency
# Run it AS THE DESKTOP USER on the board (ssh xavier), with the session up. Touches: the user unit omarchy-remote-vnc (enabled, then disabled again,
#   as the sweep does), the toggle file ~/.local/state/omarchy/toggles/remote-vnc. It never sends input, so the idle clock keeps running between attempts.
# Output: one TSV line per attempt: attempt, utc, wait_s, idle(false/true), lock(sessionLocked), dpms(1/0), screensaver windows, result, stage reached, seconds, note.
# Idempotent. Owner: Soak24 (report 31 section 3).
set -uo pipefail
export LC_ALL=C

RUNS=5 GAPS="0 120 200 330 600" OUT="$HOME/vnc-probe-$(date -u +%Y%m%dT%H%M%SZ).tsv" FIXED=8 TMO=10 POLL=0
while (($#)); do
  case $1 in
    --runs) RUNS=${2:?}; shift 2 ;;
    --gaps) GAPS=${2:?}; shift 2 ;;
    --out) OUT=${2:?}; shift 2 ;;
    --fixed-sleep) FIXED=${2:?}; shift 2 ;;
    --timeout) TMO=${2:?}; shift 2 ;;
    --poll) POLL=1; shift ;;
    -h | --help) sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "vnc_probe.sh: unknown option $1" >&2; exit 2 ;;
  esac
done

XDG_RUNTIME_DIR=/run/user/$(id -u); export XDG_RUNTIME_DIR; export OMARCHY_PATH=/usr/share/omarchy
export PATH=/usr/share/omarchy/bin:$PATH
HYPRLAND_INSTANCE_SIGNATURE=$(ls -t "$XDG_RUNTIME_DIR/hypr" 2>/dev/null | head -1); export HYPRLAND_INSTANCE_SIGNATURE
SOCK=$XDG_RUNTIME_DIR/omarchy-vnc.sock
hyprctl version >/dev/null 2>&1 || { echo "vnc_probe.sh: no running Hyprland session for $(id -un)" >&2; exit 2; }
: >"$OUT"
printf 'attempt\tutc\twait_s\tidle\tlocked\tdpms\tscreensaver_windows\tresult\tstage\tseconds\tnote\n' >>"$OUT"

state() { # idle<TAB>locked<TAB>dpms<TAB>screensaver_windows
  local i l d
  i=$(omarchy-shell idle status 2>/dev/null | jq -r '"\(.idle)\t\(.screensaverWindows)"' 2>/dev/null) || i=
  l=$(omarchy-shell lock status 2>/dev/null | jq -r .sessionLocked 2>/dev/null)
  d=$(hyprctl monitors -j 2>/dev/null | jq -r '[.[] | select(.name != "VNC-1") | if .dpmsStatus then 1 else 0 end] | min' 2>/dev/null)
  printf '%s\t%s\t%s\t%s\n' "${i%%$'\t'*}" "${l:-?}" "${d:-?}" "${i##*$'\t'}"
}

# the sweep's client, with stage markers: prints "STAGE:<n>" before each step and "OK WxH" at the end; exit 0 = handshake + full update
client() {
  python3 - "$SOCK" "$TMO" <<'PY'
import socket, struct, sys, time
t0 = time.time()
def st(n): print("STAGE:%s %.2fs" % (n, time.time() - t0), flush=True)
s = socket.socket(socket.AF_UNIX); s.settimeout(float(sys.argv[2]))
try:
    s.connect(sys.argv[1]); st("connected")
    def rd(n):
        b = b""
        while len(b) < n:
            c = s.recv(n - len(b))
            if not c: raise SystemExit("EOF")
            b += c
        return b
    assert rd(12).startswith(b"RFB 003."); st("version"); s.sendall(b"RFB 003.008\n")
    n = rd(1)[0]; types = list(rd(n)); assert 1 in types; s.sendall(bytes([1])); assert struct.unpack(">I", rd(4))[0] == 0; st("security")
    s.sendall(b"\x01"); w, h = struct.unpack(">HH", rd(4)); rd(16); rd(struct.unpack(">I", rd(4))[0]); st("serverinit %dx%d" % (w, h))
    s.sendall(struct.pack(">BxxxBBBBHHHBBBxxx", 0, 32, 24, 0, 1, 255, 255, 255, 16, 8, 0)); s.sendall(struct.pack(">BxHi", 2, 1, 0))
    s.sendall(struct.pack(">BBHHHH", 3, 0, 0, 0, w, h)); assert rd(1)[0] == 0; rd(1); struct.unpack(">H", rd(2)); st("update-header")
    x, y, rw, rh, enc = struct.unpack(">HHHHi", rd(12)); rd(rw * rh * 4); st("framebuffer %dx%d" % (rw, rh)); print("OK %dx%d" % (w, h))
except SystemExit as e:
    print("FAIL %s" % e); sys.exit(1)
except Exception as e:
    print("FAIL %s: %s" % (type(e).__name__, e)); sys.exit(1)
PY
}

n=0
for gap in $GAPS; do
  ((n < RUNS)) || break
  n=$((n + 1))
  ((gap == 0)) || sleep "$gap"
  st=$(state)
  stale=no; [[ -S $SOCK ]] && stale=yes
  t0=$(date +%s.%N)
  omarchy-remote-vnc enable >/dev/null 2>&1
  up=
  if ((POLL)); then
    for _ in $(seq 1 60); do
      pgrep -u "$(id -u)" -x wayvnc >/dev/null && [[ -S $SOCK ]] && { up=$(awk -v a="$t0" -v b="$(date +%s.%N)" 'BEGIN{printf "%.1f", b-a}'); break; }
      sleep 0.5
    done
    [[ -n $up ]] && sleep 1
  else
    sleep "$FIXED"
    pgrep -u "$(id -u)" -x wayvnc >/dev/null && up="running-after-${FIXED}s"
  fi
  out=$(client 2>&1); rc=$?
  t1=$(date +%s.%N)
  secs=$(awk -v a="$t0" -v b="$t1" 'BEGIN{printf "%.1f", b-a}')
  stage=$(grep -o '^STAGE:[^ ]*' <<<"$out" | tail -n1 | cut -d: -f2); [[ -n $stage ]] || stage=none
  res=FAIL; ((rc == 0)) && res=PASS
  note="stale_socket_before=$stale wayvnc_up=${up:-never}; $(tr '\n' '|' <<<"$out" | cut -c1-200); wayvnc: $(journalctl --user -u omarchy-remote-vnc --since "-${secs%.*}s" --no-pager -o cat 2>/dev/null | tail -n 4 | tr '\n' '|' | cut -c1-240)"
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$n" "$(date -u +%FT%TZ)" "$gap" "$(cut -f1 <<<"$st")" "$(cut -f2 <<<"$st")" "$(cut -f3 <<<"$st")" "$(cut -f4 <<<"$st")" "$res" "$stage" "$secs" "$note" | tee -a "$OUT"
  omarchy-remote-vnc disable >/dev/null 2>&1
done
echo "vnc_probe.sh: $n attempts, $(awk -F'\t' 'NR>1 && $8=="FAIL"' "$OUT" | wc -l) FAIL, written to $OUT" >&2
