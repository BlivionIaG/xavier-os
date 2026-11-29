# ADR 0007 - ext4 `metadata_csum_seed` makes NVIDIA's UEFI ignore extlinux: clear it offline, keep it off

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

- Status: Accepted (applied on the board 2026-11-11)
- Date: 2026-11-11. Author: DocsAdr, recording the board work of Main. Related: ADR 0003 (RootfsStatus 0xFF, the *other* reason extlinux
  edits never ran), ADR 0005 (Omarchy-style OS), ADR 0006 (Phase C, where this was found), report 05 (boot chain), report 07
  (`docs/research/omarchy-port/07-phase-c-prep.md`, "Outcome 2026-11-11").
- Snapshots: before `docs/research/state-snapshots/pre-phase-c-20261111.txt`, after `docs/research/state-snapshots/post-phase-c-20261111.txt`.
  The fix itself ran from a one-shot shutdown environment and left no snapshot of its own; the script prints `XAVIER-FSFIX:` lines to `ttyTCU0`, watched on the
  serial console (the Phase C capture is the build host `~/xavier-build/serial/phase-c-20261111T153104Z.log`, not committed; whether it spans the fix run is not recorded here).
- Tool: `scripts/hacks/stage_fsfix_initramfs.sh` (offline fix), `scripts/flash/make_mke2fs_conf.sh` + `scripts/flash/check_ext4_uefi_features.sh` (prevention).

## Context

Phase C (ADR 0006) needs L4TLauncher to read `/boot/extlinux/extlinux.conf` on `APP`. Since the 2026-11-10 recovery, every extlinux edit
was silently ignored, and the explanation "`RootfsStatusSlotA=0xFF` forces recovery boot" (ADR 0003, master plan section 2 item 5) was only
half of the story: the flag was reset on 2026-11-10 and edits were *still* ignored.

Observed on the serial console (ttyUSB3 on the build host, 115200 8N1) at the first Phase C cold boot with the canary token on the stock label:

```
L4TLauncher: Attempting Direct Boot
Failed to open boot\extlinux\extlinux.conf: Not Found
L4TLauncher: Attempting Kernel Boot
```

