# ADR 0006 - Phase C: boot Arch Linux ARM from a USB key on the stock L4T kernel via one added extlinux label

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

- Status: Accepted (2026-11-11; the first serial-attached attempt succeeded, see Outcome). Gate C (x10 loop, formal rollback drill) is still open.
- Date: 2026-11-11. Author: UsbPrep. Parent: ADR 0005, `docs/research/omarchy-port/00-master-plan.md` Phase C.
- Related: ADR 0003 (RootfsStatus 0xFF), report 05 (boot chain), report 07 (`docs/research/omarchy-port/07-phase-c-prep.md`, procedure + evidence).
- Snapshots: `docs/research/state-snapshots/pre-phase-c-20261111.txt` (before) and `docs/research/state-snapshots/post-phase-c-20261111.txt` (Arch up).

## Context

Phase C proves that an Arch userland (the Gate-B rootfs: ALARM + `l4t-*` + CUDA 12.2) runs on NVIDIA's unchanged boot chain
and unchanged 5.10.216-tegra kernel, while the Ubuntu rootfs on NVMe `APP` stays the default boot. The read-only audit of the
board (2026-11-11, `ssh xavier`) found:

- `/boot/extlinux/extlinux.conf` on `APP` (`/dev/nvme0n1p1`, ext4): `TIMEOUT 30`, `DEFAULT primary`, one label `primary` with
  `LINUX /boot/Image`, `INITRD /boot/initrd`, **no `FDT` line** (UEFI hands over the `kernel-dtb`/own DTB) and
  `APPEND ${cbootargs} root=/dev/nvme0n1p1 rw rootwait rootfstype=ext4 mminit_loglevel=4 console=ttyTCU0,115200n8 console=tty0
  fbcon=map:0 net.ifnames=0 rootfstype=ext4 video=efifb:off`. `/proc/cmdline` is that string without the `${cbootargs}` prefix
  (UEFI substituted nothing visible). Uses `eth0` (`net.ifnames=0`), serial console `ttyTCU0`.
- `RootfsStatusSlotA` and `...B` read `00000000` (raw efivar `07000000 00000000`: attributes, then value); `nvbootctrl dump-slots-info`
  works on Ubuntu; `/etc/nv_boot_control.conf` has `TEGRA_BOOT_STORAGE nvme0n1`, `TEGRA_EMMC_ONLY true`. Ubuntu runs
  `nv-l4t-bootloader-config.service` to reset the retry counter.
- The stock kernel has `USB_XHCI_TEGRA=y`, `USB_STORAGE=y`, `USB_UAS=y`, `BLK_DEV_SD=y`, `EXT4_FS=y`, `EFI_PARTITION=y`
  (`xavier_os/kernel/reports/board-proc-config.txt`) but **`EXTRA_FIRMWARE=""`**. The xHCI firmware (`nvidia/tegra194/xusb.bin`)
  exists only in the stock `/boot/initrd` (verified: `usr/lib/firmware/nvidia/tegra194/xusb.bin` inside the cpio). The master plan's
  "no initrd for USB" (00 section 3, 03 section 1.5.2) is therefore wrong for a USB root. [INFERENCE: without the initrd the built-in
  xHCI driver finds no firmware and the key never enumerates; not tested because it needs the board.]
- NVIDIA's initrd `/init` (read in full) parses `root=` for `/dev/{sd,nvme,mmcblk}*`, `PARTUUID=<lowercase GUID>` or
  `UUID=<lowercase GUID>`, mounts it on `/mnt` (50 tries x 0.2 s), then `exec chroot . /sbin/init 2`. On failure it waits 30 s for
  ENTER on `ttyTCU0` (a bash prompt) and otherwise reboots with `sysrq-b` (a warm reset, which spends the UEFI retry budget).
- `nvidia-l4t-{bootloader,kernel,init,initrd,kernel-dtbs}` (35.6.5 / 5.10.216-tegra) are installed and **not** held (only the
  docker/container packages are held). Ubuntu apt may rewrite `extlinux.conf`, `/boot/Image` or stage a bootloader capsule (report 05 2.3, [INFERENCE]).
- The build host's mke2fs 1.47.3 enables `orphan_file` and `metadata_csum_seed` by default; Linux 5.10 cannot mount `orphan_file`
  (merged in 6.x). A key formatted with the host defaults would not mount in the initrd.

## Decision

