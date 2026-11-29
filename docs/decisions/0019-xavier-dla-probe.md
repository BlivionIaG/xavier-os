# ADR 0019 — Isolated Xavier DLA device-tree probe

- Status: **Accepted for non-default staging only** under the user's instruction to continue the CUDA 12.6 port. This is **not authorization to boot or load a module**; each test boot still needs explicit, specific approval.
- Parents: ADR 0009 (mainline boot ladder), ADR 0013 (boot and serial recovery), ADR 0018 (native CUDA 12.6).

## Context

The running xavier3 device tree has no DLA nodes; the DLA driver is not deployed or loaded, and cuDLA reports zero devices. A separately built candidate device tree adds two Tegra194 DLA nodes, and a signed `nvhost-nvdla.ko` matching the running kernel exists. Neither has been booted or loaded. The candidate is checked to differ from the baseline only in those nodes; that does not establish that its resources are correct or that probing is safe. Evidence and build recipe: `docs/research/omarchy-port/37-cuda-126-native.md` and `xavier_os/kernel-mainline/variants/tegra194-p2972-0000-dla.dts`.

The staged xavier3 module on <BUILD_HOST> has SHA-256 `4bb35bfcb9b6ef20edc6ebf5a9c29a810c13230e8df5d3ad1fb149e2f65ab02b`, vermagic `6.18.63-xavier3-gpu SMP preempt mod_unload aarch64`, signer `Xavier mainline module signing`, and dependencies `host1x-nvhost,nvhwpm,host1x` (read-only inspection on 2026-11-20). These properties do not establish load or probe safety.

On 2026-11-20 two offline builds on <BUILD_HOST> produced identical candidate DTBs, SHA-256
`4a2eea725c32472ae6bb4e59d341bb65e56df9feae78863e34709db220cdcb41`, under
`~/xavier-build/dla-candidate.qfTzEoGM/out{,2}/6.18.63-gpu/`. Each build checked that removing the DLA nodes restores the
canonical baseline. The actual deployed L4 DTB, SHA-256 `5d730ef7045e235554778c29a3a60f4e7d4e01d909699e1dccd7140700d405b8`,
matched that baseline after sorted decompilation. This is an offline structural check, not a probe or a boot.

The deployed xavier3 Image hashes to `c029106061f4f138ada9e6f03d7b59f5cae2ddf3d95d3bb2a25705f94b5195f5`.
On a private copy of the current extlinux file, the existing `apply_extlinux_label.sh --target mainline-l5` rendered a
test entry using that release, `/boot/omarchy/dla-xavier3/` and an APPEND line identical to L4. Fixture add/remove preserved
`DEFAULT arch-mainline-L4` and restored the original file byte-for-byte; the fixture placed L5 at digit 6, which must be
rechecked on the board before any boot. The driver is currently neither resolvable by `modinfo` nor loaded, and no DLA entry
was found in the checked modules-load directories. These checks do not replace an autoload audit immediately before a boot.

The guarded stager's [board dry-run](../research/omarchy-port/30-evidence/dla-stage-dry-run-fixed-20261120.txt) passed without writing boot configuration. The [first dry-run](../research/omarchy-port/30-evidence/dla-stage-dry-run-20261120.txt) refused because its module scan included the stock 5.10 rescue kernel; the scan was corrected to check the target xavier3 kernel, while live module and autoload checks remain in place. Snapshots: [before](../research/state-snapshots/pre-dla-stage-dry-run-fixed-20261120.txt) / [after](../research/state-snapshots/post-dla-stage-dry-run-fixed-20261120.txt).

The [fixture suite](../research/omarchy-port/30-evidence/dla-stage-fixtures-final-20261120.txt) passed 267 checks, including staging, exact removal, refusal on drift and interrupted operations. The [first run](../research/omarchy-port/30-evidence/dla-stage-fixtures-20261120.txt) exposed same-second extlinux backup-name collisions; `apply_extlinux_label.sh` now chooses an unused suffix, with a deterministic regression check.

The R36 driver and R35 driver source both expect DLA firmware 1.2.0; the installed R35 firmware matches the vendor package. This is not a successful runtime firmware handshake. A driver probe could hang the board, and the retry counter can lock out the boot chain. A DLA device node or a nonzero device count alone would not establish correct inference.

## Decision: staging accepted; test boot proposed

Test the candidate first as a **separate, non-default extlinux label**, using the existing xavier3 kernel and the existing root filesystem. Do not replace the L4 DTB or make the test label default. The first test boot must not automatically load the DLA module: it tests the device-tree boot and recovery path, not DLA functionality. Only after a successful boot and a separately authorized guarded module load may the firmware handshake and device nodes be examined. A real DLA workload must additionally check its output against an independent reference and confirm actual placement and interrupt activity.

Before staging or booting, all of the following remain mandatory:

