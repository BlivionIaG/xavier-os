# Flash Playbook — Jetson AGX Xavier → JetPack 5.1.7

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

> **Goal:** land at JetPack 5.1.7 / L4T r35.6.5 / Ubuntu 20.04 / kernel 5.10
> on a Jetson AGX Xavier. Companion to [`AGENTS.md`](../../AGENTS.md) and
> [`docs/decisions/0001-jetpack-5.1.7-and-llama.cpp.md`](../decisions/0001-jetpack-5.1.7-and-llama.cpp.md).

This document is the **end-to-end procedure** for the BSP re-flash. Every
step references a script under `scripts/flash/` so an agent can drive it.

**Two halves:** the host side (automated) and the physical side (you).

---

## 0. Pre-flight

**Host requirements** (Linux x86_64 with USB-C, USB passthrough to host OS):

- Python 3.x, sudo passwordless, `bzip2`, `xz`, `mkbootimg`, `lsusb`
- `qemu-aarch64-static` — needed by `apply_binaries.sh` for cross-arch installs
- ~30 GB free disk for the BSP tarballs + extracted `Linux_for_Tegra/`
- USB-C cable connecting to the Jetson
- **NOT** under WSL (USB passthrough is unreliable)

Run the check:

```bash
./scripts/flash/preflight_host.sh --strict
```

On Fedora: `sudo dnf install qemu-user-static bzip2 xz python3 usbutils`
On Ubuntu/Debian: `sudo apt-get install qemu-user-static bzip2 xz python3 usbutils`

---

## 1. Download L4T R35.6.5 tarballs

The JetPack SDK 5.1.7 marketing page (`/embedded/jetpack-sdk-517`) does
NOT have direct download links. The actual L4T 35.6.5 download page is at:

**`https://developer.nvidia.com/embedded/jetson-linux-r3565`**

Under **Downloads and Links → Drivers** are two public links (no login
required; verified 2026-08-03):

| File | URL |
|---|---|
| Driver Package (BSP) | `https://developer.nvidia.com/downloads/embedded/l4t/r35_release_v6.5/release/jetson_linux_r35.6.5_aarch64.tbz2` |
| Sample Root Filesystem | `https://developer.nvidia.com/downloads/embedded/l4t/r35_release_v6.5/release/tegra_linux_sample-root-filesystem_r35.6.5_aarch64.tbz2` |

Both 302 → the `developer.download.nvidia.com` CDN. The script saves them
to `~/l4t/Jetson_Linux_R35.6.5_aarch64.tbz2` and
`~/l4t/tegra_linux_sample-root-filesystem_R35.6.5_aarch64.tbz2`.

**Reference SHA-256** (verified 2026-08-03):

```
0341d43c72d4b71f5d56a1bd90cf7631f6d6a00736137e40aa066258afd2fe59  Jetson_Linux_R35.6.5_aarch64.tbz2
f9b10e679d32b6e4747da49d1fc72775fc84aa7d7eeebc05b8ae8a2787fbaf38  tegra_linux_sample-root-filesystem_R35.6.5_aarch64.tbz2
```

```bash
./scripts/flash/get_bsp.sh
# Downloads both files (if missing), verifies SHA-256 against the
# reference values above. Exits non-zero on mismatch.

./scripts/flash/extract_bsp.sh
# Sets up ~/l4t/Linux_for_Tegra/ with the user-space binaries baked in
# and the default '<USER>' user. Sets APP partition to 64 GiB.
```

---

## 2. **PHYSICAL**: install the NVMe SSD

> **This step is the difference between a comfortable AGX-Xavier-for-LLM and
> a constrained one.** The default JP4.3 install uses the 32 GB eMMC for
> rootfs, which is **too tight** for any of: a Docker layer cache, an LLM
> model, a build tree, and the OS. Adding an NVMe SSD gives you the same
> rootfs on fast storage and a place to keep models.

