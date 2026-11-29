# MANIFEST — mainline kernel track (built on the build host, 2026-11-11, nothing installed or booted)

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

Builder: the build host (x86_64 Fedora 44, 8 cores), docker image `xavier-mainline-build:ubuntu24.04` (Ubuntu 24.04, aarch64-linux-gnu-gcc 13.3,
pahole 1.25), container `--cpus 4 --memory 8g`, `-j6`. Everything under `~/xavier-build/mainline/` on the build host
(`out/<KVER>-<profile>/` holds the artifacts and the raw logs quoted below). Recipe: `README.md`; pins: `versions.env`.

## 1. Kernel versions (kernel.org `releases.json`, checked 2026-11-11)

| line | version | released | role | tarball sha256 (verified: PGP detached sig by Greg KH `647F 2865 4894 E3BD 4571 99BE 38DB BDC8 6092 693E` over the .tar **and** `sha256sums.asc`) |
|---|---|---|---|---|
| stable (latest) | **7.3.4** | 2026-11-10 | canary (`KVER_CANARY`); 7.2.15 is already EOL | `b11b6df8295e8e991ff040b71aaa4994a8b55caa23b6b092907f195b5840fd1f` |
| longterm (newest) | **6.18.63** | 2026-11-10 | production (`DEFAULT_KVER`) | `81764a545072d160748beff4d9de2e7d95aa9f16e8261110288f067a2cc61d71` |

## 2. Per-version results (patches, OOT, blockers) — see §5 for timings/hashes

| KVER | profile | kernel patches | config check | kernel build | OOT (R36.5 + 15+3+2+11 patches) | blockers |
|---|---|---|---|---|---|---|
| **6.18.63** | boot | `series.boot` 10 patches, all apply (offsets only) | 379+ symbols landed | **built, E1-booted by Main** (§5) | n/a (no OOT in this profile) | first attempt failed late: `xusb.bin` missing because `fetch.sh` had not been re-run after the firmware step (fixed; resumed) |
| **6.18.63** | gpu | `series.gpu` 15 patches, all apply | 452 symbols landed | built (§5) | **BUILT, 0 source changes**: 30 OOT patches apply; 96 OOT modules built (356 s, -j5 at 4 cpus, load <3); vermagic = `6.18.63-xavier1-gpu` (rebuilt after the release rename) for all; no unresolved symbols; `depmod -e -E` (kernel + OOT Module.symvers) clean: 0 messages (§5b) | one **build-flag** fix, no patch: kernel `MEDIA_SUPPORT=m` makes nvidia-oot build `host/{vi,isp,nvcsi}` whose providers the headless patch removed -> 8 modpost errors; fixed with `CONFIG_MEDIA_SUPPORT=` on the OOT make line (§8) |
| **7.3.4** | boot | `series.boot` 10 patches apply after 2 rebases (see §8) | 379 symbols landed (after per-series fragment `hardening-kmalloc-7.3`) | built (§5) | n/a | none known |
| **7.3.4** | gpu | `series.gpu` 14 patches apply (nixos-0001 defconfig patch dropped: hunk gone, redundant); DTB builds (128454 B) | config check passes | built (§5) | **compute set BUILDS with 6 own patches** (`patches/oot/7.3/` 0001-0006, §5c): 12 modules, 0 errors, 320 s; see 7.3.6 below for display stack | conftest runs outside Kbuild -> every API test false-negative on 7.x (patch 0001) |
| **7.3.6** | gpu | `series.gpu` 18 patches + `series.gpu-gds64k` (`xavier-0006` nvme-nvfs DMA ops); DTB + `dla-dtb` build | config check passes (`500` / `503` symbols) | **`7.3.6-xavier1-gpu` (4K) & `7.3.6-xavier4k-gpu` (64K GDS) L5-booted & verified** (§5g, §5h) | **display + DLA + nv-p2p + compute set + `nvidia-fs.ko` (`build_nvfs_73.sh`) PASS on Xavier (`arch-mainline-L5`)**: full CUDA 12.6, DeepStream 7.0 + HW JPEG, DLA Core 0/1 IRQ `EVIDENCE`, and GDS 64K `0.80 GiB/s` | `zap_vma_range` (`0013`); `tegra-apbmisc.c` SMCCC (`xavier-0003`); `of_gpio.h`/camera/PVA gated out; `DEFAULT` stays on `6.18.63-xavier3-gpu` |

R35.6.5 `public_sources` OOT route: **not attempted by design** (research 09/11: 5.10-only nvhost).

## 3. Out-of-tree sources pinned

OE4T `nvidia-kernel-oot` `3428d01926de97ca8b0f25fe6edd9c76e19472a1` (branch `wip-r36.5-6.18`; submodule gitlinks in `patches/oot/README.md`).
Third-party patch origins: CybrixSystems/armbian-build `b673d05018528b6735408bd777f4e3bf33d5becf`, AkosSeres/jetson-nixos `5c52fee368f63e165e7536fc41394654c9eaf0b8`.
NVIDIA R35.6.5 `public_sources.tbz2` was **not** used for the OOT part (5.10-only nvhost; documented dead end, research 09 §3 / `patches/oot/README.md`).
XUSB firmware embedded in the Image: linux-firmware `bdeb9f0f93f18d10b281217e66e81838527ce55a` `nvidia/tegra194/xusb.bin` sha256 `adcba419d22f453a7d79ba3df302e452aa24f917dce02cefd033de2e5fa54885`.
Module-signing cert fingerprint (public; key stays on the build host `~/xavier-build/mainline/keys/modsign/`, 0600): `sha256 69:2C:67:CD:6E:5A:DD:19:BA:6F:EF:BA:87:DE:06:38:DC:C4:10:9E:3E:A3:5B:2C:E1:49:CE:A5:97:C4:55:D2`.

## 4. Hardening symbols (check-config.sh output per build)

`check-config.sh` verified every symbol of `fragments/40-hardening.config` (init_on_alloc, INIT_STACK_ALL_ZERO, ZERO_CALL_USED_REGS, KSTACK offset, LIST_HARDENED, SLAB_FREELIST_*/SLAB_BUCKETS, HARDENED_USERCOPY, FORTIFY, STACKPROTECTOR_STRONG, VMAP_STACK, RWX, KASLR, SW_TTBR0_PAN, BHB mitigation, DEBUG_WX, KFENCE, RANDSTRUCT_NONE, BPF_UNPRIV_DEFAULT_OFF, BPF_JIT_ALWAYS_ON, DMESG_RESTRICT, YAMA, LANDLOCK, LOCKDOWN_LSM, no KCORE/KEXEC, MODULE_SIG+SHA512, AF_ALG types =m, no NF_TABLES_BRIDGE/SCTP/TIPC/RDS/L2TP/ATM/AX25) as landed on **6.18.63 gpu (398 symbols) and boot (429 incl. tegra-only), 7.3.4 boot (379)**; 6.18 uses `RANDOM_KMALLOC_CACHES`, 7.3 `KMALLOC_PARTITION_CACHES`+`_RANDOM` (symbol renamed: found by the check). Deviations from report 12: `CRYPTO_USER_API_*` are `=m`, bridge nft off (as requested); MODULE_SIG_FORCE=y per build (`97-modsig.config`, `MODULE_SIG_FORCE=0` to disable); `IO_STRICT_DEVMEM` unset, `DEVMEM=y` kept for `nvbootctrl` [INFERENCE: from `strings`, research 03 s5, not traced on mainline]. Raw logs: `out/<KVER>-<profile>/check-config.log`.

