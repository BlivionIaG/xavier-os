# CUDA 12.6 acceptance gate

One command runs the CUDA 12.6 stack checks on the board and writes one index. It orchestrates the existing
suites; each keeps its own verdict and its own thermal/RAM guard.

```bash
# on the board, from a copied tree (or the repo itself)
xavier_os/validate/cuda126/run_acceptance.sh [--out DIR] [--only a,b] [--skip a,b] [--stress] [--session]
```

Components:

| name | what it runs | PASS rule |
|---|---|---|
| `default` | `check_default.sh` (helper, `LD_LIBRARY_PATH`, `/usr/local/cuda`, `nvcc --version`, the 12.2 escape) | exit 0 (6 checks; ADR 0024) |
| `extended` | `../cuda-extended/run.sh --no-stress --no-session` under the 12.6 toolkit | exit 0 (WARN/SKIP do not fail) |
| `portability` | `../cuda-portability/run.sh` under the 12.6 toolkit | exit 0; exit 3 is `INCOMPLETE` |
| `ort` | `../ort/verify.sh` (C-API + Python bindings + the built-in graph) | exit 0 |
| `opencv` | `../opencv/run_opencv_cuda_check.sh` | exit 0 |
| `gds` | `../gds/run_gds_check.sh --skip-bench` | exit 0; automatically `SKIP` unless `uname -r` is a `*xavier4k*` kernel |

`--stress` adds the 16 GiB CUDA stress test; `--session` adds the Hyprland-under-load probe. `gds` is the
64 KiB L5 kernel capability, not a default-L4 one.

Output: `$OUT/summary.tsv`, `$OUT/summary.md`, one log per component, and the suites' own JSON/TSV under
`$OUT/extended/`. Exit 0 = all selected components passed or were skipped by design; 3 = a component is
incomplete (e.g. portability skipped a case); 1 = failure; 2 = usage/setup.

Defaults: `CUDX_CUDA_HOME=/usr/local/cuda-12.6`, `CUDX_ENV_CMD=xavier-cuda-12.6-env`,
`ORT_PREFIX=/opt/ort-1.22-cuda`, `OPENCV_PREFIX=/opt/opencv-cuda-4.11`. It never writes sysfs, changes clocks
or reboots. The gap matrix this gate feeds: [`docs/projects/cuda126-full-support.md`](../../../docs/projects/cuda126-full-support.md);
the detailed queue: [`docs/status/cuda126-validation-queue.md`](../../../docs/status/cuda126-validation-queue.md).
