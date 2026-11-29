#!/usr/bin/env bash
# fixtures_func.sh - golden fixture trees and per-test mutations for tier 2 (xavier-validate --tier functional). SOURCED by run_tests.sh after fixtures.sh.
# Purpose: give every functional test a passing and a failing input without hardware. The tests reach the board only through small wrapper functions
#   (dsp_state, dkr_run, stg_bench, ...) called with xrun, and xrun answers from <root>/cmds/<key>.out in fixture mode: the golden tree holds the
#   output of a HEALTHY board (values measured on the L4 board 2026-11-12), a mutation changes exactly one answer so the test must go FAIL/WARN.
#   Defers (cleanups) are registered but not executed on a fixture tree; the runner mechanics (timeout, cleanup after a kill, flaky, gates) are tested in
#   run_tests.sh with injected tests.
# API: mk_golden_func PROFILE DIR     mk_golden + the tier 2 answers
#      mutate_func ID PROFILE DIR     breaks DIR for functional test ID; returns 3 when there is no mutation for that ID/profile
# Owner: ReplayTests.

# shellcheck disable=SC2034,SC2016  # globals shared with fixtures.sh; fixture text holds literal $ signs
FF_LAN_URL=http://lan.test/lan-200M.bin
FF_SINK=alsa_output.platform-3510000.hda.HiFi__HDMI3__sink
FF_TAB=$'\t'

# ff_tsv ID RESULT NOTE...: one sweep line
ff_line() { printf '%s\t%s\t%s\n' "$1" "$2" "$3"; }
# _ff_skey GROUP: the extra sweep flag the test passes for the group (the wrapper key includes it)
_ff_skey() { case $1 in L) printf ' --with-lock' ;; B) printf ' --with-logout' ;; esac; }
# ff_sweep GROUP IDS...: the sweep answer for a group, every id PASS except one NA (the sweep prints NA for hardware the board lacks)
ff_sweep() {
  local g=$1 out='' id n=0; shift
  for id in "$@"; do
    n=$((n + 1))
    if ((n == 2)); then out+=$(ff_line "$id" NA "no such hardware")$'\n'; else out+=$(ff_line "$id" PASS "$id ok")$'\n'; fi
  done
  fx_cmd "dsk_sweep $g$(_ff_skey "$g")" "${out%$'\n'}"
}
# ff_sweep_with GROUP LINE: append a line to the existing answer of GROUP
ff_sweep_with() {
  local g=$1 k f
  k=$(xkey dsk_sweep "$g$(_ff_skey "$g")"); f=$D/cmds/$k.out
  printf '\n%s' "$2" >>"$f"
}