| Step | Action |
|---|---|
| **2.1** | **Power off** the Jetson. SSH-in: `sudo poweroff`. Or hold the power button for 5 s. |
| **2.2** | Unplug USB-C and HDMI / DisplayPort. |
| **2.3** | Unscrew the 4 screws on the bottom plate of the AGX Xavier dev kit. |
| **2.4** | Locate the **M.2 Key M slot** under the bottom plate (PCIe x4). |
| **2.5** | Insert an **NVMe M.2 2280 SSD** (PCIe, not SATA). Recommended: 512 GB or 1 TB. Faster = better model-load time. |
| **2.6** | Secure the M.2 screw (typically a small Phillips screw, often pre-included with the SSD). |
| **2.7** | Re-attach the bottom plate. |
| **2.8** | Plug USB-C **back into the host** (the same cable that will later carry the flash). |
| **2.9** | Press the power button. The board boots into the existing JP4.3 rootfs on eMMC. Wait for SSH to come back: `ssh <USER>@<BOARD_IP>`. |

**Verify NVMe visible:**

```bash
ssh <USER>@<BOARD_IP> 'lsblk -o NAME,SIZE,TYPE,MOUNT,FSTYPE'
# Expect a /dev/nvme0n1 entry, not present before this step.
ssh <USER>@<BOARD_IP> 'nvme list'
# Should show your drive (model, serial, firmware).
```

If no NVMe is visible, re-seat the M.2 SSD and re-check.

---

## 3. (optional) Wipe the NVMe before flashing

If the SSD is brand-new, you can skip this. If it had data on it:

```bash
ssh <USER>@<BOARD_IP> 'sudo blkdiscard /dev/nvme0n1'
```

---

## 4. **PHYSICAL**: put the board in USB recovery mode

This is the gate for `l4t_initrd_flash.sh`. Without this, the host doesn't see
the board as a flashable device.

```
1. Power off the board (hold the power button for 5 s — or SSH sudo poweroff).
2. **Hold** the **recovery button** on the AGX Xavier (the small button near
   the recovery pin header). Don't release yet.
3. Press and release the **power button** while still holding recovery.
   The board powers up but does NOT boot the eMMC rootfs.
4. Release the recovery button.
5. Verify the host sees the board:
   lsusb
   → Bus 00x Device 00x: ID 0955:7019 NVIDIA Corp. APX
```

If you don't see `0955:7019`, repeat steps 2-4. The board stays in recovery
mode indefinitely until you power off or send it the right USB command.

---

## 5. Flash to NVMe

Back on the host (this Ansible control machine):

```bash
# Confirm recovery mode is visible
lsusb | grep -E '0955:'
# Bus 002 Device 005: ID 0955:7019 NVIDIA Corp. APX  ← this is what we want

# Flash. NVMe rootfs; kernel + bootloader stay on eMMC.
./scripts/flash/flash_xavier.sh --nvme --showlogs
```

The script invokes:

```bash
sudo ~/l4t/Linux_for_Tegra/tools/kernel_flash/l4t_initrd_flash.sh \
  --external-device nvme0n1p1 \
  -c ~/l4t/Linux_for_Tegra/tools/kernel_flash/flash_l4t_external.xml \
  --external-only \
  --showlogs \
  jetson-agx-xavier-devkit nvme0n1p1
```

**Time:** 20–60 min depending on host speed. Watch the log output.

After flash, the board reboots automatically into the new rootfs.

---

## 5b. Flash to eMMC (fallback — only if NVMe install skipped)

```bash
./scripts/flash/flash_xavier.sh --emmc
```

Rootfs + bootloader both on eMMC. Leaves ~32 GB total which is tight for LLMs
but works. Use this if you couldn't install an NVMe.

---

## 6. Verify the post-flash state

```bash
./scripts/flash/verify_post_flash.sh
# ssh ... uname -r  →  5.10.x-tegra
# /etc/nv_tegra_release  →  R35, REVISION: 6.5
# lsblk  →  /dev/nvme0n1p1 mounted at /
# df -h /  →  ~64 GB free on rootfs
```

