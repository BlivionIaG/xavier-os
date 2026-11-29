# ADR 0016: GPU-composited Hyprland as an opt-in session

Status: **Proposed** (2026-11-13). Phase 2 (report 33 §11-12) passed G0-G2 on the board: the opt-in GPU session starts, renders through NVIDIA EGL, ran 150 s at 3840x2160@60 with a clean kernel log, and the user saw a normal picture at 1080p60 on the TV. G3 (report 33 §14, user go 2026-11-13): GL clients run on the GV11B in that session (plain Wayland EGL client and Chromium measured; X11 GL clients stay software), with our patched egl-wayland/egl-gbm and a modifier-list shim or the Hyprland sort patch; explicit sync does not work on driver 540.5.0, so kernel patch 0410 is not recommended. It becomes Accepted only after what is still missing (list at the end of this file).

## Context

Hyprland 0.57.2 / aquamarine 0.16.0 render on the CPU (Mesa llvmpipe, about 95 % of all cores at 4K60) because Mesa has no GV11B driver. NVIDIA's R36.5.2 EGL/GLES stack runs on the board from a private dir (report 28) but cannot scan out directly without a modifier match, and its EGL device naming and the missing `DRM_CAP_SYNCOBJ_TIMELINE` raised doubts (report 28 §blockers). Report 33 traces the code and finds that aquamarine already carries a render-then-copy path (EVDI / multi-GPU) that can be reused, that Hyprland needs no patch, and that kernel patch 0402 is already in the OOT series.

## Decision (proposed)

1. Add GPU compositing as an **opt-in** second session (`omarchy-gpu` SDDM entry, wrapper `xavier-gpu-session`). The software-rendered session remains the default and the automatic fallback (kill-switch file, CmaFree < 256 MiB, missing pieces, two early exits).
2. Carry four small, env-gated patches against aquamarine 0.16.0 in `xavier_os/gpu-composite/patches/`, shipped as a separate package `aquamarine-xavier-gpu` under `/opt/xavier-gpu` (no `provides`, no replacement of the system library). Hyprland is not patched.
3. NVIDIA userland stays a private, non-redistributed tree; its EGL/GBM environment is scoped to aquamarine's own initialisation so clients keep the Mesa software stack.
4. Kernel patch 0410 (syncobj timeline) is a proposal for G3 only and is not added to the kernel series by this ADR.
5. Packaging (report 33 §15, 2026-11-14): the opt-in pieces are private packages under `xavier_os/packages/gpu-session/`: `egl-wayland-xavier` (patches 0002/0003; 0003 also settles the `/dev/dri/card0` question: tegra-drm is card1 because simpledrm owns minor 0, and the patched library uses the render node instead of a boot or tmpfiles workaround), `egl-gbm-xavier` (0001) and `xavier-gpu-session` (session scripts, `modlimit` shim, Xwayland wrapper, `chromium-gpu`). Their EGL JSON goes to `/usr/share/xavier-gpu/egl_platform.d/`, never to glvnd's system directory; every feature is off until its switch file exists in `~/.local/share/xavier-gpu/`. `--disable-gpu-sandbox` is a separate switch (`chromium-no-gpu-sandbox`), documented as a security trade-off. The Hyprland sort fix is kept as a ready but unbuilt PKGBUILD (`hyprland-xavier-gpu`, not in `PKGS`): the shim is the recommended mechanism because a forked compositor package has to follow every Arch Linux ARM hyprland update. Kernel patch 0410 stays out of the kernel series (evidence and `phase3.sh k0410` remain in the research tree). The status of this ADR does not change.

## Consequences

* No change to the default boot, session, package pipeline or kernel until Phase 2 passes; promotion to the default session needs a new ADR revision and Main's decision.
* D06 stays BROKEN until proven; GL clients remain on llvmpipe (no egl-wayland in R36.5.2), so the gain is limited to compositor and shell rendering.
* Risk: Hyprland's own EGL device match against NVIDIA's `EGL_DRM_DEVICE_FILE_EXT` (report 33 §2.2) is untested and decides whether the session can start at all.

## Alternatives considered

* Patching Hyprland: unnecessary on the evidence read so far.
* New copy path in aquamarine: rejected, the existing mgpu blit already does GPU-then-CPU fallback.
* Replacing the system aquamarine: rejected (default session must keep working).

## Phase 2 outcome (2026-11-13, board)

* **The path is direct scanout, not render-then-copy.** The plane accepts NVIDIA's block-linear (kind 0xfe) modifiers (patch 0402 live), `kms_present direct` held 4K60 with 0 missed vblanks; the CPU copy costs 14 ms (1080p) / 30 ms (4K) per frame and the GPU cannot render into a dumb LINEAR buffer, so copy mode is only a fallback (`AQ_SCANOUT_COPY=off` is the session default; patches `0001`-`0004` stay, the copy code is kept as the fallback).
* **Hyprland needed no patch, but a workaround for an upstream 0.57.2 bug:** `initDRMFormats()` sorts modifiers with a non-strict-weak comparator and crashes with more than 16 modifiers (NVIDIA exposes 26). The session sets `HYPRLAND_EGL_NO_MODIFIERS=1` and `AQ_GBM_QUERY_MODIFIER=1`. NVIDIA's EGL device reports `card0` for the tegra display (`card1`), so both aquamarine and Hyprland take their GBM-platform fallback on `renderD128`; that makes `GBM_BACKENDS_PATH` session-global (point 3 above is weakened for GBM: EGL vendor dirs stay scoped).
* Measured: Hyprland CPU 13 % of one core at 4K60 with animation, 553 % under llvmpipe; clients are unchanged (llvmpipe). D09 is WORKS-WITH-CAVEAT, D06 stays BROKEN, D10 NOT-TESTED.

## Still missing for Accepted (2026-11-13 ~15:37Z)

* A longer soak in the GPU session (so far 150 s measured plus the user's viewing).
* A human judgement of the 4K60 picture (the live 4K60 minute, Hyprland 8 % of one core, was not watched).
* Keyboard and mouse input and the cursor plane in the GPU session (the cursor was "visible", software vs hardware not distinguished; no input device was plugged in).
* The first `systemctl restart sddm` after a GPU session sometimes ends with `sddm-helper exited with 1` (two times of about five; a second restart fixes it; one later first restart worked): cause not found, retry only.
* G3 outcome (report 33 §14 / FEATURES `D10`): GL clients on the GPU work with opt-in pieces (patched egl-wayland + egl-gbm, `modlimit` shim or Hyprland sort patch, Chromium with its GPU sandbox kept ON by the opt-in `libgpuc-fdbroker.so` preload shim, report 33 §16, or else `--disable-gpu-sandbox`); 0410/explicit sync gives nothing usable and stays out of the kernel series. Still missing: a soak with those pieces, 4K60 with GL clients, installing the 0.1.0-2 package (Chromium sandbox shim) and a soak with it, and on packaging the opt-in pieces.

Live state: the user chose to stay in the GPU session; the one-shot override `99-xavier-gpu-once.conf` is still in place (rollback `phase2.sh rollback`). This does not change the packaged default, which stays the software session; promotion to the default needs a new ADR revision.

## Packaged-default decision (2026-11-20)

Keep the packaged default as the software session; keep the GPU session opt-in. The existing board-specific SDDM override is unchanged.
The clean 12-hour GPU-session soak and a human assessment of the 4K60 picture remain open; the 2026-11-13 `g3pkg12h` run was stopped
after interference and did not complete ([report 31 §5e](../research/omarchy-port/31-soak-and-stability.md)).
This decision does not claim those gates passed or promote the session.
