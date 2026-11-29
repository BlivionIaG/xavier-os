#!/usr/bin/env bash
# test_e4_fixture.sh - tests of the E4 tooling (report 24) on stub trees and a loop-mounted ext4 fixture; no board, no real disk.
# Why: stage_mainline_e4.sh (stage/unstage/pkgs/config/unconfig), the E4 loader (order, tegra-drm skip_engines fallback), xavier-nvrm-backend,
# apply_extlinux_label.sh --target mainline-l4 and the GPU cap must be idempotent and exactly reversible, and must leave the primary entry's files
# alone, before they run on the board.
#
#   test_e4_fixture.sh               full run (Linux, sudo for losetup/mount/mknod; touches only the /dev/loopN it creates)
#   SKIP_LOOP=1 test_e4_fixture.sh   the parts that need no mount: payloads, loader (stubs), backend helper, label script, GPU cap
#   env: E3_ART=DIR   boot + modules tarballs of the gpu kernel (default ~/xavier-build/mainline/out/6.18.63-gpu)
#        E4_ART=DIR   the display OOT tarball (default ~/xavier-build/DisplayCuda/work/out/6.18.63-gpu); the stage tests are skipped when absent
#        E3_OOT_ART=DIR   the E3 compute OOT tarball -nvhost1 (default ~/xavier-build/NvhostCtrl/out); the E3 -> E4 take-over test is skipped when absent
# Exit 0 = all checks passed. Prints one line per check.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
STAGE=$HERE/stage_mainline_e4.sh STAGE3=$HERE/stage_mainline_e3.sh LABEL=$HERE/apply_extlinux_label.sh
CAPTEST=$HERE/../../packages/l4t-r36/test/test-gpu-cap.sh
SUDO=sudo; ((EUID != 0)) || SUDO=
SKIP_LOOP=${SKIP_LOOP:-0}
ART3=${E3_ART:-$HOME/xavier-build/mainline/out/6.18.63-gpu}
ART4=${E4_ART:-$HOME/xavier-build/DisplayCuda/work/out/6.18.63-gpu}
ART5=${E5_ART:-$HOME/xavier-build/DockerKernel/work/out/6.18.63-gpu}     # the xavier2 (stabilization, L5) boot/modules/display tarballs; the L5 stage tests are skipped when absent
ART6=${E6_ART:-$HOME/xavier-build/DockerKernel/work3/out/6.18.63-gpu}    # the xavier3 boot/modules/display tarballs; the xavier3 stage tests are skipped when absent
ART3OOT=${E3_OOT_ART:-$HOME/xavier-build/NvhostCtrl/out}
KREL=6.18.63-xavier1-gpu
KREL2=6.18.63-xavier2-gpu
KREL3=6.18.63-xavier3-gpu
T=$(mktemp -d "${TMPDIR:-/tmp}/e4fixture.XXXXXX")
LOOP=
PASS=0 FAIL=0

ok() { PASS=$((PASS + 1)); printf 'ok   %s\n' "$*"; }
bad() { FAIL=$((FAIL + 1)); printf 'FAIL %s\n' "$*"; }
check() { # check DESC CMD...: passes if CMD succeeds
  local d=$1; shift
  if "$@" >"$T/last.out" 2>&1; then ok "$d"; else bad "$d"; sed 's/^/     | /' "$T/last.out" | tail -12; fi
}
check_fail() { # check_fail DESC CMD...: passes if CMD fails
  local d=$1; shift
  if "$@" >"$T/last.out" 2>&1; then bad "$d (succeeded, must fail)"; else ok "$d"; fi
}
cleanup() {
  if mountpoint -q "$T/mnt" 2>/dev/null; then $SUDO umount "$T/mnt" || true; fi
  [[ -z $LOOP ]] || $SUDO losetup -d "$LOOP" 2>/dev/null || true
  $SUDO rm -rf "$T"
}
trap cleanup EXIT

# ---------------------------------------------------------------- 1. payload syntax
payload_tests() {
  local n
  for n in loader unit conf backend rule dockerd dropin; do check "print $n" bash "$STAGE" print "$n"; done
  bash "$STAGE" print loader >"$T/loader.sh"
  bash "$STAGE" print backend >"$T/backend.sh"
  check "loader: bash -n" bash -n "$T/loader.sh"
  check "backend helper: bash -n" bash -n "$T/backend.sh"
  bash "$STAGE" print dockerd >"$T/dockerd.sh"
  check "xavier-dockerd: bash -n" bash -n "$T/dockerd.sh"
  check "stage script: bash -n" bash -n "$STAGE"
  check "e4_collect.sh: bash -n" bash -n "$HERE/e4_collect.sh"
  check "stage script: no argument prints the usage" bash -c "bash '$STAGE' 2>&1 | grep -q 'stage_mainline_e4.sh status'"
  check_fail "stage: unknown command refused" bash "$STAGE" frobnicate
  check_fail "stage: bad --compat refused" bash "$STAGE" status --compat 13.0
  check "unit: kernel gate, oneshot, ordered before the display manager" bash -c "bash '$STAGE' print unit > '$T/unit' && grep -qx 'ConditionKernelVersion=\*-gpu' '$T/unit' && grep -qx 'Type=oneshot' '$T/unit' && grep -q '^Before=.*display-manager.service' '$T/unit' && grep -qx 'ExecStart=/usr/local/sbin/xavier-gpu-load auto' '$T/unit'"
  check "gpu.conf defaults: autoload no, display yes, levels 0 1 2, devfreq_timer=delayed" bash -c "bash '$STAGE' print conf > '$T/conf' && grep -qx 'GPU_AUTOLOAD=no' '$T/conf' && grep -qx 'GPU_DISPLAY=yes' '$T/conf' && grep -qx 'GPU_DRM_LEVELS=\"0 1 2\"' '$T/conf' && grep -q 'GPU_NVGPU_ARGS=\"devfreq_timer=delayed\"' '$T/conf'"
  check "nothing in the payloads writes /etc/modprobe.d (options would hit the stock kernel)" bash -c "! bash '$STAGE' print loader | grep -q '/etc/modprobe.d/' && ! bash '$STAGE' print backend | grep -q '/etc/modprobe.d/'"
  check "no sddm drop-in in the E4 payloads (the display manager must run on *-gpu)" bash -c "! grep -q 'ConditionKernelVersion=!' '$T/unit' && ! grep -q 'nogpu' '$T/loader.sh'"
  check "the rule embedded in the backend helper is the printed rule" bash -c "bash '$STAGE' print rule > '$T/rule'; awk '/<<.EOF.\$/{f=1;next} /^EOF\$/{f=0} f' '$T/backend.sh' | cmp -s - '$T/rule'"
  check "rule: render nodes root-only, uaccess tag removed, 71- ordering documented" bash -c "grep -qF 'SUBSYSTEM==\"drm\", KERNEL==\"renderD*\", GROUP=\"root\", MODE=\"0600\", TAG-=\"uaccess\"' '$T/rule' && grep -q '71-' '$T/rule'"
  check "pins: no unset sha256 placeholders in the stage script" bash -c "! grep -n '^SHA_.*__SHA\|^  \"__SHA' '$STAGE'"
}

