# Xavier attention: native C ABI vs forced PyTorch EFFICIENT_ATTENTION (comparison harness)

**Status: written without a board and never run.** Nothing here is a measurement, a compatibility claim or a performance claim until
`compare_attention.py` has run on the Xavier and its output has been read. Both the tool and this document were produced without
building, running or touching the GPU. Assumptions that could not be checked off-board are listed at the end.

## Files

| file | role |
| --- | --- |
| `compare_build_lib.sh` | builds `libxavier_flash.so` from the existing `forward.cu` + `backward.cu` (sm_72, shared CUDA runtime) |
| `compare_attention.py` | loads that library into a PyTorch process and compares it with forced `EFFICIENT_ATTENTION` on identical tensors |
| `compare_README.md` | this file |

No existing file is modified. The native sources are compiled with the flags of `build_and_test.sh`, the only additions being
`-Xcompiler -fPIC -shared`, so the code is the one its self-test validates (`build_and_test.sh` must still be what proves the kernels;
this harness is not a replacement for it).

## What is compared

Same process, same device, same current CUDA stream, same FP16 tensors `Q,K,V,dO` (contiguous `[B,H,S,D]`, seeded CPU generator,
uploaded once). Three paths:

| path | what runs |
| --- | --- |
| `xavier_c_abi` | `xavier_fa_forward` / `xavier_fa_backward` through `ctypes` with the **data pointers of the same tensors** and the handle of `torch.cuda.current_stream()` |
| `torch_sdpa_efficient` | `F.scaled_dot_product_attention` inside `sdpa_kernel([EFFICIENT_ATTENTION])` (flash, cuDNN, math disabled; forced backend raises rather than falling back); inputs require grad so the logsumexp is computed as in the C ABI; backward = `torch.autograd.grad(..., retain_graph=True)` |
| `torch_aten_efficient_op` | `aten._scaled_dot_product_efficient_attention` and `..._backward` called directly (the ops SDPA dispatches to); separates dispatcher/autograd cost from kernel cost. Drop with `--torch-paths sdpa` |

Shapes: noncausal (Sq may differ from Sk) and **square** causal only. For `Sq == Sk` PyTorch's top-left `is_causal` and the ABI's
bottom-right rule select the same keys, so no mask translation is involved. FP16 only, `D % 8 == 0` (required by the forced PyTorch
backend), `D <= 256`, no dropout, no mask tensor, no GQA. Default cases: `B=1,H=8` with `S=1024` and `S=2048` (`D=64`), `Sq=512,Sk=2048`
(noncausal only), and `S=1024,D=128`, noncausal and causal (7 cases). `--quick` replaces them with `B=1,H=4,S=256,D=64`, noncausal and
causal, and caps rounds at 3. Add your own with `--case B,H,Sq,Sk,D,noncausal|causal` (repeatable, replaces the defaults).

## Step 1 - build the shared library

On the Xavier, under the R36 userland, with the CUDA 12.6 environment wrapper (compile/link only; no GPU, no build lock):

```bash
bash scripts/llm/xavier_flash/compare_build_lib.sh --out /var/tmp/xavier-flash-compare      # XAVIER_FLASH_CCACHE=1 to use the isolated ccache
```

It prints source hashes, builds, then **verifies** the result: `xavier_fa_forward` and `xavier_fa_backward` exported, `libcudart.so.12`
listed as a dynamic dependency, `sm_72` device code present. It writes `libxavier_flash.so` and `libxavier_flash.so.build.txt` (source and
library SHA-256, nvcc version) and refuses to overwrite either. Manual equivalent:

```bash
cd scripts/llm/xavier_flash
for s in forward backward; do
  xavier-cuda-12.6-env nvcc --cudart shared -std=c++17 -O2 -gencode=arch=compute_72,code=sm_72 -Xcompiler -fPIC -I. -c $s.cu -o /tmp/$s.o
done
xavier-cuda-12.6-env nvcc --cudart shared -shared -gencode=arch=compute_72,code=sm_72 -Xlinker -soname=libxavier_flash.so \
  /tmp/forward.o /tmp/backward.o -o libxavier_flash.so
```

`--cudart shared` is mandatory: it links the library against `libcudart.so.12` so it uses the runtime torch already loaded. The default
(`--cudart static`) would embed a second runtime instance in the process.

## Step 2 - how the library is linked into the comparison

There is no link step against Python or torch. `compare_attention.py` `dlopen`s the absolute path given by `--lib` through
`ctypes.CDLL(..., RTLD_LOCAL)` (no search path, no fallback location) and binds the two C functions of `xavier_flash.h`
(`xavier_fa_forward`, `xavier_fa_backward`; pointers, `int` sizes, `float` scale, `int` causal, `cudaStream_t`). Before any launch it
checks, and refuses to run otherwise (exit 2):