## 5. Artifacts (sha256), timings, disk

All four kernel builds finished (the build host, `-j6`, container `--cpus 4`, `TEGRA_ONLY=1`; gpu profile `TRIM_DGPU=1`). Artifacts live in `~/xavier-build/mainline/out/<KVER>-<profile>/` (not in git). `KREL` is `<KVER>-xavier1`. `Image` is the raw (uncompressed) arm64 Image with `xusb.bin` built in; the DTB is `tegra194-p2972-0000.dtb`, padded by 64 KiB (`dtc -p 65536`, dts-equivalence checked) plus `…unpadded.dtb`.

| out/ dir | file | bytes | sha256 |
|---|---|---|---|
| 6.18.63-boot | `xavier-mainline-boot-boot-6.18.63-xavier1.tar.zst` | 15637064 | `ec93ef125b4eb41c8ef388ab56b6476a36e8964c4d83ffa18692f25ea322e0d9` |
| 6.18.63-boot | `xavier-mainline-boot-modules-6.18.63-xavier1.tar.zst` | 14137733 | `81f974bc7c22f1f096a1d546d26dd8512779a96060ee0dd998e8474ab26f02a8` |
| 6.18.63-gpu | `xavier-mainline-gpu-boot-6.18.63-xavier1-gpu.tar.zst` (release `-gpu`, relinked 2026-11-12, 136 s incremental) | 15626973 | `a61151e89f1da5cdb4d605329148d61a06fc1b7f98a45e9be55e31741804ac86` |
| 6.18.63-gpu | `xavier-mainline-gpu-modules-6.18.63-xavier1-gpu.tar.zst` | 13126897 | `c9b94d6ae410fa86c98f983518b384b9bb0585e2a13c63bdcf76587de9d0ea3e` |
| 7.3.4-boot | `xavier-mainline-boot-boot-7.3.4-xavier1.tar.zst` | 15643059 | `1f074ef6acc72292d5163b50ac56827f87704a57bf6bde9b6b6788423db77f5c` |
| 7.3.4-boot | `xavier-mainline-boot-modules-7.3.4-xavier1.tar.zst` | 15959970 | `c5c486c3150402b5b7dd2556adce894350d37d43f58a1c1b41b59c9c98485a0a` |
| 7.3.4-gpu | `xavier-mainline-gpu-boot-7.3.4-xavier1.tar.zst` | 15652018 | `1c93a62f8f8eca64f4751256d22722ec3d01c8e0ab3ca48ba702f12de09e0acd` |
| 7.3.4-gpu | `xavier-mainline-gpu-modules-7.3.4-xavier1.tar.zst` | 14865415 | `49b381e20cce35e39c9b6ab09fab251d1ffa634cc2183a2519fc8447c0ffcdd6` |

Image sizes/sha256 (raw `boot/Image-<KREL>` inside the boot tarballs): 6.18.63-boot 48069120 B `1f1a257d2e8d3e2326bf492d2fbb9ea4e72e41fcb9faddb7a56faf4285f32357`; 6.18.63-gpu 48069120 B `7c7ab4aa018523e45f04ba3cf2f8960d70f268954135b0729312cc6e1f0b3166` (release `6.18.63-xavier1-gpu`; the earlier `-xavier1` build, `7b368a42...`, is superseded; padded DTB 193950 B `5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8`, unpadded 128414 B `2f32d82e6d1534a30b6d2ba852f9b644df4eec5688ae18a90fdef28f2096be3f`); 7.3.4-boot 48712192 B `6944eb5054fff9b1a37c35a509fe9311957921a656c0de124365f6ecf3fc29e1`; 7.3.4-gpu 48712192 B `ddd69d7af543345ea1c7d530cb703bf8bc007564aa9a8e9bb6e698dc623b99b9`.

| profile | kernel+dtb+modules (`timings.txt`) | padded DTB (`dtb-padding.txt`) | check-config | modules dir | build tree |
|---|---|---|---|---|---|
| 6.18.63 boot | 1665 s (resumed run: the first run died at the missing `xusb.bin` after ~1.7 h of compiling) | 128231 -> 193767 B (+65536) | 429 symbols, all landed | 71 MB | 8.4 GB |
| 6.18.63 gpu | 3773 s (+22 s `modules_prepare`) | 128414 -> 193950 B | 452, all landed | 66 MB | 7.6 GB |
| 7.3.4 boot | 4287 s | 128271 -> 193807 B | 431, all landed | 81 MB | 9.0 GB |
| 7.3.4 gpu | 3931 s | 128454 -> 193990 B | 454, all landed | 75 MB | 8.2 GB |

`check-config.log` NOTE common to all: `CONFIG_USB_XHCI_TEGRA` wanted `=m`, resolved `=y` (the built-in firmware variant needs it built in).
**E1 result (Main, `docs/research/omarchy-port/14-e1-mainline-boot.md`): the 6.18.63 boot-profile Image booted on the board.**

### 5b. OOT modules for 6.18.63 gpu (OE4T R36.5 `3428d019`, 30 patches, 0 source changes)

`KVER=6.18.63 PROFILE=gpu ./build.sh oot` then `ootpackage` (the build host, 2026-11-12). `oot-modules` 356 s. Raw evidence in `results/oot-6.18.63-gpu/` (`oot-modinfo.txt`, `oot-modules*.list`, `oot-depmod.txt`, `patches-oot.log`).

| file | bytes | sha256 |
|---|---|---|
| `xavier-mainline-gpu-oot-modules-6.18.63-xavier1-gpu.tar.zst` (**compute set, 12 modules + merged `modules.dep/.alias/.symbols/.softdep/.devname`(+`.bin`) for kernel+OOT; the E3 package**) | 1904430 | `66018604222274b28f4b20a7b351288fb8d5e945a54a1d2caa18ac20b232eb2a` |
| `xavier-mainline-gpu-oot-modules-all-6.18.63-xavier1-gpu.tar.zst` (all 96 modules that built; reference, **not for the board**) | 3190297 | `2ed93bc052f725c653821d8590a61e0f32d23865da297ad6167b6b45c15498c7` |

Compute set = dependency closure (by `modinfo -F depends`) of `nvgpu nvmap nvidia host1x host1x-fence host1x-nvhost nvhwpm governor_pod_scaling` (the last because `nvgpu` has `softdep pre: governor_pod_scaling`). It deliberately omits `tegra-drm`, `nvidia-drm`, `nvidia-modeset` (display = E3b/X4) and the camera/CAN/T234/vblk/IVC modules that would autoload by DT compatible. Files (stripped, signed with the build key, `modinfo -F signer` = "Xavier mainline module signing", all vermagic `6.18.63-xavier1-gpu SMP preempt mod_unload aarch64`), installed under `lib/modules/6.18.63-xavier1-gpu/updates/` (tarball paths are `lib/modules/...`: extract with `tar -C <root>/usr`, `/lib` is a symlink to `usr/lib` on Arch):