# ---------------------------------------------------------------- 2. loader with stubs (no kernel, no modules)
loader_tests() {
  local S=$T/stub L=$T/loader.sh D=$T/dev C=$T/gpu.conf calls=$T/calls R=$T/run
  mkdir -p "$S" "$D/nvgpu/igpu0" "$D/dri" "$R"
  printf '#!/bin/sh\n[ "$1" = "-r" ] && echo "$FAKE_KREL" || /usr/bin/uname "$@"\n' >"$S/uname"
  # modprobe stub: logs the call, fails for FAKE_FAIL (module name), and "binds" the DRM device (creates a render node) when the tegra-drm call has the
  # skip_engines level FAKE_DRM_LEVEL (a plain `modprobe -v tegra-drm` = level 0); `modprobe -r tegra-drm` removes the node again
  cat >"$S/modprobe" <<'EOS'
#!/bin/sh
echo "modprobe $*" >>"$FAKE_CALLS"
if [ "$1" = "-r" ]; then rm -f "$FAKE_DRI/renderD128"; exit 0; fi
[ "$FAKE_FAIL" = "$2" ] && exit 1
if [ "$2" = tegra-drm ]; then
  lvl=0; for a in "$@"; do case $a in skip_engines=*) lvl=${a#skip_engines=} ;; esac; done
  [ "$lvl" = "$FAKE_DRM_LEVEL" ] && : >"$FAKE_DRI/renderD128"
fi
exit 0
EOS
  printf '#!/bin/sh\nif [ "${FAKE_NOHOST1X:-0}" = 1 ]; then echo "nvgpu 1 0"; else echo "host1x 1 0"; echo "nvgpu 1 0"; fi\n' >"$S/lsmod"
  printf '#!/bin/sh\necho "[    1.0] stub dmesg tegra-drm host1x line"\n' >"$S/dmesg"
  printf '#!/bin/sh\nexit 0\n' >"$S/sleep"
  chmod +x "$S"/*
  printf 'GPU_DRM_WAIT=1\n' >"$C"
  # E [VAR=value...]: the environment of one loader run
  E() { env PATH="$S:$PATH" XAVIER_GPU_CONF="$C" XAVIER_DEVDIR="$D" XAVIER_FWPARAM="$T/fwpath" XAVIER_RUNDIR="$R" FAKE_CALLS="$calls" FAKE_DRI="$D/dri" FAKE_FAIL=none FAKE_DRM_LEVEL=0 FAKE_KREL="$KREL" "$@"; }
  : >"$calls"
  check "loader on the STOCK kernel: does nothing (primary safety)" E FAKE_KREL=5.10.216-tegra bash "$L" load
  [[ ! -s $calls ]] && ok "  no modprobe call on 5.10.216-tegra" || bad "  the loader called modprobe on the stock kernel"
  check "loader on the display kernel (-xavier1, no -gpu): does nothing" E FAKE_KREL=6.18.63-xavier1 bash "$L" load
  [[ ! -s $calls ]] && ok "  no modprobe call on 6.18.63-xavier1" || bad "  the loader called modprobe on the L1/L2 kernel"
  check "loader auto with GPU_AUTOLOAD=no: does nothing" E bash "$L" auto
  [[ ! -s $calls ]] && ok "  no modprobe call with GPU_AUTOLOAD=no" || bad "  auto loaded modules with GPU_AUTOLOAD=no"
  check_fail "loader gpu: no device nodes -> fails (30 s wait stubbed)" E bash "$L" gpu
  grep -q 'no .*nvgpu/igpu0/ctrl' "$T/last.out" && ok "  says which node is missing" || bad "  no 'missing node' message"
  check "  gpu order host1x, host1x-fence, host1x-nvhost, nvmap, nvgpu devfreq_timer=delayed" bash -c "[[ \$(tr '\n' '|' <'$calls') == 'modprobe -v host1x|modprobe -v host1x-fence|modprobe -v host1x-nvhost|modprobe -v nvmap|modprobe -v nvgpu devfreq_timer=delayed|' ]]"
  $SUDO mknod -m 666 "$D/nvmap" c 1 3; $SUDO mknod -m 666 "$D/nvgpu/igpu0/ctrl" c 1 3; $SUDO mknod -m 666 "$D/nvhost-ctrl" c 1 3
  : >"$calls"
  check "loader load, tegra-drm binds at level 0" E bash "$L" load
  grep -q 'GPU stack loaded' "$T/last.out" && ok "  prints GPU stack loaded" || bad "  no success line"
  grep -q 'tegra-drm up with skip_engines=0' "$T/last.out" && ok "  tegra-drm up at level 0" || bad "  no 'tegra-drm up' line"
  check "  full order: GPU stack, tegra_wmark, tegra-drm (no parameter at level 0)" bash -c "[[ \$(tr '\n' '|' <'$calls') == 'modprobe -v host1x|modprobe -v host1x-fence|modprobe -v host1x-nvhost|modprobe -v nvmap|modprobe -v nvgpu devfreq_timer=delayed|modprobe -v tegra_wmark|modprobe -v tegra-drm|' ]]"
  [[ $(cat "$T/fwpath" 2>/dev/null) == /usr/lib/firmware ]] && ok "  firmware_class.path set to /usr/lib/firmware before the modules (report 22)" || bad "  firmware_class.path not written"
  [[ $(cat "$R/tegra-drm-level" 2>/dev/null) == 0 ]] && ok "  run state tegra-drm-level = 0" || bad "  tegra-drm-level not recorded"
  rm -f "$D/dri/renderD128" "$R/tegra-drm-level"
  : >"$calls"
  if E FAKE_DRM_LEVEL=1 bash "$L" display >"$T/disp.out" 2>&1; then ok "loader: level 0 never binds, level 1 does -> unload, retry with skip_engines=1"; else bad "loader: level 1 run failed"; tail -8 "$T/disp.out"; fi
  check "  sequence: tegra_wmark, tegra-drm, -r tegra-drm, tegra-drm skip_engines=1" bash -c "[[ \$(tr '\n' '|' <'$calls') == 'modprobe -v tegra_wmark|modprobe -v tegra-drm|modprobe -r tegra-drm|modprobe -v tegra-drm skip_engines=1|' ]]"
  [[ $(cat "$R/tegra-drm-level" 2>/dev/null) == 1 ]] && ok "  run state tegra-drm-level = 1" || bad "  level 1 not recorded"
  grep -q 'stub dmesg' "$T/disp.out" && ok "  the failing level's dmesg excerpt is printed" || bad "  no dmesg excerpt after the failed level"
  rm -f "$D/dri/renderD128" "$R/tegra-drm-level"; : >"$calls"
  check "loader: level 2 binds" E FAKE_DRM_LEVEL=2 bash "$L" display
  check "  sequence ends with tegra-drm skip_engines=2" bash -c "tail -1 '$calls' | grep -qx 'modprobe -v tegra-drm skip_engines=2'"
  rm -f "$D/dri/renderD128" "$R/tegra-drm-level"; : >"$calls"
  E FAKE_DRM_LEVEL=none bash "$L" display >"$T/last.out" 2>&1 && rc=0 || rc=$?
  [[ $rc == 3 ]] && ok "loader: no level binds -> exit 3" || bad "loader: no level bound but exit was $rc"
  grep -q 'CUDA keeps working through /dev/nvhost-ctrl' "$T/last.out" && ok "  says CUDA keeps working" || bad "  no CUDA-keeps-working message"
  [[ $(grep -c '^modprobe -v tegra-drm' "$calls") == 3 && $(grep -c '^modprobe -r tegra-drm' "$calls") == 3 ]] && ok "  three attempts, each unloaded again" || bad "  attempts/unloads differ: $(tr '\n' '|' <"$calls")"
  [[ ! -e $D/dri/renderD128 ]] && ok "  no stale render node" || bad "  render node left behind"
  printf 'GPU_DRM_WAIT=1\nGPU_DRM_LEVELS="2"\n' >"$C"; : >"$calls"
  check "loader honours GPU_DRM_LEVELS=\"2\"" E FAKE_DRM_LEVEL=2 bash "$L" display
  [[ $(grep -c '^modprobe -v tegra-drm' "$calls") == 1 ]] && ok "  exactly one tegra-drm attempt" || bad "  GPU_DRM_LEVELS ignored"
  rm -f "$D/dri/renderD128"
  printf 'GPU_DRM_WAIT=1\nGPU_TEGRA_DRM_ARGS="modeset=1"\n' >"$C"; : >"$calls"
  check "loader passes GPU_TEGRA_DRM_ARGS" E bash "$L" display
  grep -q 'modprobe -v tegra-drm modeset=1' "$calls" && ok "  tegra-drm modeset=1" || bad "  GPU_TEGRA_DRM_ARGS not passed"
  rm -f "$D/dri/renderD128"
  printf 'GPU_AUTOLOAD=yes\nGPU_DISPLAY=no\nGPU_DRM_WAIT=1\n' >"$C"; : >"$calls"
  check "loader auto with GPU_AUTOLOAD=yes GPU_DISPLAY=no: GPU stack only" E bash "$L" auto
  ! grep -q 'tegra' "$calls" && ok "  tegra_wmark/tegra-drm not touched with GPU_DISPLAY=no" || bad "  display modules loaded with GPU_DISPLAY=no"
  printf 'GPU_AUTOLOAD=yes\nGPU_DRM_WAIT=1\n' >"$C"; : >"$calls"
  check "loader auto with GPU_AUTOLOAD=yes: GPU stack + display" E bash "$L" auto
  grep -q 'modprobe -v tegra-drm' "$calls" && ok "  tegra-drm loaded" || bad "  auto did not load tegra-drm"
  rm -f "$D/dri/renderD128"; : >"$calls"
  check_fail "loader stops at the first failing modprobe (nvmap)" E FAKE_FAIL=nvmap bash "$L" gpu
  ! grep -q nvgpu "$calls" && ok "  nvgpu was not tried after nvmap failed" || bad "  nvgpu loaded after a failure"
  : >"$calls"
  check_fail "loader: tegra_wmark failing stops before tegra-drm" E FAKE_FAIL=tegra_wmark bash "$L" display
  ! grep -q 'modprobe -v tegra-drm' "$calls" && ok "  tegra-drm not tried without its governor" || bad "  tegra-drm tried without tegra_wmark"
  : >"$calls"
  E FAKE_NOHOST1X=1 bash "$L" display >"$T/last.out" 2>&1 && rc=0 || rc=$?
  [[ $rc == 1 && ! -s $calls ]] && ok "loader display without host1x loaded: refuses (exit 1), no modprobe" || bad "loader display without host1x: exit $rc, calls $(cat "$calls")"
  check "loader status runs" E bash "$L" status
}

# ---------------------------------------------------------------- 3. xavier-nvrm-backend with a fixture /etc/udev and /dev
backend_tests() {
  local B=$T/backend.sh U=$T/udev DV=$T/bdev rule
  mkdir -p "$U" "$DV/dri"
  : >"$DV/dri/renderD128"; : >"$DV/nvhost-ctrl"; : >"$DV/host1x-fence"
  rule=$U/71-xavier-nvrm-backend.rules
  bk() { env XAVIER_UDEV_DIR="$U" XAVIER_DEVDIR="$DV" XAVIER_NO_UDEVADM=1 "$@"; }
  check "status without the rule" bk bash "$B" status
  grep -q 'rule        : absent' "$T/last.out" && ok "  rule absent -> drm backend text" || bad "  status does not say the rule is absent"
  grep -q 'would pick the drm backend' "$T/last.out" && ok "  an openable render node -> DRM backend" || bad "  status does not predict the drm backend"
  check "nvhost needs root" bash -c "[[ \$EUID -eq 0 ]] || ! env XAVIER_UDEV_DIR='$U' XAVIER_NO_UDEVADM=1 bash '$B' nvhost"
  [[ ! -e $rule ]] && ok "  nothing written by a non-root nvhost" || { bad "  rule written without root"; rm -f "$rule"; }
  check "nvhost (as root)" $SUDO env XAVIER_UDEV_DIR="$U" XAVIER_DEVDIR="$DV" XAVIER_NO_UDEVADM=1 bash "$B" nvhost
  bash "$STAGE" print rule | cmp -s - "$rule" && ok "  rule file = the printed rule" || bad "  rule file differs from the printed rule"
  grep -q 'rule        : present' "$T/last.out" && ok "  status after nvhost says present" || bad "  status after nvhost does not say present"
  check "nvhost again: same file" $SUDO env XAVIER_UDEV_DIR="$U" XAVIER_DEVDIR="$DV" XAVIER_NO_UDEVADM=1 bash "$B" nvhost
  bash "$STAGE" print rule | cmp -s - "$rule" && ok "  idempotent" || bad "  second nvhost changed the rule"
  check "drm (as root)" $SUDO env XAVIER_UDEV_DIR="$U" XAVIER_DEVDIR="$DV" XAVIER_NO_UDEVADM=1 bash "$B" drm
  [[ ! -e $rule ]] && ok "  rule removed" || bad "  rule still there after drm"
  check "drm again: nothing to remove, no error" $SUDO env XAVIER_UDEV_DIR="$U" XAVIER_DEVDIR="$DV" XAVIER_NO_UDEVADM=1 bash "$B" drm
  if ((EUID != 0)); then
    chmod 000 "$DV/dri/renderD128"
    bk bash "$B" status >"$T/last.out" 2>&1; grep -q 'would pick the nvhost backend' "$T/last.out" && ok "  an unopenable render node -> NvHost backend" || bad "  status does not predict nvhost for a 000 node"
    chmod 644 "$DV/dri/renderD128"
  fi
  rm -f "$DV/dri/renderD128"
  bk bash "$B" status >"$T/last.out" 2>&1; grep -q 'would pick the nvhost backend' "$T/last.out" && ok "  no render node -> NvHost backend" || bad "  status does not predict nvhost without a node"
  check_fail "unknown argument refused" bk bash "$B" frobnicate
}

# ---------------------------------------------------------------- 4. extlinux label mainline-l4 on a fixture file
label_tests() {
  local X=$T/extlinux.conf K=$T/kdir stock cur l123 l1234 b P U
  P=$(cat /proc/sys/kernel/random/uuid) U=$(cat /proc/sys/kernel/random/uuid)
  mkdir -p "$K"
  cat >"$X" <<'EOF'
TIMEOUT 30
DEFAULT primary

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      APPEND ${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200 console=tty0 fbcon=map:0 net.ifnames=0 video=efifb:off
EOF
  stock=$(sha256sum <"$X")
  local L=($SUDO env EXTLINUX="$X" bash "$LABEL")
  { printf 'MZ'; head -c 54 /dev/zero; printf 'ARM\x64'; head -c 100 /dev/zero; } >"$K/Image-6.18.63-xavier1"
  { printf 'MZ'; head -c 54 /dev/zero; printf 'ARM\x64'; head -c 100 /dev/zero; } >"$K/Image-6.18.63-xavier1-gpu"
  local filecheck=0
  if command -v dtc >/dev/null 2>&1; then
    printf '/dts-v1/; / { };\n' | dtc -q -I dts -O dtb -p 65536 -o "$K/tegra194-p2972-0000.dtb"
    filecheck=1
  fi
  check "add arch-usb" "${L[@]}" add --partuuid "$U" --no-device-check --extlinux "$X"
  check "add mainline-l1" "${L[@]}" add --target mainline-l1 --partuuid "$U" --no-device-check --extlinux "$X"
  check "add mainline-l2" "${L[@]}" add --target mainline-l2 --partuuid "$U" --no-device-check --extlinux "$X"
  check "add mainline-l3" "${L[@]}" add --target mainline-l3 --partuuid "$P" --no-device-check --extlinux "$X"
  l123=$(cat "$X")
  if ((filecheck)); then
    check "add mainline-l4 (file checks on, default krel 6.18.63-xavier1-gpu)" "${L[@]}" add --target mainline-l4 --partuuid "$P" --no-device-check --kdir "$K"
    $SUDO env EXTLINUX="$X" bash "$LABEL" remove --target mainline-l4 >/dev/null
    mv "$K/Image-$KREL" "$K/x.img"
    check_fail "add mainline-l4 without the gpu Image is refused (file check)" "${L[@]}" add --target mainline-l4 --partuuid "$P" --no-device-check --kdir "$K"
    mv "$K/x.img" "$K/Image-$KREL"
  fi
  check "add mainline-l4 (--extlinux, no file checks)" "${L[@]}" add --target mainline-l4 --partuuid "$P" --no-device-check --extlinux "$X"
  l1234=$(cat "$X")
  [[ $l1234 == "$l123"* ]] && ok "L1/L2/L3 blocks byte-identical (prefix of the file) after adding L4" || bad "adding L4 changed the L1/L2/L3 part of the file"
  check "menu is 0 primary, 1 arch-usb, 2 L1, 3 L2, 4 L3, 5 L4" bash -c "bash '$LABEL' status --extlinux '$X' | grep -Fx -e '  0 = primary  [DEFAULT]' -e '  1 = arch-usb' -e '  2 = arch-mainline-L1' -e '  3 = arch-mainline-L2' -e '  4 = arch-mainline-L3' -e '  5 = arch-mainline-L4' | wc -l | grep -qx 6"
  check "DEFAULT/TIMEOUT unchanged" bash -c "grep -qx 'DEFAULT primary' '$X' && grep -qx 'TIMEOUT 30' '$X'"
  b=$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} f{print} /END xavier-arch-mainline-L4/{exit}' "$X")
  check "L4 cmdline: NVMe PARTUUID, blacklist incl. tegra_drm, cma=512M, firmware path, no initrd, console=ttyTCU0 last console" bash -c "
    l=\$(printf '%s\n' '$b' | grep 'APPEND')
    [[ \$l == *root=PARTUUID=$P* && \$l == *efi=noruntime* && \$l == *'console=tty0 console=ttyTCU0,115200n8'* && \$l == *firmware_class.path=/usr/lib/firmware* && \$l == *cma=512M* && \$l == *modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv,tegra_drm* ]] &&
    [[ \$l != *panic=* && \$l != *initrd* && '$b' != *INITRD* ]]"
  check "L4 label: MENU, LINUX, FDT of the gpu kernel (same files as L3)" bash -c "
    [[ '$b' == *'MENU LABEL Arch Linux ARM (NVMe, mainline 6.18.63-xavier1-gpu, E4 display+GPU)'* && '$b' == *'LINUX /boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu'* && '$b' == *'FDT /boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb'* ]]"
  check "L3 cmdline unchanged (byte-identical L3 block)" bash -c "awk '/BEGIN xavier-arch-mainline-L3/{f=1} f{print} /END xavier-arch-mainline-L3/{exit}' '$X' | grep -q 'modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv\$'"
  check "add L4 again: no change" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4 --partuuid '$P' --no-device-check --extlinux '$X' | grep -q 'no change'"
  [[ $(cat "$X") == "$l1234" ]] && ok "  file byte-identical after the second add" || bad "  file changed on the second add"
  check "render mainline-l4 prints the block (read only)" bash -c "bash '$LABEL' render --target mainline-l4 --partuuid '$P' --extlinux '$X' | grep -q 'LABEL arch-mainline-L4'"
  check "remove L4 leaves L1, L2, L3 and arch-usb (file = state before L4)" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l4 >/dev/null && ! grep -q 'arch-mainline-L4' '$X' && [[ \$(cat '$X') == '$l123' ]]"
  check "remove L3, L2, L1, usb gives back the stock file" bash -c "for t in mainline-l3 mainline-l2 mainline-l1; do $SUDO env EXTLINUX='$X' bash '$LABEL' remove --target \$t >/dev/null; done; $SUDO env EXTLINUX='$X' bash '$LABEL' remove >/dev/null && [[ \$(sha256sum <'$X') == '$stock' ]]"
  check "L4 alone on the stock file (menu digit 1), then remove: stock file restored" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4 --partuuid '$P' --no-device-check --extlinux '$X' >/dev/null && bash '$LABEL' status --extlinux '$X' | grep -Fqx '  1 = arch-mainline-L4' && $SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l4 >/dev/null && [[ \$(sha256sum <'$X') == '$stock' ]]"
  check "L4 --extra-args appends one change" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4 --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'panic=30' >/dev/null && grep -q 'tegra_drm panic=30' '$X'"
  $SUDO env EXTLINUX="$X" bash "$LABEL" remove --target mainline-l4 >/dev/null
  check "L4 --kdir/--krel defaults on --extlinux (no file checks)" bash -c "bash '$LABEL' render --target mainline-l4 --partuuid '$P' --extlinux '$X' | grep -q 'LINUX /boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu'"
  # ---- L5 (report 28): TEST entry for the xavier2 kernel, added after L4, L4 untouched, removing it is the whole rollback
  check "L5 test: add L4 (with the board's extra arg), then L5 last" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4 --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'video=DP-9:e' >/dev/null && $SUDO env EXTLINUX='$X' bash '$LABEL' status --extlinux '$X' >/dev/null"
  l4only=$(cat "$X")
  check "add mainline-l5" "${L[@]}" add --target mainline-l5 --partuuid "$P" --no-device-check --extlinux "$X" --extra-args 'video=DP-9:e'
  [[ $(cat "$X") == "$l4only"* ]] && ok "  L4 block and everything before it byte-identical after adding L5" || bad "  adding L5 changed the file before its own block"
  check "L5 is the LAST menu entry (digit 2 after primary=0, L4=1); DEFAULT/TIMEOUT unchanged" bash -c "bash '$LABEL' status --extlinux '$X' | grep -Fx -e '  1 = arch-mainline-L4' -e '  2 = arch-mainline-L5' | wc -l | grep -qx 2 && grep -qx 'DEFAULT primary' '$X' && grep -qx 'TIMEOUT 30' '$X'"
  b4=$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} f{print} /END xavier-arch-mainline-L4/{exit}' "$X")
  b5=$(awk '/BEGIN xavier-arch-mainline-L5/{f=1} f{print} /END xavier-arch-mainline-L5/{exit}' "$X")
  check "L5 label: MENU, LINUX, FDT point into the xavier2 directory only" bash -c "
    [[ '$b5' == *'MENU LABEL Arch Linux ARM (NVMe, mainline 6.18.63-xavier2-gpu, L5 test)'* && '$b5' == *'LINUX /boot/omarchy/mainline-6.18.63-xavier2-gpu/Image-6.18.63-xavier2-gpu'* && '$b5' == *'FDT /boot/omarchy/mainline-6.18.63-xavier2-gpu/tegra194-p2972-0000.dtb'* && '$b5' != *mainline-6.18.63-gpu* && '$b5' != *xavier1* ]]"
  check "L5 APPEND is byte-identical to L4's (same cmdline, only the kernel differs)" bash -c "[[ \$(printf '%s\n' '$b5' | grep APPEND) == \$(printf '%s\n' '$b4' | grep APPEND) ]]"
  check "L5 cmdline holds back the GPU stack and tegra_drm, has cma=512M and no initrd" bash -c "l=\$(printf '%s\n' '$b5' | grep APPEND); [[ \$l == *modprobe.blacklist=*nvgpu*tegra_drm* && \$l == *cma=512M* && \$l == *video=DP-9:e* && '$b5' != *INITRD* ]]"
  check "add L5 again: no change" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l5 --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'video=DP-9:e' | grep -q 'no change'"
  check "remove L5: the file is exactly the L4-only state (rollback)" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l5 >/dev/null && [[ \$(cat '$X') == '$l4only' ]]"
  $SUDO env EXTLINUX="$X" bash "$LABEL" remove --target mainline-l4 >/dev/null
  check "L4 and L5 removed: stock file restored" bash -c "[[ \$(sha256sum <'$X') == '$stock' ]]"

  # ---- promotion (report 30): the xavier2 kernel becomes arch-mainline-L4 IN PLACE (DEFAULT stays L4), xavier1 stays as arch-mainline-L4-prev for rollback
  local K1=/boot/omarchy/mainline-6.18.63-gpu K2=/boot/omarchy/mainline-6.18.63-xavier2-gpu
  lab() { local c=$1; shift; $SUDO env EXTLINUX="$X" bash "$LABEL" "$c" --partuuid "$P" --no-device-check --extlinux "$X" "$@"; }
  lab add --target mainline-l4 --extra-args 'video=DP-9:e' >/dev/null
  $SUDO sed -i 's/^DEFAULT .*/DEFAULT arch-mainline-L4/' "$X"
  local pre; pre=$(cat "$X")
  check "promote: rewrite the L4 block in place to xavier2 (it is the DEFAULT label's own block)" lab add --target mainline-l4 --kdir "$K2" --krel 6.18.63-xavier2-gpu --extra-args 'video=DP-9:e'
  local post; post=$(cat "$X")
  check "  DEFAULT and TIMEOUT unchanged; L4 block points at the xavier2 directory only" bash -c "grep -qx 'DEFAULT arch-mainline-L4' '$X' && grep -qx 'TIMEOUT 30' '$X' && b=\$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} f{print} /END xavier-arch-mainline-L4/{exit}' '$X') && [[ \$b == *'LINUX $K2/Image-6.18.63-xavier2-gpu'* && \$b == *'FDT $K2/tegra194-p2972-0000.dtb'* && \$b != *mainline-6.18.63-gpu* ]]"
  check "  everything outside the L4 block is byte-identical" bash -c "[[ \$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} !f{print} /END xavier-arch-mainline-L4/{f=0}' <<<'$pre') == \$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} !f{print} /END xavier-arch-mainline-L4/{f=0}' '$X') ]]"
  check "  the APPEND line is unchanged (same cmdline, only the kernel differs)" bash -c "[[ \$(grep APPEND <<<'$pre' | tail -1) == \$(grep APPEND '$X' | tail -1) ]]"
  check "add L4-prev (xavier1 files) after the promoted L4" lab add --target mainline-l4-prev --extra-args 'video=DP-9:e'
  check "  L4-prev: own label and markers, xavier1 directory, DEFAULT still L4, LAST menu entry" bash -c "p=\$(awk '/BEGIN xavier-arch-mainline-prev-L4/{f=1} f{print} /END xavier-arch-mainline-prev-L4/{exit}' '$X') && [[ \$p == *'LABEL arch-mainline-L4-prev'* && \$p == *'LINUX $K1/Image-6.18.63-xavier1-gpu'* && \$p == *'FDT $K1/tegra194-p2972-0000.dtb'* ]] && grep -qx 'DEFAULT arch-mainline-L4' '$X' && bash '$LABEL' status --extlinux '$X' | grep -Fx -e '  1 = arch-mainline-L4  [DEFAULT]' -e '  2 = arch-mainline-L4-prev' | wc -l | grep -qx 2"
  check "  L4-prev APPEND identical to the promoted L4's" bash -c "[[ \$(awk '/BEGIN xavier-arch-mainline-prev-L4/{f=1} f{print} /END xavier-arch-mainline-prev-L4/{exit}' '$X' | grep APPEND) == \$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} f{print} /END xavier-arch-mainline-L4/{exit}' '$X' | grep APPEND) ]]"
  check "  add L4-prev again: no change" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4-prev --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'video=DP-9:e' | grep -q 'no change'"
  check "  status of the promoted L4 verifies (xavier2 files named in the block)" bash -c "bash '$LABEL' status --target mainline-l4 --kdir '$K2' --krel 6.18.63-xavier2-gpu --partuuid '$P' --extlinux '$X' >/dev/null"
  check "remove L4-prev: the promoted state is exactly back" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l4-prev >/dev/null && [[ \$(cat '$X') == '$post' ]]"
  check "rollback by rewriting L4 back to xavier1: the file is byte-identical to the pre-promotion state" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4 --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'video=DP-9:e' >/dev/null && [[ \$(cat '$X') == '$pre' ]]"

  # ---- second promotion (xavier3 into L4, xavier2 moves to L4-prev, xavier1 leaves the menu; its files stay on disk): both blocks rewritten IN PLACE
  local K3=/boot/omarchy/mainline-6.18.63-xavier3-gpu
  lab add --target mainline-l4 --kdir "$K2" --krel 6.18.63-xavier2-gpu --extra-args 'video=DP-9:e' >/dev/null
  lab add --target mainline-l4-prev --extra-args 'video=DP-9:e' >/dev/null
  local s2; s2=$(cat "$X")
  check "promote 2: L4 block to xavier3" lab add --target mainline-l4 --kdir "$K3" --krel 6.18.63-xavier3-gpu --extra-args 'video=DP-9:e'
  check "promote 2: L4-prev block to xavier2 (rewritten in place)" lab add --target mainline-l4-prev --kdir "$K2" --krel 6.18.63-xavier2-gpu --extra-args 'video=DP-9:e'
  check "  L4 = xavier3, L4-prev = xavier2, no xavier1 path left, DEFAULT and TIMEOUT untouched, order L4 then L4-prev" bash -c "l4=\$(awk '/BEGIN xavier-arch-mainline-L4/{f=1} f{print} /END xavier-arch-mainline-L4/{exit}' '$X'); pv=\$(awk '/BEGIN xavier-arch-mainline-prev-L4/{f=1} f{print} /END xavier-arch-mainline-prev-L4/{exit}' '$X'); [[ \$l4 == *'LINUX $K3/Image-6.18.63-xavier3-gpu'* && \$pv == *'LINUX $K2/Image-6.18.63-xavier2-gpu'* && \$pv == *'FDT $K2/tegra194-p2972-0000.dtb'* ]] && ! grep -q 'mainline-6.18.63-gpu' '$X' && grep -qx 'DEFAULT arch-mainline-L4' '$X' && grep -qx 'TIMEOUT 30' '$X' && bash '$LABEL' status --extlinux '$X' | grep -Fx -e '  1 = arch-mainline-L4  [DEFAULT]' -e '  2 = arch-mainline-L4-prev' | wc -l | grep -qx 2"
  check "  status of the promoted L4 (xavier3) and of L4-prev (xavier2) verify" bash -c "bash '$LABEL' status --target mainline-l4 --kdir '$K3' --krel 6.18.63-xavier3-gpu --partuuid '$P' --extlinux '$X' >/dev/null && bash '$LABEL' status --target mainline-l4-prev --kdir '$K2' --krel 6.18.63-xavier2-gpu --partuuid '$P' --extlinux '$X' >/dev/null"
  check "rollback of promotion 2 (prev back to xavier1, L4 back to xavier2): byte-identical to the state before it" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4-prev --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'video=DP-9:e' >/dev/null && $SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l4 --kdir '$K2' --krel 6.18.63-xavier2-gpu --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'video=DP-9:e' >/dev/null && [[ \$(cat '$X') == '$s2' ]]"
  lab remove --target mainline-l4-prev >/dev/null
  lab add --target mainline-l4 --extra-args 'video=DP-9:e' >/dev/null
  lab remove --target mainline-l4 >/dev/null; $SUDO sed -i 's/^DEFAULT .*/DEFAULT primary/' "$X"
  check "promotion tests cleaned up: stock file restored" bash -c "[[ \$(sha256sum <'$X') == '$stock' ]]"
  check_fail "unknown target mainline-l9 refused" bash "$LABEL" render --target mainline-l9 --partuuid "$P" --extlinux "$X"
}