The script writes the result to `docs/research/state-snapshots/post-flash-*.txt`.

**If anything fails** the snapshot shows what's wrong. The most common:
- "kernel still 4.9.x" → flash didn't take; check that recovery mode held
  through the flash and the host didn't drop the USB cable.
- "L4T R35, REVISION: 6.5 not found" → same, BSP didn't apply.
- "ssh unreachable" → board is in a different network state. Plug a
  DisplayPort cable or use the serial console header.

---

## 6b. Host-side flash troubleshooting (learned 2026-08..11)

**The flash host MUST be a real Linux x86_64 machine.** Apple-Silicon macOS
(QEMU/UTM VM + `usb-host` passthrough, or native pyusb) cannot complete the
boot-ROM RCM handshake: control transfers work, bulk transfers on EP `0x81`
time out → `BootRom is not running`. Reproduced natively with the VM stopped.

**`command is failed` right after `_BASE_KERNEL_VERSION=...`, then
`flash.idx is not found`** — host OpenSSH ≥ 10.0 (Fedora 43+/44) has no DSA, but
`tools/ota_tools/version_upgrade/ota_make_recovery_img_dtb.sh` runs
`ssh-keygen -t dsa`. Fix: `./scripts/flash/patch_bsp_openssh10.sh`
(drops the unused DSA line). The `gzip: Image: not in gzip format` line above it
is harmless noise. **Do not** stub out the recovery-image function or fake
`recovery.img`: the resulting initrd has no sshd, the host then waits forever at
`Waiting for target to boot-up`, and the board falls back to its old NVMe
rootfs (this is the likely cause of the failed 2026-08-09/10 attempts, which
stubbed the function out). Likewise do NOT add `7020` to `fill_devpaths`:
`7019` is the only recovery-mode ID the host must flash; `7020` is the board's
normal running USB-gadget ID (`192.168.55.1`).

**Every aborted attempt consumes the boot ROM.** Once `tegrarcm_v2` has loaded
the applet the board needs a fresh recovery entry (power off → hold REC → tap
power → release) before the next run; otherwise: `BootRom is not running` /
`CPU Bootloader is not running`.

**Never `dd`/`scp` an image over SSH into a booted board's rootfs** — a partial
write corrupted the NVMe ext4 on 2026-08-09. Always use `l4t_initrd_flash.sh`.

**Flash host prerequisites that were actually needed** (Fedora 44 x86_64, "the build host"):
`sudo dnf install sshpass abootimg dtc lz4 gdisk nfs-utils bc zstd lsof` (plus
the packages from section 1). The BSP lives at `~/l4t65/Linux_for_Tegra`
(`scripts/flash/extract_bsp.sh`); `flash_xavier.sh` runs the whole flash.
`scripts/flash/initrd_shell.sh` boots the flash initrd only (no flashing) for
inspection/repair. In that initrd the USB net iface is e.g. `enp0s13f0u1`; the
board is `root@fe80::1%enp0s13f0u1` (password `root`); only
`cp tar sed mkfs.ext4 blkid dd` exist (no `systemctl`, `strings`, `python3`).

**Serial console (the thing that finally showed the board booting):** micro-USB
debug port + a **data** cable (charge-only cables enumerate nothing) → FT4232H
(`0403:6011`) → `/dev/ttyUSB0-3` on a Linux host; the Tegra console is
`ttyUSB3`, 115200 8N1, e.g. `sudo stty -F /dev/ttyUSB3 115200 raw -echo; sudo cat /dev/ttyUSB3 | tee boot.log`.
Capture from before power-on; a normal boot prints `... login:` on `ttyTCU0`.
Pitfalls: `pkill -f`/`pgrep -f` over ssh matches the ssh shell itself; `rm` of a log
file that a `cat` still holds open silently discards later output.

---

## 6c. Flash OK but "logo, then black, never boots" — check the UEFI rootfs flag

