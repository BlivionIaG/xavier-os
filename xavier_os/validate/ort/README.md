# ONNX Runtime with the CUDA execution provider on Xavier (sm_72)

Goal: run an ONNX model on the GV11B through ONNX Runtime's CUDA EP on the mainline `6.18.63-xavier3-gpu`
kernel, from source, because no usable wheel exists for this board. The build produces both the C/C++ library
and a CPython 3.14 wheel with the Python bindings.

## Why there is no usable wheel

| option | result |
|---|---|
| `onnxruntime-gpu` from PyPI, aarch64 | The newest aarch64 wheel is 1.32.0 and links `libcublasLt.so.13`; CUDA 13 dropped Volta (sm_70 V100 and sm_72 Xavier). 1.29.0 is the same: its CUDA provider needs `libcublasLt.so.13`. |
| `onnxruntime-gpu` 1.18/1.19 from jetson-containers | Built for Orin (sm_87) against CUDA 12.x; no sm_72 fatbin, and the old wheels are not reproducible from here. |
| source from GitHub | `github.com/microsoft/onnxruntime` returns 404 since 2026-11-17 (the repository was removed from GitHub; the same 404 is seen from the board and from the workstation). |

So the source comes from Software Heritage: `swh:1:dir:edc8b6174f009f9919aed0a3920624688325275d`
(the archived `v1.22.0` tag tree, 2026-11-23 visit). `build.sh` fetches that flat tarball, checks its
SHA-256, applies the patches, and builds.

## The patches

`patches/0001-eigen-archive-sha1.patch` moves the Eigen download hash in `cmake/deps.txt` to the value the
current gitlab.com tarball for commit `1d8b82b0` actually hashes to. The content is identical: the gitlab
tarball and the github mirror tarball for the same commit extract to identical trees (`diff -r` clean,
1891 files); only the zip envelope changed. Without the patch the configure step stops with
"Each download failed!".

`patches/0002-pybind11-3.patch` moves the pybind11 pin from 2.13.6 to v3.1.0. ONNX Runtime 1.22's pin stops at
CPython 3.13 and this board runs 3.14.9, so the Python extension cannot be built against it. The patch changes
only the header-only binding library; the C++ core is unchanged.

`patches/0003-cuda-int32-dequantize.patch` registers DequantizeLinear for int32 input (QDQ bias initializers)
at opsets 10-12/13-18/19-20/21, with a float-math kernel for the int32 -> half edge. Upstream registers
uint8/int8 only. Verified on the board (opset 10/13/19-21/axis, CUDA-only, exact).

`patches/0004-dynamic-quantize-linear-uint8-matmul-integer.patch` adds the DynamicQuantizeLinear kernel
(opset 11, float -> uint8) and uint8 MatMulInteger (u8s8/u8u8, through an int8 shift scratch); the int8xint8
path is unchanged. 82/82 bit-exact checks on the board; it also rewrites ReduceColSumOnMatrixB
(297.7 -> 45.3 us at 768x768).

`patches/0005-qlinear-matmul.patch` adds QLinearMatMul (opset 10-20, all 8 int8/uint8 T1/T2/T3 combinations):
shift -> row/col sums -> GemmInt8 -> requantize (round-half-to-even, zero point, clamp). Per-row `a` and per-column
`b` parameters work because the zero points are applied in the requantize kernel. 440/440 byte-exact vs the CPU EP
in CUDA-only sessions (108 direct, 332 through exact rewrites the CPU EP accepts); 64x768x768 is 1.8-2.2x the
CPU EP (u8u8u8 2319.8 -> 1133.2 us, 606.2 us with the inputs already on the GPU).

## Build

```bash
xavier_os/validate/ort/build.sh --prefix /opt/ort-1.22-cuda --jobs 4 --venv /var/tmp/ort-venv
```

What it does: fetch the SWH tarball, verify its SHA-256, extract, apply the five patches, run
`tools/ci_build/build.py --build_shared_lib --cuda_home /usr/local/cuda-12.6 --cudnn_home ... --enable_pybind
--build_wheel`, then install under the prefix: `libonnxruntime.so.1.22.0` (+ soname links),
`libonnxruntime_providers_cuda.so`, `libonnxruntime_providers_shared.so`, the C/C++ headers,
`bin/t_ort_cuda` and `bin/t_ort_model` built against the install, and the wheel in `wheels/`. With `--venv` it
also uninstalls any `onnxruntime`/`onnxruntime-gpu` from that venv and pip-installs the built wheel.

