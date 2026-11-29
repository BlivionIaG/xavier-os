#!/usr/bin/env bash
# Run a command (default: bash) inside the Arch Linux ARM rootfs on the Jetson WITHOUT booting it and
# without touching the boot chain: a private mount/pid/uts/ipc namespace + chroot (RUNNER=unshare,
# default) or systemd-nspawn (RUNNER=nspawn, using a copy of the host's own systemd-container 245
# extracted under $BASE/host-tools: the Ubuntu host has no systemd-nspawn and we must not apt-install).
# Run ON THE BOARD (stock L4T, Ubuntu 20.04, kernel 5.10.216-tegra):
#
#   alarm_enter.sh [-- CMD ARGS...]
#   BIND_RO="/mnt/llm-models:/models /home/<USER>/llama.cpp-cuda122:/opt/llama.cpp-host" alarm_enter.sh -- bash -lc ...
#
# Layout: $BASE/root = the rootfs (rsync target), $BASE/host-tools, $BASE/logs; `rm -rf $BASE` is the rollback.
# Bound from the host (checked against `strings` of libnvrm_gpu/mem/host1x, report 03 §1.2.2):
#   /dev/nvmap /dev/nvgpu(dir: igpu0/*) /dev/nvhost-* /dev/l3cache /dev/dma_heap /dev/dri /dev/host1x-fence
#   (those that exist). NOT bound: /dev/mem. /sys is read-only; /proc is a fresh procfs of the new pid ns.
# The container shares the host network; /etc/resolv.conf in the tree is replaced by a copy of the
# host's real resolver config (its systemd-resolved stub symlink dangles outside systemd).
set -euo pipefail
BASE=${BASE:-/srv/alarm}
ROOT=${ROOT:-$BASE/root}
RUNNER=${RUNNER:-unshare}
BIND_RO=${BIND_RO:-}
BIND_RW=${BIND_RW:-}
[[ ${1:-} = -- ]] && shift
[[ -d $ROOT/usr/bin ]] || { echo "$ROOT is not a rootfs" >&2; exit 1; }

devs=()
for n in /dev/nvmap /dev/nvgpu /dev/l3cache /dev/dma_heap /dev/dri /dev/host1x-fence /dev/nvsciipc /dev/nvhost-*; do
  [[ -e $n ]] && devs+=("$n")
done

# resolver: the container shares the host network namespace, so the host's stub (127.0.0.53, systemd-resolved) works.
# /run/systemd/resolve/resolv.conf lists link-local IPv6 servers with "%3" scope ids, which glibc 2.43 does not resolve.
res=/etc/resolv.conf
if [[ -L $ROOT/etc/resolv.conf || ! -e $ROOT/etc/resolv.conf ]]; then
  sudo rm -f "$ROOT/etc/resolv.conf"; sudo cp "$res" "$ROOT/etc/resolv.conf"
fi

if [[ $RUNNER = nspawn ]]; then
  nspawn=$BASE/host-tools/usr/bin/systemd-nspawn
  [[ -x $nspawn ]] || { echo "missing $nspawn (see docs: apt-get download systemd-container + dpkg -x into $BASE/host-tools)" >&2; exit 1; }
  args=(); for d in "${devs[@]}"; do args+=("--bind=$d"); done
  for b in $BIND_RO; do args+=("--bind-ro=$b"); done
  for b in $BIND_RW; do args+=("--bind=$b"); done
  # SYSTEMD_SECCOMP=0: nspawn 245's filter has no clone3 -> EPERM (glibc >= 2.34 only falls back on ENOSYS)
  exec sudo env SYSTEMD_SECCOMP=0 SYSTEMD_LOG_LEVEL=info "$nspawn" -D "$ROOT" --machine=alarm --register=no --quiet \
    --property=DevicePolicy=auto "${args[@]}" -- "${@:-/bin/bash}"
fi

# ---- RUNNER=unshare: everything below runs as root in a private mount namespace (nothing leaks to the host)
inner=$(cat <<'EOS'
set -euo pipefail
ROOT=$1; shift
mount --make-rprivate /
mount --rbind "$ROOT" "$ROOT"; mount --make-private "$ROOT"
mount -t proc proc "$ROOT/proc"
mount --rbind /sys "$ROOT/sys"; mount -o remount,ro,bind "$ROOT/sys" 2>/dev/null || true
mount -t tmpfs -o mode=755,size=64m tmpfs "$ROOT/dev"
mkdir -p "$ROOT/dev/pts" "$ROOT/dev/shm"
mount -t devpts -o gid=5,mode=620,ptmxmode=666 devpts "$ROOT/dev/pts"; ln -sf pts/ptmx "$ROOT/dev/ptmx"
mount -t tmpfs tmpfs "$ROOT/dev/shm"
for n in null zero full random urandom tty; do touch "$ROOT/dev/$n"; mount --bind "/dev/$n" "$ROOT/dev/$n"; done
ln -sf /proc/self/fd "$ROOT/dev/fd"; ln -sf /proc/self/fd/0 "$ROOT/dev/stdin"; ln -sf /proc/self/fd/1 "$ROOT/dev/stdout"; ln -sf /proc/self/fd/2 "$ROOT/dev/stderr"
n_devs=$1; shift
for ((i = 0; i < n_devs; i++)); do
  d=$1; shift
  if [[ -d $d ]]; then mkdir -p "$ROOT$d"; mount --rbind "$d" "$ROOT$d"
  else mkdir -p "$ROOT$(dirname "$d")"; touch "$ROOT$d"; mount --bind "$d" "$ROOT$d"; fi
done
n_ro=$1; shift
for ((i = 0; i < n_ro; i++)); do
  s=${1%%:*}; t=${1#*:}; shift; mkdir -p "$ROOT$t"; mount --rbind "$s" "$ROOT$t"; mount -o remount,ro,bind "$ROOT$t" 2>/dev/null || true
done
n_rw=$1; shift
for ((i = 0; i < n_rw; i++)); do
  s=${1%%:*}; t=${1#*:}; shift; mkdir -p "$ROOT$t"; mount --rbind "$s" "$ROOT$t"
done
hostname alarm 2>/dev/null || true
exec chroot "$ROOT" /usr/bin/env -i HOME=/root TERM="${TERM:-xterm}" LANG=C.UTF-8 \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/bin "$@"
EOS
)
[[ $# -gt 0 ]] || set -- /bin/bash -l
ro=($BIND_RO); rw=($BIND_RW)
exec sudo unshare --mount --uts --ipc --pid --fork --kill-child bash -c "$inner" _ \
  "$ROOT" "${#devs[@]}" "${devs[@]}" "${#ro[@]}" "${ro[@]}" "${#rw[@]}" "${rw[@]}" "$@"
