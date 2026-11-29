#!/usr/bin/env bash
# container-test.sh - install the R36 userland packages next to the R35 ones in a throw-away ALARM aarch64 container (qemu-user) and check
# that the two coexist and that the per-boot selector gives exactly the right ld.so state for each kernel. Off-board, no GPU: it proves file
# layout, conflicts, loader resolution and reversibility, not CUDA. Owner: E3Prep (report 21).
#
#   container-test.sh PKGDIR [R35DIR]
#     PKGDIR   the built l4t-r36-*/cuda-compat-12-*/xavier-userland-select *.pkg.tar.zst (build_packages.sh build l4t-r36/...)
#     R35DIR   the R35 repo (default $XB/repo, XB=~/xavier-build/rootfs): l4t-core l4t-cuda l4t-3d-core l4t-firmware l4t-init l4t-tools l4t-nvpmodel
# Env: CPUS (default 3) MEM (default 6g) BUILDER (image, default xavier-alarm-builder) OUT (log dir, default ./out) NAMCAP=0 (skip namcap)
# Steps (each prints PASS/FAIL): pacman -Syu (a full upgrade: the builder image is older than the mirror), R35 install + ld.so baseline,
# R36 install (file conflicts), ld.so unchanged by the install, selector on the stock kernel (nothing changes), on 6.18.63-xavier1-gpu (R36
# dir first, libcuda resolves libnvrm_* to nvidia/), back to stock (ld.so.cache byte-identical to the baseline), unresolved NEEDED of every R36
# ELF, pacman -Qkk, namcap, systemd-analyze verify of the unit, removal of the R36 packages leaves the R35 state.
set -euo pipefail

PKGDIR=${1:?usage: container-test.sh PKGDIR [R35DIR]}
R35=${2:-$HOME/xavier-build/rootfs/repo}
CPUS=${CPUS:-3} MEM=${MEM:-6g} BUILDER=${BUILDER:-xavier-alarm-builder} OUT=${OUT:-$PWD/out}
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/../../.." && pwd)        # xavier_os/
mkdir -p "$OUT"
[[ -d $PKGDIR && -d $R35 ]] || { echo "PKGDIR or R35DIR missing" >&2; exit 2; }