The CUDA host compiler is `/usr/bin/g++-12` (CUDA 12.6 refuses gcc 16); the system absl and re2 are excluded
from the CMake search so the bundled copies are used; `-lgcc` is appended to every C++ and CUDA link, because
Arch's g++-12 driver does not pull the outline-atomics helpers out of `libgcc.a` for the shared libraries
(without it the `libonnxruntime.so` link fails on `__aarch64_cas4_acq` and `libonnxruntime_providers_cuda.so`
loads with an undefined `__aarch64_swp4_sync`). Source tree default `/var/tmp/ort-src`, build directory
`/var/tmp/ort-build`; a source tree whose patches match is reused and the build directory is incremental
(`--clean` starts over). The install prefix must be writable by the invoking user: the script stops early with
the `install -d` command to run when it is not (the board's `/opt/ort-1.22-cuda` was chowned to `<USER>`).

Measured on the board: 6 h 35 min for the C-API-only build and 7 h 15 min for the wheel build (the pybind
switch changes compile definitions, so the core objects recompile), both at `-j4` in `MODE_15W_DESKTOP`
(the flash-attention and MoE templates dominate). The wheel is 184 MB and bundles the CUDA provider
(`libonnxruntime_providers_cuda.so` is 283 MB unpacked).

CUDA is a *shared* provider: `libonnxruntime_providers_cuda.so` is dlopen()ed when the provider is appended
and needs `libonnxruntime_providers_shared.so` beside it. `OrtApi::SessionOptionsAppendExecutionProvider` only
knows the EPs compiled into `libonnxruntime.so` itself (it rejects `CUDAExecutionProvider`); append CUDA through
`CreateCUDAProviderOptions` + `SessionOptionsAppendExecutionProvider_CUDA_V2`.

## Verify

```bash
xavier_os/validate/ort/verify.sh            # model when absent, C-API check, Python bindings check; exit 0 = PASS
```

`verify.sh` sets `LD_LIBRARY_PATH` to the install's `lib` and the CUDA 12.6 `lib64` (the binary carries an
rpath for the install only; `libcudnn.so.9`/`libcudart.so.12` still come from the CUDA environment), generates
`/var/tmp/ort-cuda-ep/ort-cuda-ep.onnx` when it is missing, and runs `t_ort_cuda`. When the venv interpreter
has this build's wheel (`onnxruntime 1.22.0`), it also runs `run_ort_cuda_ep.py`, which compares against a
NumPy reference.

Both checks create the session with `session.disable_cpu_ep_fallback=1`, so every node must be assigned to the
CUDA provider; a session that silently fell back to CPU would not be created. They print the provider list,
the CUDA-only session time, the CUDA device memory delta, and the max difference against the CPU EP/NumPy.

## Status

**PASS, 2026-11-24/25** (board, mainline L4 `6.18.63-xavier3-gpu`):
- C API: `GetAvailableProviders` lists `CUDAExecutionProvider CPUExecutionProvider`; the CUDA-only session
  (CPU fallback disabled) takes 207-261 MiB of device memory, init 283 ms, run 436 ms, and agrees with the
  CPU EP to 2.98e-08 over 4 values.
- Python bindings: `onnxruntime 1.22.0` from the wheel, providers `CUDAExecutionProvider
  CPUExecutionProvider`; CUDA session init 352 ms, run 412 ms; 9.07e-09 vs the NumPy reference and 1.49e-08
  vs the CPU EP. `verify.sh` exit 0.

Build and verification details: `docs/status/cuda.md` (ONNX Runtime row) and
`docs/research/omarchy-port/45-onnxruntime-cuda-source-20261124.txt`.

## Full-graph support

`verify.sh` proves the built-in graph. For an arbitrary model, freeze its dimensions and run it:

```bash
PY=/var/tmp/ort-venv/bin/python       # needs numpy, onnx, onnxruntime; sympy + coloredlogs for the tools
"$PY" xavier_os/validate/ort/freeze_shapes.py --model in.onnx --output out.onnx --check
"$PY" xavier_os/validate/ort/run_ort_model.py --model out.onnx
# or both through verify.sh (built-in C-API + bindings checks, then the model)
xavier_os/validate/ort/verify.sh --model out.onnx
# the same check through the C API, without Python
LD_LIBRARY_PATH=/opt/ort-1.22-cuda/lib:/usr/local/cuda-12.6/lib64 /opt/ort-1.22-cuda/bin/t_ort_model out.onnx [ITERS]
```

The Python helpers check their imports and stop with the venv hint if they are run with another interpreter;
`verify.sh` invokes them with `$PYTHON`. `freeze_shapes.py` also re-stamps the model to IR version 10 (ORT 1.22's
maximum) and refuses opset > 22 with the `onnx.version_converter` command to run.

`t_ort_model` (`t_ort_model.cpp`) creates a CPU-only and a CUDA-only session (`session.disable_cpu_ep_fallback=1`,
CUDA appended with `SessionOptionsAppendExecutionProvider_CUDA_V2`), feeds deterministic inputs (float: LCG in
[-1, 1); int8/uint8: LCG bytes; int32/int64/bool: zeros), and compares every float output (rtol = atol = 1e-3). It
rejects symbolic input dimensions and other input types, prints session init, first-run and median run times
(10 runs by default), and exits 1 when the CUDA-only session cannot be created (a node on the CPU EP) or the outputs
differ. Measured on the board (2026-11-25, two runs): squeezenet PASS, CPU 33.8/37.3 ms vs CUDA 7.4/5.9 ms
(4.6-6.4x), max abs 3.9e-07; TFBert frozen PASS, 8.2-9.8 vs 28.6-30.7 ms, 1.5e-08; coreml ResNet50 QDQ fixed FAIL
(exit 1) with "This session contains graph nodes that are assigned to the default CPU EP, but fallback to CPU EP has
been explicitly disabled by the user."

