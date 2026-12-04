#!/usr/bin/env bash
# test_e3_fixture.sh - tests of the E3 tooling (report 21) on a loop-mounted ext4 fixture and on stub trees; no board, no real disk.
# Why: stage_mainline_e3.sh (stage/unstage/config/unconfig), apply_extlinux_label.sh --target mainline-l3 and the per-boot userland selector must
# be idempotent and exactly reversible, and must leave the primary entry's files alone, before they run on the board (report 21).
#
#   test_e3_fixture.sh               full run (Linux, sudo for losetup/mount; touches only the /dev/loopN it creates)
#   SKIP_LOOP=1 test_e3_fixture.sh   the parts that need no mount: label script, selector, loader (stubs), payload syntax
#   env: E3_ART=DIR   the three gpu tarballs (default ~/xavier-build/mainline/out/6.18.63-gpu); the stage tests are skipped when absent
# Exit 0 = all checks passed. Prints one line per check.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
STAGE=$HERE/stage_mainline_e3.sh LABEL=$HERE/apply_extlinux_label.sh
SELECT=$HERE/../../packages/l4t-r36/xavier-userland-select/xavier-userland-select
ENVW=$HERE/../../packages/l4t-r36/xavier-userland-select/xavier-cuda-env
PROFILE=$HERE/../../packages/l4t-r36/xavier-userland-select/xavier-userland.sh
SUDO=sudo; ((EUID != 0)) || SUDO=
SKIP_LOOP=${SKIP_LOOP:-0}
ART=${E3_ART:-$HOME/xavier-build/mainline/out/6.18.63-gpu}
KREL=6.18.63-xavier1-gpu
T=$(mktemp -d "${TMPDIR:-/tmp}/e3fixture.XXXXXX")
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
  for n in loader unit conf sddm; do check "print $n" bash "$STAGE" print "$n"; done
  bash "$STAGE" print loader >"$T/loader.sh"
  check "loader: bash -n" bash -n "$T/loader.sh"
  check "selector: sh -n" sh -n "$SELECT"
  check "xavier-cuda-env: sh -n" sh -n "$ENVW"
  check "profile.d snippet: sh -n" sh -n "$PROFILE"
  check "stage script: bash -n" bash -n "$STAGE"
  check "stage script: no argument prints the usage" bash -c "bash '$STAGE' 2>&1 | grep -q 'stage_mainline_e3.sh status'"
  check_fail "stage: unknown command refused" bash "$STAGE" frobnicate
  check_fail "stage: bad --compat refused" bash "$STAGE" status --compat 13.0
  check "unit parses and states the kernel gate" bash -c "bash '$STAGE' print unit | grep -qx 'ConditionKernelVersion=\*-gpu'"
  check "sddm drop-in negates the gate" bash -c "bash '$STAGE' print sddm | grep -qx 'ConditionKernelVersion=!\*-gpu'"
  check "gpu.conf defaults: autoload no, nvidia no, devfreq_timer=delayed" bash -c "bash '$STAGE' print conf | grep -qx 'GPU_AUTOLOAD=no' && bash '$STAGE' print conf | grep -qx 'GPU_NVIDIA=no' && bash '$STAGE' print conf | grep -q 'GPU_NVGPU_ARGS=\"devfreq_timer=delayed\"'"
  check "nothing in the payloads writes /etc/modprobe.d (options would hit the stock kernel)" bash -c "! bash '$STAGE' print loader | grep -q '/etc/modprobe.d/'"
}

