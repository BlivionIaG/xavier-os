# xavier_os/kernel: NVIDIA L4T R35.6.5 kernel 5.10 "stage-2" for the Arch port

Off-board, containerised, reproducible build of the Jetson AGX Xavier (tegra194) kernel from NVIDIA's public
`public_sources.tbz2` of Jetson Linux **R35.6.5**, in two flavours:

| stage | what | purpose |
|---|---|---|
| `stock` | NVIDIA's unmodified `nvbuild.sh -o` (`tegra_defconfig`) | parity check against the running board (`reports/stock-parity.md`) |
| `arch` | `tegra_defconfig` + `fragments/arch.config` (PSI, CGROUP_BPF, nftables, WireGuard, ...) | **stage-2 kernel** for Arch Linux ARM / systemd / Omarchy-lite |

`uname -r` stays **`5.10.216-tegra`** (`CONFIG_LOCALVERSION=""`, `-tegra` from `LOCALVERSION=-tegra` on the make line,
exactly as `nvbuild.sh` does), so `/lib/modules/5.10.216-tegra`, NVIDIA userland and module-load config keep working.
**Nothing here was installed on or booted by the board** (only read-only `zcat /proc/config.gz`, `/proc/version`,
`sudo cat /proc/kallsyms`, `lsmod`, `find`/`modinfo` under `/lib/modules`, `sysfs` listing were run there).

Artifacts (not in git; sha256 + sizes in [MANIFEST.md](MANIFEST.md)) are on the build host in `~/xavier-build/kernel/out/`.

## Results in one screen

* Stock rebuild `.config` == board `/proc/config.gz` except 2 symbols; modules 1103/1106 (the 3 missing are the separate Orin
  display package); device tree identical except build path/time; **Image 384 KiB smaller** because NVIDIA's `kernel/nvlink`
  overlay (built in on the board, `CONFIG_TEGRA_NVLINK=y`) is *not in the public sources*. All 176 symbols present only in
  the board kernel are NVLINK; none is used on AGX Xavier. **Bit-identical output is impossible** (reasons in `reports/stock-parity.md` §2).
