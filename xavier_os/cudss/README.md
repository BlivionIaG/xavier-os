# cudss — a cuDSS-compatible sparse direct solver for AGX Xavier (`sm_72`)

NVIDIA's cuDSS has no Xavier kernels: the aarch64 wheels install, but every kernel launch returns
`CUDA_ERROR_NO_KERNEL_IMAGE_FOR_DEVICE` (report 37). This directory provides an **independent implementation of
the cuDSS 0.5 public interface** (our own header, not NVIDIA's) so a program written against cuDSS can be
relinked and run on the board.

* Decision and scope: [`docs/decisions/0023-cudss-compatible-shim.md`](../../docs/decisions/0023-cudss-compatible-shim.md)
* API inventory of the vendor surface: [`docs/research/omarchy-port/40-cudss-api-inventory-20261123.txt`](../../docs/research/omarchy-port/40-cudss-api-inventory-20261123.txt)
* First results (vendor sample + ABI test): [`docs/research/omarchy-port/41-cudss-compat-first-sample-20261124.txt`](../../docs/research/omarchy-port/41-cudss-compat-first-sample-20261124.txt)

## Build and test

On the board, with CUDA 12.6 and `g++-12`:

```sh
cd xavier_os/cudss
CUDA_HOME=/usr/local/cuda-12.6 ./build.sh          # builds build/libcudss.so.0, runs tests/t_cudss_abi
CUDA_HOME=/usr/local/cuda-12.6 ./build.sh --no-test
```

The script compiles the backend (`scripts/llm/xavier_sparse`, `sm_72` only), the shim (`src/cudss.cpp`) and the
test into `build/`; nothing is installed. To use the library in another program:

```sh
nvcc -std=c++17 -x cu -gencode arch=compute_72,code=sm_72 --cudart shared -ccbin /usr/bin/g++-12 \
  -I xavier_os/cudss/include my_program.cpp -o my_program \
  -L xavier_os/cudss/build -lcudss -Xlinker -rpath -Xlinker "$PWD/xavier_os/cudss/build"
```

## What works (phase 1)

| Request | Behaviour |
|---|---|
| `CUDSS_MTYPE_SPD`, CSR, f32/f64, int32 or int64 (narrowed after a range check), base 0 | Cholesky via the `sm_72` backend |
| `CUDSS_MTYPE_SYMMETRIC`, same storage | unpivoted LDLᵀ (SPD, negative definite, quasi-definite), inertia available |
| `CUDSS_MTYPE_GENERAL`, CSR, f32/f64, int32/int64, FULL view | LU via cuSOLVER's host sparse LU (`cusolverSp*csrlsvluHost`, singularity reported), solved per right-hand side; there is no factor reuse between solves yet |
| `CUDSS_MVIEW_UPPER` / `_LOWER` | expanded to the full symmetric pattern (SPD/SYMMETRIC only) |
| phases | `ANALYSIS`, `FACTORIZATION`, `REFACTORIZATION`, `SOLVE`, and their bitwise combinations |
| config | all 17 `CUDSS_CONFIG_*` parameters are stored and read back; reordering selects nested dissection or natural |
| data | `LU_NNZ`, `NPIVOTS`, `INERTIA`, `PERM_REORDER_ROW/COL`, `DIAG`, `MEMORY_ESTIMATES`, `USER_PERM` input |
| validation | NVIDIA's own 0.5 sample prints the expected solution; `tests/t_cudss_abi.cpp` (33 checks) passes |

## What is rejected (`CUDSS_STATUS_NOT_SUPPORTED`)

Hermitian/HPD matrices, complex values, batches, hybrid memory modes, matching, distributed communicators, and
the single triangular solve phases (`SOLVE_FWD/DIAG/BWD`).

## Caveats

Device CSR values and dense right-hand sides are copied to the host for the backend and results are copied back
(correct, not performance-competitive). Reports must state which backend served a call; no performance claim is
made. The vendor wheels are used only as a compatibility oracle and are never redistributed.
