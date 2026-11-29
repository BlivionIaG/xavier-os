# CUDA extended test suite (`CUDX-01..27`)

A replayable check list for **CUDA on the Xavier** and for the things that must keep working next to it. It complements
`xavier_os/validate` (`xavier-validate`, ids `GPU-03..06`: deviceQuery, vector add, one SGEMM, llama-bench) with further
checks. Status of every CUDA library/feature: `docs/status/cuda.md`; all features: `docs/status/FEATURES.md`.

Requested by the user on 2026-11-12: "build proper tests we can replay to validate cuda and other features".

## Public interface (stable: callers such as `run_on_board.sh` and the Makefile may rely on it)

```
xavier_os/validate/cuda-extended/run.sh [options]          # one entry point, run it ON the board as a normal user
```

| Option | Meaning |
|---|---|
| `--profile auto\|primary\|rescue\|mainline-l3\|mainline-l4` | boot entry; `auto` (default) detects it from the kernel release and the cmdline (same rule as `xavier-validate`). `mainline-l1`/`l2` have no GPU driver: the suite prints a note and exits 0 |
| `--only ID\|GROUP[,..]`, `--skip ID\|GROUP[,..]` | select / exclude checks by id or group (`TOOLCHAIN DEVICE RUNTIME LIBS TOOLS CONCURRENCY STRESS PERF SAFETY`); repeatable |
| `--list`, `--dry-run` | print the catalogue / print what would run; both touch nothing |
| `--bench MODEL.gguf`, `--llama-bench PATH` | enable CUDX-20 (llama-bench, ~3 min) with this model and binary; without `--bench` CUDX-20 is SKIP |
| `--no-session` | skip CUDX-21 (CUDA load next to Hyprland) |
| `--no-stress` | skip CUDX-19 (16 GiB memory stress) |
| `--out DIR [--tag T]` | write `DIR/<UTC stamp>-<kernel>-<profile>-cuda-extended[-T].{json,tsv}` (same naming as `xavier-validate --out`) |
| `--json FILE`, `--tsv FILE` | write exactly these files |
| `--keep` | keep the temp work directory (compiled binaries, raw program output) for debugging |
| `--strict` | WARN also gives exit 1 |
| `--quiet` | print only non-PASS lines and the summary |

**Exit codes** (same as `xavier-validate`): `0` no blocker failed (WARN/SKIP do not count) · `1` at least one FAIL (or a WARN with `--strict`) ·
`2` usage error, or a check that aborted/crashed (status `ERROR`).

**Environment overrides**: every name in `thresholds.conf` (`MEM_GIB=20 ./run.sh --only CUDX-19`), plus `CUDX_CUDA_HOME` (default:
the toolkit `xavier-cuda-env --print` selects, i.e. `/usr/local/cuda-12.6` on an R36 boot and `/usr/local/cuda-12.2` on R35), `CUDX_ENV_CMD`
(default `xavier-cuda-env`, else `cuda-12.2-env`, else a plain `LD_LIBRARY_PATH`), `CUDX_EXPECT_NVCC_RELEASE` (default: the same
userland decision; set it explicitly to pin a release), `CUDX_CACHE=DIR` (keep compiled binaries between runs),
`CUDX_WORKROOT`, and the test hooks `CUDX_ROOT` (fixture `/proc`,`/sys` tree), `CUDX_NVCC`, `CUDX_SANITIZER`, `CUDX_TEGRASTATS`,
`CUDX_CUOBJDUMP`, `CUDX_CUDAGDB`, `CUDX_NVDISASM` (used by `tests/selftest.sh`). Use separate `CUDX_CACHE` directories per toolkit:
the cache key includes source text but not compiler or library versions.

**Output.** Console: one line per non-PASS result (all with no `--quiet`), then `== summary: N pass, ...`.
JSON, `schema: 1`, same shape as `xavier-validate` with `"tool": "xavier-cuda-extended"` and one extra per-result field `seconds`:

