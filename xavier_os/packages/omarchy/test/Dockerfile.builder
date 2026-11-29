# Arch Linux ARM build/test image for the omarchy layer packages.
# Base pinned by digest (menci/archlinuxarm:base, multi-arch index, pulled 2026-11-11).
# Build on an x86_64 host with qemu-user binfmt:
#   docker build --platform linux/arm64 -t xavier-omarchy-builder -f Dockerfile.builder .
FROM menci/archlinuxarm@sha256:0a3d8d3fd20fac254dca6bfb67be99a74db1743ccbc77503762a8b3f2e2d0c8f

# pacman 7's download sandbox needs Landlock/seccomp, which qemu-user does not provide.
RUN sed -i 's/^#\?\s*DisableSandbox.*//; s/^\[options\]/[options]\nDisableSandbox/' /etc/pacman.conf \
 && sed -i 's/^DownloadUser.*//' /etc/pacman.conf \
 && pacman-key --init && pacman-key --populate archlinuxarm \
 && pacman -Syu --noconfirm --needed base-devel git namcap sudo \
 && pacman -Scc --noconfirm \
 && useradd -m -G wheel builder \
 && echo '%wheel ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/wheel \
 && rm -rf /var/cache/pacman/pkg/*
USER builder
WORKDIR /home/builder