# ---------------------------------------------------------------- 4b. xavier-dockerd with stub modinfo / sysctl / dockerd (report 27)
dockerd_tests() {
  local D=$T/dockerd.sh BIN=$T/dbin out
  mkdir -p "$BIN"
  printf '#!/bin/sh\nfor m in "$@"; do case " $FAKE_MODS " in *" $m "*) ;; *) exit 1 ;; esac; done\nexit 0\n' >"$BIN/modinfo"
  printf '#!/bin/sh\necho "sysctl $*" >>"$FAKE_LOG"\n' >"$BIN/sysctl"
  printf '#!/bin/sh\necho "dockerd $*" >>"$FAKE_LOG"\n' >"$BIN/dockerd"
  chmod 755 "$BIN"/*
  dk() { env PATH="$BIN:$PATH" FAKE_LOG="$T/dk.log" XAVIER_DOCKERD="$BIN/dockerd" "$@"; }
  local NFT="nf_tables nft_nat nft_masq nft_ct"
  : >"$T/dk.log"; FAKE_MODS="$NFT" dk bash "$D" >/dev/null 2>&1
  grep -qx 'dockerd -H fd:// --containerd=/run/containerd/containerd.sock --firewall-backend=nftables' "$T/dk.log" && ok "dockerd: nft kernel without xt_MASQUERADE -> nftables backend, packaged arguments kept" || { bad "dockerd: nft kernel did not get the nftables backend"; cat "$T/dk.log"; }
  grep -qx 'sysctl -qw net.ipv4.ip_forward=1' "$T/dk.log" && ok "  IPv4 forwarding switched on" || bad "  no ip_forward sysctl"
  : >"$T/dk.log"; FAKE_MODS="$NFT xt_MASQUERADE" dk bash "$D" >/dev/null 2>&1
  grep -qx 'dockerd -H fd:// --containerd=/run/containerd/containerd.sock' "$T/dk.log" && ! grep -q sysctl "$T/dk.log" && ok "dockerd: kernel with xt_MASQUERADE keeps the default backend, no sysctl" || { bad "dockerd: xt_MASQUERADE kernel changed"; cat "$T/dk.log"; }
  : >"$T/dk.log"; FAKE_MODS="" dk bash "$D" >/dev/null 2>&1
  grep -qx 'dockerd -H fd:// --containerd=/run/containerd/containerd.sock' "$T/dk.log" && ok "dockerd: no netfilter modules at all -> default arguments" || { bad "dockerd: bare kernel changed"; cat "$T/dk.log"; }
  : >"$T/dk.log"; FAKE_MODS="nf_tables nft_nat" dk bash "$D" >/dev/null 2>&1
  ! grep -q 'firewall-backend' "$T/dk.log" && ok "dockerd: partial nft set (no nft_masq/nft_ct) is not enough for the nftables backend" || bad "dockerd: partial nft set selected nftables"
  : >"$T/dk.log"; FAKE_MODS="$NFT" XAVIER_DOCKER_FIREWALL=iptables dk bash "$D" >/dev/null 2>&1
  ! grep -q 'firewall-backend' "$T/dk.log" && ok "dockerd: XAVIER_DOCKER_FIREWALL=iptables forces the default backend" || bad "dockerd: override iptables ignored"
  : >"$T/dk.log"; FAKE_MODS="" XAVIER_DOCKER_FIREWALL=nftables dk bash "$D" >/dev/null 2>&1
  grep -q 'firewall-backend=nftables' "$T/dk.log" && ok "dockerd: XAVIER_DOCKER_FIREWALL=nftables forces nftables" || bad "dockerd: override nftables ignored"
  : >"$T/dk.log"; FAKE_MODS="$NFT" dk bash "$D" --debug --log-level=warn >/dev/null 2>&1
  grep -q -- '--firewall-backend=nftables --debug --log-level=warn$' "$T/dk.log" && ok "dockerd: extra arguments are passed through" || { bad "dockerd: extra arguments lost"; cat "$T/dk.log"; }
  out=$(FAKE_MODS="$NFT" XAVIER_DOCKER_FIREWALL=bogus dk bash "$D" 2>&1) && bad "dockerd: bogus XAVIER_DOCKER_FIREWALL accepted" || { [[ $out == *'expected auto|iptables|nftables'* ]] && ok "dockerd: bogus XAVIER_DOCKER_FIREWALL refused (exit 2)" || bad "dockerd: bogus value gave a wrong message: $out"; }
  bash "$STAGE" print dropin >"$T/dropin.conf"
  check "docker drop-in: clears and replaces ExecStart with the launcher, nothing else" bash -c "grep -vE '^#|^\$' '$T/dropin.conf' | paste -sd' ' | grep -qx '\[Service\] ExecStart= ExecStart=/usr/local/sbin/xavier-dockerd'"
}

# ---------------------------------------------------------------- 5. stage / config on a loop-mounted ext4 fixture
snap() { # snap NAME: content, mode, size, mtime, link target of every non-directory + the directory names, read-only mount
  mkdir -p "$T/ro"
  $SUDO mount -o ro "$LOOP" "$T/ro"
  ( cd "$T/ro" && $SUDO find . -mindepth 1 \( -type d -printf 'D %p\n' -o ! -type d -printf '%y %p %m %s %T@ %l\n' \) | grep -v '^D ./lost+found' | sort ) >"$T/snap.$1"
  $SUDO umount "$T/ro"
}
st() { # st ARGS...: run stage_mainline_e4.sh --root on the mounted fixture, unmount again; exit status of the script
  local rc=0
  $SUDO mount "$LOOP" "$T/mnt"
  $SUDO bash "$STAGE" "$@" --root "$T/mnt" || rc=$?
  $SUDO umount "$T/mnt"
  return $rc
}
st3() { local rc=0; $SUDO mount "$LOOP" "$T/mnt"; $SUDO bash "$STAGE3" "$@" --root "$T/mnt" || rc=$?; $SUDO umount "$T/mnt"; return $rc; }
rw() { $SUDO mount "$LOOP" "$T/mnt"; "$@"; local rc=$?; $SUDO umount "$T/mnt"; return $rc; }

loop_tests() {
  local have_art=1 f
  for f in boot modules; do [[ -f $ART3/xavier-mainline-gpu-$f-$KREL.tar.zst ]] || have_art=0; done
  [[ -f $ART4/xavier-mainline-gpu-oot-modules-display-$KREL.tar.zst && -f $ART3/SHA256SUMS.kernel && -f $ART4/SHA256SUMS.oot ]] || have_art=0
  mkdir -p "$T/mnt" "$T/ro"
  truncate -s 480M "$T/app.img"
  mkfs.ext4 -q -L NVME-APP-TEST -O ^metadata_csum_seed "$T/app.img" 2>/dev/null || mkfs.ext4 -q -L NVME-APP-TEST "$T/app.img"
  LOOP=$($SUDO losetup -f --show "$T/app.img")
  $SUDO mount "$LOOP" "$T/mnt"
  $SUDO bash -c "cd '$T/mnt' && mkdir -p etc/systemd/system/multi-user.target.wants etc/systemd/system/docker.service.d etc/systemd/system/sockets.target.wants etc/xavier boot/extlinux boot/omarchy usr/local/sbin usr/lib/modules/5.10.216-tegra usr/lib/systemd/system usr/bin &&
    printf '[Service]\nTimeoutStartSec=0\n' > etc/systemd/system/docker.service.d/no-block-boot.conf && printf '[Socket]\nListenStream=/run/docker.sock\n' > usr/lib/systemd/system/docker.socket &&
    ln -s usr/lib lib && printf 'EMC_PIN_MHZ=1331\n' > etc/xavier/emc-pin.conf &&
    printf '[Unit]\nDescription=sddm\n[Service]\nExecStart=/usr/bin/sddm\n' > usr/lib/systemd/system/sddm.service &&
    printf 'TIMEOUT 30\nDEFAULT primary\nLABEL primary\n      LINUX /boot/Image\n      APPEND root=/dev/nvme0n1p1 rw\n' > boot/extlinux/extlinux.conf"
  $SUDO umount "$T/mnt"
  snap 0

  # ---- config / unconfig (no artifacts needed)
  check "config --dry-run" st config --dry-run
  grep -q '\[dry-run\]' "$T/last.out" && ok "  dry-run lines printed" || bad "  no dry-run lines"
  snap 1; cmp -s "$T/snap.0" "$T/snap.1" && ok "  config --dry-run changed nothing" || bad "  config --dry-run changed the fixture"
  check "config" st config
  grep -q 'overlay verified' "$T/last.out" && ok "  overlay verified line printed" || bad "  no 'overlay verified' line"
  $SUDO mount -o ro "$LOOP" "$T/mnt"
  check "  xavier-gpu-load and xavier-nvrm-backend are executable" bash -c "test -x '$T/mnt/usr/local/sbin/xavier-gpu-load' && test -x '$T/mnt/usr/local/sbin/xavier-nvrm-backend'"
  check "  unit enabled by symlink" test "$(readlink "$T/mnt/etc/systemd/system/multi-user.target.wants/xavier-gpu-load.service")" = /etc/systemd/system/xavier-gpu-load.service
  check "  gpu.conf autoload no, display yes" bash -c "grep -qx 'GPU_AUTOLOAD=no' '$T/mnt/etc/xavier/gpu.conf' && grep -qx 'GPU_DISPLAY=yes' '$T/mnt/etc/xavier/gpu.conf'"
  check "  NO sddm drop-in installed (display manager runs on *-gpu)" test ! -e "$T/mnt/etc/systemd/system/sddm.service.d"
  check "  /lib -> usr/lib symlink intact" test "$(readlink "$T/mnt/lib")" = usr/lib
  check "  no etc/modprobe.d, etc/modules-load.d, etc/udev/rules.d written by config" bash -c "test ! -e '$T/mnt/etc/modprobe.d' && test ! -e '$T/mnt/etc/modules-load.d' && test ! -e '$T/mnt/etc/udev'"
  $SUDO umount "$T/mnt"
  check "config again" st config
  ! grep -q 'wrote' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
  snap 2
  rw test -x "$T/mnt/usr/local/sbin/xavier-dockerd" && ok "  xavier-dockerd is executable" || bad "  xavier-dockerd missing or not executable"
  rw grep -qx 'ExecStart=/usr/local/sbin/xavier-dockerd' "$T/mnt/etc/systemd/system/docker.service.d/10-xavier-dockerd.conf" && ok "  docker.service drop-in installed" || bad "  docker.service drop-in missing"
  rw grep -qx 'TimeoutStartSec=0' "$T/mnt/etc/systemd/system/docker.service.d/no-block-boot.conf" && ok "  the other package's docker drop-in is untouched" || bad "  no-block-boot.conf changed"
  check_fail "docker needs on|off" st docker maybe
  check "docker on" st docker on
  rw test -L "$T/mnt/etc/systemd/system/sockets.target.wants/docker.socket" && ok "  docker.socket enabled by symlink" || bad "  docker.socket link missing"
  check "docker on again" st docker on
  grep -q 'keep etc/systemd/system/sockets.target.wants/docker.socket' "$T/last.out" && ok "  second docker on changed nothing" || bad "  second docker on wrote something"
  check "docker off" st docker off
  rw test ! -e "$T/mnt/etc/systemd/system/sockets.target.wants/docker.socket" && ok "  docker.socket link removed" || bad "  docker.socket link still there"
  check "autoload on" st autoload on
  rw grep -qx 'GPU_AUTOLOAD=yes' "$T/mnt/etc/xavier/gpu.conf" && ok "  GPU_AUTOLOAD=yes" || bad "  autoload not set"
  check "display off" st display off
  rw grep -qx 'GPU_DISPLAY=no' "$T/mnt/etc/xavier/gpu.conf" && ok "  GPU_DISPLAY=no" || bad "  display not set"
  check "config keeps the user-edited gpu.conf" st config
  rw grep -qx 'GPU_AUTOLOAD=yes' "$T/mnt/etc/xavier/gpu.conf" && ok "  edit survived" || bad "  edit lost"
  check "config --replace refreshes it" st config --replace
  rw grep -qx 'GPU_AUTOLOAD=no' "$T/mnt/etc/xavier/gpu.conf" && ok "  back to GPU_AUTOLOAD=no" || bad "  not refreshed"
  check_fail "autoload needs on|off" st autoload maybe
  # the nvhost backend rule is removed by unconfig as well
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO mkdir -p "$T/mnt/etc/udev/rules.d"; bash "$STAGE" print rule | $SUDO tee "$T/mnt/etc/udev/rules.d/71-xavier-nvrm-backend.rules" >/dev/null; $SUDO umount "$T/mnt"
  check "docker on before unconfig" st docker on
  check "unconfig" st unconfig
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO rmdir "$T/mnt/etc/udev/rules.d" "$T/mnt/etc/udev" 2>/dev/null || true; $SUDO umount "$T/mnt"
  snap 3; cmp -s "$T/snap.0" "$T/snap.3" && ok "  fixture identical to the original after unconfig (files, modes, mtimes, dirs, incl. the backend rule and the docker.socket link)" || { bad "  fixture differs after unconfig"; diff "$T/snap.0" "$T/snap.3" | head; }
  check_fail "docker on is refused without the overlay (dockerd would use the iptables backend)" st docker on
  # a foreign file with a managed name is never replaced
  $SUDO mount "$LOOP" "$T/mnt"; printf '#!/bin/sh\necho foreign\n' | $SUDO tee "$T/mnt/usr/local/sbin/xavier-gpu-load" >/dev/null; $SUDO umount "$T/mnt"
  check_fail "config refuses a foreign xavier-gpu-load" st config
  $SUDO mount -o ro "$LOOP" "$T/mnt"; grep -q foreign "$T/mnt/usr/local/sbin/xavier-gpu-load" && ok "  foreign file untouched" || bad "  foreign file was modified"; $SUDO umount "$T/mnt"
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO rm -f "$T/mnt/usr/local/sbin/xavier-gpu-load"; $SUDO umount "$T/mnt"

  # ---- take-over of an E3 overlay (the E3 script writes it; E4 config replaces it, drops the headless sddm drop-in, unconfig restores the original)
  snap 0
  check "E3 config (the previous rung's overlay)" st3 config
  $SUDO mount -o ro "$LOOP" "$T/mnt"; [[ -e $T/mnt/etc/systemd/system/sddm.service.d/20-xavier-l3-nogpu.conf ]] && ok "  E3 sddm drop-in is there" || bad "  E3 sddm drop-in missing"; $SUDO umount "$T/mnt"
  check "E4 config takes over the E3 overlay" st config
  grep -q 'taking over' "$T/last.out" && ok "  take-over reported" || bad "  no take-over message"
  $SUDO mount -o ro "$LOOP" "$T/mnt"
  check "  E3 sddm drop-in and its directory are gone" test ! -e "$T/mnt/etc/systemd/system/sddm.service.d"
  check "  loader is the E4 one (tegra-drm aware)" grep -q 'xavier-gpu-load display' "$T/mnt/usr/local/sbin/xavier-gpu-load"
  check "  unit is E4's (display-manager ordering)" grep -q '^Before=.*display-manager.service' "$T/mnt/etc/systemd/system/xavier-gpu-load.service"
  $SUDO umount "$T/mnt"
  check "E4 unconfig after the take-over" st unconfig
  snap 3; cmp -s "$T/snap.0" "$T/snap.3" && ok "  fixture identical to the original after E3 config + E4 config + E4 unconfig" || { bad "  fixture differs"; diff "$T/snap.0" "$T/snap.3" | head; }
  # a foreign sddm drop-in with the E3 name is not ours to delete
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO mkdir -p "$T/mnt/etc/systemd/system/sddm.service.d"; printf '[Unit]\nConditionKernelVersion=!*-gpu\n' | $SUDO tee "$T/mnt/etc/systemd/system/sddm.service.d/20-xavier-l3-nogpu.conf" >/dev/null; $SUDO umount "$T/mnt"
  check "E4 config keeps a foreign sddm drop-in (and says so)" st config
  grep -q 'keep etc/systemd/system/sddm.service.d/20-xavier-l3-nogpu.conf (not managed' "$T/last.out" && ok "  warning printed" || bad "  no warning for the foreign drop-in"
  check "E4 unconfig" st unconfig
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO rm -rf "$T/mnt/etc/systemd/system/sddm.service.d"; $SUDO umount "$T/mnt"
  snap 3; cmp -s "$T/snap.0" "$T/snap.3" && ok "  fixture back to the original" || { bad "  fixture differs"; diff "$T/snap.0" "$T/snap.3" | head; }

  # ---- stage / unstage (needs the real tarballs)
  if ((!have_art)); then echo "skip stage tests: no gpu tarballs in $ART3 / display tarball in $ART4"; check "e2fsck -fn on the fixture is clean" $SUDO e2fsck -fn "$LOOP"; return 0; fi
  mkdir -p "$T/art"
  for f in xavier-mainline-gpu-boot-$KREL.tar.zst xavier-mainline-gpu-modules-$KREL.tar.zst; do cp "$ART3/$f" "$T/art/"; done
  cp "$ART4/xavier-mainline-gpu-oot-modules-display-$KREL.tar.zst" "$T/art/"
  # the stage scripts take the tarball sha256 from the build's own sums files next to the tarballs: kernel sums of the E3 build, OOT sums of the display set
  cp "$ART3/SHA256SUMS.kernel" "$ART4/SHA256SUMS.oot" "$T/art/"
  snap 0
  check "stage --dry-run" st stage --dir "$T/art" --dry-run
  grep -q '\[dry-run\]' "$T/last.out" && ok "  dry-run lines printed" || bad "  no dry-run lines"
  snap 1; cmp -s "$T/snap.0" "$T/snap.1" && ok "  stage --dry-run changed nothing" || { bad "  stage --dry-run changed the fixture"; diff "$T/snap.0" "$T/snap.1" | head -5; }
  mkdir -p "$T/bad"; for f in xavier-mainline-gpu-modules-$KREL.tar.zst xavier-mainline-gpu-oot-modules-display-$KREL.tar.zst SHA256SUMS.kernel SHA256SUMS.oot; do ln -sf "$T/art/$f" "$T/bad/"; done
  { cat "$ART3/xavier-mainline-gpu-boot-$KREL.tar.zst"; printf x; } >"$T/bad/xavier-mainline-gpu-boot-$KREL.tar.zst"
  check_fail "stage refuses a tarball with a wrong sha256" st stage --dir "$T/bad"
  snap 1; cmp -s "$T/snap.0" "$T/snap.1" && ok "  nothing written before the refusal" || bad "  the refusal came after writes"
  check "stage" st stage --dir "$T/art"
  $SUDO mount -o ro "$LOOP" "$T/mnt"
  check "  Image sha256 (the E3 Image)" bash -c "[[ \$(sha256sum '$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL' | cut -d' ' -f1) == 7c7ab4aa018523e45f04ba3cf2f8960d70f268954135b0729312cc6e1f0b3166 ]]"
  check "  padded DTB sha256 (the E3 DTB)" bash -c "[[ \$(sha256sum '$T/mnt/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb' | cut -d' ' -f1) == 5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8 ]]"
  check "  tegra-drm.ko, tegra_wmark.ko and nvgpu.ko are in the module dir" bash -c "cd '$T/mnt/usr/lib/modules/$KREL' && test -f updates/drivers/gpu/drm/tegra/tegra-drm.ko && test -f updates/drivers/devfreq/tegra_wmark.ko && test -f updates/nvgpu.ko"
  check "  tegra-drm is signed (module signature marker)" bash -c "tail -c 28 '$T/mnt/usr/lib/modules/$KREL/updates/drivers/gpu/drm/tegra/tegra-drm.ko' | grep -q 'Module signature appended'"
  check "  modules.dep: tegra-drm depends on host1x, nvhwpm, drm_display_helper, cec, drm_dp_aux_bus" bash -c "grep '^updates/drivers/gpu/drm/tegra/tegra-drm.ko:' '$T/mnt/usr/lib/modules/$KREL/modules.dep' | grep -q 'host1x.ko' && grep '^updates/drivers/gpu/drm/tegra/tegra-drm.ko:' '$T/mnt/usr/lib/modules/$KREL/modules.dep' | grep -q 'nvhwpm.ko' && grep '^updates/drivers/gpu/drm/tegra/tegra-drm.ko:' '$T/mnt/usr/lib/modules/$KREL/modules.dep' | grep -q 'drm_display_helper.ko'"
  check "  modules.softdep: tegra_drm pre tegra_wmark" grep -qx 'softdep tegra_drm pre: tegra_wmark' "$T/mnt/usr/lib/modules/$KREL/modules.softdep"
  check "  the stock module dir is untouched" test -d "$T/mnt/usr/lib/modules/5.10.216-tegra"
  check "  /lib -> usr/lib intact" test "$(readlink "$T/mnt/lib")" = usr/lib
  if command -v modinfo >/dev/null 2>&1; then
    check "  modinfo -b finds tegra_drm with the gpu vermagic" bash -c "modinfo -b '$T/mnt' -k $KREL -F vermagic tegra_drm | grep -q '^6.18.63-xavier1-gpu '"
  fi
  $SUDO umount "$T/mnt"
  check "stage again" st stage --dir "$T/art"
  ! grep -q -E 'wrote |extract |\[dry-run\]' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
  snap 2
  check "status runs on the staged fixture" st status --dir "$T/art"
  grep -q 'merged (kernel+OOT display) OK' "$T/last.out" && ok "  status reports the merged modules.dep" || bad "  status does not report the merged modules.dep"
  # an E3 module dir (compute set only) is refused, --replace turns it into the E4 one
  st unstage >/dev/null
  if [[ -f $ART3OOT/xavier-mainline-gpu-oot-modules-$KREL-nvhost1.tar.zst && -f $ART3OOT/SHA256SUMS.oot ]]; then
    mkdir -p "$T/art3"; for f in xavier-mainline-gpu-boot-$KREL.tar.zst xavier-mainline-gpu-modules-$KREL.tar.zst; do ln -f "$T/art/$f" "$T/art3/$f"; done
    cp "$ART3OOT/xavier-mainline-gpu-oot-modules-$KREL-nvhost1.tar.zst" "$ART3OOT/SHA256SUMS.oot" "$T/art3/"; ln -f "$T/art/SHA256SUMS.kernel" "$T/art3/SHA256SUMS.kernel"
    check "E3 stage (compute set) on the fixture" st3 stage --dir "$T/art3"
    check_fail "E4 stage refuses the E3 module dir (different modules.dep)" st stage --dir "$T/art"
    check "E4 stage --replace turns it into the display set" st stage --dir "$T/art" --replace
    $SUDO mount -o ro "$LOOP" "$T/mnt"; check "  tegra-drm.ko present now" test -f "$T/mnt/usr/lib/modules/$KREL/updates/drivers/gpu/drm/tegra/tegra-drm.ko"; $SUDO umount "$T/mnt"
  else
    check "E4 stage on the clean fixture" st stage --dir "$T/art"
  fi
  # a half-done earlier attempt (kernel modules only = wrong order) must be refused, --replace repairs it
  $SUDO mount "$LOOP" "$T/mnt"
  $SUDO rm -rf "$T/mnt/usr/lib/modules/$KREL"
  zstd -dc "$ART3/xavier-mainline-gpu-modules-$KREL.tar.zst" | $SUDO tar -xpf - -C "$T/mnt/usr/lib" --strip-components=1 "lib/modules/$KREL"
  $SUDO umount "$T/mnt"
  check_fail "stage refuses a module dir with the kernel-only modules.dep" st stage --dir "$T/art"
  check "stage --replace repairs it" st stage --dir "$T/art" --replace
  # a different existing Image is never overwritten
  $SUDO mount "$LOOP" "$T/mnt"; printf 'other' | $SUDO tee "$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL" >/dev/null; $SUDO umount "$T/mnt"
  check_fail "stage refuses to overwrite a different Image" st stage --dir "$T/art"
  rw grep -q other "$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL" && ok "  the foreign Image is untouched" || bad "  the Image was overwritten"
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO rm -f "$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL"; $SUDO umount "$T/mnt"
  check "stage restores the Image" st stage --dir "$T/art"
  check "unstage --dry-run" st unstage --dry-run
  check "unstage" st unstage
  snap 6; cmp -s "$T/snap.0" "$T/snap.6" && ok "  fixture identical to the original after unstage (files, modes, mtimes, dirs)" || { bad "  fixture differs after unstage"; diff "$T/snap.0" "$T/snap.6" | head; }
  check "unstage again: nothing left, no error" st unstage
  # whole round trip: stage + config, then unconfig + unstage
  st stage --dir "$T/art" >/dev/null && st config >/dev/null && ok "  stage then config" || bad "  stage/config failed"
  st unconfig >/dev/null && st unstage >/dev/null && ok "  unconfig then unstage" || bad "  unconfig/unstage failed"
  snap 7; cmp -s "$T/snap.0" "$T/snap.7" && ok "  fixture identical to the original after the full round trip" || { bad "  fixture differs after the full round trip"; diff "$T/snap.0" "$T/snap.7" | head; }

  # ---- L5 / xavier2 (report 28): the second kernel is staged NEXT to xavier1; unstaging it is the rollback and never touches xavier1
  if [[ -f $ART5/xavier-mainline-gpu-boot-$KREL2.tar.zst && -f $ART5/xavier-mainline-gpu-modules-$KREL2.tar.zst && -f $ART5/xavier-mainline-gpu-oot-modules-display-$KREL2.tar.zst && -f $ART5/SHA256SUMS.kernel && -f $ART5/SHA256SUMS.oot ]]; then
    mkdir -p "$T/art2"; for f in boot modules oot-modules-display; do cp "$ART5/xavier-mainline-gpu-$f-$KREL2.tar.zst" "$T/art2/"; done
    cp "$ART5"/SHA256SUMS.kernel "$ART5"/SHA256SUMS.oot "$T/art2/"
    D1=boot/omarchy/mainline-6.18.63-gpu D2=boot/omarchy/mainline-6.18.63-xavier2-gpu
    check_fail "xavier2: --build bogus refused" st stage --build bogus --dir "$T/art2"
    check_fail "xavier2: the xavier1 tarballs are not accepted as xavier2 (names/pins differ)" st stage --build xavier2 --dir "$T/art"
    check "xavier2: stage --dry-run" st stage --build xavier2 --dir "$T/art2" --dry-run
    check "xavier1 first (the running L4 kernel's files)" st stage --dir "$T/art"
    snap 8
    check "xavier2: stage next to xavier1" st stage --build xavier2 --dir "$T/art2"
    snap 9
    [[ -z $(comm -23 <(sort "$T/snap.8") <(sort "$T/snap.9")) ]] && ok "  nothing of xavier1 changed or vanished (files, modes, sizes, mtimes, links)" || { bad "  staging xavier2 changed xavier1"; comm -23 <(sort "$T/snap.8") <(sort "$T/snap.9") | head -5; }
    $SUDO mount -o ro "$LOOP" "$T/mnt"
    check "  xavier2 Image and padded DTB in their own directory, xavier1's still in its own" bash -c "test -f '$T/mnt/$D2/Image-$KREL2' && test -f '$T/mnt/$D2/tegra194-p2972-0000.dtb' && test -f '$T/mnt/$D1/Image-$KREL' && test ! -e '$T/mnt/$D2/Image-$KREL'"
    check "  both module trees exist with their own modules.dep" bash -c "test -f '$T/mnt/usr/lib/modules/$KREL/modules.dep' && test -f '$T/mnt/usr/lib/modules/$KREL2/modules.dep' && ! cmp -s '$T/mnt/usr/lib/modules/$KREL/modules.dep' '$T/mnt/usr/lib/modules/$KREL2/modules.dep'"
    check "  xavier2: OOT set merged (tegra-drm, tegra_wmark, nvgpu, nvmap, host1x, host1x-nvhost; hdmi_tmds_termadj parameter in tegra-drm)" bash -c "cd '$T/mnt/usr/lib/modules/$KREL2/updates' && test -f drivers/gpu/drm/tegra/tegra-drm.ko && test -f drivers/devfreq/tegra_wmark.ko && test -f nvgpu.ko && test -f drivers/video/tegra/nvmap/nvmap.ko && test -f drivers/gpu/host1x/host1x.ko && test -f drivers/gpu/host1x-nvhost/host1x-nvhost.ko && grep -q hdmi_tmds_termadj drivers/gpu/drm/tegra/tegra-drm.ko"
    check "  xavier2: the new kernel set is there (xt_MASQUERADE, xt_comment, ipt_REJECT, tcp_bbr, nft_compat, tegra_cec)" bash -c "cd '$T/mnt/usr/lib/modules/$KREL2' && for n in xt_MASQUERADE xt_comment ipt_REJECT tcp_bbr nft_compat xt_nat xt_multiport tegra_cec; do find kernel -name \"\$n.ko*\" | grep -q . || { echo missing \$n; exit 1; }; done"
    check "  xavier1 has none of them (it is the old kernel, unchanged)" bash -c "cd '$T/mnt/usr/lib/modules/$KREL' && ! find kernel -name 'xt_MASQUERADE.ko*' | grep -q ."
    check "  every xavier2 module is signed" bash -c "cd '$T/mnt/usr/lib/modules/$KREL2' && n=0; bad=0; while IFS= read -r f; do n=\$((n+1)); case \$f in *.zst) zstd -dc <\"\$f\" ;; *.xz) xz -dc <\"\$f\" ;; *) cat \"\$f\" ;; esac | tail -c 28 | grep -q 'Module signature appended' || bad=\$((bad+1)); done < <(find . -name '*.ko*' | head -400); [ \$n -gt 100 ] && [ \$bad -eq 0 ]"
    if command -v modinfo >/dev/null 2>&1; then
      check "  modinfo -b: xavier2 tegra_drm vermagic is 6.18.63-xavier2-gpu" bash -c "modinfo -b '$T/mnt' -k $KREL2 -F vermagic tegra_drm | grep -q '^6.18.63-xavier2-gpu '"
    fi
    check "  the xavier1 module dir is not a symlink target of xavier2 (separate real directories)" bash -c "test -d '$T/mnt/usr/lib/modules/$KREL2' && test ! -L '$T/mnt/usr/lib/modules/$KREL2' && test ! -L '$T/mnt/usr/lib/modules/$KREL'"
    $SUDO umount "$T/mnt"
    check "xavier2: stage again" st stage --build xavier2 --dir "$T/art2"
    ! grep -q -E 'wrote |extract |\[dry-run\]' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
    check "xavier2: status runs" st status --build xavier2 --dir "$T/art2"
    grep -q 'sha256 OK' "$T/last.out" && ok "  status reports the xavier2 pins as OK" || bad "  status does not report sha256 OK"
    check "xavier2: unstage --dry-run" st unstage --build xavier2 --dry-run
    check "xavier2: unstage (the rollback)" st unstage --build xavier2
    snap 10; cmp -s "$T/snap.8" "$T/snap.10" && ok "  fixture identical to the xavier1-only state after unstaging xavier2 (xavier1 untouched)" || { bad "  fixture differs after unstaging xavier2"; diff "$T/snap.8" "$T/snap.10" | head; }
    check "xavier2: unstage again, nothing left, no error" st unstage --build xavier2
    check "xavier1: unstage" st unstage
    snap 11; cmp -s "$T/snap.0" "$T/snap.11" && ok "  fixture identical to the original after unstaging both" || { bad "  fixture differs after unstaging both"; diff "$T/snap.0" "$T/snap.11" | head; }
  else
    echo "skip L5/xavier2 stage tests: no xavier2 tarballs in $ART5 (E5_ART)"
  fi

  # ---- xavier3 (report 30 sec 8): staged NEXT to xavier1 and xavier2; unstaging it never touches either
  if [[ -f $ART6/xavier-mainline-gpu-boot-$KREL3.tar.zst && -f $ART6/xavier-mainline-gpu-modules-$KREL3.tar.zst && -f $ART6/xavier-mainline-gpu-oot-modules-display-$KREL3.tar.zst && -f $ART5/xavier-mainline-gpu-boot-$KREL2.tar.zst && -f $ART6/SHA256SUMS.kernel && -f $ART6/SHA256SUMS.oot && -f $ART5/SHA256SUMS.kernel && -f $ART5/SHA256SUMS.oot ]]; then
    mkdir -p "$T/art3" "$T/art2"; for f in boot modules oot-modules-display; do cp "$ART6/xavier-mainline-gpu-$f-$KREL3.tar.zst" "$T/art3/"; cp "$ART5/xavier-mainline-gpu-$f-$KREL2.tar.zst" "$T/art2/"; done
    cp "$ART6"/SHA256SUMS.kernel "$ART6"/SHA256SUMS.oot "$T/art3/"; cp "$ART5"/SHA256SUMS.kernel "$ART5"/SHA256SUMS.oot "$T/art2/"
    D3=boot/omarchy/mainline-6.18.63-xavier3-gpu
    check_fail "xavier3: the xavier2 tarballs are not accepted as xavier3 (names/pins differ)" st stage --build xavier3 --dir "$T/art2"
    check "xavier3: stage --dry-run" st stage --build xavier3 --dir "$T/art3" --dry-run
    st stage --dir "$T/art" >/dev/null && st stage --build xavier2 --dir "$T/art2" >/dev/null && ok "  xavier1 + xavier2 staged" || bad "  staging xavier1/xavier2 failed"
    snap 12
    check "xavier3: stage next to the other two" st stage --build xavier3 --dir "$T/art3"
    snap 13
    [[ -z $(comm -23 <(sort "$T/snap.12") <(sort "$T/snap.13")) ]] && ok "  nothing of xavier1/xavier2 changed or vanished" || { bad "  staging xavier3 changed an older build"; comm -23 <(sort "$T/snap.12") <(sort "$T/snap.13") | head -5; }
    $SUDO mount -o ro "$LOOP" "$T/mnt"
    check "  xavier3 Image and padded DTB in their own directory" bash -c "test -f '$T/mnt/$D3/Image-$KREL3' && test -f '$T/mnt/$D3/tegra194-p2972-0000.dtb' && test ! -e '$T/mnt/$D3/Image-$KREL2'"
    check "  xavier3 padded DTB is byte-identical to xavier2's" bash -c "cmp '$T/mnt/$D3/tegra194-p2972-0000.dtb' '$T/mnt/boot/omarchy/mainline-6.18.63-xavier2-gpu/tegra194-p2972-0000.dtb'"
    check "  xavier3 has the ufw-v6 match modules (ip6t_rt, xt_hl) and xavier2 does not" bash -c "cd '$T/mnt/usr/lib/modules' && find '$KREL3/kernel' -name 'ip6t_rt.ko*' | grep -q . && find '$KREL3/kernel' -name 'xt_hl.ko*' | grep -q . && ! find '$KREL2/kernel' -name 'xt_hl.ko*' | grep -q ."
    check "  xavier3 OOT set merged (tegra-drm, nvgpu, nvmap, host1x, host1x-nvhost)" bash -c "cd '$T/mnt/usr/lib/modules/$KREL3/updates' && test -f drivers/gpu/drm/tegra/tegra-drm.ko && test -f nvgpu.ko && test -f drivers/video/tegra/nvmap/nvmap.ko && test -f drivers/gpu/host1x/host1x.ko && test -f drivers/gpu/host1x-nvhost/host1x-nvhost.ko"
    $SUDO umount "$T/mnt"
    check "xavier3: stage again" st stage --build xavier3 --dir "$T/art3"
    ! grep -q -E 'wrote |extract |\[dry-run\]' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
    check "xavier3: status runs" st status --build xavier3 --dir "$T/art3"
    grep -q 'sha256 OK' "$T/last.out" && ok "  status reports the xavier3 pins as OK" || bad "  status does not report sha256 OK"
    check "xavier3: unstage (the rollback)" st unstage --build xavier3
    snap 14; cmp -s "$T/snap.12" "$T/snap.14" && ok "  fixture identical to the xavier1+xavier2 state after unstaging xavier3" || { bad "  fixture differs after unstaging xavier3"; diff "$T/snap.12" "$T/snap.14" | head; }
    st unstage --build xavier2 >/dev/null; st unstage >/dev/null
    snap 15; cmp -s "$T/snap.0" "$T/snap.15" && ok "  fixture identical to the original after unstaging all three" || { bad "  fixture differs after unstaging all three"; diff "$T/snap.0" "$T/snap.15" | head; }
  else
    echo "skip xavier3 stage tests: tarballs missing in $ART6 (E6_ART) or $ART5"
  fi
  check "e2fsck -fn on the fixture is clean" $SUDO e2fsck -fn "$LOOP"
}

payload_tests
loader_tests
backend_tests
dockerd_tests
label_tests
check "GPU cap fixture test (packages/l4t-r36/test/test-gpu-cap.sh)" bash "$CAPTEST"
if ((SKIP_LOOP)); then echo "skip loop-mounted fixture (SKIP_LOOP=1)"; else loop_tests; fi
echo "---- passed $PASS, failed $FAIL"
((FAIL == 0))