inner='
set -uo pipefail
PASS=0 FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS $*"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL $*"; }
sed -i "s/^#DisableSandboxFilesystem/DisableSandboxFilesystem/;s/^#DisableSandboxSyscalls/DisableSandboxSyscalls/" /etc/pacman.conf
echo "== pacman -Syu"; pacman -Syu --noconfirm --noprogressbar 2>&1 | tail -4
[ "${NAMCAP:-1}" = 0 ] || pacman -S --noconfirm --needed --noprogressbar namcap 2>&1 | tail -2
# l4t-firmware 35.6.5 declares conflicts=(linux-firmware-nvidia linux-firmware-broadcom) on purpose (xavier_os/packages/l4t): the board has no linux-firmware
pacman -Rdd --noconfirm --noprogressbar $(pacman -Qq | grep "^linux-firmware") >/dev/null 2>&1 || true
R35PK=; for n in l4t-core l4t-cuda l4t-3d-core l4t-firmware l4t-tools l4t-nvpmodel l4t-init; do R35PK="$R35PK $(ls /r35/$n-3*.pkg.tar.zst)"; done
echo "== 1. R35 userland"
if pacman -U --noconfirm --noprogressbar $R35PK >/tmp/r35.log 2>&1; then ok "R35 packages install"; else bad "R35 packages install"; tail -15 /tmp/r35.log; fi
ldconfig
ldconfig -p | grep -E "libnvrm_gpu|libcuda\.so|libnvos" | sort >/tmp/ldp.base
cat /tmp/ldp.base
grep -q "/tegra/libnvrm_gpu.so" /tmp/ldp.base && ! grep -q "/nvidia/" /tmp/ldp.base && ok "baseline: libnvrm_gpu resolves to tegra/ only" || bad "baseline cache unexpected"
sha256sum /etc/ld.so.cache | cut -d" " -f1 >/tmp/cache.base
ls /etc/ld.so.conf.d >/tmp/confd.base; pacman -Qq >/tmp/pkgs.base
echo "== 2. R36 userland (file conflicts with R35)"
P=; for n in l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select cuda-compat-12-6 cuda-compat-12-9; do P="$P $(ls /e3/$n-[0-9]*.pkg.tar.zst)"; done
if pacman -U --noconfirm --noprogressbar $P >/tmp/r36.log 2>&1; then ok "R36 packages install next to R35 (no file conflicts)"; else bad "R36 packages install"; tail -20 /tmp/r36.log; fi
grep -iE "warning|conflict" /tmp/r36.log | head -5
pacman -Qk $(pacman -Qq | grep -E "^(l4t-r36|cuda-compat-12-[69]|xavier-userland)") 2>&1 | grep -v " 0 missing" && bad "pacman -Qk reports missing files" || ok "pacman -Qk: every packaged file is present"
pacman -Qkk $(pacman -Qq | grep -E "^(l4t-r36|cuda-compat-12-[69]|xavier-userland)") 2>&1 | grep -E "warning|error" | grep -v "/etc/profile.d\|userland.conf" | head -5
[ -d /usr/lib/aarch64-linux-gnu/tegra ] && [ ! -L /usr/lib/aarch64-linux-gnu/tegra ] && ok "tegra/ is still the R35 real directory (not replaced by the deb symlink)" || bad "tegra/ was replaced"
[ -e /usr/lib/aarch64-linux-gnu/nvidia/libnvrm_gpu.so ] && [ -e /usr/lib/aarch64-linux-gnu/nvidia/libcuda.so.1 ] && ok "R36 libnvrm_gpu.so and libcuda.so.1 are in nvidia/" || bad "R36 libs missing"
ldconfig -p | grep -E "libnvrm_gpu|libcuda\.so|libnvos" | sort >/tmp/ldp.after
cmp -s /tmp/ldp.base /tmp/ldp.after && ok "installing the R36 packages did not change what ldconfig -p resolves (primary unchanged)" || { bad "ldconfig -p changed by the install"; diff /tmp/ldp.base /tmp/ldp.after; }
sha256sum /etc/ld.so.cache | grep -q "$(cat /tmp/cache.base)" && ok "/etc/ld.so.cache byte-identical after the R36 install" || bad "ld.so.cache changed by the install"
[ ! -e /etc/ld.so.conf.d/00-xavier-userland.conf ] && ok "no ld.so.conf.d entry for R36 on the stock state" || bad "ld.so.conf.d entry present on the stock state"
[ -L /usr/lib/systemd/system/sysinit.target.wants/xavier-userland-select.service ] && ok "selector unit enabled in sysinit.target.wants" || bad "unit not enabled"
echo "== 3. selector on the stock kernel (5.10.216-tegra)"
XAVIER_UNAME_R=5.10.216-tegra XAVIER_CMDLINE=/dev/null XAVIER_RUN=/tmp/run xavier-userland-select status
XAVIER_UNAME_R=5.10.216-tegra XAVIER_CMDLINE=/dev/null XAVIER_RUN=/tmp/run xavier-userland-select apply 2>&1 | tail -2
sha256sum /etc/ld.so.cache | grep -q "$(cat /tmp/cache.base)" && [ ! -e /etc/ld.so.conf.d/00-xavier-userland.conf ] && ok "stock boot: ld.so state unchanged" || bad "stock boot changed ld.so state"
echo "== 4. selector on the E3 kernel (6.18.63-xavier1-gpu)"
XAVIER_UNAME_R=6.18.63-xavier1-gpu XAVIER_CMDLINE=/dev/null XAVIER_RUN=/tmp/run xavier-userland-select apply 2>&1 | tail -3
ldconfig -p | grep -E "libnvrm_gpu|libnvrm_mem|libnvos|libcuda\.so|libnvidia-ptxjit|libnvidia-nvvm" | sort
ls -l /etc/ld.so.conf.d/00-xavier-userland.conf
r=$(ldd /usr/lib/aarch64-linux-gnu/nvidia/libcuda.so.1.1 2>&1 | grep -E "libnvrm_(gpu|mem)")
echo "$r"
echo "$r" | grep -q "/usr/lib/aarch64-linux-gnu/nvidia/libnvrm_gpu.so" && echo "$r" | grep -q "/usr/lib/aarch64-linux-gnu/nvidia/libnvrm_mem.so" && ok "R36 boot: libcuda.so.1.1 resolves libnvrm_gpu/libnvrm_mem to nvidia/ (R36 first in the cache)" || bad "R36 boot: libnvrm_* not resolved to nvidia/"
r2=$(ldd /usr/lib/aarch64-linux-gnu/tegra/libcuda.so.1.1 2>&1 | grep -E "libnvrm_gpu")
echo "R35 libcuda under the R36 cache state: $r2"
echo "(documented: while the R36 state is active EVERY process resolves libnvrm_* to nvidia/, including R35 binaries such as nvpmodel: ldd /usr/bin/nvpmodel -> $(ldd /usr/bin/nvpmodel 2>&1 | grep -E "nvsocsys" | tr -s " "))"
XAVIER_UNAME_R=6.18.63-xavier1-gpu XAVIER_CMDLINE=/dev/null XAVIER_RUN=/tmp/run xavier-userland-select apply 2>&1 | tail -1
echo "== 5. unresolved NEEDED of every R36 ELF (R36 state active)"
n=0
for f in /usr/lib/aarch64-linux-gnu/nvidia/*.so* /usr/local/cuda-12.6/compat/*.so* /usr/local/cuda-12.9/compat/*.so*; do
  [ -L "$f" ] && continue; [ -f "$f" ] || continue
  n=$((n + 1))
  # a compat directory is used through LD_LIBRARY_PATH (xavier-cuda-env), so its own libs resolve each other there
  u=$(LD_LIBRARY_PATH=${f%/*} ldd "$f" 2>&1 | grep "not found" | sed "s/^[[:space:]]*//" | tr "\n" ";")
  [ -z "$u" ] || echo "  $f: $u"