# ---------------------------------------------------------------- 2. loader with stubs (no kernel, no modules)
loader_tests() {
  local S=$T/stub L=$T/loader.sh D=$T/dev C=$T/gpu.conf calls=$T/calls
  mkdir -p "$S" "$D/nvgpu/igpu0"
  printf '#!/bin/sh\n[ "$1" = "-r" ] && echo "$FAKE_KREL" || /usr/bin/uname "$@"\n' >"$S/uname"
  printf '#!/bin/sh\necho "modprobe $*" >>"$FAKE_CALLS"\n[ "$FAKE_FAIL" = "$2" ] && exit 1\nexit 0\n' >"$S/modprobe"
  printf '#!/bin/sh\necho "nvgpu 1 0"\n' >"$S/lsmod"
  printf '#!/bin/sh\necho "[    1.0] stub dmesg"\n' >"$S/dmesg"
  printf '#!/bin/sh\nexit 0\n' >"$S/sleep"
  chmod +x "$S"/*
  : >"$C"
  local E=(env PATH="$S:$PATH" XAVIER_GPU_CONF="$C" XAVIER_DEVDIR="$D" XAVIER_FWPARAM="$T/fwpath" FAKE_CALLS="$calls" FAKE_FAIL=none FAKE_KREL="$KREL")
  : >"$calls"
  check "loader on the STOCK kernel: does nothing (primary safety)" "${E[@]/FAKE_KREL=$KREL/FAKE_KREL=5.10.216-tegra}" bash "$L" load
  [[ ! -s $calls ]] && ok "  no modprobe call on 5.10.216-tegra" || bad "  the loader called modprobe on the stock kernel"
  check "loader auto with GPU_AUTOLOAD=no: does nothing" "${E[@]}" bash "$L" auto
  [[ ! -s $calls ]] && ok "  no modprobe call with GPU_AUTOLOAD=no" || bad "  auto loaded modules with GPU_AUTOLOAD=no"
  check_fail "loader load: no device nodes -> fails (30 s wait stubbed)" "${E[@]}" bash "$L" load
  grep -q 'no .*nvgpu/igpu0/ctrl' "$T/last.out" && ok "  says which node is missing" || bad "  no 'missing node' message"
  check "  load order host1x, host1x-fence, host1x-nvhost, nvmap, nvgpu devfreq_timer=delayed" bash -c "[[ \$(tr '\n' '|' <'$calls') == 'modprobe -v host1x|modprobe -v host1x-fence|modprobe -v host1x-nvhost|modprobe -v nvmap|modprobe -v nvgpu devfreq_timer=delayed|' ]]"
  $SUDO mknod -m 666 "$D/nvmap" c 1 3; $SUDO mknod -m 666 "$D/nvgpu/igpu0/ctrl" c 1 3; $SUDO mknod -m 666 "$D/nvhost-ctrl" c 1 3
  : >"$calls"
  check "loader load with the nodes present: succeeds" "${E[@]}" bash "$L" load
  grep -q 'GPU stack loaded' "$T/last.out" && ok "  prints GPU stack loaded" || bad "  no success line"
  [[ $(cat "$T/fwpath" 2>/dev/null) == /usr/lib/firmware ]] && ok "  firmware_class.path set to /usr/lib/firmware before the modules (report 22)" || bad "  firmware_class.path not written"
  grep -q 'nvhost-ctrl' "$T/last.out" && ok "  nodes() lists nvhost-ctrl" || bad "  nvhost-ctrl missing from the node list"
  : >"$calls"
  check_fail "loader stops at the first failing modprobe (nvmap)" env PATH="$S:$PATH" XAVIER_GPU_CONF="$C" XAVIER_DEVDIR="$D" XAVIER_FWPARAM="$T/fwpath" FAKE_CALLS="$calls" FAKE_FAIL=nvmap FAKE_KREL="$KREL" bash "$L" load
  ! grep -q nvgpu "$calls" && ok "  nvgpu was not tried after nvmap failed" || bad "  nvgpu loaded after a failure"
  printf 'GPU_AUTOLOAD=yes\nGPU_NVIDIA=no\n' >"$C"; : >"$calls"
  check "loader auto with GPU_AUTOLOAD=yes loads the stack" "${E[@]}" bash "$L" auto
  ! grep -q 'modprobe -v nvidia' "$calls" && ok "  nvidia.ko not loaded with GPU_NVIDIA=no" || bad "  nvidia loaded with GPU_NVIDIA=no"
  printf 'GPU_AUTOLOAD=yes\nGPU_NVIDIA=yes\n' >"$C"; : >"$calls"
  check "loader auto with GPU_NVIDIA=yes also loads nvidia" "${E[@]}" bash "$L" auto
  grep -q 'modprobe -v nvidia' "$calls" && ok "  nvidia loaded last" || bad "  nvidia not loaded"
  check "loader status runs" "${E[@]}" bash "$L" status
}

# ---------------------------------------------------------------- 3. userland selector with a stub ldconfig
selector_tests() {
  local E=$T/sel/etc L=$T/sel/lib36 R=$T/sel/run calls=$T/sel/ldcalls K=$T/sel/cache_r36 B=$T/sel/bin
  mkdir -p "$E/ld.so.conf.d" "$E/xavier" "$T/sel/share" "$L" "$R" "$B" "$T/sel/cuda126" "$T/sel/cuda122"
  printf '/usr/lib/aarch64-linux-gnu/nvidia\n' >"$T/sel/share/r36.conf"
  : >"$L/libnvrm_gpu.so"
  # a fake ldconfig: `-p` lists the R36 libnvrm_gpu.so only while the cache flag exists; a real run (re)builds the flag from the conf symlink
  cat >"$T/sel/ldconfig" <<EOS
#!/bin/sh
if [ "\${1:-}" = "-p" ]; then
  [ ! -e "$K" ] || echo "libnvrm_gpu.so (libc6,AArch64) => $L/libnvrm_gpu.so"
  echo "libnvrm_gpu.so (libc6,AArch64) => /usr/lib/aarch64-linux-gnu/tegra/libnvrm_gpu.so"; exit 0
fi
echo ldconfig >>"$calls"
if [ -L "$E/ld.so.conf.d/00-xavier-userland.conf" ]; then : >"$K"; else rm -f "$K"; fi
EOS
  chmod +x "$T/sel/ldconfig"
  : >"$calls"
  # sel KERNEL-RELEASE ARGS...: the selector with every path redirected into the fixture
  sel() { local k=$1; shift; env XAVIER_UNAME_R="$k" XAVIER_ETC="$E" XAVIER_SHARE="$T/sel/share" XAVIER_RUN="$R" XAVIER_R36_LIBDIR="${LIBD:-$L}" XAVIER_LDCONFIG="$T/sel/ldconfig" XAVIER_CMDLINE="${CMDF:-/dev/null}" XAVIER_CUDA_LINK="$T/sel/cuda" XAVIER_CUDA_126="$T/sel/cuda126" XAVIER_CUDA_122="$T/sel/cuda122" sh "$SELECT" "$@"; }
  [[ $(sel 5.10.216-tegra print) == r35 ]] && ok "print on the stock kernel = r35" || bad "stock kernel is not r35"
  [[ $(sel 6.18.63-xavier1 print) == r35 ]] && ok "print on the 6.18.63-xavier1 display kernel (L1/L2) = r35" || bad "display kernel is not r35"
  [[ $(sel $KREL print) == r36 ]] && ok "print on $KREL = r36" || bad "$KREL is not r36"
  [[ $(LIBD=$T/sel/nolibs sel $KREL print) == r35 ]] && ok "r36 wanted but l4t-r36-core missing -> r35" || bad "missing R36 libs did not fall back to r35"
  check "apply on the stock kernel, clean system" sel 5.10.216-tegra apply
  [[ ! -s $calls && ! -e $E/ld.so.conf.d/00-xavier-userland.conf ]] && ok "  nothing changed (no link, no ldconfig run)" || bad "  the stock boot changed ld.so state"
  [[ $(cat "$R/userland") == r35 ]] && ok "  /run/xavier/userland = r35" || bad "  wrong run state"
  [[ $(readlink "$T/sel/cuda") == "$T/sel/cuda122" ]] && ok "  /usr/local/cuda -> cuda-12.2 on the stock boot" || bad "  cuda symlink is not cuda-12.2"
  check "apply on $KREL" sel "$KREL" apply
  [[ -L $E/ld.so.conf.d/00-xavier-userland.conf && $(readlink "$E/ld.so.conf.d/00-xavier-userland.conf") == "$T/sel/share/r36.conf" ]] && ok "  link 00-xavier-userland.conf -> r36.conf" || bad "  link missing/wrong"
  [[ $(wc -l <"$calls") == 1 ]] && ok "  ldconfig ran once" || bad "  ldconfig ran $(wc -l <"$calls") times"
  [[ $(cat "$R/userland") == r36 ]] && ok "  /run/xavier/userland = r36" || bad "  wrong run state"
  [[ $(readlink "$T/sel/cuda") == "$T/sel/cuda126" ]] && ok "  /usr/local/cuda -> cuda-12.6 on the R36 boot" || bad "  cuda symlink is not cuda-12.6"
  : >"$calls"
  check "apply on $KREL again" sel "$KREL" apply
  [[ ! -s $calls ]] && ok "  nothing to change: no second ldconfig run" || bad "  ldconfig ran again"
  check "status on $KREL" sel "$KREL" status
  grep -q 'decision    : r36' "$T/last.out" && ok "  status says r36" || bad "  status does not say r36"
  : >"$calls"
  check "apply on the stock kernel after an R36 boot" sel 5.10.216-tegra apply
  [[ ! -e $E/ld.so.conf.d/00-xavier-userland.conf && $(wc -l <"$calls") == 1 ]] && ok "  link removed, one ldconfig run" || bad "  stock boot did not restore the R35 state"
  printf 'quiet xavier.userland=r36 ro\n' >"$T/sel/cmdline"
  [[ $(CMDF=$T/sel/cmdline sel 5.10.216-tegra print) == r36 ]] && ok "cmdline xavier.userland=r36 forces r36 on a stock kernel" || bad "cmdline override ignored"
  printf 'quiet xavier.userland=r35 ro\n' >"$T/sel/cmdline"
  [[ $(CMDF=$T/sel/cmdline sel $KREL print) == r35 ]] && ok "cmdline xavier.userland=r35 forces r35 on $KREL" || bad "cmdline override ignored"
  printf 'foreign\n' >"$E/ld.so.conf.d/00-xavier-userland.conf"; : >"$calls"
  check "apply leaves a foreign regular file alone" sel "$KREL" apply
  [[ $(cat "$E/ld.so.conf.d/00-xavier-userland.conf") == foreign && ! -s $calls ]] && ok "  foreign file kept, no ldconfig" || bad "  foreign file was modified"
  rm -f "$E/ld.so.conf.d/00-xavier-userland.conf"
  check "--dry-run changes nothing" sel "$KREL" apply --dry-run
  [[ ! -e $E/ld.so.conf.d/00-xavier-userland.conf && ! -s $calls ]] && ok "  dry run wrote nothing" || bad "  dry run changed state"
  check_fail "--force with a bad value refused" sel 5.10.216-tegra print --force r99
  printf "R36_KERNEL_GLOB='*-mygpu'\n" >"$E/xavier/userland.conf"
  [[ $(sel 6.1-mygpu print) == r36 && $(sel $KREL print) == r35 ]] && ok "R36_KERNEL_GLOB from userland.conf is honoured" || bad "userland.conf glob ignored"
  rm -f "$E/xavier/userland.conf"

  # xavier-cuda-env and the profile.d snippet
  printf '#!/bin/sh\necho "R35 cuda-12.2-env: $*"\n' >"$B/cuda-12.2-env"; chmod +x "$B/cuda-12.2-env"
  local N126=$T/sel/nope126 F126=$T/sel/fake126 FH=$T/sel/fakeheaders H126=$HERE/../../packages/cuda/cuda-toolkit-12-6/xavier-cuda-12.6-env
  mkdir -p "$F126/bin" "$FH"
  : >"$F126/bin/nvcc"; chmod +x "$F126/bin/nvcc"; : >"$FH/features.h"
  cp "$H126" "$B/xavier-cuda-12.6-env"; chmod +x "$B/xavier-cuda-12.6-env"
  printf 'r35\n' >"$R/userland"
  [[ $(env -u LD_LIBRARY_PATH PATH="$B:$PATH" XAVIER_RUN="$R" sh "$ENVW" ./x a) == 'R35 cuda-12.2-env: ./x a' ]] && ok "xavier-cuda-env on r35 delegates to cuda-12.2-env" || bad "r35 delegation broken"
  printf 'r36\n' >"$R/userland"
  # 12.6 absent: the old 12.2-on-R36 behaviour
  [[ $(env PATH="$B:$PATH" XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="$N126" LD_LIBRARY_PATH=/usr/local/cuda-12.2/compat:/opt/x sh "$ENVW" --print | grep LD_LIBRARY_PATH) == 'export LD_LIBRARY_PATH=/usr/local/cuda-12.2/lib64:/opt/x' ]] \
    && ok "xavier-cuda-env on r36 without 12.6: the R35-paired 12.2 compat dir is dropped, the rest kept" || bad "r36 fallback LD_LIBRARY_PATH wrong"
  printf 'R36_CUDA_COMPAT=12.9\n' >"$E/xavier/userland.conf"
  [[ $(env -u LD_LIBRARY_PATH PATH="$B:$PATH" XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="$N126" sh "$ENVW" --print | grep LD_LIBRARY_PATH) == 'export LD_LIBRARY_PATH=/usr/local/cuda-12.9/compat:/usr/local/cuda-12.2/lib64' ]] \
    && ok "xavier-cuda-env on r36 without 12.6 with R36_CUDA_COMPAT=12.9: 12.9 compat first" || bad "r36 fallback 12.9 LD_LIBRARY_PATH wrong"
  printf 'R36_CUDA_COMPAT=13.1\n' >"$E/xavier/userland.conf"
  check_fail "xavier-cuda-env refuses an unknown R36_CUDA_COMPAT" env -u LD_LIBRARY_PATH PATH="$B:$PATH" XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="$N126" sh "$ENVW" --print
  rm -f "$E/xavier/userland.conf"
  # 12.6 present: the default on an R36 boot
  [[ $(env PATH="$B:$PATH" XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="$F126" XAVIER_CUDA_HEADERS="$FH" LD_LIBRARY_PATH=/usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64:/opt/x sh "$ENVW" --print | grep CUDA_HOME) == "export CUDA_HOME=$F126 CUDA_PATH=$F126" ]] \
    && ok "xavier-cuda-env on r36 with 12.6: CUDA_HOME is the 12.6 toolkit" || bad "r36 12.6 CUDA_HOME wrong"
  [[ $(env PATH="$B:$PATH" XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="$F126" XAVIER_CUDA_HEADERS="$FH" LD_LIBRARY_PATH=/usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64:/opt/x sh "$ENVW" --print | grep LD_LIBRARY_PATH) == "export LD_LIBRARY_PATH=$F126/lib64:/usr/lib/aarch64-linux-gnu/nvidia:/opt/x" ]] \
    && ok "xavier-cuda-env on r36 with 12.6: 12.6 lib64 and the R36 driver dir, 12.2 entries dropped" || bad "r36 12.6 LD_LIBRARY_PATH wrong"
  [[ $(env PATH="$B:$PATH" XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="$F126" XAVIER_CUDA_HEADERS="$FH" sh "$ENVW" --cuda 12.2 --print | grep CUDA_HOME) == 'export CUDA_HOME=/usr/local/cuda-12.2 CUDA_PATH=/usr/local/cuda-12.2' ]] \
    && ok "xavier-cuda-env --cuda 12.2 on r36: explicit 12.2 escape hatch" || bad "12.2 escape hatch broken"
  # the login-shell snippet: sourced, then LD_LIBRARY_PATH printed
  prof() { env XAVIER_RUN="$R" XAVIER_ETC="$E" XAVIER_CUDA_126="${C126:-$N126}" XAVIER_CUDA_HEADERS="$FH" LD_LIBRARY_PATH="$1" sh -c ". '$PROFILE'; printf '%s' \"\${LD_LIBRARY_PATH-UNSET}\""; }
  printf 'r35\n' >"$R/userland"
  [[ $(prof /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64) == /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64 ]] && ok "profile.d on r35: LD_LIBRARY_PATH untouched (primary keeps the 12.2 compat first)" || bad "profile.d changed the r35 environment"
  printf 'r36\n' >"$R/userland"
  [[ $(prof /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64:/opt/x) == /usr/local/cuda-12.2/lib64:/opt/x ]] && ok "profile.d on r36 without 12.6: the 12.2 compat dir is removed" || bad "profile.d r36 fallback result: $(prof /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64:/opt/x)"
  [[ $(prof /usr/local/cuda-12.2/compat) == UNSET ]] && ok "profile.d on r36 without 12.6: an LD_LIBRARY_PATH that held only the compat dir is unset" || bad "profile.d left an empty LD_LIBRARY_PATH"
  printf 'R36_CUDA_COMPAT=12.6\n' >"$E/xavier/userland.conf"
  [[ $(prof /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64) == /usr/local/cuda-12.6/compat:/usr/local/cuda-12.2/lib64 ]] && ok "profile.d on r36 without 12.6 with R36_CUDA_COMPAT=12.6: 12.6 compat first" || bad "profile.d 12.6 fallback result wrong"
  rm -f "$E/xavier/userland.conf"
  C126=$F126
  [[ $(prof /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64:/opt/x) == "$F126/lib64:/usr/lib/aarch64-linux-gnu/nvidia:/opt/x" ]] && ok "profile.d on r36 with 12.6: 12.6 lib64 and the R36 driver dir, 12.2 entries dropped" || bad "profile.d r36 12.6 result: $(prof /usr/local/cuda-12.2/compat:/usr/local/cuda-12.2/lib64:/opt/x)"
  [[ $(prof /usr/local/cuda-12.2/compat) == "$F126/lib64:/usr/lib/aarch64-linux-gnu/nvidia" ]] && ok "profile.d on r36 with 12.6: a compat-only LD_LIBRARY_PATH is replaced" || bad "profile.d 12.6 replacement wrong"
  unset C126
  rm -f "$R/userland"
  [[ $(prof /usr/local/cuda-12.2/compat) == /usr/local/cuda-12.2/compat ]] && ok "profile.d without the run state file: untouched" || bad "profile.d acted without the run state"
}

# ---------------------------------------------------------------- 4. extlinux label mainline-l3 on a fixture file
label_tests() {
  local X=$T/extlinux.conf K=$T/kdir stock cur l12 P U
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
  if command -v dtc >/dev/null 2>&1; then
    printf '/dts-v1/; / { };\n' | dtc -q -I dts -O dtb -p 65536 -o "$K/tegra194-p2972-0000.dtb"
    check "add arch-usb" "${L[@]}" add --partuuid "$U" --no-device-check --extlinux "$X"
    check "add mainline-l1 (file checks on)" "${L[@]}" add --target mainline-l1 --partuuid "$U" --no-device-check --kdir "$K" --krel 6.18.63-xavier1
    check "add mainline-l2 (file checks on)" "${L[@]}" add --target mainline-l2 --partuuid "$U" --no-device-check --kdir "$K" --krel 6.18.63-xavier1
    l12=$(cat "$X")
    check "add mainline-l3 (file checks on, default krel 6.18.63-xavier1-gpu)" "${L[@]}" add --target mainline-l3 --partuuid "$P" --no-device-check --kdir "$K"
    mv "$K/Image-$KREL" "$K/x.img"
    check_fail "add mainline-l3 without the gpu Image is refused (file check)" "${L[@]}" add --target mainline-l3 --partuuid "$P" --no-device-check --kdir "$K"
    mv "$K/x.img" "$K/Image-$KREL"
  else
    check "add arch-usb" "${L[@]}" add --partuuid "$U" --no-device-check --extlinux "$X"
    check "add mainline-l1 (--extlinux, no file checks)" "${L[@]}" add --target mainline-l1 --partuuid "$U" --no-device-check --extlinux "$X"
    check "add mainline-l2 (--extlinux, no file checks)" "${L[@]}" add --target mainline-l2 --partuuid "$U" --no-device-check --extlinux "$X"
    l12=$(cat "$X")
    check "add mainline-l3 (--extlinux, no file checks)" "${L[@]}" add --target mainline-l3 --partuuid "$P" --no-device-check --extlinux "$X"
  fi
  cur=$(cat "$X")
  check "menu is 0 primary, 1 arch-usb, 2 L1, 3 L2, 4 L3" bash -c "bash '$LABEL' status --extlinux '$X' | grep -Fx -e '  0 = primary  [DEFAULT]' -e '  1 = arch-usb' -e '  2 = arch-mainline-L1' -e '  3 = arch-mainline-L2' -e '  4 = arch-mainline-L3' | wc -l | grep -qx 5"
  check "DEFAULT/TIMEOUT unchanged" bash -c "grep -qx 'DEFAULT primary' '$X' && grep -qx 'TIMEOUT 30' '$X'"
  check "L3 cmdline: NVMe PARTUUID, blacklist of the GPU stack, no cma=, no initrd, no panic=, console=ttyTCU0 last console" bash -c "
    b=\$(awk '/BEGIN xavier-arch-mainline-L3/{f=1} f{print} /END xavier-arch-mainline-L3/{exit}' '$X')
    l=\$(printf '%s\n' \"\$b\" | grep 'APPEND')
    [[ \$l == *root=PARTUUID=$P* && \$l == *efi=noruntime* && \$l == *'console=tty0 console=ttyTCU0,115200n8'* && \$l == *modprobe.blacklist=host1x,host1x_fence,host1x_nvhost,nvmap,nvgpu,nvhwpm,nvidia,tegra_dce,tsecriscv* ]] &&
    [[ \$l != *cma=* && \$l != *panic=* && \$l != *initrd* && \$b != *INITRD* ]]"
  check "L3 label: MENU, LINUX, FDT of the gpu kernel" bash -c "
    b=\$(awk '/BEGIN xavier-arch-mainline-L3/{f=1} f{print} /END xavier-arch-mainline-L3/{exit}' '$X')
    [[ \$b == *'MENU LABEL Arch Linux ARM (NVMe, mainline 6.18.63-xavier1-gpu, E3 GPU)'* && \$b == *'LINUX $K/Image-6.18.63-xavier1-gpu'* && \$b == *'FDT $K/tegra194-p2972-0000.dtb'* ]]"
  [[ $cur == "$l12"* ]] && ok "L1/L2 blocks byte-identical (prefix of the file) after adding L3" || bad "adding L3 changed the L1/L2 part of the file"
  check "add L3 again: no change" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l3 --partuuid '$P' --no-device-check --kdir '$K' | grep -q 'no change'"
  [[ $(cat "$X") == "$cur" ]] && ok "  file byte-identical after the second add" || bad "  file changed on the second add"
  check "render mainline-l3 prints the block (read only)" bash -c "bash '$LABEL' render --target mainline-l3 --partuuid '$P' --extlinux '$X' | grep -q 'LABEL arch-mainline-L3'"
  check "uppercase PARTUUID is lowercased (NVIDIA's initrd path wants [0-9a-f])" bash -c "bash '$LABEL' render --target mainline-l3 --partuuid '${P^^}' --extlinux '$X' | grep -q 'root=PARTUUID=$P '"
  check "remove L3 leaves L1, L2 and arch-usb" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l3 >/dev/null && ! grep -q 'arch-mainline-L3' '$X' && grep -q 'arch-mainline-L1' '$X' && grep -q 'arch-mainline-L2' '$X' && grep -q 'arch-usb' '$X' && [[ \$(cat '$X') == '$l12' ]]"
  check "remove L2, L1 and arch-usb gives back the stock file" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l2 >/dev/null && $SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l1 >/dev/null && $SUDO env EXTLINUX='$X' bash '$LABEL' remove >/dev/null && [[ \$(sha256sum <'$X') == '$stock' ]]"
  check "L3 alone on the stock file, then remove: stock file restored" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l3 --partuuid '$P' --no-device-check --extlinux '$X' >/dev/null && $SUDO env EXTLINUX='$X' bash '$LABEL' remove --target mainline-l3 >/dev/null && [[ \$(sha256sum <'$X') == '$stock' ]]"
  check "L3 --extra-args appends one change" bash -c "$SUDO env EXTLINUX='$X' bash '$LABEL' add --target mainline-l3 --partuuid '$P' --no-device-check --extlinux '$X' --extra-args 'panic=30' >/dev/null && grep -q 'tsecriscv panic=30' '$X'"
  $SUDO env EXTLINUX="$X" bash "$LABEL" remove --target mainline-l3 >/dev/null
  check "L3 --kdir/--krel defaults on --extlinux (no file checks)" bash -c "bash '$LABEL' render --target mainline-l3 --partuuid '$P' --extlinux '$X' | grep -q 'LINUX /boot/omarchy/mainline-6.18.63-gpu/Image-6.18.63-xavier1-gpu'"
  check "L1 defaults unchanged (kdir mainline-6.18.63, krel 6.18.63-xavier1)" bash -c "bash '$LABEL' render --target mainline-l1 --partuuid '$U' --extlinux '$X' | grep -q 'LINUX /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1\$'"
  check_fail "unknown target refused" bash "$LABEL" render --target mainline-l9 --partuuid "$P" --extlinux "$X"
}

# ---------------------------------------------------------------- 5. stage / config on a loop-mounted ext4 fixture
snap() { # snap NAME: content, mode, size, mtime, link target of every non-directory + the directory names, read-only mount
  mkdir -p "$T/ro"
  $SUDO mount -o ro "$LOOP" "$T/ro"
  ( cd "$T/ro" && $SUDO find . -mindepth 1 \( -type d -printf 'D %p\n' -o ! -type d -printf '%y %p %m %s %T@ %l\n' \) | grep -v '^D ./lost+found' | sort ) >"$T/snap.$1"
  $SUDO umount "$T/ro"
}
st() { # st ARGS...: run stage_mainline_e3.sh --root on the mounted fixture, unmount again; exit status of the script
  local rc=0
  $SUDO mount "$LOOP" "$T/mnt"
  $SUDO bash "$STAGE" "$@" --root "$T/mnt" || rc=$?
  $SUDO umount "$T/mnt"
  return $rc
}
rw() { $SUDO mount "$LOOP" "$T/mnt"; "$@"; local rc=$?; $SUDO umount "$T/mnt"; return $rc; }

loop_tests() {
  local have_art=1 f
  for f in boot modules; do [[ -f $ART/xavier-mainline-gpu-$f-$KREL.tar.zst ]] || have_art=0; done; [[ -f $ART/xavier-mainline-gpu-oot-modules-$KREL-nvhost1.tar.zst ]] || have_art=0
  mkdir -p "$T/mnt" "$T/ro"
  truncate -s 480M "$T/app.img"
  mkfs.ext4 -q -L NVME-APP-TEST -O ^metadata_csum_seed "$T/app.img" 2>/dev/null || mkfs.ext4 -q -L NVME-APP-TEST "$T/app.img"
  LOOP=$($SUDO losetup -f --show "$T/app.img")
  $SUDO mount "$LOOP" "$T/mnt"
  $SUDO bash -c "cd '$T/mnt' && mkdir -p etc/systemd/system/multi-user.target.wants etc/xavier boot/extlinux boot/omarchy usr/local/sbin usr/lib/modules/5.10.216-tegra usr/lib/systemd/system usr/bin &&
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
  snap 1
  ! cmp -s "$T/snap.0" "$T/snap.1" && ok "  the fixture changed" || bad "  the fixture did not change"
  $SUDO mount -o ro "$LOOP" "$T/mnt"
  check "  xavier-gpu-load is executable" test -x "$T/mnt/usr/local/sbin/xavier-gpu-load"
  check "  unit enabled by symlink" test "$(readlink "$T/mnt/etc/systemd/system/multi-user.target.wants/xavier-gpu-load.service")" = /etc/systemd/system/xavier-gpu-load.service
  check "  gpu.conf autoload no" grep -qx 'GPU_AUTOLOAD=no' "$T/mnt/etc/xavier/gpu.conf"
  check "  sddm drop-in installed" grep -Fxq 'ConditionKernelVersion=!*-gpu' "$T/mnt/etc/systemd/system/sddm.service.d/20-xavier-l3-nogpu.conf"
  check "  /lib -> usr/lib symlink intact" test "$(readlink "$T/mnt/lib")" = usr/lib
  check "  no etc/modprobe.d file written" test ! -e "$T/mnt/etc/modprobe.d"
  check "  no etc/modules-load.d file written" test ! -e "$T/mnt/etc/modules-load.d"
  check "  unit: ExecStart is the loader, kernel gate present, enabled in multi-user.target.wants" bash -c "grep -Fxq 'ExecStart=/usr/local/sbin/xavier-gpu-load auto' '$T/mnt/etc/systemd/system/xavier-gpu-load.service' && grep -Fxq 'ConditionKernelVersion=*-gpu' '$T/mnt/etc/systemd/system/xavier-gpu-load.service' && test \"\$(readlink '$T/mnt/etc/systemd/system/multi-user.target.wants/xavier-gpu-load.service')\" = /etc/systemd/system/xavier-gpu-load.service"
  $SUDO umount "$T/mnt"
  check "config again" st config
  ! grep -q 'wrote' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
  snap 2; cmp -s "$T/snap.1" "$T/snap.2" && ok "  fixture identical (content, mode, mtime) after the second run" || bad "  fixture changed on the second run"
  check "autoload on" st autoload on
  rw grep -qx 'GPU_AUTOLOAD=yes' "$T/mnt/etc/xavier/gpu.conf" && ok "  GPU_AUTOLOAD=yes" || bad "  autoload not set"
  check "nvidia on" st nvidia on
  rw grep -qx 'GPU_NVIDIA=yes' "$T/mnt/etc/xavier/gpu.conf" && ok "  GPU_NVIDIA=yes" || bad "  nvidia not set"
  check "config keeps the user-edited gpu.conf" st config
  rw grep -qx 'GPU_AUTOLOAD=yes' "$T/mnt/etc/xavier/gpu.conf" && ok "  edit survived" || bad "  edit lost"
  check "config --replace refreshes it" st config --replace
  rw grep -qx 'GPU_AUTOLOAD=no' "$T/mnt/etc/xavier/gpu.conf" && ok "  back to GPU_AUTOLOAD=no" || bad "  not refreshed"
  check_fail "autoload needs on|off" st autoload maybe
  check "unconfig" st unconfig
  snap 3; cmp -s "$T/snap.0" "$T/snap.3" && ok "  fixture identical to the original after unconfig (files, modes, mtimes, dirs)" || { bad "  fixture differs after unconfig"; diff "$T/snap.0" "$T/snap.3" | head; }
  # a foreign file with a managed name is never replaced
  $SUDO mount "$LOOP" "$T/mnt"; printf '#!/bin/sh\necho foreign\n' | $SUDO tee "$T/mnt/usr/local/sbin/xavier-gpu-load" >/dev/null; $SUDO umount "$T/mnt"
  check_fail "config refuses a foreign xavier-gpu-load" st config
  $SUDO mount -o ro "$LOOP" "$T/mnt"; grep -q foreign "$T/mnt/usr/local/sbin/xavier-gpu-load" && ok "  foreign file untouched" || bad "  foreign file was modified"; $SUDO umount "$T/mnt"
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO rm -f "$T/mnt/usr/local/sbin/xavier-gpu-load"; $SUDO umount "$T/mnt"
  # no sddm in the rootfs: the drop-in is skipped, unconfig still round-trips
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO mv "$T/mnt/usr/lib/systemd/system/sddm.service" "$T/mnt/usr/lib/systemd/system/sddm.service.off"; $SUDO umount "$T/mnt"
  snap 4
  check "config without sddm.service skips the drop-in" st config
  grep -q 'skip etc/systemd/system/sddm.service.d' "$T/last.out" && ok "  skip line printed" || bad "  no skip line"
  check "unconfig without sddm.service" st unconfig
  snap 5; cmp -s "$T/snap.4" "$T/snap.5" && ok "  round trip identical without sddm" || bad "  round trip differs without sddm"
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO mv "$T/mnt/usr/lib/systemd/system/sddm.service.off" "$T/mnt/usr/lib/systemd/system/sddm.service"; $SUDO umount "$T/mnt"

  # ---- stage / unstage (needs the real tarballs)
  if ((!have_art)); then echo "skip stage tests: no gpu tarballs in $ART"; check "e2fsck -fn on the fixture is clean" $SUDO e2fsck -fn "$LOOP"; return 0; fi
  snap 0
  check "stage --dry-run" st stage --dir "$ART" --dry-run
  grep -q '\[dry-run\]' "$T/last.out" && ok "  dry-run lines printed" || bad "  no dry-run lines"
  snap 1; cmp -s "$T/snap.0" "$T/snap.1" && ok "  stage --dry-run changed nothing" || { bad "  stage --dry-run changed the fixture"; diff "$T/snap.0" "$T/snap.1" | head -5; }
  # wrong sha: a copy of the boot tarball with one byte appended
  mkdir -p "$T/bad"; for f in xavier-mainline-gpu-modules-$KREL.tar.zst xavier-mainline-gpu-oot-modules-$KREL-nvhost1.tar.zst; do ln -sf "$ART/$f" "$T/bad/"; done
  { cat "$ART/xavier-mainline-gpu-boot-$KREL.tar.zst"; printf x; } >"$T/bad/xavier-mainline-gpu-boot-$KREL.tar.zst"
  check_fail "stage refuses a tarball with a wrong sha256" st stage --dir "$T/bad"
  snap 1; cmp -s "$T/snap.0" "$T/snap.1" && ok "  nothing written before the refusal" || bad "  the refusal came after writes"
  check "stage" st stage --dir "$ART"
  snap 2
  $SUDO mount -o ro "$LOOP" "$T/mnt"
  check "  Image sha256" bash -c "[[ \$(sha256sum '$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL' | cut -d' ' -f1) == 7c7ab4aa018523e45f04ba3cf2f8960d70f268954135b0729312cc6e1f0b3166 ]]"
  check "  padded DTB sha256" bash -c "[[ \$(sha256sum '$T/mnt/boot/omarchy/mainline-6.18.63-gpu/tegra194-p2972-0000.dtb' | cut -d' ' -f1) == 5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8 ]]"
  check "  merged modules.dep sha256" bash -c "[[ \$(sha256sum '$T/mnt/usr/lib/modules/$KREL/modules.dep' | cut -d' ' -f1) == bce66e2db2c83cc3785e12300b579f09bcd741b52517b970413ffda57d95dcd0 ]]"
  check "  938 files in the module dir" bash -c "[[ \$(find '$T/mnt/usr/lib/modules/$KREL' ! -type d | wc -l) == 938 ]]"
  check "  12 OOT modules under updates/" bash -c "[[ \$(find '$T/mnt/usr/lib/modules/$KREL/updates' -name '*.ko' | wc -l) == 12 ]]"
  check "  nvgpu is signed (module signature marker)" bash -c "tail -c 28 '$T/mnt/usr/lib/modules/$KREL/updates/nvgpu.ko' | grep -q 'Module signature appended'"
  check "  the stock module dir is untouched" test -d "$T/mnt/usr/lib/modules/5.10.216-tegra"
  check "  /lib -> usr/lib intact" test "$(readlink "$T/mnt/lib")" = usr/lib
  if command -v modinfo >/dev/null 2>&1; then
    check "  modinfo -b finds nvgpu with the gpu vermagic" bash -c "modinfo -b '$T/mnt' -k $KREL -F vermagic nvgpu | grep -q '^6.18.63-xavier1-gpu '"
  fi
  $SUDO umount "$T/mnt"
  check "stage again" st stage --dir "$ART"
  ! grep -q -E 'wrote |extract |\[dry-run\]' "$T/last.out" && ok "  second run wrote nothing" || { bad "  second run wrote something"; cat "$T/last.out"; }
  snap 3; cmp -s "$T/snap.2" "$T/snap.3" && ok "  fixture identical after the second stage" || bad "  fixture changed on the second stage"
  check "status runs on the staged fixture" st status --dir "$ART"
  grep -q 'merged (kernel+OOT) OK' "$T/last.out" && ok "  status reports the merged modules.dep" || bad "  status does not report the merged modules.dep"
  # a half-done earlier attempt (kernel modules only = wrong order) must be refused, --replace repairs it
  $SUDO mount "$LOOP" "$T/mnt"
  $SUDO rm -rf "$T/mnt/usr/lib/modules/$KREL"
  zstd -dc "$ART/xavier-mainline-gpu-modules-$KREL.tar.zst" | $SUDO tar -xpf - -C "$T/mnt/usr/lib" --strip-components=1 "lib/modules/$KREL"
  $SUDO umount "$T/mnt"
  check_fail "stage refuses a module dir with the kernel-only modules.dep" st stage --dir "$ART"
  check "stage --replace repairs it" st stage --dir "$ART" --replace
  snap 3; cmp -s "$T/snap.2" "$T/snap.3" && ok "  identical to the clean stage (content, mode, size; mtimes of extracted files differ only by extraction time)" || { echo "     (diff ignoring mtimes below)"; diff <(cut -d' ' -f1-4,6- "$T/snap.2") <(cut -d' ' -f1-4,6- "$T/snap.3") >/dev/null && ok "  same files, modes and sizes after --replace" || bad "  --replace result differs"; }
  # a different existing Image is never overwritten
  $SUDO mount "$LOOP" "$T/mnt"; printf 'other' | $SUDO tee "$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL" >/dev/null; $SUDO umount "$T/mnt"
  check_fail "stage refuses to overwrite a different Image" st stage --dir "$ART"
  rw grep -q other "$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL" && ok "  the foreign Image is untouched" || bad "  the Image was overwritten"
  $SUDO mount "$LOOP" "$T/mnt"; $SUDO rm -f "$T/mnt/boot/omarchy/mainline-6.18.63-gpu/Image-$KREL"; $SUDO umount "$T/mnt"
  check "stage restores the Image" st stage --dir "$ART"
  check "unstage --dry-run" st unstage --dry-run
  snap 3
  check "unstage" st unstage
  snap 6; cmp -s "$T/snap.0" "$T/snap.6" && ok "  fixture identical to the original after unstage (files, modes, mtimes, dirs)" || { bad "  fixture differs after unstage"; diff "$T/snap.0" "$T/snap.6" | head; }
  check "unstage again: nothing left, no error" st unstage
  # whole round trip: stage + config, then unconfig + unstage
  st stage --dir "$ART" >/dev/null && st config >/dev/null && ok "  stage then config" || bad "  stage/config failed"
  st unconfig >/dev/null && st unstage >/dev/null && ok "  unconfig then unstage" || bad "  unconfig/unstage failed"
  snap 7; cmp -s "$T/snap.0" "$T/snap.7" && ok "  fixture identical to the original after the full round trip" || { bad "  fixture differs after the full round trip"; diff "$T/snap.0" "$T/snap.7" | head; }
  check "e2fsck -fn on the fixture is clean" $SUDO e2fsck -fn "$LOOP"
}

payload_tests
loader_tests
selector_tests
label_tests
if ((SKIP_LOOP)); then echo "skip loop-mounted fixture (SKIP_LOOP=1)"; else loop_tests; fi
echo "---- passed $PASS, failed $FAIL"
((FAIL == 0))