g_func() {
  local m mode out='HDMI-A-1'
  # ---- BST
  fx_cmd "bst_retry_read" "slot: 0,             status: normal,        retry_count: 3,  max: 3
RETRY_COUNT_A=3"
  fx_cmd "systemctl show -p ActiveState,SubState,Result,ExecMainStatus,NRestarts nv-update-verifier.service" "ActiveState=active
SubState=exited
Result=success
ExecMainStatus=0
NRestarts=0"
  fx_cmd "systemctl show -p FinishTimestampMonotonic --value" "23012345"
  fx_cmd "bst_dmesg" "[    0.000000] Booting Linux on physical CPU 0x0000000000
[    8.040183] nvme nvme0: pci function 0000:01:00.0
[   22.400000] tegra-drm: initialized"
  fx_cmd "bst_coredumps" "No coredumps found." 1
  # ---- DSP (mainline-l4 only, but harmless elsewhere)
  fx_cmd "pgrep -x Hyprland" "1234"
  fx_cmd "dsp_edid /sys/class/drm/card1-HDMI-A-1/edid" "blocks=2 sums=ok"
  fx_cmd "dsp_modes list $out" "3840x2160@60.00Hz
4096x2160@60.00Hz
3840x2160@59.94Hz
3840x2160@30.00Hz
3840x2160@29.97Hz
2560x1440@120.00Hz
1920x1080@60.00Hz
1920x1080@60.00Hz
1920x1080@59.94Hz
1280x720@60.00Hz
1280x720@59.94Hz
1024x768@60.00Hz
$(for m in $(seq 1 30); do echo "800x600@$((m + 30)).00Hz"; done)"
  fx_cmd "dsp_wake wake" "ok"; fx_cmd "dsp_wake on" "ok"; fx_cmd "dsp_wake cleanup" "ok"
  fx_cmd "dsp_dpms_off off" "ok"
  fx_cmd "dsp_restore restore" "ok"
  fx_cmd "dsp_state now $out" "1920x1080@60.00000 dpms=1"
  fx_cmd "dsp_state restore $out" "1920x1080@60.00000 dpms=1"
  fx_cmd "dsp_state final $out" "1920x1080@60.00000 dpms=1"
  fx_cmd "dsp_state dpms-off $out" "1920x1080@60.00000 dpms=0"
  fx_cmd "dsp_state dpms-on $out" "1920x1080@60.00000 dpms=1"
  fx_cmd "dsp_shot default" "geometry=1920x1080 colors=27987 mean=0.395146 sd=0.138306"
  fx_cmd "dsp_shot after-dpms" "geometry=1920x1080 colors=27987 mean=0.395146 sd=0.138306"
  fx_cmd "dsp_cpu idle 8" "4"
  fx_cmd "dsp_cma now" "412"
  fx_cmd "cma_free start" "412"; fx_cmd "cma_free end" "405"
  for mode in 1920x1080@60 3840x2160@30 3840x2160@60 1280x720@60; do
    fx_cmd "dsp_apply $mode $out" "ok"
    fx_cmd "dsp_state apply-$mode $out" "${mode%%@*}@${mode#*@}.00000 dpms=1"
    fx_cmd "dsp_shot $mode" "geometry=${mode%%@*} colors=31000 mean=0.4 sd=0.14"
    fx_cmd "dsp_cpu $mode 5" "37"
    fx_cmd "dsp_cma before-$mode" "412"; fx_cmd "dsp_cma after-$mode" "330"; fx_cmd "dsp_cma restored-$mode" "410"
  done
  # ---- DSK / INP-01: the sweep groups
  ff_sweep S S01 S02 S03 S04 S05 S06 S07 S08 S09
  ff_sweep K K01 K02 K03 K04 K05 K06 K07 K08 K09 K10 K11 K12
  ff_sweep A A01 A02 A03 A04 A05 A06
  ff_sweep C C01 C02 C03 C04
  ff_sweep T T01 T02 T03 T04
  ff_sweep N N01 N02 N03 N04 N05
  ff_sweep OM OM01 OM02 OM03 OM08 OM09
  ff_sweep FM FM01 FM02 FM03
  ff_sweep SC SC01 SC02 SC03 SC04
  ff_sweep WR WR01 WR02 WR03
  ff_sweep L L01 L02 L03
  ff_sweep AU AU01 AU02 AU03 AU04
  ff_sweep NW NW01 NW02 NW03 NW04
  ff_sweep R R01
  ff_sweep H H01 H02 H03
  ff_sweep U U01 U02 U03
  ff_sweep B B01 B02 B03
  ff_sweep I I01 I02 I03
  # ---- DKR
  fx_cmd "dkr_info" "29.9.3|overlayfs|2|8"
  fx_cmd "dkr_unit" "active active inactive "
  fx_cmd "dkr_run --rm --label xavier-functional=1 hello-world" "Hello from Docker!
This message shows that your installation appears to be working correctly."
  fx_cmd "dkr_run -d --name xvf-web --label xavier-functional=1 -p 127.0.0.1:18089:80 busybox sh -c mkdir -p /www && echo xvf-port-ok >/www/index.html && httpd -f -p 80 -h /www" "Unable to find image 'busybox:latest' locally
0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d4e5f60718293a4b5c6d7e8f9"
  fx_cmd "dkr_curl http://127.0.0.1:18089/" "xvf-port-ok"
  fx_cmd "dkr build -t xvf-build:1 /dkr-build" "#8 naming to docker.io/library/xvf-build:1 done"
  fx_cmd "dkr_run --rm --label xavier-functional=1 xvf-build:1" "xvf-built"
  fx_cmd "dkr compose version" "Docker Compose version v5.7.0"
  fx_cmd "dkr compose -p xvf-compose -f /dkr-compose/compose.yml up -d" "Container xvf-compose-web-1 Started"
  fx_cmd "dkr compose -p xvf-compose -f /dkr-compose/compose.yml exec -T client wget -qO- http://web/" "xvf-compose-ok"
  fx_cmd "dkr_run --rm --label xavier-functional=1 busybox nslookup archlinuxarm.org" "Server:		127.0.0.11
Name:	archlinuxarm.org
Address: 50.116.36.110"
  fx_cmd "dkr_run --rm --label xavier-functional=1 busybox sh -c wget -q -T 10 -O /dev/null http://connectivitycheck.gstatic.com/generate_204 && echo xvf-egress-ok" "xvf-egress-ok"
  fx_cmd "dkr_cleanup run" ""
  fx_cmd "dkr ps -aq --filter label=xavier-functional=1" ""
  fx_cmd "dkr network ls -q --filter name=xvf-" ""
  # ---- LAN
  fx_cmd "lan_addr eth0" "2: eth0    inet 192.0.2.45/24 metric 1024 brd 192.0.2.255 scope global dynamic eth0\\       valid_lft 86000sec preferred_lft 86000sec"
  fx_cmd "lan_gateway" "default via 192.0.2.1 dev eth0 proto dhcp src 192.0.2.45 metric 1024"
  fx_cmd "lan_ping 192.0.2.1" "--- 192.0.2.1 ping statistics ---
3 packets transmitted, 3 received, 0% packet loss, time 2003ms
rtt min/avg/max/mdev = 0.723/0.882/1.167/0.201 ms"
  fx_cmd "lan_dns archlinuxarm.org" "2600:3c02::f03c:93ff:fe4b:2f67 archlinuxarm.org"
  fx_cmd "lan_resolvectl archlinuxarm.org" "archlinuxarm.org: 2600:3c02::f03c:93ff:fe4b:2f67            -- link: eth0
                  50.116.36.110                             -- link: eth0"
  fx_cmd "lan_ntp" "NTPSynchronized=yes
NTP=yes
TimeUSec=Thu 2026-11-12 22:19:01 UTC"
  fx_cmd "lan_http $FF_LAN_URL" "99250000 209715200 200"
  fx_cmd "lan_https https://archlinuxarm.org/" "200 0.567691"
  # ---- STG
  fx_cmd "stg_free_mib" "388000"
  fx_cmd "stg_bench seqw seqw" "1200.0"
  fx_cmd "stg_bench seqr seqr" "1600.0"
  fx_cmd "stg_bench randr randr" "NA (no fio: random 4k needs fio)"
  fx_cmd "stg_trim" "/: 266.6 MiB (279523328 bytes) trimmed"
  fx_cmd "stg_health" "=== START OF SMART DATA SECTION ===
SMART overall-health self-assessment test result: PASSED"
  fx_cmd "stg_smart" "critical_warning=0 temp_k=322 percent_used=0 media_errors=0 unsafe_shutdowns=90 avail_spare=100"
  fx_cmd "stg_dumpe2fs" "Filesystem features:      has_journal ext_attr resize_inode dir_index
Filesystem state:         clean
Errors behavior:          Continue"
  # ---- SND / INP-02
  fx_w '/proc/asound/card0/eld#5.0' "monitor_present		1
eld_valid		1
monitor_name		Example TV
sad_count		4"
  fx_cmd "snd_eld" "card0/eld#5.0${FF_TAB}Example TV"
  fx_cmd "snd_wpctl" "Audio
 ├─ Sinks:
 │  *   45. Built-in Audio Stereo               [vol: 0.40]
 │      59. Built-in Audio HDMI / DisplayPort 3 Output [Example TV] (Stereo) [vol: 0.40]"
  fx_cmd "snd_sinks" "Sink #175
	State: IDLE
	Name: $FF_SINK
	Description: Built-in Audio HDMI / DisplayPort 3 Output [Example TV] (Stereo)
Sink #178
	State: SUSPENDED
	Name: alsa_output.platform-sound.stereo-fallback
	Description: Built-in Audio Stereo"
  fx_cmd "snd_play tone $FF_SINK" "state=RUNNING inputs=1 rc=0 after=IDLE"
  fx_w /proc/bus/input/devices "I: Bus=0019 Vendor=0001 Product=0001 Version=0100
N: Name=\"gpio-keys\"
P: Phys=gpio-keys/input0
H: Handlers=kbd event0

I: Bus=0003 Vendor=046d Product=c31c Version=0110
N: Name=\"Logitech USB Keyboard\"
P: Phys=usb-3610000.usb-2.1/input0
H: Handlers=sysrq kbd leds event1

I: Bus=0003 Vendor=046d Product=c077 Version=0111
N: Name=\"Logitech USB Optical Mouse\"
P: Phys=usb-3610000.usb-2.2/input0
H: Handlers=mouse0 event2
"
  # ---- THM
  fx_cmd "thm_temps" "cpu-thermal=42.5 gpu-thermal=42.5 aux-thermal=42.0 "
  fx_cmd "thm_fan" "pwm=0 enable=1"
  fx_cmd "thm_burn load 20" "max_c=61.5 pwm_before=0 pwm_after=102 freq_khz=1190400"
  fx_cmd "thm_burn emc 8" "max_c=52.0 pwm_before=0 pwm_after=0 freq_khz=1190400"
  fx_cmd "thm_emc before" "1331200000"
  fx_cmd "thm_emc after" "1331200000"
  fx_cmd "thm_gpu" "peak_hz=624750000 min_hz=318750000 max_hz=675750000 cap=in effect sanity=PASS"
  fx_cmd "thm_power" "VDD_IN=19250mV/1200mA VDD_CPU_GPU_CV=19250mV/410mA VDD_SOC=19250mV/380mA "
  # ---- PKF
  fx_cmd "pkf_qk" "l4t-core: 112 total files, 0 missing files
cuda-compat-12-2: 400 total files, 0 missing files
omarchy-desktop: 30 total files, 0 missing files"
  fx_cmd "pkf_dk" "No database errors have been found!"
  fx_cmd "pkf_lock" "== summary: 1 pass, 0 fail, 2 warn, 0 skip, 0 error  (profile $P)"
  # ---- CUF
  fx_cmd "cuf_sanity" "DEVICE name=Xavier sm=7.2 sms=8
VECADD PASS
SGEMM PASS"
  fx_cmd "cuf_ext --no-stress" "== summary: 22 pass, 0 fail, 1 warn, 1 skip, 0 error  (profile $P)"
  fx_cmd "cuf_ext --only STRESS" "== summary: 1 pass, 0 fail, 0 warn, 0 skip, 0 error  (profile $P)"
}