done > /tmp/unresolved.txt
cat /tmp/unresolved.txt
[ ! -s /tmp/unresolved.txt ] && ok "ldd: no unresolved NEEDED in any of the $n packaged ELF files (R36 state active; compat dirs via LD_LIBRARY_PATH)" || bad "ldd: unresolved NEEDED (listed above)"
echo "== 6. back to the stock kernel"
XAVIER_UNAME_R=5.10.216-tegra XAVIER_CMDLINE=/dev/null XAVIER_RUN=/tmp/run xavier-userland-select apply 2>&1 | tail -2
[ ! -e /etc/ld.so.conf.d/00-xavier-userland.conf ] && sha256sum /etc/ld.so.cache | grep -q "$(cat /tmp/cache.base)" && ok "after R36 -> stock: no link and ld.so.cache byte-identical to the R35 baseline" || bad "stock boot after an R36 boot did not restore ld.so.cache"
ldconfig -p | grep -E "libnvrm_gpu|libcuda\.so|libnvos" | sort | cmp -s - /tmp/ldp.base && ok "ldconfig -p equals the baseline again" || bad "ldconfig -p differs from the baseline"
echo "== 7. systemd-analyze verify (selector unit; E3 overlay unit + loader as printed by stage_mainline_e3.sh)"
bash /src/scripts/usb/stage_mainline_e3.sh print unit >/etc/systemd/system/xavier-gpu-load.service
bash /src/scripts/usb/stage_mainline_e3.sh print loader >/usr/local/sbin/xavier-gpu-load; chmod 755 /usr/local/sbin/xavier-gpu-load
mkdir -p /etc/xavier; bash /src/scripts/usb/stage_mainline_e3.sh print conf >/etc/xavier/gpu.conf
v=$(systemd-analyze verify --man=no /usr/lib/systemd/system/xavier-userland-select.service /etc/systemd/system/xavier-gpu-load.service 2>&1 | grep -E "xavier-" || true)
echo "${v:-(no complaint about the two xavier units)}"
[ -z "$v" ] && ok "systemd-analyze verify: no complaint about xavier-userland-select.service / xavier-gpu-load.service" || bad "systemd-analyze verify complained"
l=$(/usr/local/sbin/xavier-gpu-load auto 2>&1; echo "rc=$?")
echo "$l"
case $l in *"not a *-gpu kernel: nothing to do"*"rc=0") ok "xavier-gpu-load on this (non -gpu) kernel: does nothing, exit 0" ;; *) bad "xavier-gpu-load acted on a non -gpu kernel" ;; esac
rm -f /etc/systemd/system/xavier-gpu-load.service /usr/local/sbin/xavier-gpu-load /etc/xavier/gpu.conf
echo "== 8. file lists"
for p in l4t-r36-core l4t-r36-cuda l4t-r36-3d-core l4t-r36-jetson-cuda-runtime xavier-userland-select cuda-compat-12-6 cuda-compat-12-9; do
  echo "-- $p ($(pacman -Qi $p | grep "Installed Size" | cut -d: -f2))"; pacman -Ql $p | awk "{print \$2}" | grep -v "/\$" | head -${LIST:-60}