```json
{"schema":1,"tool":"xavier-cuda-extended","version":"0.1.0","profile":"mainline-l4","profile_source":"auto","host":"...","kernel":"6.18.63-xavier1-gpu",
 "boot_id":"...","date_utc":"...","fixture":false,"summary":{"pass":0,"fail":0,"warn":0,"skip":0,"error":0},
 "results":[{"id":"CUDX-02","group":"DEVICE","severity":"blocker","kind":"bench","status":"PASS","detail":"...","notes":["..."],"seconds":3}]}
```

TSV: header `id group severity status seconds detail`, one row per result. Status values: `PASS FAIL WARN SKIP ERROR`.
`catalogue.tsv` has the same 8 tab-separated columns as `xavier_os/validate/catalogue.tsv` (`id group profiles severity kind description how pass`;
profiles here are `primary rescue mainline-l3 mainline-l4`), so the same tooling can render it.

## What is checked (thresholds in `thresholds.conf`)

| Id | Group | What | Pass / fail rule |
|---|---|---|---|
| CUDX-01 | TOOLCHAIN | selected nvcc builds CUDA test programs for sm_72 | expected compiler release and sm_72 SASS in the ELF; cuDNN test source is compiled only when cuDNN is present |
| CUDX-02 | DEVICE | device properties, versions, feature attributes | sm 7.2, 8 SMs, configured runtime; driver deviation from `EXPECT_DRIVER_<profile>` is WARN |
| CUDX-03 | RUNTIME | streams, priorities, events, pinned async copies, stream-ordered allocations | verified, event times > 0; allocation and free tested when memory pools are supported |
| CUDX-04 | RUNTIME | managed memory, Tegra stream-attachment hints, mapped and registered host memory | round trips and stream-attachment hints correct; failing `cudaMemPrefetchAsync`/advise hints = WARN (measured on L4: error 101); host registration tested when supported |
| CUDX-05 | RUNTIME | CUDA graphs: capture + explicit kernel node | both launch and verify |
| CUDX-06 | RUNTIME | cooperative groups, `grid.sync()` | exact; unsupported grid sync = WARN |
| CUDX-07 | RUNTIME | NVRTC to CUBIN and to PTX + driver API | both images run and verify |
| CUDX-08 | RUNTIME | fp16 tensor cores (WMMA) | max_abs_diff < 0.05 at 256^3 |
| CUDX-09..13 | LIBS | cuFFT, cuRAND, cuSPARSE, cuSOLVER dense and sparse QR, cuBLAS+cuBLASLt | CPU reference within tolerance (printed in the detail) |
| CUDX-14 | TOOLS | compute-sanitizer memcheck: clean program clean, planted OOB (`t_oob`) found | 0 errors / >= 1 error; WARN if the tool is blind or absent |
| CUDX-15 | TOOLS | cuda-gdb, cuobjdump, nvdisasm; HMMA SASS in `t_wmma` | tools run, HMMA count > 0 |
| CUDX-16 | TOOLS | cuDNN / TensorRT presence | equals `EXPECT_CUDNN`/`EXPECT_TENSORRT` (`absent`); a change is a WARN: update the docs |
| CUDX-17 | TOOLS | `tegrastats` (there is no nvidia-smi/NVML on Tegra) | a line with `GR3D_FREQ` |
| CUDX-18 | CONCURRENCY | two processes use the GPU at once (`MULTI_SECONDS`=15) | both exit 0 with verified passes |
| CUDX-19 | STRESS | `MEM_GIB`=16 GiB `cudaMalloc` fill+verify on the 32 GB shared DRAM, stop at `MEM_STOP_PCT`=85 % RAM | no mismatch; guard stop = WARN |
| CUDX-20 | PERF | llama-bench Qwen3-8B Q4_K_M `-fa 1 -p 512 -n 128 -r 3` (opt-in) | pp512 and tg128 >= `BENCH_MIN_PCT`=95 % of the baseline: primary/rescue 151.22 / 9.07, L4 149.25 / 8.68 |
| CUDX-21 | CONCURRENCY | CUDA load (`SESSION_SECONDS`=30) next to the running Hyprland | same Hyprland PID, `hyprctl`/`grim` answer < 5 s; SKIP without a session |
| CUDX-22 | SAFETY | GPU devfreq stays <= 675.75 MHz (MODE_15W_DESKTOP cap; MAXN is not approved) | max sampled cur_freq and max_freq <= `GPU_CAP_MAX_HZ` |
| CUDX-23 | SAFETY | hottest thermal zone < `TEMP_MAX_C`=70 for the whole run | peak < 70 C |
| CUDX-24 | SAFETY | no oops/BUG/trace, nvgpu fault/error, nvmap failure, SError, OOM kill during the run | 0 matching lines (a diff of `dmesg`/`journalctl -k` before/after) |
| CUDX-25 | SAFETY | **CMA does not leak**: `CmaFree` (`/proc/meminfo`) is read before and after every check; the display's dumb buffers (Hyprland swapchains) come from the 512 MiB CMA pool (incident 2026-11-12: CmaFree 7 MB, Hyprland `CREATE_DUMB` ENOMEM) | every check except `CMA_EXCLUDE` (`CUDX-01`, nvcc page cache) returns to within `CMA_DRIFT_MIB`=16 MiB of its pre-check value, except the first judged check of the run which gets `CMA_FIRST_OPEN_MIB`=64 MiB once (measured on L4: the first CUDA context after a boot permanently took 37 MiB; the next 23 checks incl. the 16 GiB stress took 0); WARN if CmaFree < `CMA_MIN_FREE_MIB`=64 MiB at the start (a leak cannot be seen: reboot first). The per-check before/after kB are in each result's `notes` and the JSON fields `cma_free_before_kb` / `cma_free_after_kb`; `t_memstress` also logs start / at-peak / after-free. CUDX-24 additionally flags `drm failed to allocate buffer` |
| CUDX-26 | LIBS | cuDNN FP32 and FP16 convolutions | four output values per type match a CPU reference; SKIP when cuDNN is absent |
| CUDX-27 | RUNTIME | VMM GPU allocation and interprocess event shared with another CUDA process | event synchronizes GPU writes and imported data matches; SKIP when VMM or fd export is unsupported |
| CUDX-28 | RUNTIME | Runtime API surface frameworks rely on: pitched 2-D copies, `cudaMemsetAsync`, a texture object read by a kernel, `cudaGraphExecUpdate` of a kernel parameter, four host threads with their own streams, then `cudaDeviceReset` and re-init | every result verified on the host; the reset cycle must re-initialise cleanly |
| CUDX-29 | LIBS | cuDNN beyond the plain convolution: softmax (channel), relu/sigmoid/tanh, average and max pooling, inference batchnorm, grouped/depthwise convolution, dilated convolution, small-kernel convolution | all outputs match the CPU reference within 1e-5; SKIP when cuDNN is absent |
| CUDX-30 | RUNTIME | CUDA driver API (`cu*`) surface: two primary-context retains, push/pop across threads, pitched alloc + `cuMemcpy2D`, `cuMemsetD32Async`, `cuStreamWriteValue32`/`WaitValue32` ordering, an explicit memory pool with an attribute round trip, `cuGetProcAddress` | every result verified on the host; the two retains return the same context and the second thread allocates through a pushed context |
| CUDX-31 | LIBS | cuBLASLt heuristic algorithm selection and an FP32 matmul (the GEMM path ONNX Runtime, TensorRT and PyTorch use) | a heuristic algorithm is found and the 512x384x256 result matches a double-precision CPU reference within 5e-3 |