Measured on the board (2026-11-25, fresh provider): of the 807 `.onnx` files in the ORT source tree, 88 are invalid
fixtures; of the 719 valid models **639 (88.9%) load with every node on the CUDA EP**, and the other 80 load with
CPU nodes (2197 nodes). 56% are TFBertForQuestionAnswering's shape subgraph (1235 nodes); freezing its dynamic
batch to 1 takes it to **0 CPU nodes**. The rest: gpt2 shape (352), the 16-bit QDQ test models (uint16 DQ/QL), one
opset-8 uint8 DQ model (coreml ResNet50; the registration starts at opset 10), QuantizeLinear type gaps and
ai.onnx.ml ops. The int32-DQ patch plus the DynamicQuantizeLinear/uint8-MatMulInteger kernels flipped 30 models
from the earlier 609/110/2316 sweep; no MatMulInteger, DQL or int8/int32-DQ nodes remain on the CPU.

| model | nodes | CPU nodes | CPU | CUDA | speedup | max abs diff |
|---|---|---|---|---|---|---|
| squeezenet | 66 | 0 | 35.5 ms | 7.5 ms | 4.8x | 2.2e-07 |
| bart_tiny | 537 | 0 | 1244.8 ms | 133.1 ms | 9.4x | 1.95e-03 (rel 1.0e-07) |
| coreml ResNet50 QDQ | 237 | 56 | 511.4 ms | 275.2 ms | 1.86x | (string outputs) |
| TFBert-QA, batch 1, seq 7 | 3836 | 1235 | 11.1 ms | 34.7 ms | 0.32x | 1.5e-08 |
| TFBert-QA frozen to batch 1 | 3836 | 0 | 7.4 ms | 26.8 ms | 0.28x | 1.5e-08 |

The BERT row is launch-bound (7 tokens); full-graph placement and speed are different questions. With
`enable_cuda_graph=1` (a **provider** option, not a session config entry; fixed shapes, after 3 warm-ups) the
frozen TFBert run drops from 28.91 ms to 6.33 ms (1.36x the CPU EP), squeezenet from 7.5 to 3.9 ms (1.9x) and
bart_tiny 138.6 to 133.3 ms; `cudnn_conv_algo_search` and `cudnn_conv_use_max_workspace=0` changed nothing.

## Not done / limits

- **IR/opset ceiling**: IR <= 10 and opset <= 22 (ONNX 1.17). onnx 1.23.2 writes IR 14; set `model.ir_version = 10`
  (`freeze_shapes.py` does) and convert opset > 22 with `onnx.version_converter`. Newer ORT (1.23+) needs a new
  source snapshot and a rebuild.
- **Few fused int8 kernels**: QLinearMatMul (patch 0005) and MatMulInteger (patch 0004) run on CUDA now; QLinearConv,
  QAttention and QGemm still do not, so QDQ models that dequantize run float kernels with no int8 speedup. On sm_72
  the only fast cuDNN int8 path is engine 44 (NCHW_VECT_C x32, per-tensor scale, int8 output; the heuristics never
  return it and int8+int32 output is silently wrong), so a general QLinearConv is not worth it.
  int32-bias DequantizeLinear (patch 0003) is verified on the fixed install (opset 10/13/19-21/axis, CUDA-only,
  exact); the earlier failure was the stale capi provider that build.sh installed, now fixed.
- **Quantized kernel limits**: DynamicQuantizeLinear and uint8 MatMulInteger are in patch 0004 (82/82 bit-exact);
  QLinearMatMul is in patch 0005 (440/440 byte-exact, per-row/col params included; per-row parameters on 3-D
  inputs use one value per A row shared across the batch, opset 21+ is not registered).
  Per-column B / per-row A zero points are valid ONNX but the CUDA kernel rejects them at Run (scalar or 1D size 1
  only); `y_zero_point` is still read on the host, so DQL->MMI inserts a MemcpyToHost and a stream sync (CUDA
  graphs cannot span it).
- **TensorRT EP**: not built — no TensorRT is installed, TensorRT 10.4 cannot create a builder config on T194
  (CU11), and the working 8.5.2 is a CUDA 11.4 JetPack 5 build that does not match this CUDA 12.6 ORT.
- **Dynamic shapes** keep their shape subgraph on the CPU by design; freeze them for full-CUDA placement.
- **ai.onnx.ml ops** (TreeEnsemble*, ZipMap, LabelEncoder, ...) have no CUDA kernels upstream.
- The wheel is cp314 only; another interpreter needs a rebuild. onnxruntime-extensions and ORT Training are not built.
