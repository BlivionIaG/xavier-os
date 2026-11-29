# ADR 0023 — cuDSS-compatible sparse direct solver shim on `sm_72`

Status: Accepted (2026-11-24; implementation started immediately, phase 1 built and validated)
Owners: CudaExtended / spare-solver track
Related: `docs/status/cuda126-validation-queue.md` §1, `scripts/llm/xavier_sparse/`, report 37 §…

## Context

cuDSS is NVIDIA's sparse direct solver (LU, LDLᵀ, Cholesky) for CUDA. On this board it cannot be used:

- the PyPI aarch64 wheels 0.4.0.2 and 0.5.0.16 install, but every kernel launch in the version-matched
  sample fails with `CUDA_ERROR_NO_KERNEL_IMAGE_FOR_DEVICE` (58 launches, [evidence](../../docs/research/omarchy-port/37-cuda-126-native.md));
- the Jetson `cuda-cudss` packages carry Orin/Thor images only;
- NVIDIA's platform list does not include Xavier;
- the library is closed source (EULA-only binaries; `libcudss.so.0` is 63 MB of SASS plus two communication
  layers), so nothing can be recompiled for `sm_72`.

A first-party solver already exists in this repository: `scripts/llm/xavier_sparse/` implements `sm_72` SPD
Cholesky and unpivoted symmetric-indefinite LDLᵀ (FP32/FP64, both orderings, refactorization, multiple RHS,
independent residual checks; 3,798 checks / 0 failures; memcheck, initcheck, synccheck and racecheck clean).

The public cuDSS surface is small: header `cudss.h` (282 lines) declares **31 functions**, 16 typedefs and 70
enum constants ([inventory](../research/omarchy-port/40-cudss-api-inventory-20261123.txt)); the difficulty is
the numerics and performance, not the ABI.

## Decision

Implement a **cuDSS-compatible library** (working name `libcudss` compat shim, `<cudss.h>` written by us, not
copied) that provides the same 31 entry points and semantics for single-process, single-GPU use, backed by:

1. our existing sparse core (Cholesky SPD, unpivoted LDLᵀ) for `CUDSS_MTYPE_SPD` / `CUDSS_MTYPE_SYM`;
2. cuSOLVER's `cusolverRf` (LU with partial pivoting, RCM/SYMAMD ordering, refactorization) for
   `CUDSS_MTYPE_GENERAL`;
3. `cusolverSp{C,D,S,Z}csrlsvchol` as an independent cross-check for the SPD path.

Scope of the first supported release (phase 1):

- matrix storage: CSR (general/symmetric/SPD), dense RHS, f64 and f32; complex (`c32/c64`) declared but
  rejected with `CUDSS_STATUS_NOT_SUPPORTED` and a clear message;
- phases: `ANALYSIS`, `FACTORIZATION`, `SOLVE`, `REFACTORIZATION`, configuration of reordering and pivoting
  thresholds; `A/B` reuse across solves; `cudssDataGet/Set` for the factor and pivoting data;
- streams (`cudssSetStream`), device selection, user device-memory handler hooks (`cudssSetDeviceMemHandler`)
  as no-op pass-throughs with explicit documentation;
- batch CSR/dense: implemented by looping; error semantics preserved;
- the distributed (`cudss_distributed_interface.h`) and threading-layer entry points exist, but the distributed
  path is validated only single-rank / same-GPU multi-rank through the existing NCCL harness, and the threading
  layer is pass-through.

**Out of scope** (declared `NOT_SUPPORTED`): multi-node/distributed factorization, out-of-core/hybrid memory
modes beyond host+device allocation, mixed-precision (FP16/BF16) factorizations, and performance parity with the
vendor library.

Validation gates:

1. NVIDIA's own cuDSS 0.5 sample (`NVIDIA/CUDALibrarySamples` at `b16f701d`, already on the board) compiles
   against our header and links against our library, and prints the same solution as its CPU expectation;
2. the existing `xavier_sparse` suite is re-run through the shim API (not the internal core) and stays at 0
   failures;
3. an error-code matrix: invalid matrix type, non-SPD input, wrong phase order, null pointers, insufficient
   workspace — each must return the cuDSS status a consumer tests for;
4. memory lifecycle: 30 create/factor/solve/destroy cycles leave device memory flat, checked with CmaFree and
   `cudaMemGetInfo`.

## Outcome so far (2026-11-24)

Phase 1 is built and validated in `xavier_os/cudss/` (our header, `src/cudss.cpp`, `tests/t_cudss_abi.cpp`,
`build.sh`): `libcudss.so.0` with sm_72 SASS only and all 31 entry points, backed by the existing
`sm_72` Cholesky/LDLᵀ core. NVIDIA's own cuDSS 0.5 sample, compiled against our header, prints the expected
solution (`Example PASSED`) where the vendor library produced zeros on this board; our 27-check ABI test passes
(SPD and symmetric paths, refactorization, data queries, inertia, error codes). Supported today: real CSR
f32/f64, int32, FULL and one-triangle views, SPD/SYMMETRIC, all phases and combinations, config/data access.
Rejected with `NOT_SUPPORTED`: general/Hermitian/complex, 64-bit indices, batches, hybrid memory, matching,
distributed. Evidence: `docs/research/omarchy-port/41-cudss-compat-first-sample-20261124.txt`.

The general (unsymmetric) path followed the same day using cuSOLVER's host sparse LU
(`cusolverSp*csrlsvluHost`, singularity reported), with the 30-check ABI test covering an unsymmetric system.
Next phases: a factor-reusing LU (`cusolverRf`), complex and 64-bit indices, batches, then the distributed
interface on the same-GPU NCCL harness.

## Consequences

- A consumer written against cuDSS (its public header) can run on an AGX Xavier with only a link/`LD_LIBRARY_PATH`
  change, which is what the board is otherwise missing; models/scripts that need cuDSS stop being a hard blocker.
- It is **our** implementation: results are validated against independent references, not NVIDIA's library, on
  this board only.
- Realistically multi-week: phase 1 (SPD + general LU + CSR/dense + refactorization + sample compatibility) is
  the first deliverable; pivoted symmetric-indefinite, complex, batches and the distributed interface follow.
- Performance will not match vendor cuDSS; every report must state which backend served a call.
- Licensing: the shim is an independent implementation of a documented API (Apache-2.0 in this tree, private
  first); NVIDIA's headers and binaries are never redistributed, and the vendor wheel stays a local, unshipped
  artefact used only as the compatibility oracle.
- If NVIDIA ever ships Xavier images, this shim becomes optional rather than required.