The uncapped llama-bench figure 243.22 / 11.46 (report 21 E3b, before the GPU cap existed) is **not** a baseline.

## Safety guards (always on)

A monitor samples the hottest thermal zone, RAM use and the GPU devfreq clock once a second. A test is not started at or above 70 C (it is SKIPped
with the reason), and the running test is killed at 75 C or 92 % RAM use. The suite never writes sysfs/UEFI/boot files, never changes a clock or
power mode (no `nvpmodel`, no `jetson_clocks`, no MAXN), never uses `/dev/mem`, never reboots and installs nothing. Everything lives in one temp
directory that is removed on exit (`--keep` keeps it). CUDA errors are recorded with their code as FAIL; they never abort the suite.

## Run it on the board

```sh
# from the repo root on the workstation
COPYFILE_DISABLE=1 tar --exclude tests -cf - -C xavier_os/validate cuda-extended | ssh xavier 'tar -C ~ -xf -'
ssh xavier 'cd ~/cuda-extended && ./run.sh --out ~/cuda-extended/out --tag board \
   --bench /mnt/llm-models/Qwen3-8B-Q4_K_M.gguf --llama-bench ~/llama.cpp-cuda126/build/bin/llama-bench'
ssh xavier 'rm -rf ~/cuda-extended'          # clean up when done
```