1. Confirm the candidate DTB and signed module against recorded hashes and source, review the device-tree resource and firmware gates, and capture the board state and extlinux configuration with restorable backups. Provide an idempotent staging/removal procedure that refuses an unexpected current configuration and leaves existing labels unchanged.
2. Verify the serial capture on <BUILD_HOST>, the retry counter, available menu digit and a viable physical power-cycle operator. Follow ADR 0013; never use repeated warm resets or automatic reboot loops. Confirm the primary and USB rescue entries and their boot files are intact.
3. Record the exact staging, one-boot, abort and rollback commands, including how module autoload is prevented. Fixture-test the staging and rollback procedures without touching the board. Take before/after snapshots around every actual board mutation.
4. Obtain **explicit approval for the specific single test boot**; broad autonomy is not that approval. A subsequent boot needs its own approval. A module load is a separate board mutation and is not implied by boot approval.

On a hang, capture serial output and use the physical power cycle plus serial rescue procedure in ADR 0013; do not repeatedly reset. On any unexpected counter, serial, boot, device-tree or kernel-log state, stop and preserve evidence. Remove only test-owned artifacts after review, leaving the existing default and rescue paths intact.

## One-boot runbook

**Do not proceed without a physical recovery path.** On 2026-11-20 <BUILD_HOST> had `/dev/ttyUSB3`, `~/xavier-build/e1_serial.sh`, and noninteractive sudo. The [board retry-counter preflight](../research/omarchy-port/30-evidence/dla-retry-counter-20261120.txt) read slot A normal and `RETRY_COUNT_A=3`. A [fresh Xavier serial marker](../research/omarchy-port/30-evidence/dla-serial-preflight-20261121.txt) reached <BUILD_HOST>'s live capture; [before](../research/state-snapshots/pre-dla-serial-preflight-20261121.txt) and [after](../research/state-snapshots/post-dla-serial-preflight-20261121.txt). This proves capture with Linux running, not menu input or power control. The user asked the agent to handle any power cycle itself; no remote power control is configured in the project runbooks. No boot was attempted.

1. On the workstation, take a fresh board snapshot with `XAVIER_HOST=xavier bash scripts/probe/probe.sh docs/research/state-snapshots/pre-dla-stage-<UTC>.txt`. Save `sudo -n cat /boot/extlinux/extlinux.conf` via SSH to a new private workstation file and record its SHA-256. Coordinate an exclusive window for boot-config edits; the stager cannot lock out other extlinux tools.
2. Transfer `stage_dla_candidate.sh`, `apply_extlinux_label.sh`, and the pinned `tegra194-p2972-0000-dla.dtb` to a private board directory. Run `sudo -n bash stage_dla_candidate.sh stage --candidate tegra194-p2972-0000-dla.dtb --dry-run` from that directory, then `stage --candidate tegra194-p2972-0000-dla.dtb --confirm` using the same script only if the staging gates pass. Run `sudo -n bash stage_dla_candidate.sh status`, and take the after-stage snapshot. Recheck the menu digit; expect `6` only if the other labels are unchanged. Do not transfer or install the module.
3. For the separately approved test boot, verify the physical operator or proven remote power control, rerun `status` and `retry_counter_read.sh --label dla-before-boot` (must read `3`), and take a pre-boot snapshot. On <BUILD_HOST> run `bash ~/xavier-build/e1_serial.sh start dla-dtb`; verify the reader is active, then arm `bash ~/xavier-build/e1_serial.sh pick <verified-digit> 400` in a separate session before issuing the single reboot. Do not start if the serial reader, rescue configuration or power-cycle path is unavailable. A missed pick is not a trial pass and does not authorize a second attempt.
4. On reconnect, confirm the serial log selected L5 and the live device tree exposes exactly the two candidate DLA nodes. Use `preflight_dla.sh --sudo` for read-only inventory; no module or device node is expected. Check slot A retry count `3`, `nv-update-verifier.service`, failed units, and new kernel errors; take the post-boot snapshot. An unexpected node, driver bind, kernel error, missing verification, or lack of reconnect is an abort, not a reason for an automatic retry. On a hang, preserve serial evidence and follow ADR 0013's physical cold-power-cycle and serial rescue path. Any recovery start or later test boot is outside this single test.
5. To remove the candidate without restarting, take a pre-removal snapshot and use `sudo -n bash stage_dla_candidate.sh remove --dry-run`, then `remove --confirm` using the same script. Check `status`, compare extlinux against the saved pre-stage file, and take the after-removal snapshot. Removing the label does not change the live device tree; returning to L4 requires a separate boot. If removal reports drift, retain files and state; do not blindly overwrite the current extlinux file.

## Consequences

This limits the first experiment's blast radius but cannot eliminate a hardware or boot hang. The first boot alone does not prove DLA firmware, cuDLA, TensorRT or inference. The current TensorRT 10.4 builder fails before an engine is built even for a GPU-only network; a DLA boot does not resolve that independent blocker. The staging/rollback fixtures, board dry-run and live serial-output check passed. Live staging and boot still need a viable power-cycle operator or proven remote power control. No candidate has been staged or booted.