| module | bytes | depends (OOT) | autoload alias (of:) |
|---|---|---|---|
| `nvgpu.ko` | 4895020 | host1x, nvmap, mc-utils (+ softdep `governor_pod_scaling`) | `nvidia,gv11b`, `nvidia,ga10b`, `nvidia,tegra210-gm20b` |
| `nvidia.ko` (nvdisplay, NVRM-only on T194) | 2442396 | tsecriscv, mc-utils, host1x-nvhost, tegra-dce | `nvidia,tegra194-nvrm`, PCI vendor 10de VGA/3D/other classes, `char-major-195-*` |
| `nvmap.ko` | 411244 | nvsciipc | `nvidia,carveouts-t19x`, `-t18x`, ... |
| `host1x.ko` | 342804 | - | `nvidia,tegra20/30/114/124/210/186/194-host1x` |
| `nvhwpm.ko` | 217108 | - | - |
| `tegra-dce.ko` | 184156 | - | - |
| `tsecriscv.ko` | 55388 | - | - |
| `host1x-nvhost.ko` | 47452 | host1x | - |
| `nvsciipc.ko` | 32860 | - | - |
| `host1x-fence.ko` | 20044 | host1x | - |
| `mc-utils.ko` | 16788 | - | - |
| `governor_pod_scaling.ko` | (in set) | - | - |

Module-set facts: no module-name collision with the 6.18.63 **gpu** kernel's own modules; against the **boot**-profile kernel `host1x` and `tegra-drm` collide (it has mainline host1x/tegra-drm as modules). The OOT tarball carries `modules.dep/.alias/.symbols/.softdep/.devname` (+`.bin`) generated by `depmod` on the build host over **kernel modules + OOT modules**: extract the kernel modules tarball first, the OOT tarball second (it overwrites those files); no `depmod` is needed on the board. NOTE: `CONFIG_MODVERSIONS` is off in all our kernels, so every CRC is `0x00000000` and the "CRC" part of the check below is vacuous; the symbol-resolution part (unknown symbols) is real. The `vermagic` string (= release) is the only guard against loading a module into the wrong kernel, hence the `-gpu` release suffix.

**Vermagic/ABI compatibility OOT-vs-kernel (answer for E3):** the OOT modules are built against, and **only load on, the `gpu`-profile kernel** `6.18.63-xavier1-gpu` (`xavier-mainline-gpu-boot-...-xavier1-gpu`, Image sha256 `7c7ab4aa...3166`). Check method: `depmod -b <merged tree> -e -E <kernel Module.symvers + the four OOT Module.symvers>` (unknown-symbol test; CRCs are zero, see above): **gpu kernel: 0 messages (all CRCs and symbols resolve)**. **boot kernel (the E1/E2 image, Image `1f1a257d...`): `nvmap.ko` and `tsecriscv.ko` "need unknown symbol `arch_invalidate_pmem`"** (`results/oot-6.18.63-gpu/abi-oot-modules-vs-boot-profile-kernel.txt`; the gpu profile sets `ARM64_PMEM`/`ARCH_HAS_PMEM_API`, boot does not), and mainline `host1x`/`tegra-drm` are there too. The vermagic strings are identical (same version, `SMP preempt mod_unload`), but `MODULE_SIG_FORCE`, symbol CRCs and these symbols are not: **E3 needs the gpu-profile Image + gpu modules tarball; the E1/E2 boot-profile kernel cannot carry the OOT modules.** All boot/gpu differences: `fragments/30-gpu-oot.config`, `31-oot-owns-host1x.config` vs `32-mainline-display.config`, `50-no-dgpu.config` (gpu profile: no amdgpu/radeon/nouveau), `series.gpu` (DT nodes for nvmap carveouts / nvgpu / NVRM + the `TEGRA_HOST1X_CONTEXT_BUS` Kconfig patch).

### 5d. OOT display set for 6.18.63 gpu (E4, report 24; 34 series entries = the 32 of the E3/`-nvhost1` build incl. 0200, plus 0300/0301; kernel unchanged)

`OOT_DISPLAY=1 KVER=6.18.63 PROFILE=gpu ./build.sh oot` then `OOT_DISPLAY=1 ... ./build.sh ootpackage` (the build host, 2026-11-12, `--cpus 2`, `-j3`, `SOURCE_DATE_EPOCH=1784246400`, 12 GB build tree copied from the E3 one). `oot-modules` 669 s, **0 `error:` lines**, 96 modules (the same as 5b), signed. **No kernel rebuild**: `config-6.18.63-xavier1-gpu` differs from the E3 one only in `CONFIG_LOCALVERSION`; it already has `DRM=y`, `DRM_KMS_HELPER=y`, `DRM_DISPLAY_HELPER=m`, `DRM_DISPLAY_DP_AUX_BUS=m`, `CEC_CORE=m`, `DRM_FBDEV_EMULATION=y`, `FRAMEBUFFER_CONSOLE=y`, `SND_HDA_TEGRA=m`, `CMA` 256 MiB; only `DRM_TEGRA`/`TEGRA_HOST1X` (in-tree) are off. The E3 Image (`7c7ab4aa...3166`), padded DTB (`5d730ef7...05b8`), boot tarball (`a61151e8...ac86`) and modules tarball (`c9b94d6a...ea3e`) are reused. Raw evidence in `results/oot-6.18.63-gpu-display/`.

| file | bytes | sha256 |
|---|---|---|
| `xavier-mainline-gpu-oot-modules-display-6.18.63-xavier1-gpu.tar.zst` (**display set, 14 modules + merged `modules.*` for kernel+OOT; the E4 package**) | 2046406 | `48dd6e34e39a55f02bb2eaad14af8ba08d8ad4c6c099e02fef4818fb76dda509` |
| merged `modules.dep` inside it (927 lines; pinned as `SHA_DEP` by `stage_mainline_e4.sh`) | - | `0523b7874c96185e5170f6483678ebfb5d235de24548ba0921410bbbb9c236b8` |
| `xavier-mainline-gpu-oot-modules-6.18.63-xavier1-gpu.tar.zst` (compute set rebuilt in the same run; the E3 board used `-nvhost1`, `99708b89...`; **not used by E4**) | 1909561 | `c31ef139149e75571184bbc9891974784c6cd51403bf1115ee2899afc951cbb7` |
| `xavier-mainline-gpu-oot-modules-all-6.18.63-xavier1-gpu.tar.zst` (reference, **not for the board**) | 3201357 | `aa6713f51c71a245ef7461d4638afd85e472129e6f4a590d518d142560787920` |