1. the file is a 64-bit little-endian AArch64 ELF whose `DT_NEEDED` contains `libcudart.so.<torch CUDA major>` (parsed from the section
   headers, no external tools);
2. the process maps exactly one `libcudart.so.*` file, and loading the library did not add another;
3. both symbols resolve.

`--allow-multiple-cudart` downgrades 1-2 to a recorded note (for a deliberately static library); it is never implied.
A C/C++ host program would link the same file with `-L DIR -lxavier_flash -Wl,-rpath,DIR` against the shared `libcudart`; the harness does not need that.
The runtime must resolve to torch's `libcudart.so.12`, i.e. run inside `xavier-cuda-12.6-env`.

## Step 3 - run

Prerequisites: the CUDA 12.6 sm_72 PyTorch wheel extracted or installed somewhere (its root, the directory containing `torch/`, is
`--torch-root`; the tool fails if `torch` is imported from anywhere else, so the original/archived build cannot be hit by accident), no
PyTorch source build or archive holding the lock, `XAVIER_FA` unset or `0` (if the xavier PyTorch patch is compiled in, the tool refuses an enabled
integration so that the baseline is stock).

```bash
PY=/path/to/build-venv/bin/python           # interpreter used by validate_pytorch_cuda126_board.sh
TORCH_ROOT=/path/to/extracted-wheel         # directory that contains torch/
LIB=/var/tmp/xavier-flash-compare/libxavier_flash.so
S=scripts/llm/xavier_flash/compare_attention.py

# 1. gates only: correctness, backend selection, accounting; no timing
PYTHONPATH="$TORCH_ROOT" timeout --kill-after=10 900 xavier-cuda-12.6-env "$PY" $S --torch-root "$TORCH_ROOT" --lib "$LIB" --quick --check-only
# 2. kernel evidence: which kernels ran, per path, plus smoke-level timing
PYTHONPATH="$TORCH_ROOT" timeout --kill-after=10 900 xavier-cuda-12.6-env "$PY" $S --torch-root "$TORCH_ROOT" --lib "$LIB" --quick --kernel-profile
# 3. full default list, report saved (the JSON path must not exist)
PYTHONPATH="$TORCH_ROOT" timeout --kill-after=10 900 xavier-cuda-12.6-env "$PY" $S --torch-root "$TORCH_ROOT" --lib "$LIB" \
  --kernel-profile --json /var/tmp/xavier-flash-compare/run-$(date -u +%Y%m%dT%H%M%SZ).json
```

Other options: `--stream default` (use the device default stream instead of a new non-default one), `--seed`, `--device`, `--rounds`,
`--target-ms`, `--max-iters`, `--per-call-iters`, `--host-iters`, `--warmup`, `--profile-iters`, `--tol-out/--tol-lse/--tol-grad-rel`,
`--max-working-set-mib` (default 1024; per-case estimate including the float64 reference), `--deadline-sec` (default 900), `--wait`
(wait for the build lock), `--lock`. `--help` lists all. Exit status: `0` every gate passed, `1` a check failed / a path raised /
a safety limit stopped the run, `2` an environment or argument gate failed (nothing measured).

## What every case does

1. **Backend gate**: under the forced context `torch._fused_sdp_choice` must return `EFFICIENT_ATTENTION`; `flash`, `cudnn`, `math` flags are
   verified disabled. If the optional xavier PyTorch integration (`torch.ops.xavier_flash`) is present it must be disabled and its
   `selected` counters must not move during the run.
2. **Reference**: independent per-head float64 attention with autograd on the exact FP16 inputs, scale `1/sqrt(D)` rounded to FP32 and
   used identically by all paths.
3. **Correctness gates** (a failing case is *not timed*, the run continues and exits 1): every path's `O,dQ,dK,dV` must be finite,
   correctly shaped and within tolerance of the reference; xavier LSE within tolerance of the reference logsumexp; PyTorch SDPA forward
   must equal the aten op bitwise; xavier outputs are NaN-filled beforehand so unwritten elements fail; all pointers handed to the ABI
   are 16-byte aligned (so its vectorised path is taken); inputs are compared bitwise with a copy after all paths ran.
   Tolerances (`O` abs `8e-3`, LSE abs `5e-3`, grads `2.5e-2 * max(1, max|ref|)`) are acceptance thresholds copied from
   `pytorch/test_pytorch_integration.py`, not measured claims. Errors of every path and `xavier` vs `torch_sdpa` are printed.
