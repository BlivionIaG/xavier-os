#!/usr/bin/env bash
# e4_collect.sh - collect the E4 (HDMI display on the OOT tegra-drm + CUDA on the OOT nvgpu, one boot) evidence on the NVMe Arch booted with arch-mainline-L4.
# Runs ON THE BOARD (Arch side, root). Report 24. Complements e3_collect.sh (the CUDA half: device, vector add, SGEMM, llama-bench, soak) which this
# script calls with --cuda; e1_collect.sh (identity, storage, nvbootctrl) is still the place for the boot-health checks (run it with --verify).
#
#   sudo bash e4_collect.sh                      snapshot + automatic checklist, read only (no module load, no GPU use)
#   sudo bash e4_collect.sh --cuda               + the backend proof (strace of the CUDA sanity: which of /dev/dri/render*, /dev/nvhost-ctrl, /dev/host1x-fence
#                                                  the R36 libnvrm_host1x opened, which ioctls) and e3_collect.sh --cuda (as root and as the video user)
#   sudo bash e4_collect.sh --cuda --bench MODEL.gguf [--llama-bench PATH]      + llama-bench Qwen3-8B Q4_K_M -fa 1 with the GPU cap in effect
#   sudo bash e4_collect.sh --backend nvhost     run the CUDA parts with the render nodes hidden (xavier-nvrm-backend nvhost) and put the DRM backend back
#                                                  afterwards: CHANGES STATE temporarily (udev rule + trigger); default is the backend the system has now
#   sudo bash e4_collect.sh --dry-run ...        print what would run, run nothing
#   sudo bash e4_collect.sh --stabilization      + the 6.18.63-xavier2-gpu (L5, report 28) checks: config symbols, release, PSI, BBR, zram zstd, iptables_probe.sh (netns)
#   sudo bash e4_collect.sh --docker             + docker_check.sh --expect-backend iptables (hello-world, NAT, published port, build, compose; pulls busybox/hello-world)
# Env: E3_SANITY_BIN / E3_SANITY_SRC / E3_ENV / EXPECT_EMC / LLAMA_BENCH as in e3_collect.sh; E3_COLLECT (path of e3_collect.sh, default next to this script)
# Missing tools are "n/a", never an error; nothing is written except /var/tmp/e4-* and /tmp/e4-*; no password, key or token is read.
# Reference (stock kernel, MODE_15W_DESKTOP, EMC pinned): llama-bench pp512 151.22 / tg128 9.07; pass >= 95 % (pp >= 143.7, tg >= 8.62).
set -euo pipefail

CUDA=0 BENCH= LB=${LLAMA_BENCH:-} BACKEND= DRY=0 STAB=0 DOCKER=0
while (($#)); do
  case $1 in
    --cuda) CUDA=1 ;;
    --stabilization) STAB=1 ;;
    --docker) DOCKER=1; STAB=1 ;;
    --bench) BENCH=${2:?--bench MODEL}; shift ;;
    --llama-bench) LB=${2:?--llama-bench PATH}; shift ;;
    --backend) BACKEND=${2:?--backend drm|nvhost}; shift; [[ $BACKEND == drm || $BACKEND == nvhost ]] || { echo "e4_collect.sh: --backend drm|nvhost" >&2; exit 2; } ;;
    --dry-run) DRY=1 ;;
    -h | --help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "e4_collect.sh: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
