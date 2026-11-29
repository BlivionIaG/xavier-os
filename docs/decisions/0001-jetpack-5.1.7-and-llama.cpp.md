# ADR 0001 — JetPack 5.1.7 + Ubuntu 20.04 + llama.cpp (CUDA backend) on bare metal

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

- **Status:** Accepted (pending board mid-upgrade — see note below)
- **Date:** 2026-08-03
- **Authors:** <USER> + Sisyphus
- **Supersedes:** none
- **Superseded by:** none

**Later vendor update:** [JetPack 5.1.8](https://developer.nvidia.com/embedded/jetpack-sdk-518) supports AGX Xavier and ships L4T R35.7 with the same compute stack as 5.1.7. References below to 5.1.7 as the latest release are historical, not current. The board remains on R35.6.5 firmware; this note does not authorize an upgrade.

---

## ⚠️ Status note (2026-08-03)

Board was userland-upgraded via `do-release-upgrade` (Ubuntu 18.04 → 20.04.6).
Kernel and L4T packages did NOT update.

Current observed state:

- Ubuntu userland: **20.04.6 LTS** (focal)
- Kernel: **4.9.140-tegra** (still L4T 32.3.1 / JetPack 4.3)
- L4T packages: `nvidia-l4t-core 32.3.1` + `nvidia-l4t-kernel 4.9.140-tegra-32.3.1` (still built against 18.04)
- `/etc/nv_tegra_release`: `R32, REVISION: 3.1, DATE: 2019-12-16`

This is a **non-standard hybrid state** — far more conservative than the
target end-state (JetPack 5.1.7 / L4T 35.6.5, kernel 5.10).

**To reach this ADR's target end-state requires a board re-flash** via
`l4t_initrd_flash.sh` against L4T R35.6.5 tarballs. The control machine
can drive the host-side of the flash, but the board itself must be put
into USB recovery mode (recovery button + reset) by a human and connected
via USB-C to the flashing host.

**No mutations to the board yet.** The Ansible stack must NOT apply
`power.yml` or `llm.yml` until the kernel shows `5.10` and L4T is at
`35.6.5`. Container pulls (`dustynv/llama_cpp:r35.4.1-cu126`) and pip wheels
(`jp/v51`) targeted at the ADR's end-state will mismatch the actual
installed L4T 32.3.1.

See:
- `state-snapshots/mid-upgrade-2026-08-03.txt` (mid-upgrade snapshot)
- `state-snapshots/post-apt-upgrade-2026-08-03.txt` (userland-upgraded, kernel still JP4.3)

**Flash preparation is now in place.** The host side is fully scripted:

- `scripts/flash/preflight_host.sh --strict` — checks qemu, bzip2, USB, disk
- `scripts/flash/get_bsp.sh` — fetches/accepts L4T R35.6.5 tarballs (manual download from developer.nvidia.com required; CDN redirects to 403 for unauthenticated clients)
- `scripts/flash/extract_bsp.sh` — extracts, runs `apply_binaries.sh`, creates `<USER>` user, sizes APP partition to 64 GiB
- `scripts/flash/flash_xavier.sh --nvme|--emmc` — wrapper around `l4t_initrd_flash.sh` with recovery-mode check
- `scripts/flash/verify_post_flash.sh` — checks kernel=5.10, L4T=35.6.5, rootfs on NVMe, writes state-snapshot

**The physical steps require a human:**

1. Power off the board.
2. Open the bottom plate, install an M.2 NVMe SSD.
3. Close, power on.
4. Verify NVMe visible via SSH (`lsblk`).
5. Power off again, hold recovery button while powering on (recovery mode).
6. USB-C to host.
7. Run `./scripts/flash/flash_xavier.sh --nvme` from the host.

Full step-by-step: `docs/setup/flash-playbook.md`.

**Why NVMe instead of eMMC for the rootfs:** the 32 GB eMMC is too tight for
LLM workloads (a 7B Q4_K_M model is ~5 GB; a 30B is ~25 GB; Docker layers +
builds + system exhaust the remaining headroom). The M.2 NVMe slot gives
fast storage + headroom. Bootloader (kernel + initrd) stays on eMMC.

---

## Context

The board at `<USER>@<BOARD_IP>` is a Jetson AGX Xavier (Volta, sm_72, 32 GB
shared LPDDR4). It currently runs JetPack 4.3 / L4T 32.3.1 / Ubuntu 18.04.6
(`/etc/nvjetpack` ≈ L4T 32.4) in `MODE_15W`. The goal is to make it a competitive
LLM inference node. See `state-snapshots/initial.txt` for the current state.

Three orthogonal decisions must be made:

1. **Operating-system / BSP**: which JetPack / L4T / Ubuntu combo to run.
2. **CUDA / TensorRT stack**: which versions, and which is the last with sm_72.
3. **LLM inference engine**: which software can actually run on sm_72.

### Facts (curated)

**A. JetPack 6.x dropped Xavier AGX.** NVIDIA confirmed on the developer forum:
*"No, there's no plan to support AGX Xavier by JetPack 6."*
[Forum thread](https://forums.developer.nvidia.com/t/excuse-me-when-will-jetpack-6-be-available-on-agx-xavier/275159).
L4T r36.x is Orin-only. **The last JetPack for Xavier AGX is 5.1.7 / L4T r35.6.5.**

**B. JetPack 5.1.7 is the latest and final JetPack 5.x.** Released July 2026.
Includes all security patches (PCN 214041). EOL Q3 2026; module availability
through July 2027. RidgeRun is offering extended kernel maintenance (CIP 5.10
→ 2031) for sustaining JP5.

**C. CUDA 12.x on sm_72 is broken at the TensorRT level.** CUDA 11.4 (bundled)
or 11.8 (in-place upgrade) is the safe line. CUDA 12.4/12.5 work for `deviceQuery`
but break TensorRT 8.6 with header changes (corupta, [jetson-containers-jp5](https://github.com/corupta/jetson-containers-jp5)).

**D. TensorRT 10.5 removed Volta entirely.** From [release notes](https://docs.nvidia.com/deeplearning/tensorrt/10.16.1/getting-started/release-notes-10/10.5.0.html).
**TensorRT 8.5.2 (bundled in JP5.1.7) is the last TensorRT with sm_72 kernels.**

**E. TensorRT-LLM does NOT support Xavier AGX.** The support matrix
[lists](https://nvidia.github.io/TensorRT-LLM/reference/support-matrix.html)
only "Blackwell, Grace Hopper, Hopper, Ada Lovelace, Ampere." The only Jetson
branch (`v0.12.0-jetson`) builds sm_87 kernels for Orin, not sm_72 for Xavier.
TensorRT Edge-LLM (the replacement) supports Orin and Thor only.

**F. vLLM does NOT support Xavier AGX.** It needs `cublasLT` + sm_80+ tensor
cores and uses NVML for CUDA detection (which doesn't work on Jetson,
[vllm#5640](https://github.com/vllm-project/vllm/issues/5640)). No aarch64
wheels exist; containers are x86_64 or Orin only.

**G. llama.cpp works on Xavier AGX.** It builds CUDA kernels for sm_72 when
`-DCMAKE_CUDA_ARCHITECTURES=72` is set. Without it, runtime JIT gives ~7-8 min
load times for 8 GB models. With it, expected ~8–12 tok/s on 7B Q4_K_M at MAXN.
[llama.cpp#4006](https://github.com/ggerganov/llama.cpp/issues/4006).

**H. MLContainer-LLM and exllamav2 work via dusty-nv containers.** FP8 is
not supported on Volta ([mlc-llm#3087](https://github.com/mlc-ai/mlc-llm/issues/3087)).
exllamav2 has no Jetson benchmarks but the CUDA kernels are sm_72 compatible.

**I. TGI is in maintenance mode and problematic on Jetson.**

### Options considered

| Decision | Option | Notes |
|---|---|---|
| OS | Ubuntu 18.04 (stay) | Rejected: too old, even JP4.6 L4T 32.7 is end-of-life. |
| OS | Ubuntu 22.04 rootfs | Rejected: no official L4T r36 rootfs for Xavier; community builds break GPU drivers. |
| OS | **Ubuntu 20.04 (JetPack 5.1.7)** | **Selected.** Officially supported, last JetPack for Xavier. |
| CUDA | CUDA 11.4 (bundled) | Selected for stability. |
| CUDA | CUDA 11.8 upgrade | Available as in-place upgrade; use if a specific feature needs it. |
| CUDA | CUDA 12.x | Rejected: TensorRT 8.x incompatible; community experience unstable. |
| TRT | TRT 8.5.2 (bundled) | Selected. |
| TRT | TRT 10.x | Rejected: sm_72 removed. |
| LLM engine | llama.cpp | **Selected** as primary. |
| LLM engine | Ollama | Wrapper over llama.cpp; used for UX. |
| LLM engine | MLC-LLM | Backup backend via dusty-nv container. |
| LLM engine | exllamav2 | Backup backend for EXL2/GPTQ. |
| LLM engine | TensorRT-LLM | Rejected: no sm_72 support. |
| LLM engine | vLLM | Rejected: no sm_72 support. |
| LLM engine | TGI | Rejected: maintenance mode. |
| Provisioning | `flash.sh` (L4T R35.6.5) | Selected for BSP. |
| Provisioning | SDK Manager | Rejected for repeatability; OK for one-off. |
| Provisioning | NixOS-jetson | Deferred — would require 4–8h first-time setup. |
| Provisioning | jetson-containers + bootstrap script | Selected for app layer. |
| Quantization | Q4_K_M (GGUF) | Selected as default. |
| Quantization | Q5_K_M | Acceptable when memory allows. |
| Quantization | Q3_K_M | Acceptable when memory tight. |
| Quantization | FP8 | Rejected: Volta has no FP8. |
| Quantization | FP16 | Rejected: 7B + KV won't fit on 32 GB. |

## Decision

Adopt the following stack for the Jetson AGX Xavier:

1. **JetPack 5.1.7 / L4T r35.6.5 / Ubuntu 20.04.** Last JetPack for Xavier. UEFI + OP-TEE boot chain. Kernel 5.10.
2. **CUDA 11.4.19 bundled.** No upgrade to 12.x.
3. **TensorRT 8.5.2 bundled.** No upgrade.
4. **Primary LLM engine: llama.cpp**, built with `-DCMAKE_CUDA_ARCHITECTURES=72`. Run via `dustynv/llama_cpp:r35.4.1` container on the JP5 host.
5. **UX layer: Ollama** (uses llama.cpp), via `dustynv/ollama:r35.4.1` container.
6. **Backup engines: MLC-LLM and exllamav2** via dusty-nv containers, kept available for experimentation.
7. **Provisioning:** `flash.sh` for BSP (with `l4t_initrd_flash.sh` to NVMe), then `scripts/post-install/bootstrap_llm.sh` for power mode + Docker + container pull.
8. **Default quantization: Q4_K_M** for 7B on 32 GB Xavier AGX. Q5_K_M when memory allows.

## Consequences

### Positive
- We are on the official, supported, tested path. Everything that "just works" on Jetson will work here.
- We get the latest security patches for JP5 (PCN 214041).
- We have a clear "what runs on sm_72" answer: llama.cpp, Ollama, MLC, exllamav2.
- Container-based LLM stack gives 5/5 reproducibility for app layer.
- We can re-flash with `flash.sh` reproducibly from a pinned tarball URL.

### Negative
- We are at the end of the JP5 line. After Q3 2026, no more official NVIDIA security patches. We are dependent on RidgeRun's extended kernel for ongoing things.
- We are capped at CUDA 11.4 / TRT 8.5.2. No new CUDA features, no FP8.
- We cannot use TensorRT-LLM, vLLM, or TGI. Any future LLM-tooling that depends on these is closed to us.
- llama.cpp performance is ~3.5× slower than AGX Orin (per [llama.cpp scoreboard](https://github.com/ggml-org/llama.cpp/discussions/15013)). For 7B Q4_K_M we expect ~8–12 tok/s generation.
- 32 GB shared memory limits us to 7B–13B Q4_K_M comfortably; 30B+ is out of reach.

### Neutral
- EOL in 2027 means we should plan for retire-and-replace (DGX Spark, Orin, or later) rather than indefinite support.
- Any "GPU-accelerated" LLM training is out of scope on this hardware.

## Rollout plan

1. **Phase 1 (DONE):** document initial state — `state-snapshots/initial.txt`.
2. **Phase 2 (DONE):** document mid-upgrade hybrid state — `state-snapshots/mid-upgrade-2026-08-03.txt`.
3. **Phase 3 (IN PROGRESS):** wait for user to complete the JetPack 5.1.7 flash (kernel 5.10, L4T 35.6.5).
4. **Phase 4:** post-flash snapshot; verify nvpmodel, jetson_clocks, swap, etc.
5. **Phase 5:** run `ansible-playbook ansible/playbooks/power.yml` for MAXN + clocks + memory tweaks.
6. **Phase 6:** run `ansible-playbook ansible/playbooks/llm.yml` for Docker + llama.cpp.
7. **Phase 7:** benchmark 7B Q4_K_M with llama.cpp. Capture in `docs/llm/benchmarks.md`.
8. **Phase 8:** if Ollama is the preferred UX, document the migration in `docs/llm/ollama-setup.md`.

## References

All inlined in [`docs/research/os-cuda.md`](../research/os-cuda.md),
[`docs/research/llm-inference.md`](../research/llm-inference.md),
[`docs/research/hacks.md`](../research/hacks.md),
[`docs/research/reproducible.md`](../research/reproducible.md).
