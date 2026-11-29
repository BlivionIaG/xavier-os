# Safety: the never-do list, the lock-out model, and what to do on a hang

Read this **before** the first command of [INSTALL.md](INSTALL.md). Every rule has its reason and its source. Evidence key: `ADR` = `docs/decisions/`, `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`, `FEAT` = `docs/status/FEATURES.md`, `PB` = `docs/setup/flash-playbook.md`, `REPRO` = `xavier_os/REPRODUCE.md`. Tags: `[TESTED on our board by <source>]`, `[UNTESTED]`, `[INFERENCE]`.

The honest summary: this system boots through NVIDIA's UEFI and `L4TLauncher`, which has **no fallback to a second boot entry**, a **retry counter that locks the board after four starts without a successful verify**, and a boot menu whose digit is read **only from the serial console**. A bad kernel or bad extlinux entry therefore can turn every boot into a hang that only a serial console and a physical power cycle repair (ADR 0013). Nothing in these docs has been exercised on anybody's board but the maintainers'.

## 1. The model you must understand (three facts)

1. **Retry counter.** One 2-bit counter in a PMC scratch register is decremented at every `L4TLauncher` start, whatever the entry. A fresh state (power cycle, or `nvbootctrl verify` after a good boot) allows **three** starts; the **fourth** start without a verify sets the UEFI variable `RootfsStatusSlotA = 0xFF` ("Unbootable") and from then on every start takes the recovery-boot path, never reading extlinux. Measured on both kernels: the counter reads 2 before and 3 after `nvbootctrl verify` on two consecutive starts [TESTED on our board by R26 section 10, ADR 0013 Decision 2, FEAT B07]. The first lock-out in this project (2026-08-09 to 11-10) looked like "NVIDIA logo, then black, never boots" [TESTED on our board by ADR 0003].
2. **No fallback label.** `L4TLauncher` boots exactly one extlinux entry. It falls back to the `kernel` partition only if loading/`StartImage` returns an error; a kernel that boots and then hangs or panics is never reset and never skipped (ADR 0013 Context 4, `L4TLauncher.c:2394-2470`). If `DEFAULT` is a bad kernel, every boot hangs.
3. **Serial only.** The menu digit (`TIMEOUT 30` = 3.0 s) is taken from the debug serial console (`ttyTCU0`), not from a keyboard or HDMI (ADR 0013 Context 1, R07). `BootOrderNvme.dtbo` makes NVMe the first boot device, so a rescue USB stick does not boot by itself (R05 section 1.1).

## 2. Never do this (and why)

### Power and reset
| # | Never | Why | Source |
|---|---|---|---|
| 1 | **Press RESET, send `sysrq` reboots, or add `panic=`/watchdog auto-resets** to "retry" a failed boot | every warm reset is one more start; the fourth without `nvbootctrl verify` locks the board with any entry | ADR 0003, ADR 0013 Context 6 and Decision 4, FEAT B07 [TESTED on our board by R26 section 10] |
| 2 | **Debug with warm resets.** Between failed attempts always do a cold power cycle: unplug the DC barrel plug, wait at least 10 s, plug it back in | a cold power cycle clears the counter; warm resets spend it | ADR 0003 Consequences, ADR 0011 Consequences ("DC off >= 10 s") |
| 3 | Expect the barrel plug to power the board on after a **soft `poweroff`** | after a soft power-off the board is in soft-off: replugging the barrel plug does not power it on; press the POWER button | `docs/status/CURRENT.md` known issues, FEAT B11 [TESTED on our board by R17 section 11] |
| 4 | **Press FORCE RECOVERY** (or hold RECOVERY while powering) unless you are about to flash | that is the USB recovery mode (`0955:7019`); the board does not boot its rootfs until powered off. The repository rule is "never FORCE RECOVERY" after a soft-off; the reason beyond "it enters recovery instead of booting" was not documented | `docs/status/CURRENT.md`, PB section 4 `[INFERENCE for the rationale]` |
| 5 | Power off or reset the board while `APP` (the NVMe root) is mounted dirty and then expect UEFI to cope | UEFI's ext4 driver cannot replay an ext4 journal; `APP` must be unmounted cleanly with no `needs_recovery` when the board restarts | ADR 0011 Context |
| 6 | Leave `DEFAULT` pointing at a removable device (the rescue USB key) | a missing key under `DEFAULT arch-usb` means `rootwait` forever and a warm-reset loop that burns the retry budget | ADR 0011 Decision 4 |