Run time depends on toolkit, cache and board load; compilation dominates a cold run. `CUDX_CACHE=~/.cache/cudx` skips unchanged binaries on re-runs.
Run as a normal user; `sudo` only widens what CUDX-24 can read (`dmesg`; as a user the suite falls back to `journalctl -k`).
The default follows `xavier-cuda-env`: 12.6 on an R36 boot (ADR 0024), 12.2 on R35. To pin 12.6 explicitly set `CUDX_CUDA_HOME=/usr/local/cuda-12.6 CUDX_ENV_CMD=xavier-cuda-12.6-env CUDX_EXPECT_NVCC_RELEASE=12.6`; do not use `cuda-12.2-env` on L4 (it aborts with "double free", report 26 §10.2).

## Off-board self-test (no GPU, no nvcc, no board)

```sh
xavier_os/validate/cuda-extended/tests/selftest.sh        # ~90 s; bash >= 4.4, coreutils, awk, grep; shellcheck/python3 optional
```

Stub `nvcc`/`compute-sanitizer`/`cuobjdump`/`tegrastats`/`llama-bench`/`pgrep`/`hyprctl`/`grim` plus a fixture `/proc`,`/sys` tree prove that the golden state
PASSes on L4 and primary, that **each** test program failing (FAIL result or crash) turns its check to FAIL/WARN, that the thermal/RAM/GPU-cap/kernel-log
guards trip, the bench thresholds, the exit codes, `--list`/`--dry-run`, the JSON/TSV output and that `catalogue.tsv`, `run.sh` and `data/` agree.
Last result 2026-11-12: 201 assertions held, 0 failed.

## For whoever wires it into `run_on_board.sh` / the Makefile

* Call `run.sh --profile <p> --out <dir> [--tag T] [--bench MODEL --llama-bench BIN]` on the board; read the exit code and the JSON (`summary`).
* Do not parse the console text; use `--json`/`--tsv`. `id`s (`CUDX-NN`) never change meaning; new checks get new numbers.
* Do not copy `tests/` to the board (it needs fixtures); `data/`, `catalogue.tsv`, `thresholds.conf`, `run.sh` are the runtime set.
* A changed expectation (new driver version, cuDNN installed, new baseline) is a change of `thresholds.conf` plus the status docs, with evidence.

## Files

`run.sh` runner · `catalogue.tsv` check list · `thresholds.conf` all numbers · `data/cudx.h` shared helpers (contract: `INFO ...` lines, one final
`RESULT <name> PASS|WARN|FAIL|SKIP <detail>`, exit 0/1/3) · `data/t_*.cu` the 14 test programs (`t_oob` is the sanitizer negative control) ·
`tests/selftest.sh` the off-board self-test.
