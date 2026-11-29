#!/usr/bin/env bash
# e2_collect.sh - collect the E2 (display, network identity, EMC) evidence on the Arch key booted with arch-mainline-L2 (read only).
# Runs ON THE BOARD (Arch side, root). Owner: E2Prep. Why: one reproducible, secret-free evidence dump for the E2 report; the criteria
# are in docs/research/omarchy-port/15-e2-prep.md section 8. Complements e1_collect.sh (identity, storage, PCIe, USB, nvbootctrl: run it
# too, with --verify, for the final `nvbootctrl verify` of the rung).
#
#   ssh ... 'sudo bash -s' < e2_collect.sh > e2-state.txt                         one snapshot + the automatic checklist
#   ssh ... 'sudo bash -s -- --soak 600 30' < e2_collect.sh | tee e2-soak.txt     the snapshot, then a 10 min sampler (every 30 s)
#   env: XOS_BOARD_MAC (EXPECT_MAC), XOS_BOARD_IP (EXPECT_IP): the board's own MAC/IP, each check is skipped when unset;  EXPECT_EMC (Hz; default from /etc/xavier/emc-pin.conf)
# The soak keeps the ssh session open for SECS: use ServerAliveInterval. Missing tools are "n/a", never an error. No password, key or token is read.
set -uo pipefail

SOAK=0 INTERVAL=30
if [[ ${1:-} == --soak ]]; then
  SOAK=${2:-600}; INTERVAL=${3:-30}
  [[ $SOAK =~ ^[0-9]+$ && $INTERVAL =~ ^[0-9]+$ && $INTERVAL -ge 1 ]] || { echo "usage: --soak SECS [INTERVAL]" >&2; exit 2; }
fi
EXPECT_MAC=${EXPECT_MAC:-${XOS_BOARD_MAC:-}}
EXPECT_IP=${EXPECT_IP:-${XOS_BOARD_IP:-}}
DBG=/sys/kernel/debug
EMC_BPMP=$DBG/bpmp/debug/clk/emc

sec() { printf '\n===== %s =====\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }
sh_() { printf '$ %s\n' "$1"; bash -c "$1" 2>&1 || true; }
emc_rate() { local r; r=$(cat "$EMC_BPMP/rate" 2>/dev/null); [[ $r =~ ^[0-9]+$ ]] || r=$(awk '$1 == "emc" { print $5; exit }' $DBG/clk/clk_summary 2>/dev/null); echo "${r:-n/a}"; }
max_temp() { local m=0 t z; for z in /sys/class/thermal/thermal_zone*/temp; do t=$(cat "$z" 2>/dev/null) || continue; [[ $t =~ ^-?[0-9]+$ ]] && ((t > m)) && m=$t; done; echo "$m"; }
connected() { local s c n=0; for c in /sys/class/drm/card*-*; do s=$(cat "$c/status" 2>/dev/null); [[ $s == connected ]] && n=$((n + 1)); done; echo "$n"; }
errcount() { dmesg -l err,crit,alert,emerg 2>/dev/null | wc -l; }
warncount() { dmesg -l warn 2>/dev/null | wc -l; }

expect_emc() { # Hz expected from the pin config, "" if not pinned
  local v=""
  [[ -n ${EXPECT_EMC:-} ]] && { echo "$EXPECT_EMC"; return; }
  [[ -r /etc/xavier/emc-pin.conf ]] && v=$(sed -n 's/^EMC_PIN_MHZ=\([^ #]*\).*/\1/p' /etc/xavier/emc-pin.conf | tail -1)
  case $v in 1331) echo 1331200000 ;; 1600) echo 1600000000 ;; max) echo 2133000000 ;; "" | off) echo "" ;; *) echo "" ;; esac
}

sec "identity"
sh_ 'date -u; uname -a'
sh_ 'cat /proc/cmdline'
sh_ 'cat /proc/sys/kernel/tainted'
sh_ 'systemctl is-system-running; systemctl --failed --no-legend --no-pager'
sh_ 'uptime'

sec "modules (display, HDMI audio)"
sh_ 'lsmod | grep -E "^(Module|host1x|tegra_drm|drm|drm_kms_helper|drm_display_helper|snd_hda_tegra|snd_hda_codec_hdmi|snd_hda_codec|snd_hda_core|cec|drm_dp_aux_bus|nouveau|tegra_bpmp|tegra186_emc)" '
sh_ 'cat /sys/module/tegra_drm/initstate /sys/module/host1x/initstate 2>&1'
sh_ 'cat /sys/kernel/debug/devices_deferred 2>&1 | head -20'

