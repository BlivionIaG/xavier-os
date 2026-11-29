# nouveau GV11B (Jetson AGX Xavier) port: milestone M3

Native mainline `nouveau` support for the Tegra194 Volta iGPU (chipset `0x15b`). Start here: [`PLAN.md`](PLAN.md) (gap analysis, work packages W1-W7, board test method, firmware/licence plan, upstream strategy); [`STATUS.md`](STATUS.md) (what was built and verified).

| path | content |
|---|---|
| `PLAN.md` | the plan |
| `STATUS.md` | build/verification log of the W1 series with exact commands |
| `patches/` | W1 series against `linux-6.18.63` (also applies to `7.3.4`): `0001` ctor teardown fix, `0002` identify GV11B (gated), `0003` Tegra platform match. GPL-2.0, **unsubmitted**, no Signed-off-by (add yours when submitting) |
| `analysis/` | four source-level notes (secboot/ACR, GR/netlist, MMU/FB/FIFO/CE, UAPI/NVK/platform) with file:line citations of nvgpu and nouveau |
| `reference/` | Thierry Reding's 2019 mails and his unposted WIP GV11B patches (provenance in `reference/README.md`) |
| `tools/build.sh`, `tools/nouveau.config` | reproducible docker build (`baseline`, `patched`, `check`) of the nouveau module for a kernel version |

No NVIDIA firmware or other blob is stored here (licence: see PLAN section 7).

Apply to a tree: `cd linux-6.18.63 && for p in <this dir>/patches/*.patch; do patch -p1 -F0 < $p; done` (or `git am` after adding a Signed-off-by).
