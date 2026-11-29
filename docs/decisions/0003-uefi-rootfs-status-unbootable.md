# ADR 0003 — Recover from UEFI `RootfsStatusSlotA = 0xFF` by offline-patching `uefi_variables`

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

- Status: accepted (applied 2026-11-10)
- Snapshots: `docs/research/state-snapshots/post-flash-attempt3-failed-20260809-235000Z.txt` (before),
  `docs/research/state-snapshots/post-recovery-r3565-20261110.txt` (after)

## Context

After every flash from 2026-08-09 to 2026-11-10 the AGX Xavier showed the NVIDIA
logo, then nothing, and never started userspace, even though the flash exited 0
and the kernel, initrd and extlinux on disk were byte-identical to the BSP.
A debug extlinux entry (kernel + flash ramdisk) never appeared on USB either.
Once a serial console was available (FT4232 on the micro-USB debug port), a dump of
the eMMC `uefi_variables` partition (`mmcblk0p39`) showed
`RootfsStatusSlotA = 0xFF`, which NVIDIA defines as "Unbootable"
(UEFI Adaptation, r35.6.1). With slot A unbootable L4TLauncher takes the
recovery-boot path and never reads extlinux. The flag is set after the retry
budget (default 3 warm resets) is spent without `nv-l4t-bootloader-config`
running `nvbootctrl verify` in userspace; a cold power-cycle resets the counter
(sources: NVIDIA forum threads 277168, 246680; edk2-nvidia r35.6.0
`L4TRootfsValidation.c`). Whatever hung the first boots was never captured; the flag
is the symptom that kept every later boot dead.

## Decision

1. Back up `mmcblk0p39` (done: `sha256 908589254a2f…`), then change only the data
   of the live `RootfsStatusSlotA` record from `ff000000` to `00000000` in place,
   from the flash initrd (`scripts/hacks/uefi_vars_dump.py --set`). Exactly one byte
   differs (`cmp -l`). Xavier has no runtime `SetVariable`, and the documented UEFI
   menu path needs the serial console (not available at the time).
2. Keep stock `extlinux.conf` (`root=/dev/nvme0n1p1`); the debug entry and
   `debug.ramdisk` used for diagnosis were removed again.

## Consequences

- Board booted on the next cold start; `nv-l4t-bootloader-config` exited 0;
  `RootfsStatusSlotA` reads `00000000` in `efivarfs`.
- A raw patch bypasses UEFI's fault-tolerant-write area (`uefi_ftw`). It worked
  here, but prefer the UEFI menu or the eMMC-ESP `EFI/NVDA/Variables/` file route
  when the serial console is at hand.
- Debugging rule: power-cycle between boot attempts; warm resets spend the retry
  budget and re-arm the same failure.
- The first hang cause is unknown. If it recurs, capture the serial log before
  resetting.
