# Mainline arm64 cross build environment (Xavier). gcc 13.3 aarch64 cross + host gcc 13 on Ubuntu 24.04.
# linux/amd64 image; run on the build host with --cpus/--memory caps (build.sh). No NVIDIA/Bootlin binaries inside.
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential gcc-aarch64-linux-gnu g++-aarch64-linux-gnu binutils-aarch64-linux-gnu \
      bc bison flex libssl-dev libelf-dev libncurses-dev kmod cpio rsync python3 pahole \
      xz-utils zstd lbzip2 bzip2 device-tree-compiler ca-certificates curl file make gawk xxd git patch \
      dwarves perl lz4 u-boot-tools \
 && rm -rf /var/lib/apt/lists/*
WORKDIR /work
