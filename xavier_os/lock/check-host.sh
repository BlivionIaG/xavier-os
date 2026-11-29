#!/usr/bin/env bash
# check-host.sh - are the build prerequisites of the xavier_os pipeline present on THIS machine? (`make check-host`)
# Why   : the pipeline builds aarch64 packages and rootfs trees in containers (qemu-user on x86_64) and writes tens of GB below $BUILD_ROOT;
#         failing early with a clear line beats failing 40 minutes into a build.
# Usage : check-host.sh [--root DIR] [--min-gb N]        (DIR default $HOME/xavier-build, N default 80)
# Exit  : 0 all required checks pass, 1 a FAIL. Read only (creates DIR if missing). Owner: ReproPipeline.
set -euo pipefail

root=${BUILD_ROOT:-$HOME/xavier-build} min=80
while (($#)); do
  case $1 in
    --root) root=${2:?}; shift ;;
    --min-gb) min=${2:?}; shift ;;
    -h|--help) sed -n '2,7p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "check-host: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done

fail=0
ok() { echo "PASS  $*"; }
no() { echo "FAIL  $*"; fail=1; }

[[ $(uname -s) = Linux ]] && ok "Linux $(uname -m)" || no "not Linux: build on the Linux builder (make remote TARGET=...)"
if command -v docker >/dev/null && docker info >/dev/null 2>&1; then ok "docker usable ($(docker --version | cut -d, -f1))"; else no "docker missing or not usable by $USER"; fi
if [[ $(uname -m) = aarch64 ]]; then ok "native arm64 host: no qemu needed"
elif [[ -e /proc/sys/fs/binfmt_misc/qemu-aarch64 ]]; then ok "qemu-user binfmt for aarch64 registered"
else no "no qemu-aarch64 binfmt (Fedora: dnf install qemu-user-static; Debian/Ubuntu: apt install qemu-user-static binfmt-support)"; fi
for t in curl sha256sum tar zstd rsync awk; do command -v "$t" >/dev/null && ok "$t" || echo "WARN  $t missing (needed by some targets)"; done
tar --version 2>/dev/null | head -1 | grep -q 'GNU tar' && ok "GNU tar (--sort/--clamp-mtime)" || no "GNU tar required for the deterministic tarballs"
mkdir -p "$root"
avail=$(df -P -BG "$root" | awk 'NR==2{gsub("G","",$4); print $4}')
[[ $avail -ge $min ]] && ok "$avail GB free below $root (>= $min GB: packages + rootfs; the kernels need ~40 GB more)" || no "only $avail GB free below $root (need $min)"
echo "INFO  $(nproc) CPUs; the recipes cap themselves at 4 (CPUS=) and run nice 19"
((fail)) && { echo "check-host: FAIL"; exit 1; } || echo "check-host: OK"
