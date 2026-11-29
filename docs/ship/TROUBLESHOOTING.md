# Troubleshooting: incidents that really happened

Every entry below is an incident observed on the maintainers' one board or flash host, with where it was recorded. **Nothing here was observed on any other board**; a second person will meet problems that are not listed. The fixes are the ones that worked for the maintainers: tag `[TESTED on our board by <source>]` means that fix was exercised there; `[UNTESTED]` means it is documented but was not exercised; `[INFERENCE]` is reasoning.

Read [SAFETY.md](SAFETY.md) first (retry counter, no-fallback boot, serial-only menu). Evidence key: `ADR` = `docs/decisions/`, `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`, `FEAT` = `docs/status/FEATURES.md`, `PB` = `docs/setup/flash-playbook.md`, `REPRO` = `xavier_os/REPRODUCE.md`.

## Quick index

| Symptom | Section |
|---|---|
| NVIDIA logo, then black, never boots | 1.1 |
| `extlinux.conf` edits are ignored, "Attempting Direct Boot ... Not Found" | 1.2 |
| Black monitor | 1.3 |
| Flash tool errors: "BootRom is not running", "flash.idx is not found", DSA/ssh errors | 2.1-2.4 |
| No serial output at all | 2.5 |
| USB key not seen / not booting | 3.1-3.3 |
| Board comes up with a different IP after the kernel change (random MAC) | 3.4 |
| Docker or ufw fails on the mainline kernel | 4.1-4.2 |
| Fan or `nvfancontrol` aborts | 4.3 |
| CUDA program aborts ("double free"), `cuda-12.2-env` | 4.4 |
| Kernel log full of `sm err state` lines | 4.5 |
| `nvbootctrl` prints "read variable ... failed", `efivarfs` is empty | 4.6 |
| Desktop at 1024x768 or at 4K, or TV not detected | 5.1-5.4 |
| `sddm-helper exited with 1`, session returns to the greeter | 5.5 |
| `Hyprland --verify-config` crashes | 5.6 |
| `CmaFree` falls over time, validation or soak aborts | 6.1-6.2 |
| Validation shows FAIL on identity rows | 7.1 |
| Package build breaks months after the lock | 7.2 |

## 1. Boot

### 1.1 NVIDIA logo, then a black screen; the board never reaches extlinux
- **Symptom.** Power on: logo, then black. Serial log shows `Attempting Recovery Boot` and no extlinux menu. It persists through power cycles.
- **Cause.** UEFI variable `RootfsStatusSlotA = 0xFF` ("Unbootable"): `L4TLauncher` was started four times without a successful `nvbootctrl verify` (stock Ubuntu did not run the verifier, then the retry budget ran out). Source: ADR 0003, PB 6c, R26 section 10.
- **Fix.** Over serial: ESC at the logo, Device Manager, NVIDIA Configuration, L4T Configuration, **OS chain A status = Normal** `[UNTESTED]` (documented, never exercised); or offline: patch one byte in partition `mmcblk0p39` from the flash initrd with `scripts/hacks/uefi_vars_dump.py ... --set RootfsStatusSlotA=00000000` `[TESTED on our board by ADR 0003, PB 6c]`.
- **Avoid.** Cold power cycles only between boot attempts; never RESET (SAFETY items 1-2).

### 1.2 Edits to `extlinux.conf` are ignored; serial shows `Attempting Direct Boot`, `Failed to open boot\extlinux\extlinux.conf: Not Found`, `Attempting Kernel Boot`
- **Cause.** The root ext4 has `metadata_csum_seed`; UEFI's ext4 driver then cannot read the filesystem and L4TLauncher falls back to the `kernel` partition. Source: ADR 0007, PB 6d.
- **Fix.** Keep the flash tool's own `mke2fs` config without `metadata_csum_seed` (`MKE2FS_CONFIG` as set by `scripts/flash/flash_xavier.sh`); check with `dumpe2fs -h <root-device> | grep -i features` after the flash; fsck `APP` only with e2fsprogs >= 1.47. `[TESTED on our board by ADR 0007]`
- Related: nothing may call `mkfs`/`tune2fs` on `APP`; the migration replaces the *contents* in place for exactly this reason (ADR 0011).