sec "kernel log: display"
sh_ 'dmesg | grep -iE "host1x|tegra-drm|tegra_drm|\[drm|drm:|tegra-dc|tegradc|sor|dpaux|hdmi|vic|nvdec|fbcon|fb0|framebuffer|simpledrm|efifb|edid|hpd|cec|iommu|smmu" | head -80'
sh_ 'dmesg | grep -iE "firmware|request_firmware|Direct firmware" | head -20'
sh_ 'dmesg | grep -iE "smmu|iommu|fault|DECERR|decode error|dma" | head -30'

sec "display: DRM nodes, connectors, framebuffer"
sh_ 'ls -l /dev/dri 2>&1; ls /dev/fb* 2>&1'
sh_ 'for c in /sys/class/drm/card*-*; do echo "$c status=$(cat $c/status 2>&1) enabled=$(cat $c/enabled 2>&1) dpms=$(cat $c/dpms 2>&1) edid_bytes=$(wc -c < $c/edid 2>/dev/null)"; head -5 $c/modes 2>/dev/null | sed "s/^/    mode /"; done'
sh_ 'for f in name modes virtual_size bits_per_pixel stride; do echo "fb0/$f: $(cat /sys/class/graphics/fb0/$f 2>&1 | tr "\n" " ")"; done'
sh_ 'cat /sys/class/graphics/fbcon/cursor_blink 2>&1 | head -1; dmesg | grep -i "fbcon\|Console: switching" | head -5'
if have modetest; then sh_ 'modetest -M tegra 2>&1 | head -80'; else echo "modetest n/a (pacman -S libdrm provides it)"; fi
if have edid-decode; then sh_ 'for c in /sys/class/drm/card*-HDMI*; do [ -s $c/edid ] && edid-decode < $c/edid 2>&1 | head -40; done'; else echo "edid-decode n/a"; fi
sh_ 'for c in /sys/class/drm/card*-HDMI*; do [ -s $c/edid ] && { echo "$c edid sha256 $(sha256sum < $c/edid)"; strings $c/edid | head -4; }; done'

sec "audio"
sh_ 'cat /proc/asound/cards 2>&1'
if have aplay; then sh_ 'aplay -l 2>&1'; else echo "aplay n/a (alsa-utils)"; fi
sh_ 'for e in /proc/asound/card*/eld#*; do echo "$e"; head -12 $e; done 2>&1 | head -40'

sec "network identity"
sh_ 'ip -br link show eth0; ip -4 -br addr show eth0'
sh_ 'echo "address $(cat /sys/class/net/eth0/address) addr_assign_type $(cat /sys/class/net/eth0/addr_assign_type) (0 = permanent/hardware, 3 = set by userspace/udev, 1 = random)"'
sh_ 'dmesg | grep -iE "eth0|dwc-eth|stmmac|MAC address|ether-mac|PHY|Link is" | head -20'
sh_ 'ls -l /etc/systemd/network/10-eth0.link /etc/systemd/network/20-wired.network.d/ 2>&1'
if have networkctl; then sh_ 'networkctl status eth0 --no-pager 2>&1 | head -25'; else echo "networkctl n/a"; fi
if have udevadm; then sh_ 'udevadm info /sys/class/net/eth0 2>&1 | grep -E "ID_PATH|ID_NET_DRIVER|ID_NET_LINK_FILE|ID_NET_NAME|ID_NET_NAMING_SCHEME"'; fi
if have ethtool; then sh_ 'ethtool eth0 | grep -E "Speed|Duplex|Link detected"; ethtool -i eth0 | head -3'; else echo "ethtool n/a"; fi

sec "EMC (DRAM clock)"
sh_ 'ls /sys/kernel/debug/emc 2>&1'
sh_ 'for f in available_rates min_rate max_rate; do echo "debug/emc/$f: $(cat /sys/kernel/debug/emc/$f 2>&1)"; done'
sh_ 'for f in rate min_rate max_rate mrq_rate_locked state; do echo "bpmp emc/$f: $(cat /sys/kernel/debug/bpmp/debug/clk/emc/$f 2>&1)"; done'
sh_ 'awk "\$1 == \"emc\" || NR <= 3" /sys/kernel/debug/clk/clk_summary 2>&1 | head -5'
sh_ 'systemctl status xavier-emc-pin.service --no-pager -l 2>&1 | head -14; journalctl -b -u xavier-emc-pin.service --no-pager 2>&1 | tail -8'
sh_ '/usr/local/sbin/xavier-emc-pin status 2>&1'
sh_ 'dmesg | grep -iE "emc|tegra-mc|icc|interconnect|bpmp" | head -25'