mk_golden_func() { # PROFILE DIR
  mk_golden "$1" "$2"
  g_func
}

# ff_set CMD ANSWER [RC]: replace the answer of one command in the current tree (xkey-compatible)
ff_set() { fx_cmd "$@"; }

mutate_func() {
  local id=$1 d
  P=$2 D=$3
  PROFILE=$P; export PROFILE
  _profile_vars
  case $id in
    BST-01) ff_set "bst_retry_read" "slot: 0, status: normal, retry_count: 2,  max: 3
RETRY_COUNT_A=2" ;;
    BST-02) ff_set "systemctl show -p ActiveState,SubState,Result,ExecMainStatus,NRestarts nv-update-verifier.service" "ActiveState=failed
Result=exit-code
ExecMainStatus=1
NRestarts=0" ;;
    BST-03) ff_set "systemctl --failed --no-legend --plain" "docker.service loaded failed failed Docker Application Container Engine" ;;
    BST-04) ff_set "bst_dmesg" "[    9.0] Unable to handle kernel NULL pointer dereference at virtual address 0000000000000008" ;;
    DSP-01) _ml2 || return 3; ff_set "dsp_edid /sys/class/drm/card1-HDMI-A-1/edid" "blocks=2 sums=bad" ;;
    DSP-02) _ml2 || return 3; ff_set "dsp_state now HDMI-A-1" "3840x2160@30.00000 dpms=1" ;;
    DSP-03) _ml2 || return 3; ff_set "dsp_state apply-1920x1080@60 HDMI-A-1" "1280x720@60.00000 dpms=1" ;;
    DSP-04) _ml2 || return 3; ff_set "dsp_shot 3840x2160@30" "geometry=3840x2160 colors=1 mean=0 sd=0" ;;
    DSP-05) _ml2 || return 3; ff_set "dsp_state restore HDMI-A-1" "3840x2160@60.00000 dpms=1" ;;
    DSP-06) _ml2 || return 3; ff_set "dsp_state apply-1280x720@60 HDMI-A-1" "1920x1080@60.00000 dpms=1" ;;
    DSP-07) _ml2 || return 3; ff_set "dsp_state dpms-off HDMI-A-1" "1920x1080@60.00000 dpms=1" ;;
    DSP-08) _ml2 || return 3; ff_set "dsp_shot default" "geometry=1920x1080 colors=1 mean=0.0 sd=0.0" ;;
    DSP-09) _ml2 || return 3; ff_set "dsp_cpu idle 8" "81" ;;
    DSP-10) _ml2 || return 3; ff_set "dsp_state final HDMI-A-1" "3840x2160@30.00000 dpms=1" ;;
    DSP-11) _ml2 || return 3; ff_set "dsp_cma now" "7" ;;
    CMA-01) _ml2 || return 3; ff_set "cma_free start" "7" ;;
    CMA-02) _ml2 || return 3; ff_set "cma_free end" "150" ;;
    DSK-01) ff_sweep_with S "S06${FF_TAB}FAIL${FF_TAB}failed units: foo.service" ;;
    DSK-02) ff_sweep_with K "K03${FF_TAB}FAIL${FF_TAB}Super+Return: no terminal" ;;
    DSK-03) ff_sweep_with A "A02${FF_TAB}FAIL${FF_TAB}browser did not start" ;;
    DSK-04) ff_sweep_with T "T01${FF_TAB}FAIL${FF_TAB}theme not applied" ;;
    DSK-05) ff_sweep_with N "N02${FF_TAB}FAIL${FF_TAB}no notification layer" ;;
    DSK-06) ff_sweep_with OM "OM03${FF_TAB}FAIL${FF_TAB}menu did not open" ;;
    DSK-07) ff_sweep_with FM "FM03${FF_TAB}FAIL${FF_TAB}nautilus missing" ;;
    DSK-08) ff_sweep_with WR "WR02${FF_TAB}FAIL${FF_TAB}no reminder timer" ;;
    DSK-09) ff_sweep_with L "L02${FF_TAB}FAIL${FF_TAB}wrong password accepted" ;;
    DSK-10) ff_sweep_with NW "NW03${FF_TAB}FAIL${FF_TAB}no default route in the shell" ;;
    DSK-11) ff_sweep_with B "B02${FF_TAB}FAIL${FF_TAB}greeter crashed after logout" ;;
    DKR-01) ff_set "dkr_info" "26.1.0|overlay2|1|8" ;;
    DKR-02) ff_set "dkr_run --rm --label xavier-functional=1 hello-world" "docker: Error response from daemon: failed to create task" ;;
    DKR-03) ff_set "dkr_curl http://127.0.0.1:18089/" "" ;;
    DKR-04) ff_set "dkr build -t xvf-build:1 /dkr-build" "ERROR: failed to solve: process \"/bin/sh -c echo\" did not complete successfully" ;;
    DKR-05) ff_set "dkr compose -p xvf-compose -f /dkr-compose/compose.yml exec -T client wget -qO- http://web/" "wget: bad address 'web'" ;;
    DKR-06) ff_set "dkr_run --rm --label xavier-functional=1 busybox nslookup archlinuxarm.org" "nslookup: can't resolve 'archlinuxarm.org'" ;;
    DKR-07) ff_set "dkr_run --rm --label xavier-functional=1 busybox sh -c wget -q -T 10 -O /dev/null http://connectivitycheck.gstatic.com/generate_204 && echo xvf-egress-ok" "wget: download timed out" ;;
    DKR-08) ff_set "dkr ps -aq --filter label=xavier-functional=1" "0a1b2c3d4e5f" ;;
    LAN-01) ff_set "lan_ping 192.0.2.1" "3 packets transmitted, 0 received, 100% packet loss, time 2050ms" ;;
    LAN-02) ff_set "lan_dns archlinuxarm.org" "" 2 ;;
    LAN-03) ff_set "lan_ntp" "NTPSynchronized=no