### 1.3 The monitor is black but the board may be fine
- A black screen is not evidence of a dead boot: the console on HDMI (`tty0`) is not where boot is observed. Use the serial log or `ping`/`ssh` (warm boot: ssh in 51-61 s). `[TESTED on our board by AGENTS.md section 0.0, ADR 0013 Recovery runbook]`
- After a `reboot` the Arch GUI is typically back with SDDM auto-login; a TV that wakes late can leave the session on a wrong resolution (5.1).

## 2. Flashing and serial

### 2.1 `BootRom is not running` / bulk transfers time out
- **Cause.** The host is macOS, a VM, or WSL. Control transfers work, EP 0x81 bulk transfers do not. Reproduced on a Mac. Source: PB 6b. **Fix:** flash from a real x86_64 Linux machine. `[TESTED on our board by PB 6b]`

### 2.2 `command is failed` after `_BASE_KERNEL_VERSION=...`, then `flash.idx is not found`
- **Cause.** Host OpenSSH >= 10.0 (Fedora 43+/44) has no DSA, but NVIDIA's `ota_make_recovery_img_dtb.sh` runs `ssh-keygen -t dsa`. **Fix:** `scripts/flash/patch_bsp_openssh10.sh` (drops the unused DSA line). The `gzip: Image: not in gzip format` line above it is harmless. Do **not** stub out the recovery-image function or fake `recovery.img`: the initrd then has no sshd and the host waits forever. PB 6b. `[TESTED on our board by PB 6b on Fedora 44]`

### 2.3 Second flash attempt fails with `BootRom is not running`
- **Cause.** Every aborted attempt consumes the boot ROM: after `tegrarcm_v2` loaded the applet the board needs a fresh recovery entry. **Fix:** power off (hold the power button 5 s), hold the RECOVERY button, press and release the POWER button, release RECOVERY (PB section 4; `lsusb` shows `0955:7019`), start the flash again. PB 6b. `[TESTED on our board by PB 6b]`

### 2.4 Flash writes a filesystem UEFI cannot read after the flash
- See 1.2: newer mke2fs defaults (`metadata_csum_seed`). Use `scripts/flash/make_mke2fs_conf.sh` / the `MKE2FS_CONFIG` the script sets. `[TESTED on our board by ADR 0007]`

### 2.5 No serial output
- Charge-only micro-USB cable (use a data cable); the debug port is the micro-USB connector on the devkit; four serial ports appear (FT4232H `0403:6011`), the **fourth** is the Tegra console; `115200 8N1`. PB 6b. `[TESTED on our board by PB 6b]`
- Another program (e.g. `ModemManager`) may hold the port `[INFERENCE]`.
- After the flash script says "recovery boot", the console is silent until the first boot completes: that is normal `[INFERENCE]`.

## 3. USB key and network

### 3.1 The USB key is not detected by the stock `primary` kernel
- **Cause.** The stock 5.10 kernel needs the stock initrd (it carries `xusb.bin`, the USB 3 controller firmware); booting the stock kernel without it leaves USB dead. The mainline Image has it built in (`xusb.bin`, redistributable under `LICENCE.nvidia`). Source: AGENTS.md, ADR 0006. **Fix:** boot the key with the label the scripts generate (`arch-usb`: stock Image plus the stock initrd); mainline labels need nothing. `[TESTED on our board by ADR 0006, FEAT U01]`

### 3.2 A USB device plugged in after boot is not detected on 5.10
- Hot-plug is flaky on the stock kernel; plug the device before boot, or set `power/control=on` for the controller `[TESTED on our board by AGENTS.md]`. Hotplug on the mainline kernel was never tested (FEAT U02).

### 3.3 The key does not boot first although it is plugged in
- Expected: `BootOrderNvme.dtbo` pins the boot priority to NVMe (R05 section 1.1). The key is reached by typing its digit on the serial console in the 3.0 s menu window after a cold power cycle. There is no no-serial route we tested (ADR 0017 D3).