done
echo "== 9. namcap"
if [ "${NAMCAP:-1}" != 0 ]; then
  for f in /e3/*.pkg.tar.zst; do
    echo "-- ${f##*/}"; namcap "$f" >/tmp/nc.txt 2>&1
    echo "   $(wc -l </tmp/nc.txt) lines; classes: $(sed -E "s/^[^ ]+ ([EW]): ([A-Za-z ]+).*/\1 \2/" /tmp/nc.txt | sort | uniq -c | sort -rn | head -8 | tr "\n" ";")"
    grep -vE "outside of a valid path|non-standard directory|lacks FULL RELRO|lacks PIE|lacks.*NX" /tmp/nc.txt | head -25
  done
fi
echo "== 10. removal"
pacman -R --noconfirm --noprogressbar cuda-compat-12-9 cuda-compat-12-6 l4t-r36-jetson-cuda-runtime l4t-r36-cuda l4t-r36-3d-core l4t-r36-core xavier-userland-select >/tmp/rm.log 2>&1 && ok "R36 packages removed" || { bad "removal"; tail /tmp/rm.log; }
ls /etc/ld.so.conf.d >/tmp/confd.after; cmp -s /tmp/confd.base /tmp/confd.after && ok "ld.so.conf.d back to the baseline" || bad "ld.so.conf.d differs after removal"
pacman -Qq | cmp -s - /tmp/pkgs.base && ok "package list back to the R35 baseline" || bad "package list differs"
[ ! -e /usr/lib/aarch64-linux-gnu/nvidia ] && ok "usr/lib/aarch64-linux-gnu/nvidia gone" || { bad "nvidia/ left behind"; ls /usr/lib/aarch64-linux-gnu/nvidia | head; }
echo "---- passed $PASS failed $FAIL"
[ $FAIL -eq 0 ]
'

nice -n 19 docker run --rm --platform linux/arm64 --security-opt label=disable --cpus "$CPUS" --memory "$MEM" \
  -e NAMCAP="${NAMCAP:-1}" -v "$PKGDIR:/e3:ro" -v "$R35:/r35:ro" -v "$src:/src:ro" "$BUILDER:latest" bash -c "$inner" 2>&1 | tee "$OUT/container-test.log"
exit "${PIPESTATUS[0]}"