1. **One added label, one marked block.** `apply_extlinux_label.sh add --partuuid <GUID>` appends, between
   `# BEGIN xavier-arch-usb` and `# END xavier-arch-usb`, a `LABEL arch-usb` whose `LINUX`, `INITRD`, (`FDT`) and `APPEND` are copied
   token for token from the DEFAULT label with **only `root=` replaced by `root=PARTUUID=<GUID>`** (lowercase, as NVIDIA's initrd regex
   requires). `DEFAULT` and `TIMEOUT` are never touched, so headless boots stay Ubuntu. The stock label is unchanged except for the
   reversible Gate-C0 canary token. The block uses its own markers, so `omarchy-jetson-boot` (its `# BEGIN omarchy-jetson` block) preserves it and vice versa
   (tested on fixtures, `docs/research/omarchy-port/07-phase-c-prep.md`).
2. **Keep the stock `INITRD /boot/initrd`** and **no `FDT` line** (stock has none). Kernel, initrd and DTB stay on the NVMe `APP` `/boot`
   (read by L4TLauncher); the Arch rootfs on the key carries no `/boot/extlinux`, no kernel, no initrd. Corollary: the kernel on `APP`
   is shared, so the Ubuntu `nvidia-l4t-*` packages must not move it while Arch depends on it -> `apt-mark hold` the five packages (D2).
3. **Rootfs on a GPT disk with one ext4 partition `ARCH-ROOT`** (Kingston DataTraveler 3.0, 57.8 GiB, guarded by model/size/transport in
   `prepare_usb.sh`), created with `-O ^orphan_file,^metadata_csum_seed` and a feature whitelist check (only features Linux 5.10 mounts).
   Content: the assembled Gate-B tree (`rsync -aHAX --numeric-ids`) plus the stock `/lib/modules/5.10.216-tegra` pulled read-only from
   the board (so udev/modprobe find `nvgpu`/`nvmap`; modules are signed by the stock key, `MODULE_SIG_FORCE` is off).
4. **Machine configuration:** hostname `<BOARD_HOST>`, user `<USER>` (uid 1000, sudo NOPASSWD, key
   `<your public key>`), root locked, sshd key-only, systemd-networkd DHCP on `eth0` with `ClientIdentifier=mac`,
   `serial-getty@ttyTCU0`, `nv-update-verifier.service` (= `nvbootctrl verify`) enabled, fstab by UUID, a fixed machine-id and a masked
   `systemd-firstboot` (no interactive prompt), persistent ssh host keys. `<USER>` also gets a random console password,
   kept only on the build host (`~/xavier-build/usb/serial-password`) and as a SHA-512 hash on the key, because a locked account gives no
   serial-console recovery when sshd or networkd fail. No secret is committed.
5. **Gate C0 first** (master plan, item 5): `canary` adds `xavier_canary=1` to the stock label; a cold power-cycle must show it in `/proc/cmdline`.
   Missing token = extlinux is bypassed = **STOP (G2)**, remove the canary.
6. **Operator-only board steps**, all with serial capture on the build host (`/dev/ttyUSB3`, 115200 8N1) and **cold power-cycles** between attempts:
   `probe.sh` snapshot, `apt-mark hold`, canary, `add`, boot into `arch-usb` by selecting the entry in the 3 s extlinux menu over serial,
   check `RootfsStatusSlotA` stays `00000000`. Exact commands and abort criteria: report 07.

## Consequences

- Positive: the whole Phase C change set on the board is one marked block, one canary token and five apt holds, all reversible with
  `apply_extlinux_label.sh remove`, `canary --remove`, `apt-mark unhold`. Ubuntu remains the default, so an unattended boot cannot land in Arch.
  The cmdline of Arch differs from stock only in `root=`.
- The Arch boot depends on three things nobody has exercised yet [INFERENCE]: (a) the stock initrd mounts a PARTUUID root on the key within
  its ~10 s window; (b) NVIDIA's `exec chroot . /sbin/init 2` handoff works with systemd 262 (it works with Ubuntu's systemd 245; ALARM's
  systemd 262 sits exactly at the kernel-5.10 floor, report 03 3.5); (c) `nv-update-verifier` can run `nvbootctrl verify` from the Arch rootfs
  (`/dev/mem`, efivarfs). Failure of (a) with no operator ends in `sysrq-b` = a warm reset = one retry-budget decrement; three in a row
  without a successful `nvbootctrl verify` re-arm the ADR 0003 lockout (`RootfsStatusSlotA=0xFF`). Hence: serial attached, cold power-cycle
  between attempts, abort after the first failed boot, press ENTER within 30 s to keep the initrd shell instead of the reboot.
- The key is slow storage (USB 3.0 flash) and a single point of failure for the Arch side only; losing it loses nothing on the board.
- The stock initrd is a hard dependency (xHCI firmware). Phase D (btrfs on NVMe, own initramfs) must carry `xusb.bin` if it still boots from USB, or drop USB.
- `modules` on the key must match the running kernel exactly (`5.10.216-tegra`); any `nvidia-l4t-kernel` change on Ubuntu invalidates the key (hold).
- Gate C (loop x10, benchmarks, rollback drill) is not decided here; this ADR covers preparation and the first attempt. Accept the ADR only after the first
  serial-attached attempt has been run and recorded in report 07.
