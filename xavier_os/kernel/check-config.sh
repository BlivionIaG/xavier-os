#!/usr/bin/env bash
# Verify a resolved .config honours every CONFIG_x=v line of a fragment plus the invariants
# NVIDIA's userspace needs. Usage: check-config.sh <.config> <fragment>...   Exit 1 on any miss.
set -u
cfg=$1; shift
rc=0
for frag in "$@"; do
  while IFS= read -r line; do
    case $line in CONFIG_*=*) ;; *) continue;; esac
    sym=${line%%=*}; want=${line#*=}
    got=$(grep -E "^${sym}=" "$cfg" | head -1 | cut -d= -f2-)
    [ -n "$got" ] || got="n"
    # a fragment =y satisfied by =y only; =m by =m (or =y if Kconfig promoted it, reported as note)
    if [ "$got" != "$want" ]; then
      if [ "$want" = m ] && [ "$got" = y ]; then echo "NOTE  $sym wanted =m, resolved =y"
      else echo "FAIL  $sym wanted =$want, resolved =$got"; rc=1; fi
    fi
  done < "$frag"
done
# invariants (stock values that must survive)
inv() { # sym expected
  got=$(grep -E "^$1=" "$cfg" | head -1 | cut -d= -f2-); [ -n "$got" ] || got="n"
  [ "$got" = "$2" ] || { echo "FAIL  invariant $1 expected =$2, got =$got"; rc=1; }
}
inv CONFIG_LOCALVERSION '""'
inv CONFIG_IO_STRICT_DEVMEM n
inv CONFIG_DEVMEM y
inv CONFIG_STRICT_DEVMEM y
inv CONFIG_EFIVAR_FS y
inv CONFIG_EFI y
inv CONFIG_BLK_DEV_NVME y
inv CONFIG_EXT4_FS y
inv CONFIG_PCIE_TEGRA194_HOST y
inv CONFIG_IKCONFIG_PROC y
# systemd README baseline (all must be y/m); not part of the fragment because stock already has them
for s in DEVTMPFS CGROUPS INOTIFY_USER SIGNALFD TIMERFD EPOLL NET SYSFS PROC_FS FHANDLE CRYPTO_USER_API_HASH \
         CRYPTO_HMAC CRYPTO_SHA256 TMPFS_POSIX_ACL TMPFS_XATTR SECCOMP SECCOMP_FILTER AUTOFS_FS KCMP BPF_SYSCALL \
         CGROUP_BPF PSI DMIID BLK_DEV_BSG IPV6 UNIX USER_NS NET_NS PID_NS MEMCG CGROUP_PIDS CFS_BANDWIDTH \
         FUSE_FS TUN OVERLAY_FS BTRFS_FS ZRAM SQUASHFS EFIVAR_FS; do
  got=$(grep -E "^CONFIG_$s=" "$cfg" | head -1 | cut -d= -f2-)
  case $got in y|m) ;; *) echo "FAIL  baseline CONFIG_$s not enabled (got '${got:-unset}')"; rc=1;; esac
done
[ $rc -eq 0 ] && echo "check-config: all requested symbols resolved as requested"
exit $rc