4. **Timing** (skipped by `--check-only`): per phase (`forward`, `backward`) and path, warmup, per-path iteration calibration to
   `--target-ms`, then `--rounds` rounds in which the paths are interleaved with rotating order (thermal/DVFS drift hits all paths alike).
5. **Kernel profile** (`--kernel-profile`): `torch.profiler` (CUPTI) per path; fails if no CUDA activity was captured, if the xavier path
   launched anything but `xavier_fa_*` kernels, or if a PyTorch path launched an `xavier_fa_*` kernel or no `fmha_cutlass*` kernel.

## Reading the numbers (accounting)

| column | meaning | includes | excludes |
| --- | --- | --- | --- |
| `gpu_batched_ms` | CUDA events on the shared stream around `N` back-to-back calls, divided by `N` | GPU kernels, extra kernels/memsets of the path, allocator-induced stream work, **launch gaps when the host is slower than the GPU** | host time that overlaps GPU work |
| `gpu_per_call_ms` | one event pair around each single call (median / p90 over all samples) | same, per call, plus GPU idle between the first event and the first kernel | - |
| `host_submit_us` | wall time of one call **without synchronising** | Python, ctypes or dispatcher/autograd, submission, releasing returned objects | GPU execution (unless the launch queue is full) |
| `device_ms` | sum of CUDA kernel/memset/memcpy durations per call from the profiler | only GPU-side durations | gaps, host time |

Floors printed with each case (host, median): an empty Python call, and the C ABI with `batch=0` (argument validation and the `ctypes`
crossing, no launch), forward and backward. They bound what the `xavier_c_abi` host time contains besides submission.
`event time - device_ms` per path is the stream time not covered by profiled kernels (gaps/extra work); it is not computed for you.

Differences that exist **by construction** and are not removed:

- `xavier_c_abi` writes into preallocated outputs; the PyTorch paths allocate outputs (and, in backward, gradients and possibly workspace) from the
  caching allocator on every call. After warmup this is host work only, but any zero-fill/convert kernels it triggers appear in `device_ms` and in `gpu_batched_ms`.
- The xavier backward calls `cudaGetDevice`, `cudaDeviceGetAttribute` (and `cudaFuncSetAttribute` for large shared memory) on every call and
  launches two kernels (dK/dV, then dQ); the forward launches one kernel.
- `torch_sdpa_efficient` forward records an autograd graph (inputs require grad, needed for the logsumexp); its backward runs on the autograd
  engine thread. `torch_aten_efficient_op` has neither.
- PyTorch outputs are views of `[B,S,H,D]` storage while the ABI writes `[B,H,S,D]`; layout differences are not converted or timed.
- Ratios printed (`xavier / torch`, `< 1` means the xavier call took less time in that measurement) describe that single run on that board
  state only. Clocks, governors and power modes are neither changed nor assumed; GPU devfreq nodes are read and printed when the platform exposes them.

## Safety and locking

Mirrors `build_and_test.sh`: the PyTorch build lock `/var/tmp/xavier-cuda126-stage/.pytorch-source-build.lock` is taken exclusively before
any GPU use (refuses if missing, a symlink or held; `--wait` waits), thermal zones must read `0 < T < 70 C` and RAM use `< 92%` to start,
and the run stops at `T >= 75 C`, RAM `>= 92%`, unreadable sensors or `--deadline-sec`. Sensors are checked before every timing chunk and
every reference head, not continuously, so a single very long kernel cannot be interrupted; use the `timeout` shown above. No system state
is changed; `--json` refuses to overwrite.

## Unverified assumptions (no compiler, torch build or board was available)

The harness was written against the PyTorch sources at commit `5c4886908584029761b579af026dcfb627c84070` (op schemas
`_scaled_dot_product_efficient_attention[_backward]`, SDPA dispatch, `sdpa_kernel`, `torch._fused_sdp_choice`), but none of it has been executed.
Expect to fix: passing `None` for the non-optional `attn_bias` argument of the aten backward op (use `--torch-paths sdpa` to drop that tier
explicitly), the `fmha_cutlass` kernel-name substring used by the profile gate, CUPTI availability on the board for `--kernel-profile`,
and `ctypes`/`cudart` identity assumptions (a torch build that links CUDA statically would trip the single-runtime gate).
Whether the PyTorch memory-efficient backward is bitwise deterministic is not assumed anywhere (only forward SDPA == aten is gated).
Fully masked rows cannot occur (square causal has the diagonal), so the `-inf` LSE contract is not exercised here.