### 3.4 The board's address changes with a new kernel: the NIC has a random MAC
- **Cause.** Mainline `dwc-eth-dwmac` ignores the `nvidia,ether-mac` property the bootloader patches in; the MAC is random per boot. Source: FEAT N02, K08. **Fix:** a `systemd-networkd` link file `10-eth0.link` that pins the MAC (the installer reads it from the stock system; shipped by `ansible/roles/xavier_network` and the staging script). `[TESTED on our board by FEAT N02]`
- The kernel patch that would read the UEFI MAC is not in the running kernel.

## 4. Kernel-dependent services

### 4.1 `docker` fails or published ports misbehave on the mainline kernel
- **Cause.** Docker's iptables-nft backend needs `xt_*` modules that were missing from the first mainline kernel (`-xavier1`). Fixed in `-xavier2/3-gpu` (iptables backend, 10/10 tests); the `xavier-dockerd` nftables-wrapper exists only for old kernels. Source: R27, FEAT C01, C06. `[TESTED on our board by R27]`
- GPU inside containers was never tested (FEAT C04).

### 4.2 ufw will not enable, or cuts you off
- ufw needs the netfilter module set built into `-xavier3-gpu` (including `ip6t_rt`, `xt_hl`); always keep `22/tcp` allowed first and use the repo's guarded enabler, never raw `ufw enable` over ssh. Reboot persistence was not yet proven when this was written. Source: MANIFEST 5f, FEAT C06, `xavier_os/scripts/omarchy/enable_ufw.sh`. `[TESTED on our board for the ruleset load in a netns; reboot persistence UNTESTED]`

### 4.3 `nvfancontrol` aborts (`__stpcpy_chk`) on a `-gpu` kernel
- **Cause.** The R35 NVIDIA fan daemon trips a fortify check against the newer userland. Fixed in our `l4t-nvfancontrol` 35.6.5-2 package; thermal/fan control otherwise rests on the kernel cooling device. Source: R25 section 9.2, FEAT P06/P07. `[TESTED on our board by R25 section 9.2]`

### 4.4 CUDA aborts with "double free" when launched through `cuda-12.2-env`
- **Cause.** `cuda-12.2-env` puts the R35 `libcuda` compat directory in front of the R36 libraries. **Fix:** use `xavier-cuda-env` on the GPU kernels. Source: FEAT CU02, `l4t-r36/README.md`. `[TESTED on our board by FEAT CU02]`

### 4.5 `nvgpu` logs `sm err state` / `[ERR]` lines
- Expected after a CUDA kernel traps (`__trap`) or a deliberate fault test (FEAT CU14, CU20); the GPU recovers. Not a hardware fault by itself. `[TESTED on our board by FEAT CU20]`

### 4.6 `nvbootctrl dump-slots-info` prints `read variable BootChainFwCurrent failed`; `efivarfs` is empty
- **Cause.** The mainline kernel runs with `efi=noruntime` (UEFI runtime services off). Not a failure. Read the retry counter with `scripts/usb/retry_counter_read.sh` (read-only; never poke `/dev/mem`). Source: FEAT B08, B10, B15, R26. `[TESTED on our board by R26 section 3]`

## 5. Display and the Omarchy session

### 5.1 Hyprland comes up at 1024x768 (or the monitor is "off")
- **Cause.** The TV was powered late or the connector was not detected at the time the compositor started. The mainline tegra-drm connector needs `video=HDMI-A-1:e` (forced) in the kernel command line; our labels carry it. **Fix:** `echo detect | sudo tee /sys/class/drm/card*-HDMI-A-1/status`, then `hyprctl reload`. Source: R25 sections 11 and 11.1, FEAT D01/D02. `[TESTED on our board by R25 section 11]`

### 5.2 Hyprland sets 4K60 on a TV that shows sparkles or drops
- 4K60 is marginal on this board/cable/TV (SCDC character errors on one channel); 1080p60 is the managed default, 4K30 is clean (FEAT D03). `[TESTED on our board]` For another TV, set the mode yourself in `~/.config/hypr/monitors.lua` `[UNTESTED]`.

### 5.3 A `monitors.lua` wildcard rule is ignored
- A rule naming the output beats the wildcard `output = ""` rule (R25 section 11.1). `[TESTED on our board by R25 section 11.1]`

### 5.4 Scripts that hard-code `card0` find no display
- The tegra DRM device is `card1` when the TV is on and `card0` when it is off (the render node `renderD128` is stable): glob (`/sys/class/drm/card*-HDMI-A-1`), never hard-code. Source: R25 section 11, R30 section 7, FEAT D01. `[TESTED on our board]`

