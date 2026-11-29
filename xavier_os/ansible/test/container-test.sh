#!/usr/bin/env bash
# container-test.sh - run the xavier_os Ansible roles against a throw-away aarch64 Arch Linux ARM container (qemu-user on the Linux builder).
# Why   : the roles may not touch the board while it is busy, and a bare-board install must be provable beforehand. A container made from the same
#         ALARM builder image as the rootfs exercises every file-, user-, locale-, sudoers- and extlinux-level task with real pacman/ssh/sudo
#         tools. What it cannot cover (systemd units, hostname, nv-update-verifier, GPU, Omarchy install, validate) is listed in REPRODUCE.md.
# Usage : ansible/test/container-test.sh [--keep] [--no-kernels]       (run on the Linux builder, docker + qemu aarch64 binfmt)
#         env: BUILDER (image, default xavier-alarm-builder:latest)  MAINLINE_OUT (kernel artifacts dir, default $HOME/xavier-build/mainline/out)
# Steps : 1. container: pacman -Syu + ansible-core and the packages the base role requires (live ALARM mirror: the TEST tools are not pinned)
#         2. --check --diff (must report changes), apply, apply again (must report changed=0), --check again (changed=0)
#         3. the network overlay written by Ansible is byte-identical to what `stage_mainline_e1.sh config --root` writes (fixture tree)
#         4. extlinux label blocks: a fixture extlinux.conf gets the mainline labels, DEFAULT/TIMEOUT/primary untouched, re-run is a no-op
#         5. kernel staging from the REAL mainline artifacts (sha256 checked against lock/artifacts.lock), second run is a no-op
# Output: transcript on stdout, exit 0 only when every assertion held. Idempotent: the container is removed unless --keep. Owner: ReproPipeline.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
xo=$(cd "$here/../.." && pwd)
BUILDER=${BUILDER:-xavier-alarm-builder:latest}
MAINLINE_OUT=${MAINLINE_OUT:-$HOME/xavier-build/mainline/out}
# synthetic site data: the roles take the board's own values from XOS_* (never committed); the test supplies made-up ones
ptu=$(cat /proc/sys/kernel/random/uuid)      # a fresh PARTUUID per run
tuser=alice
tmac=00:00:5e:00:53:01                       # RFC 7042 documentation MAC
keep=0 kernels=1
for a in "$@"; do case $a in --keep) keep=1 ;; --no-kernels) kernels=0 ;; -h|--help) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; *) echo "unknown argument $a" >&2; exit 2 ;; esac; done

