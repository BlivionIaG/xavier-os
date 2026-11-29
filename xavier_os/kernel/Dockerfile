# Build environment for NVIDIA L4T R35.6.5 kernel 5.10 (Jetson AGX Xavier, tegra194).
# linux/amd64 image (build.sh passes --platform linux/amd64); the aarch64 compiler is NVIDIA's documented Bootlin gcc 9.3.0
# (Buildroot 2020.08-1) toolchain, bind-mounted at /toolchain by build.sh (see fetch.sh),
# so the image itself stays small and carries no NVIDIA/Bootlin binaries.
FROM ubuntu:20.04

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=America/Los_Angeles \
    LANG=C.UTF-8

# build-essential (host gcc 9.4, for hostprogs), bc/bison/flex/libssl/libelf (kernel
# host tools + module signing), kmod (depmod), cpio/rsync/xz/zstd/lbzip2 (packaging),
# device-tree-compiler (dtc is built in-tree; kept for debugging), tzdata (the stock
# kernel banner is stamped in PDT, see container-build.sh), python3 (scripts), xxd (nvhost_events_json.h, NVIDIA Makefile), file.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential bc bison flex libssl-dev libelf-dev kmod cpio rsync python3 \
      xz-utils zstd lbzip2 bzip2 device-tree-compiler tzdata ca-certificates curl \
      file make libncurses-dev gawk xxd git \
 && ln -fs /usr/share/zoneinfo/$TZ /etc/localtime && echo $TZ > /etc/timezone \
 && rm -rf /var/lib/apt/lists/*

WORKDIR /work