sec "thermal, cpu"
sh_ 'for z in /sys/class/thermal/thermal_zone*; do echo "$(cat $z/type) $(cat $z/temp 2>&1)"; done'
sh_ 'nproc; cat /sys/devices/system/cpu/online'
sh_ 'for c in /sys/devices/system/cpu/cpu0 /sys/devices/system/cpu/cpu4; do echo "$(basename $c) $(cat $c/cpufreq/scaling_cur_freq 2>&1) $(cat $c/cpufreq/scaling_governor 2>&1)"; done'

sec "the two E1 findings (counts)"
sh_ 'echo "EMEM decode errors: $(dmesg | grep -c "EMEM address decode error")   (E1: 1 at 0.33 s)"; dmesg | grep "EMEM address decode"'
sh_ 'echo "mmc CQE recovery lines: $(dmesg | grep -c "running CQE recovery")   (E1: 1)"; dmesg | grep -E "CQE|mmc0" | head -8'
sh_ 'dmesg -l err,crit,alert,emerg'
sh_ 'dmesg -l warn | head -60'
sh_ 'dmesg | grep -ciE "BUG|Oops|Call trace|RIP:|WARNING:"'

sec "E2 checklist (automatic part; the HDMI picture and the ssh session are checked by the operator)"
pf() { # pf NAME PASS|FAIL|INFO DETAIL
  printf 'CHECK %-34s %-4s %s\n' "$1" "$2" "$3"
}
# the tegra DRM card is card1 when simpledrm (UEFI framebuffer) took minor 0 first and was replaced; look it up by its host1x path
tcard=$(readlink -f /dev/dri/by-path/platform-13e00000.host1x-card 2>/dev/null); trender=$(readlink -f /dev/dri/by-path/platform-13e00000.host1x-render 2>/dev/null)
[[ -n $tcard && -e $tcard ]] && pf "dri tegra card" PASS "$tcard ($(ls /dev/dri | tr '\n' ' '))" || pf "dri tegra card" FAIL "no /dev/dri/by-path/platform-13e00000.host1x-card; /dev/dri: $(ls /dev/dri 2>&1 | tr '\n' ' ')"
[[ -n $trender && -e $trender ]] && pf "dri render node" PASS "$trender" || pf "dri render node" INFO "none (not a failure for E2)"
lsmod | grep -q '^tegra_drm ' && pf "module tegra_drm" PASS "loaded" || pf "module tegra_drm" FAIL "not loaded"
lsmod | grep -q '^host1x ' && pf "module host1x" PASS "loaded" || pf "module host1x" FAIL "not loaded"
n=$(connected); ((n >= 1)) && pf "connector connected" PASS "$n connected ($(grep -l '^connected' /sys/class/drm/card*-*/status 2>/dev/null | xargs -n1 dirname 2>/dev/null | xargs -n1 basename 2>/dev/null | tr '\n' ' '))" || pf "connector connected" FAIL "no connector reports connected"
mode=$(cat /sys/class/drm/card*-HDMI*/modes 2>/dev/null | head -1); [[ -n $mode ]] && pf "HDMI mode list" PASS "first mode $mode" || pf "HDMI mode list" FAIL "no modes (EDID not read?)"
[[ -e /dev/fb0 ]] && pf "fb0 (fbcon)" PASS "$(cat /sys/class/graphics/fb0/name 2>/dev/null) $(cat /sys/class/graphics/fb0/virtual_size 2>/dev/null)" || pf "fb0 (fbcon)" FAIL "no /dev/fb0"
mac=$(cat /sys/class/net/eth0/address 2>/dev/null)
if [[ -z $EXPECT_MAC ]]; then pf "eth0 MAC" INFO "skipped: set XOS_BOARD_MAC (reads $mac)"
elif [[ $mac == "$EXPECT_MAC" ]]; then pf "eth0 MAC" PASS "$mac (addr_assign_type $(cat /sys/class/net/eth0/addr_assign_type))" ; else pf "eth0 MAC" FAIL "$mac, expected $EXPECT_MAC"; fi
if [[ -z $EXPECT_IP ]]; then pf "eth0 IPv4" INFO "skipped: set XOS_BOARD_IP ($(ip -4 -br addr show eth0 2>&1))"
elif ip -4 -br addr show eth0 2>/dev/null | grep -q " $EXPECT_IP/"; then pf "eth0 IPv4" PASS "$EXPECT_IP" ; else pf "eth0 IPv4" FAIL "$(ip -4 -br addr show eth0 2>&1), expected $EXPECT_IP"; fi
want=$(expect_emc); got=$(emc_rate)
if [[ -z $want ]]; then pf "EMC rate" INFO "reads $got Hz (no pin configured / EXPECT_EMC empty)"
elif [[ $got == "$want" ]]; then pf "EMC rate" PASS "$got Hz"; else pf "EMC rate" FAIL "reads $got Hz, expected $want"; fi
if [[ -n $want && -r $DBG/emc/min_rate ]]; then
  [[ $(cat $DBG/emc/min_rate) == "$want" && $(cat $DBG/emc/max_rate) == "$want" ]] && pf "EMC min=max=pin" PASS "$want" || pf "EMC min=max=pin" FAIL "min $(cat $DBG/emc/min_rate) max $(cat $DBG/emc/max_rate)"