Symptom (2026-11-10): `l4t_initrd_flash` exits 0, kernel/initrd/extlinux on disk
hash-match the BSP, yet the board never starts userspace (`/etc/machine-id`
empty, no journal), never reaches the LAN or USB, and even an extlinux entry
booting the flash ramdisk never shows up. The monitor shows the UEFI logo then
black (the display also fails to come up under Linux, so black says nothing).

**Cause:** UEFI variable `RootfsStatusSlotA = 0xFF` (Unbootable; 0 = Normal).
L4TLauncher then takes the recovery-boot path instead of extlinux. The retry
budget (`RootfsRetryCountMax`, default 3) is spent by consecutive *warm* resets
(reset button, watchdog/panic, re-entering recovery) without
`nv-l4t-bootloader-config.service` running `nvbootctrl verify` in userspace;
a cold power-cycle resets the counter. A flash does not necessarily clear it.

**Diagnose** (needs the flash initrd: `run --flash-only --initrd` then
`ssh root@fe80::1%<usb-if>`, password `root`; never touches the rootfs):

```bash
dd if=/dev/mmcblk0p39 bs=512 > p39.bin            # partition name: uefi_variables
./scripts/hacks/uefi_vars_dump.py p39.bin | grep -E 'RootfsStatus|L4TDefault'
# RootfsStatusSlotA [4] ff000000   <- unbootable
```

**Fix (used 2026-11-10, backed up first, one byte changed):**

```bash
./scripts/hacks/uefi_vars_dump.py p39.bin --set RootfsStatusSlotA=00000000 -o p39.fixed.bin
cmp -l p39.bin p39.fixed.bin                       # exactly one differing byte
ssh root@fe80::1%<usb-if> 'dd of=/dev/mmcblk0p39 bs=512 conv=notrunc' < p39.fixed.bin
# then reboot normally (cold power-cycle)
```

Documented alternatives (not exercised here): UEFI menu (serial, ESC →
Device Manager → NVIDIA Configuration → L4T Configuration → OS chain A status =
Normal), or write `EFI/NVDA/Variables/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9`
(`07 00 00 00 00 00 00 00`) on the **eMMC** ESP.

**After boot** confirm `systemctl status nv-l4t-bootloader-config` exited 0 and
`xxd /sys/firmware/efi/efivars/RootfsStatusSlotA-781e084c-a330-417c-b678-38e696380cb9`
ends `00000000`.

---

## 6d. Flash host mke2fs features: `metadata_csum_seed` makes UEFI ignore extlinux (found 2026-11-11)

Symptom: you edit `/boot/extlinux/extlinux.conf` on the board (new label, canary token, changed `APPEND`) and nothing changes, even though
`RootfsStatusSlotA` is `00000000` (section 6c is ruled out). The serial console of a boot shows

```
L4TLauncher: Attempting Direct Boot
Failed to open boot\extlinux\extlinux.conf: Not Found
L4TLauncher: Attempting Kernel Boot
```