* Stage-2: every symbol of `arch.config` verified `=y/=m` after `olddefconfig` and again from the Image's embedded `/proc/config.gz`;
  1169 modules (1103 stock + 67 new - `zstd_compress.ko`, now built-in), `nvgpu.ko`/`nvmap.ko` `license: GPL v2`,
  `vermagic: 5.10.216-tegra SMP preempt mod_unload modversions aarch64` (== the board's).
* Build time on the build host (8 cores shared, container `--cpus 4 --memory 8g`, `nice 19`): **~43 min per full build**.

## Inputs (pinned)

| input | URL | sha256 |
|---|---|---|
| `public_sources.tbz2` (R35.6.5, 198 362 256 B) | https://developer.download.nvidia.com/embedded/L4T/r35_Release_v6.5/sources/public_sources.tbz2 (linked from https://developer.nvidia.com/embedded/jetson-linux-r3565 "Driver Package (BSP) Sources") | `720a3d39bdfc03df86245233fb0815d94aab19bbe00ccb670d35cc90eda13f56` |
| `kernel_src.tbz2` inside it | `Linux_for_Tegra/source/public/kernel_src.tbz2` | sha1 `03585950f99bc22693c4a2edb5d12af99e376ea5` (from the bundled `.sha1sum`) |
| Bootlin `aarch64--glibc--stable-2020.08-1` (gcc 9.3.0, binutils 2.33.1, glibc 2.31), NVIDIA's documented toolchain https://docs.nvidia.com/jetson/archives/r35.6.5/DeveloperGuide/AT/JetsonLinuxToolchain.html | https://toolchains.bootlin.com/downloads/releases/toolchains/aarch64/tarballs/aarch64--glibc--stable-2020.08-1.tar.bz2 | `8ab7a2f17cb96621b048ab0a872650dd62faa54cd74c961b9902b8c04bff7dd1` |
| build image base | `ubuntu:20.04` (linux/amd64), host gcc 9.4 for `hostprogs` | (tag, not digest-pinned) |

R35 layout inside `kernel_src.tbz2`: `kernel/kernel-5.10` (`kernel-overlays.txt`: `nvidia nvlink nvgpu`), `kernel/nvgpu`,
`kernel/nvidia` (nvmap, nvhost, tegra-udrm, nvethernet, ...), `kernel/nvethernetrm`, `hardware/nvidia/{platform,soc}` (device
trees), `nvbuild.sh`, `nvcommon_build.sh`. There is no separate OOT-modules tarball in R35: nvgpu/nvmap are overlays built by the
normal `modules` target. **`kernel/nvlink` is listed in `kernel-overlays.txt` but absent from the tarball.**

## Files

| file | role |
|---|---|
| `Dockerfile` | `ubuntu:20.04` + build deps (`xxd` is required by `nvhost`'s Makefile); no NVIDIA/Bootlin binaries baked in |
| `fetch.sh` | download + sha-verify + extract sources and toolchain into `$WORK` (default `~/xavier-build/kernel`) |
| `build.sh` | host driver: `image`, `fetch`, `stock`, `arch`, `package stock|arch`, `clean`; applies nice/cpu/mem limits |
| `container-build.sh` | runs inside the container: `stock` (= `nvbuild.sh -o`), `arch`, `package` |
| `fragments/arch.config` | the stage-2 config delta (documented inline) |
| `check-config.sh` | asserts every fragment symbol resolved as requested + invariants (LOCALVERSION="", IO_STRICT_DEVMEM unset, DEVMEM/STRICT_DEVMEM, EFIVAR_FS, NVMe/ext4/PCIe built-in, systemd baseline) |
| `compare-config.sh`, `compare-modules.sh` | symbol-level `.config` diff; `.ko` set diff against a reference list |
| `reports/` | board `/proc/config.gz`, `lsmod`, module list, parity report, config diffs, NVLINK-only symbol list |
| `MANIFEST.md` | artifact names, sizes, sha256 |

## Recipe (exact commands, on the build host)

```bash
# 0. one-time: copy this directory to the build host
rsync -a xavier_os/kernel/ <BUILD_USER>@<BUILD_HOST>:xavier-build/kernel/recipe/
cd ~/xavier-build/kernel/recipe
./fetch.sh                      # ~1 min, 484 MB download, extracts to ~/xavier-build/kernel/{src,ks,toolchain}
./build.sh image                # ~30-50 s
./build.sh stock                # ~43 min: nvbuild.sh -o, banner stamped as NVIDIA's build farm (see below)
./build.sh package stock        # ~90 s: modules_install (stripped+signed), boot/modules tarballs
./build.sh arch                 # ~43 min: tegra_defconfig + arch.config + olddefconfig + check-config + Image/dtbs/modules
./build.sh package arch         # ~40 s -> out/boot-5.10.216-tegra-arch1.tar, out/modules-5.10.216-tegra-arch1.tar.zst
# knobs: CPUS=4 MEM=8g JOBS=6 WORK=... SOURCE_DATE_EPOCH=... CONFIG_ONLY=1 TARGETS="Image dtbs"
```

What the stages run (identical make invocations to `nvbuild.sh`; `CROSS_COMPILE` = Bootlin `aarch64-buildroot-linux-gnu-`):

```
make -C ks/kernel/kernel-5.10 ARCH=arm64 LOCALVERSION=-tegra CROSS_COMPILE=... O=<out> tegra_defconfig
# arch only:
scripts/kconfig/merge_config.sh -m -O <out> <out>/.config fragments/arch.config <sign-key.config>
make ... olddefconfig && ./check-config.sh <out>/.config fragments/arch.config      # fails the build on any dropped symbol
make ... -j$JOBS --output-sync=target Image ; ... dtbs ; ... modules
# package:
make ... INSTALL_MOD_PATH=<stage> INSTALL_MOD_STRIP=1 modules_install   # strips then signs; depmod included
```

* **stock** banner identity is replayed from the board's `/proc/version` (`KBUILD_BUILD_USER=buildbrain`,
  `KBUILD_BUILD_HOST=mobile-u64-6200-d8000`, `KBUILD_BUILD_TIMESTAMP='Wed Jul  1 02:07:52 PDT 2026'`, `TZ=America/Los_Angeles`) so that
  the only banner difference is the compiler ident.
* **arch** banner: `<BUILD_USER>@<BUILD_HOST>` (the authors' real builds used their own builder name; yours is `KBUILD_BUILD_USER@KBUILD_BUILD_HOST`, default `xavier-os@xavier-build`), timestamp = mtime of `kernel-5.10/Makefile` (override with `SOURCE_DATE_EPOCH`).
* **arch signing key**: `CONFIG_MODULE_SIG_KEY="/keys/signing_key.pem"` (a persistent RSA-4096 key generated on first run into
  `~/xavier-build/kernel/keys/`, mode 600, **never in git**). Same sources + same toolchain + same key + same container paths => same Image/System.map/DTB
  (verified, see "Reproducibility check"; modules not re-verified from scratch). Out-of-tree/DKMS modules built later can be signed with it; **back the key up, or the
  Image's embedded certificate cannot be recreated**. `MODULE_SIG_FORCE` stays unset (stock), so unsigned/foreign modules load with taint.

## Stage-2 config delta (`fragments/arch.config`)

All requested items resolved as asked (`reports/config-diff-stock-vs-arch.txt`: 42 changed + 88 new dependency symbols, **no symbol removed**):

| area | symbols | note |
|---|---|---|
| systemd | `PSI=y`, `CGROUP_BPF=y` | `systemd-oomd`, cgroup-v2 BPF device/IP filtering; stock lacked both |
| nftables | `NF_TABLES=m` + inet/netdev/ipv4/ipv6/arp/bridge families and ~35 `NFT_*` expressions (ct, nat, masq, redir, reject, limit, quota, fib, socket, tproxy, synproxy, flow offload, compat...) + conntrack zones/labels/timeout/timestamp + `XT_TARGET_{NFLOG,NFQUEUE,CT,NOTRACK}` | `nft`, firewalld, docker/podman nft backends; iptables-legacy bits from stock untouched |
| WireGuard | `WIREGUARD=m` (+ chacha20poly1305/curve25519/poly1305 libs) | |
| qdisc | `NET_SCH_FQ_CODEL/FQ/CAKE=m` | Arch/systemd sysctl sets `net.core.default_qdisc=fq_codel` |
| crypto API | `CRYPTO_USER_API_HASH/AEAD=y` | iwd, systemd-cryptsetup |
| zram | `CRYPTO_ZSTD=y`, `CRYPTO_LZ4=y`, `ZRAM_WRITEBACK`, `ZRAM_MEMORY_TRACKING` | `zram-generator` defaults to zstd (stock `ZRAM=m` already). Side effect: `ZSTD_COMPRESS` m->y |
| filesystems | `SQUASHFS_ZSTD=y`, `EROFS_FS=m`, `XFS_FS=m`, `F2FS_FS=m`, overlayfs `REDIRECT_DIR/INDEX/XINO_AUTO/METACOPY=y`, `VIRTIO_FS=m` | btrfs (`m`), overlay (`m`), squashfs (`y`), fuse (`m`), tun (`y`) were already in stock |
| vsock/vhost | `VSOCKETS=m`, `VIRTIO_VSOCKETS=m`, `VHOST_VSOCK=m`, `VHOST_NET=m` | KVM is already `y` in stock |

Checked present in stock and therefore *not* in the fragment: `INOTIFY_USER`, `USER_NS`, `AUTOFS_FS`/`AUTOFS4_FS`, `FHANDLE`, `SECCOMP_FILTER`,
`BPF_SYSCALL`, `KCMP`, `DMIID`, `TMPFS_POSIX_ACL/XATTR`, `BTRFS_FS=m`, `ZRAM=m`, `OVERLAY_FS=m`, `FUSE_FS=m`, `TUN=y`, `EFI=y`, `EFIVAR_FS=y`,
`DEVMEM=y`, `STRICT_DEVMEM=y`, `IO_STRICT_DEVMEM` **unset** (nvbootctrl needs `/dev/mem`), `BLK_DEV_NVME/EXT4_FS/PCIE_TEGRA194_HOST=y`
(root on NVMe needs no initrd), `IKCONFIG_PROC=y`.
Deliberately not done: `CONFIG_EFI_VARS` (legacy sysfs interface; stock lacks it and `efivarfs` is `=y`, which is what
`/sys/firmware/efi/efivars` / nvbootctrl use) [INFERENCE: nvbootctrl uses efivarfs; not exercised, the board's stock kernel works
without `EFI_VARS`]; `BPF_LSM`/`DEBUG_INFO_BTF` (needs `pahole`; systemd's cgroup BPF programs do not need BTF); `TCP_CONG_BBR`
(needs `TCP_CONG_ADVANCED`, outside the brief); `NFT_REJECT_NETDEV` does not exist in 5.10 (the first draft asked for it, `check-config.sh`
caught it and it was removed).

## Installing the artifacts later (NOT done here)

`boot-5.10.216-tegra-arch1.tar` -> `/boot/{Image, tegra194-p2888-0001-p2822-0000.dtb, config-*, System.map-*}`;
`modules-5.10.216-tegra-arch1.tar.zst` -> `tar --zstd -xf ... -C /` (creates `lib/modules/5.10.216-tegra/` incl. `modules.dep`,
already depmod'ed). The module tree has **no `build`/`source` symlinks** (they would dangle into the container); NVIDIA's
`nvidia-l4t-kernel-headers` are for the stock Image only. Do not `dpkg -i nvidia-l4t-kernel` (its postinst rewrites the `kernel`/`kernel-dtb`
partitions). Boot-chain questions (extlinux vs the signed `Image.t19x.sig`, `FDT`, rollback) belong to `docs/research/omarchy-port/05-boot-and-newer-kernel.md` / the rootfs agent.
The three Orin display modules `extra/opensrc-disp/nvidia*.ko` from the `nvidia-l4t-display-kernel` deb are not part of this build.

## Pitfalls hit / to know

1. **SELinux (Fedora host)**: bind mounts need `:z` (done in `build.sh`; relabels only `$WORK` and the recipe dir). Without it `Permission denied` on `/kernel/container-build.sh`.
2. `docker run -v missing:/x` creates the missing host dir **as root**: `build.sh` refuses to run before `fetch.sh`.
3. `xxd` is needed by `nvhost` (`kernel/nvidia/drivers/video/tegra/host/Makefile`: `xxd -i nvhost_events.json`); the first full build died at ~9 min without it.
4. `--cpus 4` limits CPU time, not `nproc`: `nvbuild.sh` uses `-j$(nproc)` = 8 and is simply throttled; `arch` uses `JOBS=CPUS+2`.
5. Build in a case-sensitive Linux FS (not APFS). Build tree is large because `CONFIG_DEBUG_INFO=y` (stock): ~10 GB per stage; modules are stripped at install time (as NVIDIA's deb does) and the `.ko` are signed after the strip.
6. `modules_install` leaves `build`/`source` symlinks pointing into the container build dir; `container-build.sh package` deletes them and writes `kernel.release` into the boot tarball.
7. `CONFIG_MODULE_SIG_ALL=y`: modules are signed with the key whose certificate is embedded in the Image. With another key nothing is rejected
   (`MODULE_SIG_FORCE` unset) but the kernel is tainted; always ship Image + modules of one build.
8. What cannot be rebuilt from public material: the `kernel/nvlink` overlay, NVIDIA's exact compiler ident string, NVIDIA's throw-away signing key.
9. Do not run `docker builder prune`/`system prune` on the build host: it is a production host with other users' images/cache. `build.sh clean` only removes this project's build dirs.

## Reproducibility check

Exercised: after the first `arch` build, its tree was moved aside and `TARGETS="Image dtbs" ./build.sh arch` was run again from scratch
(same sources, toolchain, key, fresh `O=` dir with the same name; 969 s). Result: **`Image` bit-identical** (sha256 `52137c3f...fb9`),
`System.map` and `.config` identical. The first re-run's `.dtb` differed only in `nvidia,dtbbuildtime` (NVIDIA's DTS use `__DATE__, __TIME__`);
`container-build.sh` now exports `SOURCE_DATE_EPOCH`, which gcc honours for those macros, and two consecutive DTB rebuilds were then
identical (`142007f1...c8`; the shipped boot tarball contains this DTB). Repackaging modules from the same tree twice gave the same
`modules-*.tar.zst` sha256 (tar `--sort=name --mtime=@SDE`, deterministic zstd). **Not exercised:** a second from-scratch build of
all ~1100 modules compared byte-for-byte (module signatures are deterministic only because the key is fixed; the build path
`/work/ks` is also part of `.ko` strings, so keep the container paths unchanged).

## Timings / disk (the build host, `--cpus 4`, nice 19)

| step | wall |
|---|---|
| fetch (download 484 MB + extract 1.3 GB) | ~60 s |
| docker image build | ~30-50 s (595 MB image) |
| stock `nvbuild.sh -o` (Image+dtbs+modules) | 2548 s (first attempt died at ~9 min on the missing `xxd`) |
| arch build (same targets, `-j6`) | 2561 s |
| package stock / arch | 87 s / 39 s |
| reproducibility re-run (`TARGETS="Image dtbs"`) | 969 s |
| disk | `build-stock` 9.7 GB, `build-arch` 11 GB, `ks` 1.3 GB, `src` 484 MB, `toolchain` 374 MB; artifacts ~100 MB |