if ((${#BENCH} > 0)) && ((!CUDA)); then CUDA=1; fi

HERE=$(cd "$(dirname "$0")" && pwd)
E3C=${E3_COLLECT:-$HERE/e3_collect.sh}
KREL=$(uname -r)
PASSN=0 FAILN=0
OUTD=/var/tmp/e4-$(date +%Y%m%d-%H%M%S)
sec() { printf '\n===== %s =====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
sh_() { printf '$ %s\n' "$1"; if ((DRY)); then return 0; fi; bash -c "$1" 2>&1 || true; }
pf() { # pf NAME PASS|FAIL|INFO DETAIL
  printf 'CHECK %-34s %-4s %s\n' "$1" "$2" "$3"
  case $2 in PASS) PASSN=$((PASSN + 1)) ;; FAIL) FAILN=$((FAILN + 1)) ;; esac
}
# DRM_IOCTL_VERSION on a render node, exactly what libnvrm_host1x does (O_RDWR|O_CLOEXEC, name_len 6): prints the driver name or an error
drm_name() { # drm_name NODE
  have python3 || { echo "n/a (no python3)"; return 0; }
  python3 - "$1" <<'PY' 2>&1 || true
import ctypes, fcntl, os, sys
class V(ctypes.Structure):
    _fields_ = [("major", ctypes.c_int), ("minor", ctypes.c_int), ("patch", ctypes.c_int), ("name_len", ctypes.c_size_t), ("name", ctypes.c_char_p),
                ("date_len", ctypes.c_size_t), ("date", ctypes.c_char_p), ("desc_len", ctypes.c_size_t), ("desc", ctypes.c_char_p)]
try:
    fd = os.open(sys.argv[1], os.O_RDWR | os.O_CLOEXEC)
except OSError as e:
    print("open failed: %s" % e); sys.exit(0)
buf = ctypes.create_string_buffer(64)
v = V(); v.name_len = 6; v.name = ctypes.cast(buf, ctypes.c_char_p)
try:
    fcntl.ioctl(fd, 0xc0406400, v)
    print("driver=%s (true name_len %d) version %d.%d.%d" % (buf.value[:6].decode(), v.name_len, v.major, v.minor, v.patch))
except OSError as e:
    print("DRM_IOCTL_VERSION failed: %s" % e)
PY
}
gpu_dev() { local d; for d in /sys/class/devfreq/*gpu* /sys/devices/platform/17000000.gpu/devfreq/*; do [[ -e $d/cur_freq ]] && { echo "$d"; return 0; }; done; return 0; }

sec "identity"
sh_ 'date -u; uname -a'
sh_ 'cat /proc/cmdline'
sh_ 'echo "tainted $(cat /proc/sys/kernel/tainted)"; systemctl is-system-running; systemctl --failed --no-legend --no-pager'
sh_ 'cat /etc/xavier/gpu.conf 2>&1; /usr/local/sbin/xavier-gpu-load status 2>&1 | head -50'
sh_ 'systemctl status xavier-gpu-load.service xavier-gpu-cap.service --no-pager -l 2>&1 | head -40'
sh_ 'cat /run/xavier/tegra-drm-level 2>&1; cat /sys/module/tegra_drm/parameters/skip_engines 2>&1'

sec "modules and kernel log: display stack"
sh_ 'lsmod | grep -E "^(Module|nvgpu|nvmap|host1x|host1x_nvhost|host1x_fence|nvhwpm|tegra_drm|tegra_wmark|drm|drm_display_helper|drm_kms_helper|cec|drm_dp_aux_bus|snd_hda_tegra)"'
sh_ 'modinfo -F vermagic tegra_drm 2>&1; modinfo -F signer tegra_drm 2>&1; modinfo -F parm tegra_drm 2>&1'
sh_ 'dmesg | grep -iE "tegra-drm|tegra_drm|host1x|\[drm|drm:|tegradc|tegra-dc|tegra-hdmi|tegra-sor|tegra-dpaux|display-hub|nvenc|nvjpg|nvdec|vic|actmon|wmark|fbcon|framebuffer|fb0|hda" | head -200'
sh_ 'dmesg | grep -iE "bad clock rate table|failed to (get|set|init|register|probe)|probe .* failed|error -[0-9]+" | head -60'
sh_ 'dmesg -l err,crit,alert,emerg | head -80'
sh_ 'echo "Oops/BUG/Call trace/WARNING lines: $(dmesg | grep -ciE "Oops|BUG:|Call trace|WARNING:|RIP:|Internal error")"; dmesg | grep -iE -B2 -A25 "Oops|BUG:|Internal error" | head -80'
sh_ 'cat /sys/kernel/debug/devices_deferred 2>&1 | head -30'

sec "DRM: nodes, connectors, libnvrm_host1x probe"
sh_ 'ls -l /dev/dri/ /dev/dri/by-path/ 2>&1; ls -l /dev/host1x-fence /dev/nvhost-ctrl /dev/nvmap 2>&1'
sh_ 'getfacl -p /dev/dri/renderD* /dev/dri/card* 2>&1 | head -40; loginctl list-sessions --no-legend 2>&1 | head -5'
sh_ 'for c in /sys/class/drm/card*-*; do [ -d "$c" ] || continue; echo "$c: status=$(cat $c/status 2>&1) enabled=$(cat $c/enabled 2>&1) modes=$(head -3 $c/modes 2>&1 | tr "\n" " ")"; done'
sh_ 'for c in /sys/class/drm/card*; do case $c in *-*) continue;; esac; echo "$c -> $(readlink -f $c/device 2>&1) driver=$(basename $(readlink -f $c/device/driver 2>/dev/null) 2>/dev/null)"; done'
if ((!DRY)); then
  for n in /dev/dri/renderD*; do [[ -e $n ]] || continue; printf '$ DRM_IOCTL_VERSION %s (libnvrm_host1x probe): %s\n' "$n" "$(drm_name "$n")"; done
  if have sudo && [[ -n ${SUDO_USER:-} && ${SUDO_USER} != root ]]; then
    for n in /dev/dri/renderD*; do [[ -e $n ]] || continue; printf '$ same as %s: %s\n' "$SUDO_USER" "$(sudo -u "$SUDO_USER" bash -c "[ -r $n ] && [ -w $n ] && echo openable || echo NOT-openable")"; done
  fi
fi
sh_ 'xavier-nvrm-backend status 2>&1'
sh_ 'for f in /sys/kernel/debug/dri/*/name /sys/kernel/debug/dri/*/state; do [ -r "$f" ] && { echo "== $f"; head -40 "$f"; }; done 2>&1 | head -80'
have modetest && sh_ 'modetest -M tegra -c 2>&1 | head -40' || echo "(modetest not installed: pacman -S libdrm gives it on Arch)"

sec "GPU clock cap (MODE_15W_DESKTOP) and EMC"
sh_ 'xavier-gpu-cap status 2>&1; cat /etc/xavier/gpu-cap.conf 2>&1 | grep -E "^GPU_"'
sh_ 'for d in /sys/class/devfreq/*; do echo "$d: $(cat $d/name 2>&1) gov=$(cat $d/governor 2>&1) cur=$(cat $d/cur_freq 2>&1) min=$(cat $d/min_freq 2>&1) max=$(cat $d/max_freq 2>&1)"; done'
sh_ 'cat /etc/xavier/emc-pin.conf 2>&1 | grep -E "^EMC"; cat /sys/kernel/debug/bpmp/debug/clk/emc/rate 2>&1'
sh_ 'for z in /sys/class/thermal/thermal_zone*; do echo "$z $(cat $z/type 2>&1) $(cat $z/temp 2>&1)"; done | head -12'

# ---- the automatic checklist (read-only evaluation of what the snapshot above showed) ---------------------------------------------------------
sec "checklist (E4 pass criteria, report 24)"
if ((!DRY)); then
  [[ $KREL == *-gpu ]] && pf "L4-a kernel" PASS "$KREL" || pf "L4-a kernel" FAIL "$KREL is not a *-gpu kernel"
  [[ $(cat /proc/cmdline) == *modprobe.blacklist=*tegra_drm* ]] && pf "L4-a cmdline" PASS "label arch-mainline-L4 (tegra_drm held back, loader orders it)" || pf "L4-a cmdline" INFO "no tegra_drm blacklist: another label?"
  lsmod | awk '{print $1}' | grep -qx tegra_drm && pf "L4-b tegra_drm loaded" PASS "level $(cat /run/xavier/tegra-drm-level 2>/dev/null || echo '?')" || pf "L4-b tegra_drm loaded" FAIL "not loaded: xavier-gpu-load load / journalctl -u xavier-gpu-load"
  r=$(ls /dev/dri/renderD* 2>/dev/null | head -1 || true)
  if [[ -n $r ]]; then
    nm=$(drm_name "$r")
    [[ $nm == driver=tegra* ]] && pf "L4-b render node" PASS "$r $nm" || pf "L4-b render node" FAIL "$r: $nm"
  else pf "L4-b render node" FAIL "no /dev/dri/renderD*"; fi
  hd=
  for c in /sys/class/drm/card*-HDMI-A-*; do [[ -d $c ]] && [[ $(cat "$c/status" 2>/dev/null) == connected ]] && hd=$c; done
  [[ -n $hd ]] && pf "L4-c HDMI connected" PASS "$hd enabled=$(cat "$hd/enabled" 2>/dev/null) mode=$(head -1 "$hd/modes" 2>/dev/null)" || pf "L4-c HDMI connected" FAIL "no connected HDMI-A connector (TV off/other input? dmesg above)"
  [[ -n $hd && $(cat "$hd/enabled" 2>/dev/null) == enabled ]] && pf "L4-c HDMI enabled (modeset)" PASS "fbcon/compositor drives it" || pf "L4-c HDMI enabled (modeset)" FAIL "connector not enabled"
  [[ -c /dev/nvgpu/igpu0/ctrl && -c /dev/nvmap ]] && pf "L4-d GPU nodes" PASS "nvgpu/igpu0/ctrl nvmap" || pf "L4-d GPU nodes" FAIL "missing nvgpu/nvmap node"
  [[ -c /dev/nvhost-ctrl ]] && pf "L4-d nvhost-ctrl" PASS "legacy backend available" || pf "L4-d nvhost-ctrl" FAIL "missing (patch 0200 module not loaded?)"
  [[ -c /dev/host1x-fence ]] && pf "L4-d host1x-fence" PASS "DRM backend waiters available" || pf "L4-d host1x-fence" FAIL "missing"
  if [[ ! -d /sys/class/devfreq/17000000.gpu ]]; then pf "L4-e GPU cap" INFO "devfreq node not there yet: it appears at the first GPU open (re-checked after the CUDA run with --cuda)"
  elif xavier-gpu-cap status >/dev/null 2>&1; then pf "L4-e GPU cap" PASS "$(xavier-gpu-cap status 2>&1 | grep -E '^(min|max)_freq' | tr '\n' ' ')"
  else pf "L4-e GPU cap" FAIL "$(xavier-gpu-cap status 2>&1 | grep -E '^(devfreq|cap)' | tr '\n' ' ')"; fi
  n=$(dmesg | grep -ciE "Oops|BUG:|Call trace|RIP:|Internal error" || true)
  [[ ${n:-0} -eq 0 ]] && pf "L4-f no oops/BUG/call trace" PASS "0 lines" || pf "L4-f no oops/BUG/call trace" FAIL "$n lines"
  t=$(cat /proc/sys/kernel/tainted); pf "L4-f taint" INFO "$t (O/E from the OOT signed modules are expected)"
fi

backend_proof() { # backend_proof TAG [COMMAND PREFIX...]: strace the CUDA sanity (as that user) and report which sync node libnvrm_host1x opened
  local tag=$1 tr_ out; shift
  tr_=$OUTD/sanity-$tag.strace out=$OUTD/sanity-$tag.out
  : >"$tr_"; : >"$out"; chmod 666 "$tr_" "$out"
  sec "backend proof ($tag): strace of the CUDA sanity (which node did libnvrm_host1x open?)"
  if have xavier-cuda-env; then timeout 300 "$@" xavier-cuda-env strace -f -e trace=openat,ioctl -s 0 -o "$tr_" "$san" >"$out" 2>&1 || true
  else timeout 300 "$@" strace -f -e trace=openat,ioctl -s 0 -o "$tr_" "$san" >"$out" 2>&1 || true; fi
  tail -5 "$out"
  echo "--- opens of the sync backends:"; grep -E 'openat.*(/dev/dri/render|/dev/nvhost-ctrl|/dev/host1x-fence)' "$tr_" | sed 's/^[0-9]* *//' | sort | uniq -c | head -12 || true
  echo "--- DRM backend ioctls (strace decodes them as _IOC(dir, type, nr, size): host1x-fence 'X'=0x58 nr 0x10/0x11/0x2/0x5, DRM_TEGRA_SYNCPOINT_* 'd'=0x64 nr 0x60-0x62, DRM_IOCTL_VERSION by name):"; echo "host1x-fence: $(grep -cE 'ioctl\([0-9]+, _IOC\([^)]*, 0x58, 0x(10|11|2|5),' "$tr_" || true)  DRM_TEGRA syncpoint: $(grep -cE 'ioctl\([0-9]+, _IOC\([^)]*, 0x64, 0x6[0-2],' "$tr_" || true)  DRM_IOCTL_VERSION: $(grep -c 'DRM_IOCTL_VERSION' "$tr_" || true)"
  echo "--- NvHost backend ioctls on /dev/nvhost-ctrl (NVHOST_IOCTL_CTRL_* = 'H' 0x48 nr < 0x20; one ENOTTY of that family on a render fd is the library's probe):"; grep -cE 'ioctl\([0-9]+, _IOC\([^)]*, 0x48, 0x(1?[0-9a-f]),' "$tr_" || true
  if grep -qE 'openat.*/dev/dri/render.*= [0-9]' "$tr_"; then pf "L4-g CUDA backend ($tag)" INFO "DRM backend (render node opened)"; elif grep -qE 'openat.*/dev/nvhost-ctrl.*= [0-9]' "$tr_"; then pf "L4-g CUDA backend ($tag)" INFO "NvHost backend (/dev/nvhost-ctrl)"; else pf "L4-g CUDA backend ($tag)" INFO "no sync node opened (see $tr_)"; fi
  grep -qiE 'PASS|Result = PASS|deviceQuery|sm_72|7\.2' "$out" && pf "L4-g CUDA sanity ($tag)" PASS "see $out" || pf "L4-g CUDA sanity ($tag)" FAIL "see $out"
}
# ---- CUDA half ---------------------------------------------------------------------------------------------------------------------------------
if ((CUDA)); then
  if [[ -n $BACKEND ]]; then
    sec "CUDA with the $BACKEND backend"
    sh_ "xavier-nvrm-backend $BACKEND"
  fi
  sec "backend proof: strace of the CUDA sanity"
  san=${E3_SANITY_BIN:-}
  [[ -n $san ]] || san=$(ls -t /var/tmp/xavier-validate-cuda_sanity-* /var/tmp/e3-cuda_sanity 2>/dev/null | head -1 || true)
  if ((DRY)); then echo "(dry run: would strace ${san:-<no sanity binary>})"
  elif [[ -z $san || ! -x $san ]]; then echo "(no CUDA sanity binary: build it with e3_collect.sh --cuda first, or set E3_SANITY_BIN)"
  elif ! have strace; then echo "(strace not installed: pacman -S strace)"
  else
    mkdir -p "$OUTD"; chmod 755 "$OUTD"
    vu=${SUDO_USER:-}; if [[ -z $vu || $vu == root ]]; then vu=$(getent group video | awk -F: '{print $4}' | cut -d, -f1 || true); fi
    # root bypasses file permissions: it opens a render node even when the xavier-nvrm-backend nvhost rule made it 0600, so the proof is taken twice
    backend_proof root
    if [[ -n $vu ]] && have runuser; then backend_proof "$vu" runuser -u "$vu" --; else echo "(no unprivileged video user or no runuser: only the root proof)"; fi
  fi
  if [[ -f $E3C ]] && ((!DRY)); then
    sec "e3_collect.sh --cuda (device, vector add, SGEMM; root and video user)${BENCH:+ + llama-bench}"
    args=(--cuda); [[ -z $BENCH ]] || args+=(--bench "$BENCH"); [[ -z $LB ]] || args+=(--llama-bench "$LB")
    bash "$E3C" "${args[@]}" 2>&1 | tail -n 120 || true
  elif ((DRY)); then echo "(dry run: would run $E3C --cuda ${BENCH:+--bench $BENCH})"; else echo "($E3C not found: copy e3_collect.sh next to this script)"; fi
  if [[ $BACKEND == nvhost ]]; then sh_ "xavier-nvrm-backend drm"; fi
  sec "GPU/EMC/temperature after the CUDA runs"
  sh_ 'xavier-gpu-cap status 2>&1 | grep -E "^(cur|min|max)_freq|^cap"; cat /sys/kernel/debug/bpmp/debug/clk/emc/rate 2>&1'
  sh_ 'for z in /sys/class/thermal/thermal_zone*; do echo "$z $(cat $z/type 2>&1) $(cat $z/temp 2>&1)"; done | head -12'
  if [[ -d /sys/class/devfreq/17000000.gpu ]]; then
    if xavier-gpu-cap status >/dev/null 2>&1; then pf "L4-e GPU cap (after CUDA)" PASS "$(xavier-gpu-cap status 2>&1 | grep -E '^(min|max)_freq' | tr '\n' ' ')"
    else pf "L4-e GPU cap (after CUDA)" FAIL "$(xavier-gpu-cap status 2>&1 | grep -E '^(devfreq|cap)' | tr '\n' ' ')"; fi
  else pf "L4-e GPU cap (after CUDA)" FAIL "no devfreq node after the CUDA runs"; fi
fi

# ---- stabilization kernel (report 28): what the 6.18.63-xavier2-gpu config adds over xavier1; read-only except a netns probe and (--docker) containers -------
if ((STAB)); then
  sec "stabilization kernel checks (report 28)"
  cfgz=/proc/config.gz; miss=""
  if [[ -r $cfgz ]]; then
    for s in CONFIG_PSI=y CONFIG_TCP_CONG_BBR=m CONFIG_ZRAM_BACKEND_ZSTD=y CONFIG_NETFILTER_XTABLES_LEGACY=y CONFIG_NETFILTER_XT_TARGET_MASQUERADE=m CONFIG_NETFILTER_XT_MATCH_COMMENT=m CONFIG_IP_NF_TARGET_REJECT=m CONFIG_NFT_COMPAT=m CONFIG_BLK_DEV_THROTTLING=y CONFIG_CGROUP_NET_PRIO=y; do
      zcat "$cfgz" | grep -qx "$s" || miss+="$s "
    done
    [[ -z $miss ]] && pf "S-a config symbols" PASS "PSI, BBR, ZRAM zstd, XTABLES_LEGACY, MASQUERADE, comment, REJECT, NFT_COMPAT, BLK_DEV_THROTTLING, CGROUP_NET_PRIO" || pf "S-a config symbols" FAIL "missing: $miss"
  else pf "S-a config symbols" INFO "/proc/config.gz not readable"; fi
  [[ $KREL == *-xavier2-gpu ]] && pf "S-b release" PASS "$KREL" || pf "S-b release" FAIL "$KREL is not *-xavier2-gpu (wrong entry booted?)"
  [[ -r /proc/pressure/memory ]] && pf "S-c PSI" PASS "$(head -n1 /proc/pressure/memory)" || pf "S-c PSI" FAIL "/proc/pressure/memory missing"
  if ((DRY)); then echo "(dry run: would modprobe tcp_bbr, read zram algorithm, run iptables_probe.sh${DOCKER:+, docker_check.sh})"
  else
    if modprobe tcp_bbr 2>/dev/null && grep -qw bbr /proc/sys/net/ipv4/tcp_available_congestion_control; then pf "S-d BBR" PASS "bbr available; current $(cat /proc/sys/net/ipv4/tcp_congestion_control)"
    else pf "S-d BBR" FAIL "bbr not selectable"; fi
    if [[ -r /sys/block/zram0/comp_algorithm ]]; then grep -q '\[zstd\]' /sys/block/zram0/comp_algorithm && pf "S-e zram" PASS "zstd" || pf "S-e zram" FAIL "$(cat /sys/block/zram0/comp_algorithm)"
    else pf "S-e zram" INFO "no /dev/zram0 (zram-generator not active)"; fi
    if [[ -f $HERE/iptables_probe.sh ]]; then
      pout=$(bash "$HERE/iptables_probe.sh" 2>&1 || true); printf '%s\n' "$pout"
      grep -q ' 0 FAIL' <<<"$pout" && pf "S-f iptables-nft rules" PASS "$(tail -n1 <<<"$pout")" || pf "S-f iptables-nft rules" FAIL "$(grep -c '^FAIL' <<<"$pout") rule shapes rejected"
    else pf "S-f iptables-nft rules" INFO "iptables_probe.sh not next to this script"; fi
    if ((DOCKER)); then
      if [[ -f $HERE/docker_check.sh ]]; then
        dout=$(bash "$HERE/docker_check.sh" --expect-backend iptables 2>&1 || true); printf '%s\n' "$dout"
        grep -q ' 0 FAIL' <<<"$dout" && pf "S-g docker" PASS "$(tail -n1 <<<"$dout")" || pf "S-g docker" FAIL "$(grep '^FAIL' <<<"$dout" | head -n3 | tr '\n' ';')"
      else pf "S-g docker" INFO "docker_check.sh not next to this script"; fi
    fi
  fi
fi
sec "summary"
echo "checks: $PASSN PASS, $FAILN FAIL (INFO lines are observations). Evidence dir: $OUTD (only when --cuda ran strace)"
((FAILN == 0))
