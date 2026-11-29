#!/usr/bin/env bash
# Purpose: compile NCCL from a stable path without sharing build directories or mounts.
# Why: nvcc 12.6 derives device identity from paths that host file-prefix maps do not cover.
# Usage: bash canonical_make.sh /absolute/private-prepared-build-root all|object|resume
# Owner: Xavier OS. Caller must hold the board build/GPU lock and run under the thermal guard.
set -euo pipefail
[[ $# == 2 && $1 == /* && $2 =~ ^(all|object|resume)$ ]] || {
  echo "usage: $0 /absolute/private-prepared-build-root all|object|resume" >&2; exit 2;
}
root=$(realpath -e -- "$1")
[[ -d $root/src && ! -L $root/src && -f $root/src/src/device/common.cu && ! -L $root/src/build ]] || {
  echo 'canonical build requires a private source tree' >&2; exit 2;
}
if [[ $2 == resume ]]; then
  [[ -f $root/src/build/obj/device/common.cu.o && ! -L $root/src/build/obj/device/common.cu.o ]] &&
    grep -qF '/mnt/src/build/include/' "$root/src/build/obj/device/common.cu.d" || {
      echo 'resume requires objects compiled in the canonical source tree' >&2; exit 2;
    }
else
  [[ ! -e $root/src/build ]] || { echo 'canonical build requires a clean private source tree' >&2; exit 2; }
fi
host_ns=$(readlink /proc/self/ns/mnt)
exec unshare --user --map-root-user --mount --propagation private bash -euo pipefail -c '
  [[ $(readlink /proc/self/ns/mnt) != "$1" ]] || { echo "refusing mount in host namespace" >&2; exit 2; }
  mount --bind -- "$2" /mnt
  [[ /mnt/src/src/device/common.cu -ef "$2/src/src/device/common.cu" ]]
  cd /mnt/src
  export CC=/usr/bin/gcc-12 CXX=/usr/bin/g++-12 LC_ALL=C
  export NVCC_APPEND_FLAGS=--objdir-as-tempdir
  opts=(-j1 CUDARTLIB=cudart NVCC_GENCODE=-gencode=arch=compute_72,code=sm_72
        "LDFLAGS=-L/usr/local/cuda-12.6/lib64 -lcudart -lpthread -lrt -ldl -lgcc")
  if [[ $3 == object ]]; then
    # Use the same complete generated include tree as upstream device builds.
    xavier-cuda-12.6-env nice -n 19 make -C src "${opts[@]}" \
      --eval ".SECONDEXPANSION:" --eval "xos-headers: \$\$(INCTARGETS)" xos-headers
    exec xavier-cuda-12.6-env nice -n 19 make -C src/device "${opts[@]}" /mnt/src/build/obj/device/common.cu.o
  fi
  exec xavier-cuda-12.6-env nice -n 19 make "${opts[@]}" src.build
' bash "$host_ns" "$root" "$2"