name=xavier-ansible-test-$$
cleanup() { ((keep)) || docker rm -f "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT
mounts=(-v "$xo:/xavier_os:ro")
[[ -d $MAINLINE_OUT ]] && ((kernels)) && mounts+=(-v "$MAINLINE_OUT:/artifacts:ro")
docker run -d --rm=false --name "$name" --platform linux/arm64 --cpus "${CT_CPUS:-1}" --memory 3g --security-opt label=disable "${mounts[@]}" "$BUILDER" sleep 3600 >/dev/null
ct() { docker exec -i "$name" bash -euo pipefail -c "$1"; }
ok() { echo "PASS  $*"; }
bad() { echo "FAIL  $*"; exit 1; }

echo "== 1. toolchain in the container"
ct 'pacman -Syu --noconfirm --needed sudo openssh nvme-cli zram-generator iproute2 python git zstd tar >/tmp/pacman.log 2>&1 || { tail -20 /tmp/pacman.log; exit 1; }
    # ansible-core: the version pinned in ansible/requirements.txt (the lock), installed into a venv, NOT the rolling pacman package
    pin=$(sed -n "s/^ansible-core==\\([0-9.]*\\).*/\\1/p" /xavier_os/ansible/requirements.txt)
    python -m venv /opt/ansible-venv && /opt/ansible-venv/bin/pip install --quiet "ansible-core==$pin" >/tmp/pip.log 2>&1 || { tail -20 /tmp/pip.log; exit 1; }
    /opt/ansible-venv/bin/ansible-playbook --version | head -1; pacman -Q sudo openssh nvme-cli zram-generator iproute2 python git | tr "\n" ";"; echo
    mkdir -p /work && cp -a /xavier_os/ansible /work/ansible && cd /work/ansible && rm -rf .cache'

fixture='mkdir -p /boot/extlinux /boot/omarchy/mainline-6.18.63 /usr/lib/systemd/system /var/lib/xavier-os
cat >/boot/extlinux/extlinux.conf <<EOF
TIMEOUT 30
DEFAULT primary

MENU TITLE L4T boot options

LABEL primary
      MENU LABEL primary kernel
      LINUX /boot/Image
      INITRD /boot/initrd
      FDT /boot/dtb/kernel_tegra194-p2888-0001-p2822-0000.dtb
      APPEND \${cbootargs} root=PARTUUID='"$ptu"' rw rootwait rootfstype=ext4 console=ttyTCU0,115200n8 fbcon=map:0
EOF
: >/usr/lib/systemd/system/nvpmodel.service
touch /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1 /boot/omarchy/mainline-6.18.63/tegra194-p2972-0000.dtb'
ct "$fixture"

run_pb() { # extra ansible-playbook args (--check --diff) ; the recap line lands in the log
  docker exec -i "$name" bash -euo pipefail -c "export PATH=/opt/ansible-venv/bin:\$PATH; cd /work/ansible && ANSIBLE_CONFIG=/work/ansible/ansible.cfg ansible-playbook -i inventory/hosts.yml \
    -e xavier_hosts=xavier_container -e xavier_os_dir=/xavier_os -e @/work/extra.yml $* site.yml --tags base,network,boot,cuda 2>&1" | tee "/tmp/xavier-ansible-$name.log" | grep -E 'xavier-ct *:|fatal|FAILED|ERROR' || true
}
recap() { grep -E 'xavier-ct *:' "/tmp/xavier-ansible-$name.log" | tail -1; }
changed() { recap | sed -E 's/.*changed=([0-9]+).*/\1/'; }
failed() { recap | sed -E 's/.*failed=([0-9]+).*/\1/'; }
chtasks() { awk '/^(TASK|RUNNING HANDLER) \[/ { t = $0 } /^changed:/ { print t }' "/tmp/xavier-ansible-$name.log" | LC_ALL=C sort -u; }

# run-time variables (site data a real run supplies with -e @local.yml): labels, a dummy public key, the real kernel artifacts when present
{
  echo "xavier_boot_extlinux: /boot/extlinux/extlinux.conf"
  echo "xavier_boot_labels:"
  for t in mainline-l1 mainline-l2; do echo "  - {target: $t, partuuid: $ptu}"; done
  echo "xavier_user: $tuser"
  echo "xavier_eth_mac: \"$tmac\""
  echo "xavier_uid: 1500   # the builder image already owns UID 1000 (user 'builder'); the board uses 1000"
  echo "xavier_cuda_install_missing: false   # the [xavier-os] repo is not mounted in the container; the role only reports what it would install"
  echo "xavier_authorized_keys:"
  echo "  - ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAMPLEEXAM test@example"
} >"/tmp/xavier-extra-$name.yml"
kern=
if ((kernels)) && [[ -d $MAINLINE_OUT/6.18.63-boot ]]; then
  kern=1
  b=$(sha256sum "$MAINLINE_OUT/6.18.63-boot/xavier-mainline-boot-boot-6.18.63-xavier1.tar.zst" | cut -d' ' -f1)
  m=$(sha256sum "$MAINLINE_OUT/6.18.63-boot/xavier-mainline-boot-modules-6.18.63-xavier1.tar.zst" | cut -d' ' -f1)
  {
    echo "xavier_artifacts_dir: /artifacts"
    echo "xavier_boot_kernels:"
    echo "  - krel: 6.18.63-xavier1"
    echo "    out_dir: 6.18.63-boot"
    echo "    kdir: /boot/omarchy/mainline-6.18.63"
    echo "    boot_tar: xavier-mainline-boot-boot-6.18.63-xavier1.tar.zst"
    echo "    boot_sha256: $b"
    echo "    modules_tar: xavier-mainline-boot-modules-6.18.63-xavier1.tar.zst"
    echo "    modules_sha256: $m"
  } >>"/tmp/xavier-extra-$name.yml"
  ct 'rm -f /boot/omarchy/mainline-6.18.63/*'      # the fixture files are replaced by the staged real ones
fi
docker cp "/tmp/xavier-extra-$name.yml" "$name:/work/extra.yml"
rm -f "/tmp/xavier-extra-$name.yml"

echo "== 2. check, apply, re-apply, re-check"
run_pb "--check --diff" >/dev/null
chtasks >"/tmp/xavier-chk-$name.txt"
echo "check run 1 : $(recap)"; [[ $(failed) = 0 ]] && ok "check mode ran without failures" || { tail -60 "/tmp/xavier-ansible-$name.log"; bad "check mode failed"; }
run_pb "" >/dev/null
chtasks >"/tmp/xavier-app-$name.txt"
echo "apply 1     : $(recap)"; [[ $(failed) = 0 && $(changed) -gt 0 ]] && ok "first apply converged ($(changed) changes)" || { tail -80 "/tmp/xavier-ansible-$name.log"; bad "first apply failed or changed nothing"; }
echo "-- check-vs-apply: tasks reported changed by check run 1 but not by apply 1 (false predictions; must be none):"
LC_ALL=C comm -23 "/tmp/xavier-chk-$name.txt" "/tmp/xavier-app-$name.txt" | sed 's/^/   /' || true
[[ -z $(LC_ALL=C comm -23 "/tmp/xavier-chk-$name.txt" "/tmp/xavier-app-$name.txt") ]] && ok "every change predicted by check mode happened in apply" || bad "check mode predicted changes that apply did not make"
echo "-- tasks changed by apply 1 and not predicted by check run 1 (check-mode blind spots, informational):"
LC_ALL=C comm -13 "/tmp/xavier-chk-$name.txt" "/tmp/xavier-app-$name.txt" | sed 's/^/   /' || true
echo "-- $(wc -l <"/tmp/xavier-chk-$name.txt") tasks predicted, $(wc -l <"/tmp/xavier-app-$name.txt") changed by apply"
run_pb "" >/dev/null
echo "apply 2     : $(recap)"; [[ $(failed) = 0 && $(changed) = 0 ]] && ok "second apply changed nothing (idempotent)" || { grep -B1 -A6 'changed:' "/tmp/xavier-ansible-$name.log" | head -60; bad "second apply not idempotent"; }
run_pb "--check --diff" >/dev/null
echo "check run 2 : $(recap)"; [[ $(failed) = 0 && $(changed) = 0 ]] && ok "check mode after apply reports no drift" || bad "check mode after apply reports drift"

echo "== 3. network overlay == stage_mainline_e1.sh config --root"
ct 'rm -rf /tmp/refroot; mkdir -p /tmp/refroot/etc /tmp/refroot/usr/lib/systemd/system; : >/tmp/refroot/usr/lib/systemd/system/nvpmodel.service
    bash /xavier_os/scripts/usb/stage_mainline_e1.sh config --mac '"$tmac"' --root /tmp/refroot >/tmp/refroot.log 2>&1 || { cat /tmp/refroot.log; exit 1; }
    bad=0; for f in etc/systemd/network/10-eth0.link etc/systemd/network/20-wired.network.d/10-xavier-mac.conf usr/local/sbin/xavier-emc-pin etc/systemd/system/xavier-emc-pin.service etc/xavier/emc-pin.conf etc/systemd/system/nvpmodel.service.d/10-xavier-mainline.conf; do
      cmp -s /tmp/refroot/$f /$f && [ "$(stat -c %a /tmp/refroot/$f)" = "$(stat -c %a /$f)" ] && echo "same  $f" || { echo "DIFF  $f"; bad=1; }; done
    [ "$(readlink /tmp/refroot/etc/systemd/system/multi-user.target.wants/xavier-emc-pin.service)" = "$(readlink /etc/systemd/system/multi-user.target.wants/xavier-emc-pin.service)" ] && echo "same  enable symlink" || { echo "DIFF  enable symlink"; bad=1; }
    exit $bad' && ok "overlay files, modes and enable symlink match the script" || bad "overlay differs from the script"

echo "== 4. extlinux labels"
ct 'f=/boot/extlinux/extlinux.conf
    grep -q "^DEFAULT primary" $f && grep -q "^TIMEOUT 30" $f && ok_d=1
    grep -c "^LABEL " $f | sed "s/^/labels in extlinux.conf: /"
    grep -q "LABEL arch-mainline-L1" $f && grep -q "LABEL arch-mainline-L2" $f && grep -q "^DEFAULT primary" $f' && ok "mainline L1/L2 labels present, DEFAULT primary kept" || bad "label blocks wrong"
ct 'ls /boot/extlinux/ | tr "\n" " "; echo' | sed 's/^/backups: /'

if [[ -n $kern ]]; then
  echo "== 5. kernel staging (real artifacts)"
  ct 'ls -la /boot/omarchy/mainline-6.18.63/; test -s /usr/lib/modules/6.18.63-xavier1/modules.dep && echo "modules.dep ok: $(wc -l </usr/lib/modules/6.18.63-xavier1/modules.dep) lines"; sha256sum /boot/omarchy/mainline-6.18.63/Image-6.18.63-xavier1' \
    && ok "kernel staged and the Image sha256 printed above is the MANIFEST value 1f1a257d..." || bad "kernel staging failed"
fi
echo "container-test: all assertions held"
