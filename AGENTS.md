# AGENTS.md (public export)

This is the generated, sanitised agent entry point of an export of the xavier-os source tree. The maintainers' working notes are not part of the export.

## What this tree is

Recipes, scripts, patches, package definitions (PKGBUILDs), lock files and documentation to install an Arch Linux ARM + Omarchy system on **your own NVIDIA Jetson AGX Xavier**
(32 GB devkit; other modules are untested). It contains no NVIDIA software, no built package, kernel or image, and no key.

- Start with `docs/ship/README.md`, then `docs/ship/INSTALL.md`.
- The installer is `xavier_os/ship/xavier-os` (`xavier-os --help`; `xavier-os init` writes your config, `xavier-os doctor` checks your machines).
- How the tool works and what still assumes the authors' hardware: `docs/ship/DEVELOPER.md`.
- The pipeline underneath is `xavier_os/Makefile`; its inputs are pinned in `xavier_os/lock/`.

## Rules for any agent or person working on this tree

1. Do not ssh to, reboot, flash or otherwise change someone's board without that owner's explicit consent in the current conversation. `xavier-os doctor` and `xavier-os status` are read-only; everything that writes prints its plan first and needs `--yes`.
2. NVIDIA-derived files (L4T userland, CUDA libraries, firmware, the BSP) are never added to this tree and never redistributed; they are fetched from NVIDIA by `xavier-os fetch` after the user accepts NVIDIA's licence.
3. Never commit or print secrets: passwords, ssh private keys, module-signing keys, tokens. The config file (`~/.config/xavier-os/config`) holds addresses and names only.
4. Mark anything not exercised on real hardware as `[UNTESTED]`; do not claim a flow worked unless it was run.
5. Nothing is published, pushed or uploaded by this tooling. Going public is a decision of the owner.
