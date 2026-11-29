# DeepStream 7.0 Stack & Probes (`6.18.63-xavier3-gpu` & `7.3.6-xavier1-gpu`)

Design rationale and validation results: [`docs/research/omarchy-port/49-deepstream-plan.md`](../../../docs/research/omarchy-port/49-deepstream-plan.md) and [`docs/research/omarchy-port/50-7.3-full-parity-and-beyond.md`](../../../docs/research/omarchy-port/50-7.3-full-parity-and-beyond.md).

All validation gates passed on both `6.18.63-xavier3-gpu` (`arch-mainline-L4`) and `7.3.6-xavier1-gpu` (`arch-mainline-L5` + `tegra194-p2972-0000-dla.dtb`): **`DS-1`** TensorRT 8.6.2.3 + CUDA 12.2 GPU & pure DLA `ForeignNode` Core 0/1 inference (`dla_irq_placement.py` `overall: EVIDENCE`), **`DS-2`** R36.5.2 HW codecs `VIC`/`NVENC`/`NVDEC` + HW JPEG `nvjpg` (`jpeg-check`, `0.270 s`), and **`DS-3`** DeepStream 7.0 `deepstream-app` ResNet18 FP16 (`132.5–134.5 FPS` avg, 5x leak loop `delta_cma_kb=0`).

## Files

- [`validate_trt86.sh`](validate_trt86.sh) + [`trt86_gpu_probe.cpp`](trt86_gpu_probe.cpp): disposable **Gate `DS-1`** probe testing R36.3 `libnvinfer8` (`8.6.2.3-1+cuda12.2`) + `libcudnn8` (`8.9.4.25`) + `nvidia-l4t-dla-compiler` (`36.3.0-20240506102626`) against the host's `/usr/local/cuda-12.2` and R36 `/usr/lib/aarch64-linux-gnu/nvidia` driver libs. Supports `TRT86_DLA=1 TRT86_DLA_CORE=0|1` and `TRT86_DLA_IRQ_WRAP=1` (`dla_irq_placement.py`). Requires `--accept-nvidia-eula`.
- [`pins.tsv`](pins.tsv) + [`Dockerfile.ds70`](Dockerfile.ds70): Ubuntu 22.04 ARM64 DeepStream 7.0 (`xavier-deepstream:7.0`) image built from 19 SHA-256-pinned NVIDIA DEBs (`nvidia-l4t-multimedia`/`-gstreamer`/`-3d-core` `36.5.2`, `deepstream-7.0` `7.0.0-1`, `libnvinfer8` `8.6.2.3`, `libcudnn8` `8.9.4.25`), preserving container multimedia libs in `/usr/lib/aarch64-linux-gnu/nvidia-container` alongside the CDI read-only host driver mount.
- [`run_deepstream.sh`](run_deepstream.sh): host/remote runner supporting `build`, `codec-check` (Gate `DS-2`), `jpeg-check` (HW `nvjpg`), `--smoke` (Gate `DS-3`), `trt86`, or custom `deepstream-app -c ...` / shell commands over Docker `--gpus all` + `/dev/dri/renderD128`, `/dev/host1x-fence`, `/dev/v4l2-nvdec`, `/dev/v4l2-nvenc`.
- [`99-xavier-v4l2-nvdec.rules`](99-xavier-v4l2-nvdec.rules): tracked host udev rule exposing `/dev/v4l2-nvdec` and `/dev/v4l2-nvenc`.

## Prerequisites & Usage

Host requires `/etc/udev/rules.d/99-xavier-v4l2-nvdec.rules` creating `/dev/v4l2-nvdec` (`c 1 3` on `15480000.nvdec`, alongside `/dev/v4l2-nvenc`) and active `xavier-docker-cdi.service` + `docker.service`.

```sh
# Gate DS-1 (disposable TRT 8.6.2 + CUDA 12.2 GPU & DLA placement probe):
XAVIER_HOST=xavier bash scripts/llm/xavier_deepstream/validate_trt86.sh --accept-nvidia-eula
TRT86_DLA=1 TRT86_DLA_CORE=0 TRT86_DLA_IRQ_WRAP=1 XAVIER_HOST=xavier bash scripts/llm/xavier_deepstream/validate_trt86.sh --accept-nvidia-eula

# Gate DS-2 (HW VIC/NVENC/NVDEC 60-frame pipeline & HW JPEG nvjpg inside xavier-deepstream:7.0):
ssh xavier 'sudo bash -s -- codec-check' < scripts/llm/xavier_deepstream/run_deepstream.sh
ssh xavier 'sudo bash -s -- jpeg-check' < scripts/llm/xavier_deepstream/run_deepstream.sh

# Gate DS-3 (DeepStream 7.0 1080p H.264 -> nvinfer ResNet18 FP16 smoke test):
ssh xavier 'sudo bash -s -- --smoke' < scripts/llm/xavier_deepstream/run_deepstream.sh
```
