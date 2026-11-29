# Xavier Open-Source NVML (`libnvidia-ml.so.1`)

Clean-room open-source NVML (`12.540.5.0`) shared library for NVIDIA Jetson AGX Xavier (`Tegra194` / `GV11B sm_72`) compiled directly against CUDA 12.6 `nvml.h` with **zero CUDA context creation** (`0 MiB` CMA cost, fork-safe, `<1 ms`).

## Telemetry Sources

- GPU utilization: `/sys/devices/platform/bus@0/17000000.gpu/load` (`0..1000` -> `0..100%`)
- GPU / EMC clocks: `/sys/class/devfreq/17000000.gpu/{cur_freq,max_freq,available_frequencies}` & `/sys/kernel/debug/clk/emc/clk_rate` (or `/etc/xavier/emc.conf`)
- Power (mW): INA3221 `hwmon` channel labeled `GPU`
- Temperature / Fan: `thermal_zone` (`GPU-therm`) & `hwmon` (`pwmfan` `pwm1`)
- Memory / GPU PIDs: `/proc/meminfo` & `/proc/*/fd` (`/dev/nvgpu*`, `/dev/nvmap`)
- CUDA driver version: lazy `dlopen("libcuda.so.1")` -> `cuDriverGetVersion` only (no `cuInit`)

## Build, Test & Install

```bash
make -C xavier_os/nvml test
sudo make -C xavier_os/nvml install
```