NTP=yes" ;;
    LAN-04) ff_set "lan_http $FF_LAN_URL" "1000000 209715200 200" ;;
    LAN-05) ff_set "lan_https https://archlinuxarm.org/" "000 0.000" ;;
    STG-01) ff_set "stg_bench seqw seqw" "100.0" ;;
    STG-02) ff_set "stg_trim" "fstrim: /: FITRIM ioctl failed: Operation not supported" 1 ;;
    STG-03) ff_set "stg_smart" "critical_warning=0 temp_k=322 percent_used=0 media_errors=3 unsafe_shutdowns=90 avail_spare=100" ;;
    STG-04) ff_set "stg_dumpe2fs" "Filesystem state:         not clean
FS Error count:           2" ;;
    SND-01) _ml2 || return 3; ff_set "snd_eld" "" 1 ;;
    SND-02) _ml2 || return 3; ff_set "snd_sinks" "Sink #178
	Name: alsa_output.platform-sound.stereo-fallback
	Description: Built-in Audio Stereo" ;;
    SND-03) _ml2 || return 3; ff_set "snd_play tone $FF_SINK" "state=IDLE inputs=0 rc=0 after=IDLE" ;;
    INP-01) ff_sweep_with I "I03${FF_TAB}FAIL${FF_TAB}ydotool key never reached Hyprland" ;;
    INP-02) fx_w /proc/bus/input/devices "I: Bus=0019 Vendor=0001 Product=0001 Version=0100