Display set = the compute set (5b, **with** `host1x-nvhost` carrying patch 0200) + `tegra-drm.ko` (730220 B; `depends: drm_display_helper,host1x,cec,drm_dp_aux_bus,nvhwpm`, softdep `pre: tegra_wmark`; `parm=skip_engines`; module aliases are the T186/T194/T210/T234 engine compatibles) + `tegra_wmark.ko` (15132 B, devfreq governor the engines register with). Extract order on the board: kernel modules tarball first, display tarball second (it carries the merged `modules.dep/.alias/.symbols/.softdep/.devname`). `modinfo -F signer`/vermagic as in 5b (`6.18.63-xavier1-gpu SMP preempt mod_unload aarch64`). ABI check: `depmod -e -E` of the display set against the kernel + the OOT `Module.symvers`: **0 messages** (`oot-depmod-display.txt`, 0 bytes; also 0 for the compute set). `container-build.sh ootpackage` produces this tarball only with `OOT_DISPLAY=1` (and refuses it with `OOT_COMPUTE_ONLY=1`). **Not run on hardware**: whether the T194 display path of this tree probes with mainline BPMP/MC/ICC is the E4 boot (report 24).


### 5e. Stabilization kernel 6.18.63-xavier2-gpu (report 30): Docker/ufw netfilter set, BBR, ZRAM zstd, CMA diagnostics, CEC; OOT display set with 0401-0406

Release `6.18.63-xavier2-gpu` (`XAVIER_LOCALVERSION=-xavier2 PROFILE=gpu`; **gpu profile only**: the boot profile is deliberately not rebuilt, L1/L2 are obsolete and L4 is the DEFAULT). Separate `WORK=~/xavier-build/DockerKernel/work` (src is a symlink to `~/xavier-build/mainline/src`), so the `-xavier1*` trees and artifacts stay untouched. Built on the build host 2026-11-12/13, `nice -n 19`, `--cpus 2 --memory 6g`, `-j3`, `SOURCE_DATE_EPOCH=1784246400`. Artifacts: `~/xavier-build/DockerKernel/work/out/6.18.63-gpu/` (not in git; evidence in `results/6.18.63-xavier2-gpu/`).