- Rejected: `FDT` line (stock has none; an unrequired override risks a random MAC, report 05 1.3); no-initrd label (xHCI firmware, above); rootfs
  features from host defaults (unmountable); changing `DEFAULT`/`TIMEOUT` (headless boots must stay Ubuntu); GRUB/Limine/`L4TDefaultBootMode` (report 05 1.4).

## Outcome (2026-11-11)

Evidence: `docs/research/state-snapshots/post-phase-c-20261111.txt`, serial capture the build host `~/xavier-build/serial/phase-c-20261111T153104Z.log` (not committed), report 07
section "Outcome 2026-11-11", ADR 0007. Result: **Arch Linux ARM booted from the USB key on the stock 5.10.216-tegra kernel through the `arch-usb` extlinux label; Ubuntu stays DEFAULT.**

- Boot path: extlinux menu entry 1 (`Press 0-1 within 3.0 s`, digit sent over the serial console), stock `INITRD /boot/initrd` (needed for `xusb.bin`, the (a) assumption below held),
  `root=PARTUUID=<KEY_PARTUUID>`. The cmdline in the snapshot is the stock string with only `root=` changed; no `xavier_canary` token.
- Userspace: `/` = `/dev/sda1 ext4 rw,noatime`; systemd 262.1-1-arch runs on 5.10 (warns "kernel 5.10.216-tegra is older than systemd's required baseline kernel version 5.14"; BPF LSM and
  BPF/cgroup firewalling unsupported; no failed units); `systemd-analyze`: 9.9 s kernel + 20.0 s userspace = 29.9 s. `nvgpu` and `nvmap` loaded; 4 cores online (`MODE_15W_DESKTOP` unchanged).
- Boot-chain health (assumption (c)): `nv-update-verifier.service` (`nvbootctrl verify`) exited 0; `RootfsStatusSlotA` read `07000000 00000000` = `00000000`; `nvbootctrl` reports both slots `normal`.
  The snapshot's unit timestamp reads 2026-10-18 only because the system clock was wrong early in the boot (real date 2026-11-11): not an error.
- CUDA 12.2 via compat on bare metal: `Xavier sm_72 SMs=8 mem=30990MB runtime=12020`, malloc ok, `deviceQuery` OK. `llama-bench` Qwen3-8B Q4_K_M, `-fa 1`:
  **pp512 151.22 / tg128 9.07 tok/s** vs the Ubuntu host 151.12 / 9.04 (same binary and flags, `MODE_15W_DESKTOP`): +0.07 % / +0.3 %, inside the 5 % target (master plan section 6).
- Return to Ubuntu: default entry, `/boot/Image`/`/boot/initrd` hashes unchanged (as recorded at commit 12aa291).
- Assumptions (a)-(c) of the Consequences section: (a) the stock initrd mounts a PARTUUID root on the key in its window - confirmed; (b) `exec chroot . /sbin/init 2` with systemd 262 - confirmed;
  (c) `nvbootctrl verify` from Arch - confirmed.

What the attempt changed in the decision:

1. **Gate C0 failed first.** The canary never reached `/proc/cmdline`: L4TLauncher logged `Attempting Direct Boot`, `Failed to open boot\extlinux\extlinux.conf: Not Found`, `Attempting Kernel Boot`
   (kernel-partition fallback). Root cause is not in this ADR's design but in the filesystem: ext4 `metadata_csum_seed` is unsupported by UEFI's Ext4Dxe. ADR 0007 records the finding and
   the offline fix (both `APP` copies, `/dev/nvme0n1p1` and `/dev/mmcblk0p1`). Decision items 1-6 were then carried out as written. G2 fired on its letter and was resolved without any
   `kernel`-partition write.
2. **Consequence note on item 2 (shared kernel on `APP`):** extlinux is now authoritative, so the five-package `apt-mark hold` (`nvidia-l4t-{bootloader,kernel,init,initrd,kernel-dtbs}`) is in place
   and is load-bearing, not precautionary.
3. Menu numbering: the menu printed `Press 0-1 within 3.0 s`; `arch-usb` is entry 1, so the numbering is 0-based and the DEFAULT Ubuntu `primary` is entry 0 [INFERENCE for 0]. L4TLauncher takes the digit from the serial console (ttyTCU0), not from USB or HDMI input.
4. Item 3 (key features) was not at fault: the key had no `orphan_file`/`metadata_csum_seed`; the host `APP` filesystems did.

Not decided/done here (still Gate C): reboot loop x10 from Arch, formal rollback drill, `DEFAULT` flip (D8). Phase D (own initramfs on NVMe btrfs) must still carry `xusb.bin` if it boots from USB.