### Flashing and the boot chain
| # | Never | Why | Source |
|---|---|---|---|
| 7 | Flash from **macOS, a VM, or WSL** | the boot-ROM handshake cannot complete (control transfers work, bulk transfers on EP 0x81 time out: "BootRom is not running"); flash from a real x86_64 Linux machine | PB 6b [TESTED on our board by PB 6b] |
| 8 | Use a **charge-only micro-USB cable** for the serial console (or the USB-C cable for flashing) | charge-only cables enumerate nothing | PB 6b |
| 9 | Run the NVMe flash with `--external-only`; stub out the recovery-image function; add `7020` to the device paths | without a full flash the BootOrderNvme overlay and the R35.6.5 UEFI do not land; a stubbed recovery image leaves the flash waiting forever and the board falls back to its old rootfs; `7019` is the only recovery ID the host must flash | `scripts/flash/flash_xavier.sh` header, PB 6b |
| 10 | Retry a flash without re-entering recovery mode | every aborted attempt consumes the boot ROM: after `tegrarcm_v2` loaded the applet the board needs a fresh recovery entry | PB 6b |
| 11 | **`dd`/`scp` an image over SSH into a booted board's rootfs** | a partial write corrupted the NVMe ext4 on 2026-08-09; always use `l4t_initrd_flash.sh` | PB 6b |
| 12 | Create, resize or tune the `APP` ext4 with a modern `mke2fs`/`tune2fs` default feature set | `metadata_csum_seed` makes UEFI's ext4 driver ignore `extlinux.conf`: L4TLauncher falls back to the `kernel` partition and your edits "do nothing". Check with `dumpe2fs -h <dev> \| grep -i features` after every flash or any ext4 tool run on `APP`; use e2fsprogs >= 1.47 for any `fsck` of `APP` (it carries `orphan_file`, which UEFI ignores) | ADR 0007, PB 6d [TESTED on our board by ADR 0007] |
| 13 | **Skip the verified backup**, or run the migration's wipe step by hand | the migration script refuses without a backup record for this filesystem; the Ubuntu-exit run was bracketed by a `tar --compare`-verified archive; a restore from that archive was never performed | ADR 0011 Decisions 1-2, FEAT S07 |
| 14 | Delete or change `primary` (stock kernel) or `arch-usb` (rescue key) entries, set `TIMEOUT 0`, or go beyond 10 labels | they are your only keys to recovery; `TIMEOUT 0` removes the menu entirely; L4TLauncher reads at most 10 entries | ADR 0013 Decision 3 |
| 15 | Edit `DEFAULT` by hand | only `xavier_os/scripts/usb/set_default_label.sh` may change it (guards: files exist, rescue label present, one `DEFAULT`, no CR, `TIMEOUT` > 0, byte-identical restore) | ADR 0013 Decision 1 and 3 [TESTED on our board by R26 section 10, round trip byte-identical] |
| 16 | Install or upgrade **`nvidia-l4t-bootloader`, `-kernel`, `-kernel-dtbs`, `-init`, `-initrd`** (on the temporary Ubuntu sample rootfs, `apt upgrade` can pull them in) | extlinux is authoritative, so an apt change to `/boot/Image` or `extlinux.conf` hits both OSes; the bootloader package may stage a UEFI capsule update `[INFERENCE]`; they were held with `apt-mark hold` | ADR 0006, ADR 0007 Consequences, R05 section 2 |
| 17 | Mask or disable `nv-update-verifier.service` | it runs `nvbootctrl verify`, which restores the retry budget after a good boot; it is shared by every boot entry | ADR 0013 Decision 5 [TESTED on our board by R26 section 10] |
| 18 | Read or write physical memory yourself (`/dev/mem`, `devmem`, scanning the page around `0x0c390000`) | reading that page once **hung the board**; only `nvbootctrl` may touch it, one 32-bit word; the repository's counter reader runs the unmodified `nvbootctrl` over synthetic variables and never touches memory itself | FEAT B15, R25 section 8.2, R26 section 3 |

