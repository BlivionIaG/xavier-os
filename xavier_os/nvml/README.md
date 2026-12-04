# Xavier Open-Source NVML (`libnvidia-ml.so.1`)

Clean-room open-source NVML (`12.540.5.0`) shared library for NVIDIA Jetson AGX Xavier (`Tegra194` / `GV11B sm_72`) compiled directly against CUDA 12.6 `nvml.h` with **zero CUDA context creation** (`0 MiB` CMA cost, fork-safe, `<1 ms`).

## Telemetry Sources

- GPU utilization: `/sys/devices/platform/bus@0/17000000.gpu/load` (`0..1000` -> `0..100%`)
- GPU / EMC clocks: `/sys/class/devfreq/17000000.gpu/{cur_freq,max_freq,available_frequencies}` (falling back to `/sys/kernel/debug/clk/gpcclk/clk_rate` under `nvidia_rs.ko`) & `/sys/kernel/debug/clk/emc/clk_rate` (or `/etc/xavier/emc.conf`)
- Power (mW) / Limit: INA3221 `hwmon` channel labeled `GPU`, and dynamic limit (`15W` stock vs `30W` uncapped when `max_freq > 700 MHz`)
- Temperature / Fan: `thermal_zone` (`GPU-therm`) & `hwmon` (`pwmfan` `pwm1`)
- Memory / GPU PIDs: `/proc/meminfo` & `/proc/*/fd` separated cleanly into Compute (`/dev/nvgpu*`, `/dev/nvhost-*gpu*`, `/dev/nvidia-rs-rmapi*`, `anon_inode:nvgpu-*` — covers Stock CUDA, `volta-forever`, and `nvdriver` userspace/kernel stacks) vs Graphics (`/dev/dri/card*`, `/dev/dri/renderD*`, `/dev/nvmap`) so `nvtop` and `nvidia-smi` never double-count processes
- CUDA driver version: checks already-loaded `libnvdriver_cuda.so` (`RTLD_NOLOAD`), tries `/opt/nvdriver-gv11b/cuda-shim/libnvdriver_cuda.so` when `/dev/nvidia-rs-rmapi-gpu0` is active without `nvgpu`, and otherwise lazy-loads `libcuda.so.1` -> `cuDriverGetVersion` only (no `cuInit`)
- Encoder / Decoder utilization: exports `nvmlDeviceGetEncoderUtilization` and `nvmlDeviceGetDecoderUtilization` (`NVML_ERROR_NOT_SUPPORTED`) required by upstream `nvtop`

## Build, Test & Install

```bash
make -C xavier_os/nvml test
sudo make -C xavier_os/nvml install
# Build and install upstream nvtop against /usr/local/lib/libnvidia-ml.so.1:
./xavier_os/nvml/build_nvtop.sh
```

## License & Non-Affiliation

Licensed under the **Apache License 2.0** (`SPDX-License-Identifier: Apache-2.0`).

`NVIDIA`, `Jetson`, `Xavier`, `CUDA`, `NVML`, and `nvidia-smi` are trademarks
of NVIDIA Corporation. This independent clean-room implementation reads public
Linux `sysfs`, `procfs`, `hwmon`, and `debugfs` interfaces and is not
affiliated with, endorsed by, or derived from proprietary NVIDIA binaries.