### 5.5 First `systemctl restart sddm` after a GPU session fails with `sddm-helper exited with 1`
- A second restart succeeds. Cause not found. Seen after leaving the opt-in GPU session; the packaged default is software rendering. Source: ADR 0016, R33 section 11. `[TESTED on our board: workaround only]`

### 5.6 `Hyprland --verify-config` crashes (SIGSEGV)
- Whenever the config uses `hl.timer` (an upstream bug); the running session is unaffected. Source: FEAT O04. `[TESTED on our board by FEAT O04]`

### 5.7 Journal noise that is expected on the maintainers' board
- `gkr-pam` keyring warning at login; a duplicated fcitx5 registration. They did not affect function (FEAT O08). `[TESTED on our board; not investigated further]`

### 5.8 Do not install upstream Omarchy packages directly
- Upstream `omarchy-settings` ships `/etc` drop-ins and snapper/limine/mkinitcpio configuration written for an x86 Limine system (R01 section 1.8, `docs/research/omarchy-port/01-omarchy-anatomy.md`); on `L4TLauncher` such a payload is unsafe (the boot chain is NVIDIA's, ADR 0013 and `docs/projects/omarchy-xavier.md`). Use only our `omarchy-desktop` and `omarchy-jetson-platform` packages from the local `[xavier-os]` repository; the exact hazard of each upstream file was not individually exercised `[INFERENCE]`. Source: ADR 0015.

## 6. Memory (CMA) and long runs

### 6.1 A soak/validation run aborts because `CmaFree` "falls"
- **Cause.** The raw `CmaFree` figure includes reclaimable page cache; a big file copy during the run filled the pool and aborted the 12 h soak at 4839 s (about 81 min). **Fix:** read it after `sync; echo 1 | sudo tee /proc/sys/vm/drop_caches`; avoid heavy I/O during the run. Source: R31 section 5c, FEAT V06. `[TESTED on our board by R31 section 5c]`

### 6.2 `CmaFree` really leaks and the display stalls on 4K modesets
- **Cause (fixed).** `DRM_IOCTL_MODE_DESTROY_DUMB` returned `EACCES` for a render-allowed client, so dumb buffers leaked; fixed in `-xavier3-gpu` (patch series + render-allowed flag). Source: R30 sections 8-10, FEAT CU21, DISP-32. `[TESTED on our board by R30 section 10]` With `-xavier2-gpu` and earlier you will see the leak.

## 7. Replay suite and builds

### 7.1 `xavier-os validate` shows FAIL on identity/benchmark rows
- Expected until a per-site baseline exists: the shipped baselines carry the maintainers' hostname, host-key fingerprint, machine-id, PARTUUIDs, MAC, NVMe model, key USB id, kernel release/hashes and benchmark numbers. See [FIRST-HOUR.md](FIRST-HOUR.md) for which rows are site-dependent. `[UNTESTED on any second board]`

### 7.2 A package build breaks although nothing in the repo changed
- **Cause.** Arch Linux ARM keeps only the newest package files: the pinned set (221 files) disappears from the mirror as ALARM updates, and a build against the live mirror once failed within 90 minutes of the snapshot (openssl 4.1.0). Source: R20 section 3, G1, G4. **Fix:** build inside the retention window against the lock; otherwise `--no-snapshot` (unpinned, results not comparable). `[TESTED on our board by R20 G4]`
- Also unpinned: the Omarchy dependency closure (G6) and `imagemagick` used by `omarchy-desktop` icons (G13).

### 7.3 A pinned NVIDIA download returns 404 or a wrong hash
- NVIDIA's CDN has no retention promise (R20 G2). `xavier-os fetch` refuses a wrong file and removes it; nothing here mirrors NVIDIA files and nothing may. `[UNTESTED]`

## 8. If something here does not match what you see

You are the first reader outside the maintainers' network. Keep the serial log, the exact command, `uname -r`, and the output of `xavier-os doctor`; there is no public place to send them yet (`<REPORT-DESTINATION: not decided>`). Do not guess; do not repeat a failing destructive step.