### Kernel, modules, packages
| # | Never | Why | Source |
|---|---|---|---|
| 19 | Load a module built by someone else's key, or build modules separately (DKMS) for a signed kernel; stage a kernel and its modules from **different builds** | `MODULE_SIG_FORCE=y`: only modules signed by the key whose certificate the kernel embeds will load; `vermagic` is the only version guard because `CONFIG_MODVERSIONS` is off | `kernel-mainline/README.md` "Config design", REPRO "New keys", FEAT K03 |
| 20 | Disable signature enforcement "to make it work" | it is the one security property the project records for the kernel (FEAT K03/X10); rebuild with your own key instead | ADR 0017 D2 |
| 21 | Share, commit, mail, upload or paste your **module-signing key, the serial-console password file, ssh private keys or UEFI variable dumps** | the signing key can load arbitrary code into any kernel that trusts it; the maintainers' own key lived once on one disk and was backed up only after weeks | REPRO section 0, R32 (the maintainers' build-host housekeeping report) sections 4 and 8 |
| 22 | `pacman -Syu` (full or partial) or `omarchy-update`, or touch the kernel/`l4t-*`/`cuda-*`/`hyprland` packages | no update drill was ever run (FEAT O13, M02 NOT-TESTED); the system is pinned by file and the Omarchy repository order is managed; the partial-upgrade guard `OMARCHY_ALLOW_DIRECT_PACMAN` exists | REPRO section 5, ADR 0012 |
| 23 | Install the Arch `cuda`/`cuda-toolkit` metapackages, **CUDA 12.7+ natively**, or `nvidia-l4t-*` boot packages, `linux-aarch64` | Pure CUDA 12.6.85 is the tested native ceiling on Tegra R36.5.2 (`driver 12060`, ADR 0024, R53; legacy 12.2.2 is retired from L4). Upstream CUDA 13 drops Volta (`sm_70`/`sm_72`): use the `volta-forever` compatibility port rather than installing upstream CUDA 13 over the rootfs, and never install `nvdriver` for the built-in GV11B (PCIe x16 slot discrete eGPU only) | `docs/status/cuda.md`, ADR 0004/0024, `xavier_os/validate/baselines/common.json` (`packages.forbidden`), R53 |
| 24 | Run `cuda-12.2-env` on the R36 GPU kernels | legacy CUDA 12.2.2 was removed from L4 (R53); `cuda-12.2-env` on an R36 kernel prepends the R35 compat `libcuda` ("double free" abort); use `xavier-cuda-env` (or default login shell) | FEAT CU02, `l4t-r36/README.md`, R53 |
| 25 | Change power modes, `nvpmodel`, `jetson_clocks`, EMC pin or the GPU clock cap; run MAXN | **never approved or tested** by the maintainers (there is no `nvpmodel` on the mainline kernel; the GPU clock cap and EMC pin reproduce the stock 15 W desktop mode); not a hardware-damage claim | FEAT P03, P05, CU18, `docs/status/cuda.md` |
| 26 | Assume ufw protects **published container ports** | ufw-docker's default trusts private-range sources: LAN hosts reach published container ports; the stock-kernel `primary` entry has no firewall at all | FEAT C06, X03, X08 |
| 27 | Start the opt-in GPU session, 4K modesets or large file copies when `CmaFree` (after `sync` + `drop_caches`) is below 256 MiB | the CMA pool feeds display buffers; the first soak aborted at 81 min because a 22 GB file copy filled the pool with page cache | R31 section 5c, `xavier_os/gpu-composite/README.md` |

## 3. Before you start: the preparation checklist