N: Name=\"gpio-keys\"
P: Phys=gpio-keys/input0
H: Handlers=kbd event0
" ;;
    THM-01) ff_set "thm_temps" "cpu-thermal=95.0 gpu-thermal=44.0 " ;;
    THM-02) ff_set "thm_burn load 20" "max_c=95.5 pwm_before=0 pwm_after=255 freq_khz=1190400" ;;
    THM-03) ff_set "thm_gpu" "peak_hz=1377000000 min_hz=318750000 max_hz=675750000 cap=in effect sanity=PASS" ;;
    THM-04) ff_set "thm_emc before" "204000000" ;;
    THM-05) ff_set "thm_power" "" ;;
    PKF-01) ff_set "pkf_qk" "l4t-core: 112 total files, 3 missing files
omarchy-desktop: 30 total files, 0 missing files" ;;
    PKF-02) ff_set "pkf_dk" "error: database 'extra' is corrupt" 1 ;;
    PKF-03) ff_set "pkf_lock" "FAIL  PKG-03    differs from packages-base.lock: missing [foo]" 1 ;;
    CUF-01) ff_set "cuf_sanity" "DEVICE name=Xavier sm=7.2 sms=8
VECADD PASS
SGEMM FAIL max err 3.2" ;;
    CUF-02) ff_set "cuf_ext --no-stress" "FAIL  CUDX-05   graph replay mismatch" 1 ;;
    CUF-03) ff_set "cuf_ext --only STRESS" "cuda-extended: no memory" 2 ;;
    *) return 3 ;;
  esac
  return 0
}