fi
systemctl is-active --quiet xavier-emc-pin.service && pf "xavier-emc-pin.service" PASS "active" || pf "xavier-emc-pin.service" INFO "not active (expected only if no pin configured)"
cards=$(grep -c '\[' /proc/asound/cards 2>/dev/null); [[ ${cards:-0} -ge 1 ]] && pf "audio cards" PASS "$(grep '\[' /proc/asound/cards | tr -s ' ' | tr '\n' ';')" || pf "audio cards" FAIL "none in /proc/asound/cards"
emem=$(dmesg | grep -c "EMEM address decode error"); ((emem <= 1)) && pf "EMEM decode errors" PASS "$emem (E1: 1, stale UEFI EQOS DMA)" || pf "EMEM decode errors" FAIL "$emem occurrences: not the single stale one of E1"
cqe=$(dmesg | grep -c "running CQE recovery"); ((cqe <= 1)) && pf "CQE recovery lines" PASS "$cqe (E1: 1)" || pf "CQE recovery lines" FAIL "$cqe: recurring; look at the eMMC"
pf "dmesg err / warn lines" INFO "$(errcount) err, $(warncount) warn (compare with the E1 baseline in report 14)"
grep -qE 'modprobe.blacklist=.*(tegra_drm|host1x)' /proc/cmdline && pf "cmdline" FAIL "still blacklists the display modules (L1 label?)" || pf "cmdline" PASS "no display blacklist"

if ((SOAK > 0)); then
  sec "soak ${SOAK}s every ${INTERVAL}s (EMC rate, eth0, connectors, max temperature, new kernel err/warn lines)"
  e0=$(errcount) w0=$(warncount) r0=$(emc_rate) c0=$(connected) m0=$(cat /sys/class/net/eth0/address 2>/dev/null)
  start=$SECONDS bad=0
  echo "baseline: emc=$r0 connectors_connected=$c0 mac=$m0 err=$e0 warn=$w0"
  while ((SECONDS - start < SOAK)); do
    sleep "$INTERVAL"
    r=$(emc_rate) c=$(connected) m=$(cat /sys/class/net/eth0/address 2>/dev/null) car=$(cat /sys/class/net/eth0/carrier 2>/dev/null)
    e=$(errcount) w=$(warncount) t=$(max_temp)
    note=""
    [[ $r == "$r0" ]] || { note="$note EMC-CHANGED"; bad=1; }
    [[ $c == "$c0" ]] || { note="$note CONNECTOR-CHANGED"; bad=1; }
    [[ $m == "$m0" && $car == 1 ]] || { note="$note ETH0-CHANGED"; bad=1; }
    ((e == e0 && w == w0)) || { note="$note NEW-DMESG(err+$((e - e0)),warn+$((w - w0)))"; bad=1; }
    printf 't=%4ds emc=%s conn=%s mac=%s carrier=%s maxtemp=%s mC err=%s warn=%s%s\n' "$((SECONDS - start))" "$r" "$c" "$m" "$car" "$t" "$e" "$w" "$note"
  done
  if ((bad)); then echo "SOAK RESULT: CHANGES SEEN (flags at the end of the sample lines); last kernel err/warn lines:"; dmesg -l err,crit,alert,emerg,warn | tail -20
  else echo "SOAK RESULT: stable for ${SOAK}s"; fi
fi
sec "end"