- [ ] A **serial console** attached and logging from before power-on (micro-USB debug port, data cable, `115200 8N1`, the Tegra console is the fourth FTDI port): `[TESTED on our board by PB 6b]`. Without it you cannot select a menu entry and you cannot read why a boot failed. This is mandatory for [INSTALL.md](INSTALL.md).
- [ ] You know how to do a **cold power cycle** on your board (barrel plug out, 10 s, in; then POWER if it stays off).
- [ ] The **rescue USB key** exists and boots (INSTALL step 12).
- [ ] You have written down which menu digit is which label (`set_default_label.sh status` prints them; on the maintainers' board: 0 `primary`, 1 `arch-usb`, 2/3 historical mainline rungs, 4 the GPU kernel, 5 the previous GPU kernel) `[TESTED on our board by CURRENT.md]`.
- [ ] A **backup host** with enough disk for the pre-migration backup (the maintainers' backup was 22.7 GB compressed for a used Ubuntu root).
- [ ] You will **not** change anything while a validation run, a soak or a CUDA job is running.

## 4. If the board hangs or does not come up

Definition of a hang: no ping/ssh within about 10 minutes of power-on (measured warm-boot timing: menu line 21-28 s after `reboot`, ssh 51-61 s) (ADR 0013 Recovery runbook, R26 section 10.3). The cold-power-on timing was not measured.

1. **Do not press RESET and do not power-cycle in a loop.** Each start counts.
2. Keep the serial log. If a reader was not running, start one now; do not discard what the console printed (`ADR 0003`: "capture the serial log before resetting").
3. Pick the way back **before** you power-cycle: you will send a digit within the 3.0 s menu window. `0` = `primary` (stock kernel, same NVMe root), `1` = `arch-usb` (rescue key; use it if the NVMe root itself is broken), the previous GPU kernel label if your menu has one (ADR 0013 runbook step 3; on the maintainers' board key 5). A human typing the digit in a terminal program is the same byte path as the maintainers' automated `e1_serial.sh pick`, but only the automated form was exercised `[INFERENCE]`.
4. Do a **cold power cycle** (barrel plug out, wait, in). Type the digit when the menu appears (`Press 0-N within 3.0 s`).
5. Boot reaches a login or ssh: on `primary`, run `sudo bash xavier_os/scripts/usb/set_default_label.sh restore` (or `set primary`), check `systemctl status nv-update-verifier` ran, and `set_default_label.sh status` shows `[DEFAULT]` on the label you want. Keep the failed serial log for diagnosis.
6. **Lock-out** (the serial log shows `Attempting Recovery Boot` and no extlinux menu): `RootfsStatusSlotA = 0xFF`. Repair through the UEFI setup menu over serial (press ESC at the NVIDIA logo: Device Manager, NVIDIA Configuration, L4T Configuration, **OS chain A status = Normal**), or by patching the variable from the flash initrd: dump partition `mmcblk0p39` to `p39.bin` (backup it), `scripts/hacks/uefi_vars_dump.py p39.bin --set RootfsStatusSlotA=00000000 -o p39.fixed.bin`, check with `cmp -l` that exactly one byte differs, write it back with `dd conv=notrunc` (PB 6c has the exact commands and the recovery-mode ssh path). The offline patch was used once on the maintainers' board `[TESTED on our board by ADR 0003, PB 6c]`; the UEFI-menu route is documented in NVIDIA's guides and **was never exercised here** (ADR 0013 Consequences, FEAT B09).
7. If the NVMe root is damaged: boot the rescue key (`1`); a restore from the pre-migration backup was never performed (FEAT S07); the last resort is a fresh flash (PB "Reverting").
8. Still stuck: attach the serial log and `dmesg` of a working entry to a report (there is no public place to send it yet: `<REPORT-DESTINATION: not decided>`).

## 5. After a good boot: the quick health glance

`systemctl --failed` empty; `systemctl status nv-update-verifier` succeeded; on an `xavier*` kernel the GPU loader unit `xavier-gpu-load.service` active; then [FIRST-HOUR.md](FIRST-HOUR.md).