i.e. L4TLauncher could not read the file and booted the `kernel` partition (stock cmdline `root=/dev/nvme0n1p1`). Cause: NVIDIA's UEFI `Ext4Dxe` cannot mount an ext4
with `metadata_csum_seed` (incompat `0x2000`, UEFI log `[ext4] Unsupported features 2000`;
<https://forums.developer.nvidia.com/t/bsp-35-6-2-l4tlauncher-does-not-find-extlinux-conf/344359>). `mke2fs` >= 1.47 (Fedora 44 on the flash host "the build host") enables it by
default, together with `orphan_file` (a compat flag UEFI ignores). Full record: `docs/decisions/0007-ext4-csum-seed-uefi.md`.

**Check (flash host, before flashing, and board, after every flash or any `mke2fs`/`tune2fs`/`resize2fs` on `APP`):**

```bash
mke2fs -V                                    # flash host: 1.47.x enables the feature by default
sudo dumpe2fs -h /dev/nvme0n1p1 | grep -i features    # board; must NOT show metadata_csum_seed
./scripts/flash/check_ext4_uefi_features.sh IMAGE_OR_DEVICE...    # same check, any image file / device
```

`./scripts/flash/preflight_host.sh` prints the host mke2fs; `flash_xavier.sh` and `reflash_r3561.sh` export an `MKE2FS_CONFIG` built by
`scripts/flash/make_mke2fs_conf.sh` (host `mke2fs.conf` minus `metadata_csum_seed`/`orphan_file`) so the BSP's host-side `mkfs -t ext4` (`flash.sh`) omits them, and
`./scripts/flash/verify_post_flash.sh` fails the flash if the board's root has the feature. A `--sparse`/raw image can be cleaned before flashing with
`./scripts/flash/check_ext4_uefi_features.sh --fix system.img.raw` (image files only). The flash initrd's own `mkfs.ext4` is e2fsprogs 1.45.5 and cannot set the
feature; why the 2026-11-10 board still had it was not isolated (ADR 0007), so always run the check after a flash. `scripts/post-install/grow_rootfs.sh` only grows the
filesystem (features unchanged) and prints the feature line.

**Fix on a board that already has it** (live root; no recovery mode needed; serial attached, cold power-cycle afterwards):
stock `tune2fs`/`e2fsck` 1.45.5 refuse the filesystem (`orphan_file` = `FEATURE_C12`), so use e2fsprogs >= 1.47 from the Arch tree in a shutdown environment:
`sudo bash scripts/hacks/stage_fsfix_initramfs.sh stage`, `... test` (never writes), `sudo systemctl reboot`; it `umount`s `/oldroot`, runs `e2fsck -fp`,
`tune2fs -O ^metadata_csum_seed`, `e2fsck -fp` on `/dev/nvme0n1p1` and `/dev/mmcblk0p1`, and reboots (details in the script header). Re-check with the command above.
`orphan_file` is left set (harmless for UEFI; use e2fsprogs >= 1.47 for any later fsck).

---

## 7. Tag the state and run the Ansible stack

```bash
git tag -a state/jp5.1.7-$(date +%Y%m%d) -m "BSP flash to JP5.1.7 complete"

# Apply the Ansible power tuning + LLM stack
source ansible/.venv/bin/activate
ansible-playbook ansible/playbooks/power.yml     # MAXN + jetson_clocks + memory tweaks
ansible-playbook ansible/playbooks/llm.yml       # Docker + dustynv/llama_cpp
```

After this, you should have a board that:
- Boots kernel 5.10 + L4T 35.6.5 + Ubuntu 20.04 rootfs on NVMe
- Has `dustynv/llama_cpp:r35.4.1` ready to run (CUDA 11.4 inside)

---

## Reverting

The flash wrote to NVMe. The eMMC was **not** modified. To revert:

1. Physically remove the NVMe SSD (board will fail to find it; just won't boot).
2. Reboot — falls back to eMMC with the original JetPack 4.3.

Or, restore the AGX to factory JP4.3:

1. `flash.sh jetson-agx-xavier-devkit internal` (re-flash eMMC).

Either way, `docs/research/state-snapshots/post-apt-upgrade-2026-08-03.txt`
captures the state just before the BSP flash.

---

## References

- [JetPack 5.1.7 page](https://developer.nvidia.com/embedded/jetpack-sdk-517)
- [L4T 35.6.5 release notes (PDF)](https://docs.nvidia.com/jetson/archives/r35.6.5/ReleaseNotes/Jetson_Linux_Release_Notes_r35.6.5.pdf)
- [RidgeRun — boot from NVMe](https://developer.ridgerun.com/wiki/index.php/How_to_flash_and_boot_a_Jetson_from_NVMe_SSD)
- [`docs/research/reproducible.md`](../research/reproducible.md) — provisioning options
- [`docs/research/hacks.md`](../research/hacks.md) — community tuning
- [`AGENTS.md`](../../AGENTS.md) §5 cheat-sheet