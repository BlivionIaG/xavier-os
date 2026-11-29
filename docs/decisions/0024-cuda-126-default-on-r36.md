# ADR 0024 — CUDA 12.6 as the default toolkit on R36 boots

Status: Accepted (2026-11-26)
Owners: CUDA 12.6 track
Related: ADR 0018 (native 12.6 side by side), `docs/projects/cuda126-full-support.md` (G1/D1),
`docs/status/cuda.md`, `docs/status/cuda126-validation-queue.md`, report 37.

## Context

ADR 0018 installed CUDA 12.6.85 natively next to the established 12.2.140 environment and kept 12.2 as
the default on every boot. The 12.6 environment is now validated well enough to change that default on
the R36 userland:

- acceptance replay 2026-11-26: `cuda-extended` 27 pass / 0 fail / 1 warn / 3 skip; `cuda-portability`
  INCOMPLETE only on the known VMM partial-map skip and the unprivileged `ncu` check; ORT and OpenCV PASS
  ([evidence](../research/omarchy-port/30-evidence/cuda126-acceptance-20261126.txt));
- ONNX Runtime 1.22.0 runs 639/719 valid models fully on CUDA; OpenCV 4.11.0 with cuDNN passes its dnn
  checks; PyTorch (private wheel) passes conv/SDPA/gradient and NCCL same-GPU checks; NCCL 2.30.7 passes a
  7/7 two-rank quick matrix; GDS runs on the 64 KiB L5 kernel; DLA runs on the experimental L4-dla label;
  the cuDSS-compatible shim passes NVIDIA's 0.5 sample (ADR 0023);
- llama.cpp `b12282` (`aa75ff323`) built against 12.6: pp512 149.53 ± 0.48 / tg128 8.72 ± 0.06, i.e.
  100.2 % / 100.5 % of the suite's L4 baseline 149.25 / 8.68 (gate >= 95 %);
- the remaining gaps are named limits, not untested claims: managed-memory hints (platform), VMM partial
  mapping (driver), TensorRT 10.x (vendor), native GDS on the default 4 KiB L4 kernel (page size), nvJPEG
  hardware backend (mainline), and cuDSS coverage beyond the first release.

The blockers to a default flip are therefore not correctness gaps in the 12.6 stack but the consequences
of changing the default for every consumer: llama.cpp, the Docker images, the validation scripts and the
`xavier-cuda-env` helper. The 12.2 environment must remain installable and selectable on the same rootfs,
because the stock 5.10 `primary` boot cannot run 12.6 (its R35 driver reports CUDA 11.4 / 12.2-compat only).

## Decision

1. **R36 boots (`*-gpu` kernels, the L4 default) use CUDA 12.6.85 as the default toolkit.** The login
   profile, `/usr/local/cuda` and `xavier-cuda-env` resolve to `/usr/local/cuda-12.6` on an R36 boot.
2. **R35 boots (stock 5.10.216-tegra `primary`) keep CUDA 12.2.140 as the default.** The selector writes
   the decision to `/run/xavier/userland`; the profile and the helper read it.
3. **CUDA 12.2 stays installed and selectable.** `xavier-cuda-env --cuda 12.2` (and `cuda-12.2-env`)
   remain the explicit escape hatch on R36; the 12.2 package keeps its files and its own helper.
4. **The flip is a packaging change, not a manual board edit.** `cuda-toolkit-12-6` ships
   `xavier-cuda-12.6-env`; `xavier-userland-select` owns the `/usr/local/cuda` symlink,
   `/etc/profile.d/xavier-userland.sh` and the `xavier-cuda-env` dispatcher. The 12.2 profile scripts
   stay installed and keep the R35 environment; on an R36 boot the profile overrides their
   `CUDA_HOME`/`PATH`/`LD_LIBRARY_PATH` and strips the 12.2 compat/lib64 entries. The 12.2 scripts are
   not edited, so the 12.2 package stays byte-identical. `build_rootfs.sh` and the `Makefile` package
   lists include 12.6 and the host headers.
5. **Validation gate.** The ADR was marked Accepted after: the board ran the 12.6 acceptance set and the
   `cuda-default` check (`check_default.sh`: helper, `LD_LIBRARY_PATH`, `/usr/local/cuda`, `nvcc --version`
   resolve to 12.6 on L4, and `--cuda 12.2` stays 12.2), and a llama.cpp build/benchmark against 12.6 was
   recorded (149.53 / 8.72). Evidence: `docs/research/omarchy-port/30-evidence/cuda126-default-flip-20261126.txt`.
   The 12.2 default remains recoverable by reinstalling the 12.2 package set or by `xavier-cuda-env --cuda 12.2`.

## Consequences

- **Consumers change.** llama.cpp, PyTorch and container builds that used the default 12.2 toolkit now
  compile and link against 12.6 on L4. The CUDA 12.6 headers are newer; the 12.2 environment remains for
  binaries that need it. The Docker images keep their own toolkit; only host builds change.
- **Xavier is not an NVIDIA-supported CUDA 12.x Jetson target.** The flip is first-party work. The
  named limits above remain; the ADR does not claim full CUDA 12.6 coverage.
- **PyTorch reproducibility (G2) is still partial.** The flip does not fix the missing controlled pair;
  the private wheel remains the only 12.6 PyTorch artifact and stays non-redistributable.
- **Rollback is a package operation.** Downgrading `cuda-toolkit-12-6` / restoring the 12.2 profile is
  enough; no boot-chain or kernel change is involved. The 12.2 package set stays in the local repo.
- **The selector must stay idempotent.** `xavier-userland-select apply` runs on every boot; it must not
  rewrite `/usr/local/cuda` when the target is already correct and must keep working when 12.6 is absent
  (R35-only installs).
