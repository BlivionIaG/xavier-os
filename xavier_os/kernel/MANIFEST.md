# Artifact manifest

Location: the build host (`ssh -i <BUILD_KEY> <BUILD_USER>@<BUILD_HOST>`), `~/xavier-build/kernel/out/`.
Artifacts are not committed. Built 2026-11-11 with `./build.sh {stock,arch}` + `./build.sh package {stock,arch}`; recipe: `README.md`.
Kernel release string of every artifact: `5.10.216-tegra`. Toolchain: Bootlin gcc 9.3.0 / binutils 2.33.1.
Nothing in this table has been installed on or booted by the Xavier board.

## Stage-2 (arch) - the base for the Arch port

Config = NVIDIA `tegra_defconfig` + `fragments/arch.config` (sha256 of the resolved config below). Banner:
`Linux version 5.10.216-tegra (<BUILD_USER>@<BUILD_HOST>) (aarch64-buildroot-linux-gnu-gcc.br_real (Buildroot 2020.08-14-ge5a2a90) 9.3.0, GNU ld (GNU Binutils) 2.33.1) #1 SMP PREEMPT Wed Jul 1 02:05:33 PDT 2026`
Module signing key: `~/xavier-build/kernel/keys/signing_key.pem` on the build host (CN `xavier-os kernel module signing key`, not in git, back it up).

| artifact | bytes | sha256 |
|---|---|---|
| `boot-5.10.216-tegra-arch1.tar` (`boot/{Image, tegra194-p2888-0001-p2822-0000.dtb, config-5.10.216-tegra, System.map-5.10.216-tegra, kernel.release}`) | 41 021 440 | `0fb50389b02430af1f8650d728d5e077137aa20d2f812159f62f322360d46984` |
| `modules-5.10.216-tegra-arch1.tar.zst` (`lib/modules/5.10.216-tegra/`, 1169 `.ko`, stripped, signed, depmod'ed; 93 MB unpacked) | 19 387 130 | `1e8ea02b364e04fbddc1b3aee041d513455b7f826b639bf572aff66119f08e70` |
| `Image` (inside boot tar; ARM64 Image header `ARMd`) | 33 858 048 | `52137c3f71e0895863e3102b9c9d62236c79e397cfbfa56de4b707f9ecfb7fb9` |
| `tegra194-p2888-0001-p2822-0000.dtb` | 393 937 | `142007f1084f92f19497647b39f09dae01a2f3ddceb4d062bdd30318393c0cc8` |
| `config-5.10.216-tegra` = `config-arch-merged` (resolved `.config`) | 226 124 | `4609fb6fbb7c3b7f8d24b1dda5dab70a93f3fcb2fdee1d4103aa0e2186d206bd` |
| `System.map-5.10.216-tegra` | 6 528 746 | `0fc105183d70eac743dd2afcf9e09f0cacb7708695874e7d420a987357fa828a` |

(`SHA256SUMS-5.10.216-tegra-arch1` on the build host lists the first four.) Spot checks: `modinfo nvgpu.ko`/`nvmap.ko`: `license: GPL v2`,
`vermagic: 5.10.216-tegra SMP preempt mod_unload modversions aarch64`, `signer: xavier-os kernel module signing key`;
`wireguard.ko`, `nf_tables.ko`, `vsock.ko`, `xfs.ko` present. New modules vs the board: `reports/modules-added-by-arch-config.txt` (67).
Config embedded in the Image (`scripts/extract-ikconfig`) shows `PSI=y`, `CGROUP_BPF=y`, `NF_TABLES=m`, `WIREGUARD=m`, `VSOCKETS=m`,
`CRYPTO_ZSTD=y`, `SQUASHFS_ZSTD=y`, `LOCALVERSION=""`, `IO_STRICT_DEVMEM` unset.

## Stock rebuild (parity reference, NVIDIA `nvbuild.sh -o`)

| artifact | bytes | sha256 |
|---|---|---|
| `boot-5.10.216-tegra-stockrebuild.tar` | 40 591 360 | `1ab7650d609b07429d7237a377ab8d2d2744a4fb7a7277ca661079923606d243` |
| `modules-5.10.216-tegra-stockrebuild.tar.zst` (1103 `.ko`) | 18 342 525 | `cbd9a4d1895330b3cab16dbc6de9275af205f0a8578f6b9873f77848564626d5` |
| `Image` | 33 458 688 | `8784c903fd21ce99a99e239cdf528fdb9e156039c3517e2eb547107192b23b7b` |
| `tegra194-p2888-0001-p2822-0000.dtb` | 393 937 | `a97bd48d43ca7bf2aecea7be24899f98fcc99ef2b9f2f27bdfbb012dea1ea007` |

Reference (NVIDIA, == board `/boot/Image`): `Image` 33 851 904 B, sha256 `29ba74872dfdf48df9443c2dc8aba3c22313b5381292f198fc2e79502e6711f8`
(`Image.gz` in the BSP: `6e1e2511e07606e583decb6fb8d5dd3634b18e71a335da17780ff6db392cef3d`); BSP dtb
`5e71ed5b9b58db057f44e43e74bd44b35651c1379630c1f238f52e16d0086a09`.

## Inputs

| file | sha256 |
|---|---|
| `src/public_sources.tbz2` (198 362 256 B) | `720a3d39bdfc03df86245233fb0815d94aab19bbe00ccb670d35cc90eda13f56` |
| `src/aarch64--glibc--stable-2020.08-1.tar.bz2` (109 269 486 B) | `8ab7a2f17cb96621b048ab0a872650dd62faa54cd74c961b9902b8c04bff7dd1` |