(Verbatim L4TLauncher lines as recorded by Main; the surrounding timestamps are not reproduced here.) `xavier_canary=1` never reached
`/proc/cmdline`: L4TLauncher fell back to the `kernel` partition (boot.img), whose cmdline equals the stock one, which is why the board still booted
`root=/dev/nvme0n1p1` and nobody noticed. Cause, from NVIDIA's forum
(<https://forums.developer.nvidia.com/t/bsp-35-6-2-l4tlauncher-does-not-find-extlinux-conf/344359>): UEFI's `Ext4Dxe` cannot mount an ext4 with
`metadata_csum_seed` (incompat `0x2000`; UEFI debug log `[ext4] Unsupported features 2000`), so the file is "Not Found".
mke2fs 1.47.x on the flash host the build host (Fedora 44) enables `metadata_csum_seed` and `orphan_file` by default
(`flash.sh:573` of BSP r35.6.5 formats the image with `mkfs -t ext4` on the host). Which stage wrote the feature onto the board's partitions was not
isolated on the board [INFERENCE]; the BSP's flash-initrd `mkfs.ext4` is e2fsprogs 1.45.5 (strings of `libext2fs.so.2` in `bootloader/l4t_initrd.img`)
and has no code for either feature, so the host-formatted image is the suspect. Both `/dev/nvme0n1p1` (`APP`, live root) and `/dev/mmcblk0p1` (eMMC leftover `APP` copy)
carried the feature.

Constraints that shaped the fix:

- Stock Ubuntu 20.04 `tune2fs`/`e2fsck` 1.45.5 refuse the filesystem because of `orphan_file` ("FEATURE_C12", compat `0x1000`), so they cannot clear `metadata_csum_seed`
  (the same limit forced the source-built `resize2fs.new` 1.47.3, `scripts/post-install/grow_rootfs.sh`).
- The live root cannot be modified while mounted; there is no second OS with a newer e2fsprogs that boots independently of the very file system
  being fixed (the Arch USB key needs extlinux to boot, the thing that was broken).
- `orphan_file` is a *compat* feature: UEFI ignores it, so only `metadata_csum_seed` blocks extlinux.

## Decision

1. **Clear `metadata_csum_seed` offline, from a shutdown environment** (done 2026-11-11, `scripts/hacks/stage_fsfix_initramfs.sh`):
   Arch's e2fsprogs 1.47.4 plus its libraries are copied from `/srv/alarm/root` into `/run/initramfs` (tmpfs, one shot); `systemctl reboot` makes
   systemd-shutdown pivot into it after unmounting the real root. Ubuntu's systemd 245 leaves the old root mounted read-only at `/oldroot`, so the
   script first `umount -R /oldroot`, then per device (never a mounted one): `e2fsck -fp`, `tune2fs -O ^metadata_csum_seed`, `e2fsck -fp`, `dumpe2fs -h`,
   and finally a sysrq reboot. It logs `XAVIER-FSFIX:` lines to `/dev/ttyTCU0` (`/dev/console` is the *last* `console=`, i.e. `tty0`, the display).
   Devices: `/dev/nvme0n1p1` and `/dev/mmcblk0p1`. It skips a device whose pre-fsck exits >= 4. `test` mode never writes.
   Do not edit this script from this ADR; it is the reference implementation.
2. **Leave `orphan_file` set** on those two filesystems. UEFI ignores it, Ubuntu's 5.10 kernel mounts the NVMe one read-write (every boot since the flash),
   and removing it needs the same offline route for no UEFI benefit. Treat it as a known wart (Risks below).
3. **Make future flashes UEFI-readable:** `scripts/flash/flash_xavier.sh` / `reflash_r3561.sh` export `MKE2FS_CONFIG` from
   `scripts/flash/make_mke2fs_conf.sh` (host `mke2fs.conf` minus both feature names) through `sudo env` so the BSP's host-side `mkfs` omits them;
   `scripts/flash/check_ext4_uefi_features.sh` (read-only gate; `--fix` on image files only), `verify_post_flash.sh` (fails if the board's root has the
   feature), `preflight_host.sh` (reports the host mke2fs) and `grow_rootfs.sh` (prints/warns) enforce it. The config covers the host-side formatter only. The default
   flash path (tar image, formatted in the flash initrd by mke2fs 1.45.5) cannot set the feature, yet the board had it, so the true producer is unresolved
   [INFERENCE]; `verify_post_flash.sh` after every flash is therefore the real control, not the config.
4. **Feature gate for every filesystem UEFI must read** (the `APP` partition now, any future `/boot` partition): `dumpe2fs -h <dev> | grep -i features` must not list
   `metadata_csum_seed`. It applies at: every flash (playbook 6d), every `mke2fs`/`tune2fs`/`resize2fs` run on `APP` (Phase D shrink), and every
   boot-affecting step that edits extlinux (a missing canary after a cold boot means look here first, then at ADR 0003). The Arch USB key is exempt
   (Linux mounts it, not UEFI) and was already built without both features (`xavier_os/scripts/usb/prepare_usb.sh`).

## Consequences

- Positive: UEFI now reads extlinux on `APP`: the canary token reached `/proc/cmdline`, the menu appeared ("Press 0-1 within 3.0 s", entry 1 = `arch-usb`) and
  Arch booted (ADR 0006 Outcome). Master plan item 5 ("extlinux or kernel partition?") is answered: extlinux works (`L4TDefaultBootMode` direct), *if* the file system is readable.
- **Behaviour change to remember:** before the fix the board booted from the `kernel` partition, not from `APP:/boot/Image` + `/boot/initrd`. Now extlinux is
  authoritative, so apt changes to `/boot/extlinux/extlinux.conf`, `/boot/Image` or `/boot/initrd` take effect (hence the `apt-mark hold` of the five `nvidia-l4t-*` boot
  packages, ADR 0006). If extlinux becomes unreadable again, the fallback is the `kernel` partition = stock Ubuntu cmdline: a safe failure mode that looks like "my edit did nothing".
- The 2026-11-10 symptom list is now two independent causes: `RootfsStatusSlotA=0xFF` (ADR 0003: no extlinux, recovery path) and `metadata_csum_seed` (this ADR: extlinux unreadable, kernel-partition boot).
- G2 of the master plan ("extlinux bypassed => STOP") fired on the letter at Gate C0. The root cause was a readable-filesystem defect fixable in `APP`'s superblock without
  any `kernel`-partition write, which is what G2 protects against, so Phase C continued.

### Rollback

- Functional rollback of Phase C is unchanged (report 07 section 5): `apply_extlinux_label.sh remove`, `canary --remove`, `apt-mark unhold ...`. The board then
  boots Ubuntu exactly as before (stock extlinux label = stock cmdline).
- The feature clear itself has no meaningful rollback: re-enabling it (`tune2fs -O metadata_csum_seed`, offline) would only re-break UEFI. The repo holds **no image or backup of
  `APP` or of the eMMC `APP` copy**; the change is a metadata rewrite bracketed by `e2fsck -fp` (the script prints the exit codes). If a filesystem were damaged: boot the
  Arch USB key (only if extlinux still works) or the flash initrd, `e2fsck` with e2fsprogs >= 1.47, else re-flash (`docs/setup/flash-playbook.md`).
- A failed run of the script leaves the live root untouched (it skips on fsck rc >= 4 and the real root is only touched after a successful unmount); the board then reboots into the previous state.

### Risks (accepted)

- **The eMMC `APP` copy was modified** (`/dev/mmcblk0p1`, a leftover pre-NVMe rootfs, 28 GB). Its `extlinux.conf` was also edited during the canary work; backups `extlinux.conf.xavier-orig` and
  `.xavier-prev-*` sit beside it. This record does not claim which of the two copies L4TLauncher reads; both are now readable and must be kept consistent with each other for as long as
  the eMMC copy exists (Phase D should decide whether to delete it).
- **`orphan_file` remains on both.** [INFERENCE] Linux 5.10 (Ubuntu) does not process the orphan file, so entries left by an unclean power-off are only cleaned by an e2fsck that knows the feature; stock `e2fsck` 1.45.5
  refuses these filesystems. Use e2fsprogs >= 1.47 (Arch `e2fsprogs` in `/srv/alarm/root`; the 1.47.3 source build of `grow_rootfs.sh` only installs `resize2fs.new`) for any fsck of `APP`.
  The Phase D shrink (`e2fsck -f`, `resize2fs`) therefore needs the same newer tools; `resize2fs` does not change features (feature gate 4 stays valid).
- The fix path depended on the Arch tree in `/srv/alarm/root` (Phase A artefact). `stage` refuses to run without `usr/bin/tune2fs` there.
- Unverified: that a flash with the new `MKE2FS_CONFIG` produces a clean image (not run; needs a flash). The generator and checker were tested only against a sample config and a stubbed `dumpe2fs`.

## Alternatives considered

- Re-flash with a feature-free image: destroys the Ubuntu state and consumes a recovery-mode session for a flag; offline fix is metadata-only.
- Build a newer `tune2fs` on the Ubuntu board and run it on the unmounted root: not possible while it is the running root; a pivot into tmpfs is needed anyway.
- Boot the Phase C key without extlinux (kernel partition + cmdline `root=`): needs `kernel`-partition writes (outside the rules).
- Remove `orphan_file` too: not needed for UEFI; deferred to the Phase D shrink if at all.
