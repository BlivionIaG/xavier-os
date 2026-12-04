# Xavier Strict-15W Driver & Compute Performance Tooling

## `xavier-power-profile.sh` (`/usr/local/bin/xavier-power-profile`)

Inspects and switches runtime GPU, EMC, CPU, and `nvgpu` power-gating state on Jetson AGX Xavier while enforcing the strict **15W ceiling** (`GPU <= 675.75 MHz`, `EMC <= 1331.2 MHz`):

- `status`: dumps `17000000.gpu` devfreq (`governor`, `min_freq`, `max_freq`, `cur_freq`), `nvgpu` sysfs/debugfs (`railgate_enable`, `elpg_enable`, `aelpg_enable`, `disable_bigpage`, `ltc_enabled`), EMC rates, CPU governor/clocks, thermals/fan, and live `INA3221` rail power.
- `15w-stock`: restores `MODE_15W_DESKTOP` defaults (`nvhost_podgov`, `318.75..675.75 MHz`, EMC `1331.2 MHz`, `railgate/elpg/aelpg=1`, CPU `schedutil`).
- `15w-perf`: keeps `GPU max_freq = 675750000 Hz` and `EMC <= 1331200000 Hz`, switches GPU devfreq to `performance` (`cur_freq = 675.75 MHz`, eliminating `318 -> 675 MHz` ramp lag), disables `railgate_enable`, `elpg_enable`, and `aelpg_enable`, and sets CPU governor to `performance`.
- `30w` / `maxn`: refused (`exit 2`) unless `--allow-over-15w` is passed explicitly.

## Measured Phase 1 Findings (`7.3.6-xavier1-gpu`, `4 KiB` pages, Strict `15W`)

| Configuration (`675.75 MHz` GPU / `1331.2 MHz` EMC) | `Llama-3.2-3B` `pp512 / tg128` | `Inkling-2-Mini` `pp512 / tg64` | Notes |
|---|---:|---:|---|
| `15w-stock` | `351.54 / 18.33 tok/s` | `78.77 / 6.91 tok/s` | `nvhost_podgov`, railgate/ELPG on |
| `15w-perf` | `360.74 / 19.26 tok/s` (`+5.1%` decode) | `79.78 / 6.94 tok/s` | Zero ramp/wake lag, `0` dmesg errors |
| `15w-perf` + `disable_bigpage=N` (`64 KiB` GMMU) | `356.50 / 20.19 tok/s` (`+10.1%` decode) | **HUNG** (kernel reclaim wedge) | Unsafe on `4 KiB` kernel for `16 GiB` allocations |

### Kernel Notes (`disable_bigpage` & `tegra186-emc`)
- **`disable_bigpage`:** Must stay at `Y` on the `4 KiB` `7.3.6-xavier1-gpu` kernel. On small models (`1.87 GiB`), enabling `64 KiB` GMMU big pages improved decode `+4.8%` via TLB reach, but contiguous/compacted `64 KiB` GMMU allocations for `16.27 GiB` (`Inkling-2-Mini`) wedged memory compaction on the `4 KiB` kernel (resolved cleanly by cold power cycle; `disable_bigpage` is non-persistent and resets to `Y`). If `64 KiB` IOMMU/GMMU efficiency is needed cleanly, use the `64 KiB`-page kernel (`L5`, `7.3.6-xavier4k-gpu`).
- **`nvgpu` -> `tegra186-emc` dynamic scaling:** Mainline `drivers/memory/tegra/tegra186-emc.c` honors kernel interconnect (`icc`) requests as an EMC clock floor (`cybrix-0009`), while `xavier-emc-pin.service` writes `/sys/kernel/debug/emc/{min_rate,max_rate}` to pin `1331.2 MHz` (`15W` cap) cleanly without blocking kernel `clk_set_min_rate()` floors (as long as `EMC_FALLBACK_BPMP=0`). Dynamic GPU-to-EMC scaling on `15W` cannot improve peak throughput over a static `1331.2 MHz` pin (it only saves idle DRAM power by letting EMC drop below `1331.2 MHz` when idle).