Config delta vs xavier1-gpu (`results/6.18.63-xavier2-gpu/config-delta-xavier1-to-xavier2.txt`, `CONFIG_LOCALVERSION` excluded): the 39 Docker/ufw symbols of `fragments/20-systemd-arch.config` (report 27: `NETFILTER_XTABLES_LEGACY=y`, xt_MASQUERADE/NAT/REDIRECT/comment/limit/multiport/mark/recent/hashlimit/iprange/TCPMSS/CHECKSUM/bpf/addrtype/..., `IP_NF_TARGET_REJECT`, `NFT_COMPAT`, `BLK_DEV_THROTTLING=y`, `CGROUP_NET_PRIO=y`, ZRAM `ZRAM_BACKEND_ZSTD=y` with zstd as default compressor), `TCP_CONG_ADVANCED=y` + `TCP_CONG_BBR=m` (Omarchy's sysctl sets `bbr`; default stays CUBIC), and the new `fragments/33-display-spec.config` in the gpu profile (`CEC_TEGRA=m`, `CMA_DEBUGFS=y`, `CMA_SYSFS=y`). PSI was already `=y`. `check-config.sh`: **497 requested symbols, all landed** (1 promoted m->y: `USB_XHCI_TEGRA`, as in every build); `fragment-symbols.tsv` is the per-symbol listing (496 ok, 1 promoted, 0 FAIL).

| file | bytes | sha256 |
|---|---|---|
| `xavier-mainline-gpu-boot-6.18.63-xavier2-gpu.tar.zst` | 15640914 | `68a9a166c8471a96772620840cb1b24c59ba2db6c1997fa128dbc4c5d99769af` |
| `xavier-mainline-gpu-modules-6.18.63-xavier2-gpu.tar.zst` | 13202929 | `d139a96381416b158ced6edfaecc50db2dd0892b6baeb80a80ac2d448c33ead3` |
| `xavier-mainline-gpu-oot-modules-display-6.18.63-xavier2-gpu.tar.zst` (**the L5 package**, 14 modules, merged `modules.*`) | 2050177 | `7d2b9ed7dabeae3fb98c59b90f0dcd4c063b7424ed80afe026add010d785cd4c` |
| merged `modules.dep` inside it (964 lines; `SHA_DEP`) | - | `100de33cf64dc5dc1bd780df92fe2f28f6353bfe2183a17242ca8579f7dd06a0` |
| `Image-6.18.63-xavier2-gpu` (raw, 48073216 B) | 48073216 | `ed95fc59637fc3eb119d877092265dd2819fa175a45365a1b1fa9f2be8b8da8e` |
| `tegra194-p2972-0000.dtb` (padded, 193950 B): **byte-identical to xavier1's** (no DT patch changed) | 193950 | `5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8` |
| `tegra194-p2972-0000.l6-iso-smmu.dtb` (**separate, experimental, not staged by default**: the 0404 ISO-SMMU change applied to the padded DTB by `display-spec/dt/build_l6_dtb.sh`) | 194042 | `ab670b32445e92c4197af77b68a3629ada8c45cf56e59666d10fdd53b65e81c9` |
| `xavier-mainline-gpu-oot-modules-6.18.63-xavier2-gpu.tar.zst` (compute set, not used by L5) | 1911718 | `2786a05195b380ac67da06d6c0a2c78d62e2345de1f9bbcde549d5de4bf06aac` |
| `xavier-mainline-gpu-oot-modules-all-6.18.63-xavier2-gpu.tar.zst` (reference, not for the board) | 3201522 | `5c861f8e28eed9949f06939c2e365b08db9792ed869c54a44843f5afc0d8de7f` |

Timings (`timings.txt`): kernel+dtbs+modules 4333 s from scratch (2 cpus), then 178 s incremental when `33-display-spec` joined the gpu profile (same tree; the Image/modules above are the second build); `oot-modules` 651 s, **0 `error:` lines**; `depmod -e -E` of the display set: 0 messages (`oot-depmod-display.txt`, 0 bytes). OOT series: 39 entries (the xavier1 display set's 34 + five: `0401` mode filter, `0402` kind-0xfe modifiers, `0403` sRGB CMU LUT, **`0405` CMA-leak fix**, `0406` `hdmi_tmds_termadj` module parameter; all applied with zero fuzz, see `patches/oot/README.md`); `tegra-drm.ko` (733180 B, vermagic `6.18.63-xavier2-gpu SMP preempt mod_unload aarch64`, signer `Xavier mainline module signing`) carries `parm=hdmi_tmds_termadj` and `parm=skip_engines`. **Not run on hardware.**

**5e status (2026-11-13, supersedes "Not run on hardware" above):** booted as L5, all tests passed except the two known defects, then **promoted: `arch-mainline-L4` (DEFAULT) boots this kernel; `-xavier1-gpu` is `arch-mainline-L4-prev`** (report 30 sections 7 and 9). The staged board files are exactly the sha256 above (`stage_mainline_e4.sh stage --build xavier2` verified them; `Image-6.18.63-xavier2-gpu` `ed95fc59...a8e` on `/boot/omarchy/mainline-6.18.63-xavier2-gpu/`).

### 5f. Stabilization kernel 6.18.63-xavier3-gpu (report 30 section 8): xavier2 + one DRM core flag + the two ufw-v6 match modules

Release `6.18.63-xavier3-gpu` (`XAVIER_LOCALVERSION=-xavier3 PROFILE=gpu`), built on the build host 2026-11-13 in its own `WORK=~/xavier-build/DockerKernel/work3` (`src` symlink to the shared cache, signing key copied from `work/keys`, the xavier1/xavier2 trees and artifacts untouched), `nice -n 19 --cpus 2 --memory 7g` (the first attempt with `6g` died with `Killed` in the BTF step, most likely the container memory limit [INFERENCE]: log `build-xavier3-all.try1-oom.log`; the retry linked in 398 s, then `OOT_DISPLAY=1 ./build.sh oot` 644 s and `ootpackage`), `-j3`, `SOURCE_DATE_EPOCH=1784246400`. **Delta against xavier2, nothing else:** (1) `patches/linux/6.18/xavier-0002-drm-allow-DESTROY_DUMB-on-render-nodes.patch` (series.gpu line 17): `DRM_IOCTL_MODE_DESTROY_DUMB` gets `DRM_RENDER_ALLOW` (destroy only; CREATE_DUMB/MAP_DUMB unchanged), applied with zero fuzz and zero offset; fixes the in-session swapchain leak (report 30 section 8; the effect is NOT yet measured on hardware); (2) `CONFIG_IP6_NF_MATCH_RT=m`, `CONFIG_NETFILTER_XT_MATCH_HL=m` (ufw `before6.rules`); `config-delta-xavier2-to-xavier3.txt` is exactly these two lines (`CONFIG_LOCALVERSION` excluded); `check-config`: 499 requested symbols all landed (1 promoted m->y, as before). The OOT display set is unchanged source (the 39-entry series of 5e): 0 `error:` lines, `depmod -e -E` of the display set 0 messages, `tegra-drm.ko` vermagic `6.18.63-xavier3-gpu SMP preempt mod_unload aarch64` (modules must be rebuilt per release string). `modules.dep` of the display package 966 lines (xavier2: 964; the reason for +2 was not examined). **The default DTB is byte-identical to xavier1's and xavier2's** (`5d730ef7...05b8`). Artifacts: `~/xavier-build/DockerKernel/work3/out/6.18.63-gpu/`, results in `results/6.18.63-xavier3-gpu/`.

| file | bytes | sha256 |
|---|---|---|
| `xavier-mainline-gpu-boot-6.18.63-xavier3-gpu.tar.zst` | 15641267 | `bf665891935cf1e60b3715b2323bdb2c0d538daed169380491c69f87ac332530` |
| `xavier-mainline-gpu-modules-6.18.63-xavier3-gpu.tar.zst` (has `ip6t_rt.ko`, `xt_hl.ko`) | 13211200 | `177797d65fa67ea0364b1e13e78daf7bbd1aed93e0b956ff0a81efcf2e8a8ac4` |
| `xavier-mainline-gpu-oot-modules-display-6.18.63-xavier3-gpu.tar.zst` (**the L4/L5 package**, merged `modules.*`) | 2050685 | `9368e972766c9aaf4e95d828558e7c6d4fd3492d6206e6cf82c6daa7dcce3661` |
| merged `modules.dep` inside it (966 lines) | - | `f3b4619b248330db8488fd718d611331d77e5f4f703d37a120dbb9711501425a` |
| `Image-6.18.63-xavier3-gpu` (raw, 48073216 B) | 48073216 | `c029106061f4f138ada9e6f03d7b59f5cae2ddf3d95d3bb2a25705f94b5195f5` |
| `tegra194-p2972-0000.dtb` (padded): **identical to xavier1/xavier2** | 193950 | `5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8` |
| `tegra194-p2972-0000.unpadded.dtb` | - | `2f32d82e6d1534a30b6d2ba852f9b644df4eec5688ae18a90fdef28f2096be3f` |
| `xavier-mainline-gpu-oot-modules-6.18.63-xavier3-gpu.tar.zst` (compute set, not used by L4) | 1911986 | `eb803bf56b96498265d28dadcb44bda7c2202388769bc749a4c0b8c2af83e733` |
| `xavier-mainline-gpu-oot-modules-all-6.18.63-xavier3-gpu.tar.zst` (reference, not for the board) | 3197486 | `2e1903d79db180dd022e2a04e6d91415710f4deb813c3918ea97af8d38196dec` |

**Booted 2026-11-13 and promoted to `arch-mainline-L4` (DEFAULT)** after one serial-attached test boot as `arch-mainline-L5`: DISP-32 PASS, 0 EACCES on `MODE_DESTROY_DUMB`, ufw v4+v6 rules load in a netns, docker 10/10, cuda-extended + stress, tier 1 109/0 and tier 2 on the promoted boot, 1 serial-attached swap boot + 3 unattended boots; `6.18.63-xavier2-gpu` is the `arch-mainline-L4-prev` entry, xavier1 left the menu (files stay on disk). Staging pins in `stage_mainline_e4.sh --build xavier3`; results in report 30 sections 10-11 and `docs/research/omarchy-port/30-evidence/x3-*`.

### 5c. OOT modules for 7.3.4 gpu (drift triage and compute-set build)

Method: `OOT_COMPUTE_ONLY=1 KVER=7.3.4 PROFILE=gpu ./build.sh oot` (`container-build.sh oot_make`: `NV_OOT_COMPUTE_ONLY=y NV_EXCLUDE_KERNEL_MODULES="nvidia-modeset nvidia-drm"`, patches `patches/oot/7.3/series` applied fresh by `oot_prep`, `-k`, `-j5` at 4 cpus, load <5). Log in `results/oot-7.3.4-gpu/`.

| step | nvidia-oot | nvgpu | nvdisplay (`nvidia`/`-modeset`/`-drm`) | hwpm |
|---|---|---|---|---|
| no 7.3 patch (first contact) | 420 error lines (conftest fall-back variants) | not reached (hwpm first) | not reached | 3 |
| + 0001 (conftest sees `kconfig.h`, `-fms-extensions`) | 223 (tegra-drm ~125, `of_gpio.h` in 9 modules, rest few) | 35 | 68 unique (4 error classes in `nvidia`, rest `nvidia-drm`; timers/`sys_close` ones are a `Module.symvers`-order artefact) | **0** |
| + 0002..0006 and compute-only gating | **0** (allow-listed modules) | **0** | **0** (`nvidia.ko` only) | 0 |

Result: **12 modules, vermagic `7.3.4-xavier1 SMP preempt mod_unload aarch64`** (kernel release still without `-gpu` suffix at that build, see 5b): governor_pod_scaling, host1x-fence, host1x, host1x-nvhost, mc-utils, nvgpu, nvhwpm, nvidia, nvmap, nvsciipc, tegra-dce, tsecriscv. On 7.3.4 the display stack remained unported; see §5g below for the 7.3.6 display + compute port.
Not done: signing/packaging of the 7.3.4 compute set and a runtime test (no board); the 7.3.4 gpu kernel has to be rebuilt with the `-gpu` release suffix first.

### 5g. OOT display + compute + DLA + nv-p2p set for 7.3.6 gpu (13 OOT patches, `OOT_DISPLAY=1`, L5-verified on hardware)

Method: `KVER=7.3.6 PROFILE=gpu ./build.sh all`, `./build.sh dla-dtb`, then `OOT_DISPLAY=1 KVER=7.3.6 PROFILE=gpu ./build.sh oot` and `ootpackage` (<BUILD_HOST>, 2026-11-27, `--cpus 4`, `-j6`), followed by incremental `tegra-apbmisc.o` relink + repackage after adding `xavier-0003-soc-tegra-apbmisc-prefer-apbmisc-over-smccc.patch`. Linux `series.gpu` has 18 patches (adding `xavier-0001` EQOS MAC from `/chosen/nvidia,ether-mac`, `xavier-0002` `DRM_RENDER_ALLOW` on `DRM_IOCTL_MODE_DESTROY_DUMB`, and `xavier-0003` `if (!apbmisc_base)` SMCCC guard so R35.6.5 ATF SMCCC does not shadow Tegra194 chip ID `0x19` / platform `0`; `check-config.log`: 500 symbols checked, all landed, 1 promoted m->y); the 6.18 NVMe nvfs (GDS) patch was not carried to 7.3 (`drivers/nvme/host/pci.c` diverged). `patches/oot/7.3/series` (`0001..0013`) + `NV_OOT_DISPLAY_ONLY=y` (expanded `0008` adds `host/nvdla/` and `nv-p2p/`): 55 OOT patches applied with `-F0` (0 failures), **0 compile or modpost errors** (`kernel-Image-dtbs-modules` 3953 s initial / incremental relink after `xavier-0003`, `oot-modules` 540 s). Kernel `7.3.6-xavier1-gpu` (`Image` sha256 `8ad0360bb7fe7d5cd8417693d7ac861dc392787bd47cd32cfc0545aa7d136633`), padded DTB `tegra194-p2972-0000.dtb` (`488afcfacad8fdd35707fd5303025a9909d3ee618a1b000bfd105f9a868bb714`), experimental `tegra194-p2972-0000-dla.dtb` 194522 B (`28ec1a226ca646dae736fc879923eab6b1aa780e51e17857e3a68549dee20ab3`).

| file | bytes | sha256 |
|---|---|---|
| `xavier-mainline-gpu-boot-7.3.6-xavier1-gpu.tar.zst` | 15679609 | `7ee3128387dd998f84a5e27763ab18d45fac733df548b25e8bdb04e0787fdd6e` |
| `xavier-mainline-gpu-modules-7.3.6-xavier1-gpu.tar.zst` | 14971967 | `044c3ad99b9401b6b5efae795489e98958e5b2a28758287d5420ad2345c30fda` |
| `tegra194-p2972-0000-dla.dtb` | 194522 | `28ec1a226ca646dae736fc879923eab6b1aa780e51e17857e3a68549dee20ab3` |
| `xavier-mainline-gpu-oot-modules-display-7.3.6-xavier1-gpu.tar.zst` (**display set, 15 modules + merged `modules.*`**) | 2115534 | `a6cc79db52cbc742402abee2d1d9561955972cf71498fb945ee5f941ce97f637` |
| `xavier-mainline-gpu-oot-modules-7.3.6-xavier1-gpu.tar.zst` (compute set) | 1991552 | `ab3fff21747d49ea796924ef2c0722447f9baaf788592815e964517ba1fe5346` |
| `xavier-mainline-gpu-oot-modules-all-7.3.6-xavier1-gpu.tar.zst` (all 18 built modules, incl. `nvidia-p2p.ko`, `nvidia-drm.ko`, `nvidia-modeset.ko`) | 2419274 | `784a49b57cf7035beafcdab578d031b6725835ffe3e32444d33ee473e970148a` |

Verification: `oot-modules-display.list` (15 modules) matches `results/oot-6.18.63-gpu-display/oot-modules-display.list` plus `nvhost-nvdla.ko`; `oot-modules.list` (18 modules) adds `nvidia-p2p.ko`, `nvidia-drm.ko`, and `nvidia-modeset.ko`; all 18 built `.ko` modules carry `vermagic=7.3.6-xavier1-gpu SMP preempt mod_unload aarch64` and `signer=Xavier mainline module signing`; `depmod -e -E` against `7.3.6-xavier1-gpu` (`oot-depmod.txt`, `oot-depmod-display.txt`): **0 messages** (rc=0, 0 bytes). Live hardware verification on `arch-mainline-L5` (DEFAULT left unchanged at `arch-mainline-L4`): `soc_id=25`, `platform=0`, `revision=Silicon A02`, `eth0` MAC `00:00:5e:00:53:01`, GPU `nvhost_podgov` `318.75..675.75 MHz` (`xavier-gpu-cap` in effect, `railgate/elpg/slcg/blcg/elcg=1`), `EMC 1331.2 MHz`, `zram0` `[zstd]`, DRM connector `connected`, idle INA3221 `5.18..5.71 W` (`5.32 W` avg; `5.13 W` settled), CUDA 12.6 (`check_default` 6/6, `cuda-extended` 28/0/1w/2s, `check_tools` 16/16, PyTorch/ORT/OpenCV/cuDSS/NCCL/llama-bench parity), TRT 8.6.2 DLA Core 0/1 `ForeignNode` exact inference + `dla_irq_placement.py` `EVIDENCE` (`+34` IRQs/core), DeepStream 7.0 `codec-check` + `jpeg-check` (`0.270 s`) + `--smoke` (`137.54 FPS` peak / `134.51 FPS` avg, 5x leak loop `0` CMA/fd delta), `DISP-32` 5x `0 KiB` delta, `dmesg` clean.

### 5h. `7.3.6-xavier4k-gpu` (`VARIANT=gds64k`, `64 KiB` pages + `nvidia-fs.ko`, L5-verified on hardware)

Method: `KVER=7.3.6 PROFILE=gpu VARIANT=gds64k XAVIER_LOCALVERSION=-xavier4k ./build.sh kernel && package` + `OOT_DISPLAY=1 ... ./build.sh oot && ootpackage` on <BUILD_HOST> (`2026-11-27/28`), adding `patches/linux/7.3/xavier-0006-nvme-nvfs-dma-ops.patch` (`series.gpu-gds64k`), followed by `NVFS_TAR=~/xavier-build/gds-port/nvfs.tar.gz bash build_nvfs_73.sh`. `check-config`: `503 requested symbols checked, all landed (1 promoted m->y)`; `oot-depmod*.txt` and `nvfs-depmod.txt`: **0 bytes**; `nvidia-fs.ko` (`2.31.5`, `depends: nvidia-p2p`, `vermagic=7.3.6-xavier4k-gpu`, signed). `Image-7.3.6-xavier4k-gpu` (`50858496` B, `65ba3e56a7a3b2a7092ec36559b8fb195f4fa7585bd3ff53b4b71dee422ded0b`), `tegra194-p2972-0000.dtb` (`193990` B, `488afcfacad8fdd35707fd5303025a9909d3ee618a1b000bfd105f9a868bb714`).

| file | bytes | sha256 |
|---|---|---|
| `xavier-mainline-gpu-boot-7.3.6-xavier4k-gpu.tar.zst` | 15614786 | `b345770d9e5c875493ac00c0bb034fcf3394d04d074d2ff5d569928f4ba7e3d8` |
| `xavier-mainline-gpu-modules-7.3.6-xavier4k-gpu.tar.zst` | 14964862 | `1d6524fedf8208c1e2c59aa70405a10f3197d4f8d39cf949d77dbcb261bdd5dc` |
| `xavier-mainline-gpu-oot-modules-7.3.6-xavier4k-gpu.tar.zst` (compute set, 13 modules) | 1990992 | `f2aa60f1cfbe49f5b109f624d69256fe036cff4bfb01da02e803e64cfa40b86b` |
| `xavier-mainline-gpu-oot-modules-display-7.3.6-xavier4k-gpu.tar.zst` (display set, 15 modules) | 2126775 | `a4b1cd948c2704a6ab6cb2fe0b13e7038ad854d8c21f6f3580d997e7b1c4f18d` |
| `xavier-mainline-gpu-oot-modules-all-7.3.6-xavier4k-gpu.tar.zst` (18 modules) | 2417392 | `89a5b6eeef20192bda6dc570f8745e50793b94cdd82c82574c090c6384e7a1d2` |
| `xavier-mainline-gpu-nvfs-7.3.6-xavier4k-gpu.tar.zst` (`nvidia-fs.ko` + `nvidia-p2p.ko`) | 287841 | `5f03d13be0e49678bd51fbce8eb30eae78917a7adc1a417449ad16fbba5e7e8e` |

Live hardware verification on `arch-mainline-L5` (`docs/research/omarchy-port/50-7.3-full-parity-and-beyond.md`, report 50): `PAGESIZE=65536`, boot `20.336 s`, `run_gds_check.sh` PASS (1 MiB offset read & 4 MiB read/write `0` diffs, `100` cycles `0 bad`, `64 MiB` in `0.078 s = 0.80 GiB/s`, kprobes `nvfs_blk_rq_dma_map_iter_start=140`, `nvfs_is_gpu_page=2899`, `0` dmesg errors), `run_acceptance.sh --only default,gds,ort,opencv` `4/4 PASS`. After Boot 3, `arch-mainline-L5` was restored to `7.3.6-xavier1-gpu` (`4 KiB` + `tegra194-p2972-0000-dla.dtb`); `DEFAULT` remains `arch-mainline-L4`.

## 6. UAPI comparison for the userland-compatibility question (R35.6.5 vs R36.5 vs R39.2.1)

Tool: `tools/uapi-diff.py` (compiles a probe against each tree's headers, compares encoded ioctl numbers = direction/magic/nr/**argument size**, plus struct body text). Raw output: `results/uapi-diff-*.txt`.
* **nvgpu ioctls:** R35.6.5 156, R36.5 168, R39.2.1 184. R35 -> R36.5: 0 removed, 12 added, **3 changed encoding**: `NVGPU_GPU_IOCTL_OPEN_TSG` arg 8 -> 24, `NVGPU_IOCTL_CHANNEL_SETUP_BIND` 80 -> 104, `NVGPU_PROFILER_IOCTL_FREE_PMA_STREAM` 0 -> 12. R39.2.1 vs R35: 28 added, 4 changed (the same 3 + `CHANNEL_ALLOC_GPFIFO_EX` same size, text change); 12 argument structs differ textually.
* **nvmap/nvhost ioctls (76 / 78 / 76):** R35 -> R36.5: 2 added, **5 changed encoding**: `NVMAP_IOC_ALLOC` 16 -> 20 (appended `s32 numa_nid`), `GET_SCIIPCID`/`HANDLE_FROM_SCIIPCID` 24 -> 32, `PARAMETERS` 64 -> 72, `QUERY_HEAP_PARAMS` 40 -> 48. R39.2.1: `NVMAP_IOC_ALLOC` 32 (+`u64 va`), and **removes** `NVMAP_IOC_CACHE_LIST`, `GET_HEAP_SIZE`, `SET_TAG_LABEL`.
* **Consequence:** an R35 userland (`libnvrm_mem`, `libnvrm_gpu`, libcuda 11.4/12.2-compat) sends the old cmd numbers; both R36.5 and R39.2.1 nvmap/nvgpu dispatch on the full cmd (`switch (cmd)` in `nvmap_dev.c`) so those calls fail with `-ENOTTY`. Layout changes are append-only, so a kernel-side compat shim (accept the legacy cmd, zero-fill the new tail) for the 5 nvmap + 3 nvgpu ioctls is a small, bounded work package; alternatively use R36 userland (what jetson-nixos/Cybrix do). R39.2.1 additionally drops 3 nvmap ioctls R35 may use [INFERENCE: not checked against libcuda's actual call set].

## 7. R39.2.1 nvgpu trial rebase (time-boxed)

Sources located and cloned (shallow) on the build host `src/ref/`: nvgpu `gitlab.com/nvidia/nv-tegra/tegra/kernel-src/linux-nvgpu` `l4t/l4t-r39.2.1` @ `fc23d33512d3bf1361b201e31406c47762102429`; nvidia-oot `gitlab.com/nvidia/nv-tegra/linux-nv-oot` `l4t/l4t-r39.2.1` @ `e71bacb7c611f880c5f341263967f13de54de3a9`; R36.5 nvgpu `OE4T/linux-nvgpu` `l4t/l4t-r36.5` @ `a4145c7b`. R39.2.1 nvgpu still has `hal_gv11b*` and `CONFIG_NVGPU_SUPPORT_GV11B := y` (GM20B/GP10B HALs are gone, GV11B/GA10B/GA100/GB10B/GB20C present). Delta vs the R36.5 nvgpu gitlink: **2324 files / ~551k changed lines** (new `nvsched/`, multimedia, VM sched ioctls). **Trial result (2026-11-12, the build host, against the 6.18.63 gpu tree, R36.5 superproject Makefile with `nvgpu`/`nvidia-oot`/`hwpm` swapped for R39.2.1, no patches, `OOT_DIR=/work/tree/oot-r39-trial`):** (1) **nvgpu R39.2.1: 0 compile errors, 896 objects built** (all GV11B/GA10B/GA100/GB20C HALs, new `nvsched`), `nvgpu.o` links and `nvgpu.ko` is produced (330 MB unstripped) once modpost is told the missing `nvidia-oot` `Module.symvers` is empty; modpost then lists 10 symbols that R39's own nvidia-oot must provide (`nvmap_get_vpr_dev`, `nvmap_get_vpr1_dev`, `nvmap_dma_free_attrs`, `wrap_host1x_fence_create`, `wrap_host1x_syncpt_get_shim_info`, `emc_freq_to_bw`, `tegra_hv_ivc_reserve`, `tegra_hv_mempool_(un)reserve`, `is_tegra_hypervisor_mode`), i.e. nvgpu R39 needs R39 nvmap/host1x-nvhost wrappers: they are not API drift but a new OOT pairing. (2) **hwpm R39.2.1 builds** (`nvhwpm.ko`). (3) **nvidia-oot R39.2.1: 37073 error lines, all in modules not needed for CUDA**: `drivers/net/wireless/realtek` 441 unique error sites (`unknown type name u8/u32`, `-Werror=undef` of `RTL*_SUPPORT`), `drivers/crypto/nvvse` 9, `drivers/bluetooth/realtek` 2, one `nvethernet` error; **no error reported in host1x, nvmap, nvsciipc, mc-utils, tegra-dce** (but kbuild does not run modpost for a directory with errors, so no `.ko` of those exists: their final status is *not proven*; a compute-only gating patch like `patches/oot/7.3/0005` is the next step). Not done: R39 nvidia-oot compute-only build, `nvgpu` modpost against a real R39 nvmap, any boot. (4) Userland side: R39 nvmap/nvgpu removes 3 nvmap ioctls and widens `NVMAP_IOC_ALLOC` (above), so R39 needs a **R39 userland**, which has no t194 feed [INFERENCE]; the R39 path stays a research track, E3 uses R36.5. Evidence: `results/r39-trial-summary.txt`. Estimated effort to a booting R39 compute set on 6.18 [INFERENCE]: 3-6 pd (compute-only gating, nvmap/host1x pairing, DT/firmware check) plus a userland source.

## 8. Drift log (fixes written by us)

* **Linux 7.3.4:** `cybrix-0009` (EMC ICC floor) rebased: ICC callback renamed `tegra186_emc_icc_set_bw()`, include context moved (`patches/linux/7.3/cybrix-0009-...`). `nixos-0004` (stmmac TX defaults): `include/linux/stmmac.h` hunk context (`u8 host_dma_width` etc.). `nixos-0001` (arm64 defconfig) dropped: hunk gone and redundant. Other stmmac patches (`cybrix-0011`, `nixos-0004/0006`) apply with offsets up to +429 lines in `stmmac_main.c` (heavy refactor in 7.x): **semantic review and a compile on real hardware paths still required**.
* **Linux 6.18.63:** all patches apply unchanged (offsets <= 25 lines).
* **OOT on 6.18.63:** no source change for any of the 96 modules (nvgpu/nvmap/host1x/nvhost/hwpm/nvidia/...). One build-flag fix: the kernel has `MEDIA_SUPPORT=m` (arm64 defconfig), `nvidia-oot/drivers/video/tegra/Makefile` then builds `host/{nvcsi,vi,isp}` whose providers (`drivers/media/platform/tegra`) the headless patch `nixos-oot-0002` removes, so modpost fails with 8 undefined symbols (`csi5_fops`, `tegra_csi_media_controller_*`, `isp_channel_drv_*`). Fix: pass `CONFIG_MEDIA_SUPPORT=` (empty) on the OOT make command line (`container-build.sh oot_make`); jetson-nixos gets the same effect by having `MEDIA_SUPPORT` off in its kernel. On a `modules_prepare`-only tree the nvdisplay conftest reports false negatives (see above); the real build passes.
* **OOT on 7.3.4 / 7.3.6:** 13 patches, `patches/oot/7.3/series`: 0001-0006 for the compute set (conftest include/`-fms-extensions` 0001, conftest `vm_flags` test 0002, host1x-fence `dma_fence_spinlock` 0003, nvgpu strncpy/of_gpio/zap_vma_ptes/round_rate 0004, compute-only gating 0005, nvidia.ko in_irq/strncpy/map_resource/pm_runtime_put 0006) + `OOT_COMPUTE_ONLY` (see §5c); 0007-0013 add the display stack (`drm_atomic_commit` rename 0007, `NV_OOT_DISPLAY_ONLY=y` gating 0008, `dma_fence_array_create` 4-arg 0009, `drm_print.h` in `fb.c` 0010, `tegra-drm` `drm_print.h`/`atomic_create_state`/`drm_atomic_get_new_crtc_state`/`devm_tegra_pmc_get` 0011, `nvdisplay` `nvidia-drm`/`nvidia-modeset` 0012, `nvgpu` exported `zap_special_vma_range` 0013) + `OOT_DISPLAY=1` (see §5g).
* **Release suffix:** the gpu profile builds as `<KVER>-xavier1-gpu` (`container-build.sh`), because `CONFIG_MODVERSIONS` is off and boot/gpu builds otherwise share the same `vermagic` and `/usr/lib/modules/<release>`.
* **Recipe fixes found while building:** `fetch.sh` must run before the first build (firmware); never `rm -rf` the tool dir under a running chain; OOT conftest false negatives on trees without `Module.symvers`.

## 9. E2 variant (prepared 2026-11-11, nothing booted; report `docs/research/omarchy-port/15-e2-prep.md`)

* **E2a needs no new kernel**: the display DT (display-hub, dpaux, sor0/1/2, hda, HDMI ddc/hpd/supply) is already in the E1 DTB and the display/HDA drivers are already `=m` in the E1 config. A `VARIANT=e2` DTB build is byte-identical to E1 (`dtb` step: unpadded sha256 `40dd7f29…bd0`; padded `cb9ffc1d…a4be2f`, 65536 B free). E2a reuses `Image-6.18.63-xavier1` + its modules; only the cmdline (label `arch-mainline-L2`) and the key rootfs overlay change.
* **E2b (optional): `-xavier2`** = `xavier-0001-net-stmmac-dwc-qos-take-the-MAC-from-chosen-nvidia-ether-mac.patch` (`patches/linux/6.18/`, listed in `series.boot-e2`): `tegra_eqos_probe()` takes the MAC from the string property `/chosen/nvidia,ether-mac` (UEFI) when `res->mac` is zero, instead of letting `stmmac_check_ether_addr` invent a random one. Recipe: `VARIANT=e2 XAVIER_LOCALVERSION=-xavier2 KVER=6.18.63 PROFILE=boot ./build.sh all` (work dirs `6.18.63-boot-e2`, refuses `-xavier1`). Cost [INFERENCE from the E1 run: ~28 min at 4 cpus + modules]; not run.
* **Verified off-board on the build host (`~/xavier-build/E2Prep/`)**: the patch applies with **zero fuzz** after the 10 `series.boot` patches; `dwmac-dwc-qos-eth.o` compiles with **no warnings** (`./build.sh objects`) and contains the string `nvidia,ether-mac`; `check-config.sh`: 429 requested symbols checked, all landed; `config-6.18.63-xavier2` differs from `-xavier1` only in `CONFIG_LOCALVERSION`; `modules_prepare` 14 s. **Not done**: the 7.3.4 apply of the patch (the the build host host has no `patch`), a full `-xavier2` build, any boot.
* **Recipe additions**: `VARIANT` (extra series `series.<profile>-<VARIANT>`, `TAG=<KVER>-<profile>-<VARIANT>`; the `prep` stamp of plain builds is unchanged) and the `objects` step (`OBJS=...`).
* **Not shipped, documented in report 15**: DT `assigned-clock-rates` for the EMC (a failing `of_clk_set_defaults()` fails the EMC probe and defers every interconnect consumer); a DT HDMI patch (stock and mainline agree on HPD gpio M2, DDC bus, supplies); a `supports-cqe` delete for `mmc@3460000`.
