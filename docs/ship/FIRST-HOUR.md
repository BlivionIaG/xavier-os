# First hour: prove the install with the validation suite

Use this after [INSTALL.md](INSTALL.md) Phase F (the board boots the GPU kernel and shows the desktop). The suite is the maintainers' definition of "works": 139 read-only state checks (tier 1), functional tests (tier 2), a CUDA replay, and six manual items. **It was written for one board; on yours, some rows are expected to fail for identity reasons only.** Nothing here has been run on a second board.

Markers: `[TESTED on our board by <source>]` = exercised on the maintainers' board with their baselines; `[UNTESTED]` = never run on any other board or through the `xavier-os` wrapper. Sources: `R<NN>` = `docs/research/omarchy-port/<NN>-*.md`; `VAL` = `xavier_os/validate/README.md`; `CURRENT` = `docs/status/CURRENT.md`; `FEAT` = `docs/status/FEATURES.md`; `ADR` = `docs/decisions/`.

## 0. Before you start (2 minutes)

- Serial console attached and logging (SAFETY section 3).
- `<BOARD_HOST>` reachable by ssh with your key; `xavier-os status` and `xavier-os doctor --scope board` run `[UNTESTED]` (read-only probes: L4T release, root device and ext4 features, boot slot, extlinux DEFAULT/labels, serial tty, kernel).
- Nothing else is using the board (no build, no copy, no soak). The CMA display pool must be calm: after a big file copy wait, or read `CmaFree` only after `sync; echo 1 | sudo tee /proc/sys/vm/drop_caches` (R31 section 5c).
- `DEFAULT` is still `primary` unless you have already completed the three-boot check of INSTALL E4.

## 1. The checklist

| # | Minute | Command (from the workstation) | What green looks like | Marker |
|---|---|---|---|---|
| 1 | 0-5 | `xavier-os validate --tier 1` (read-only, 1-2 min; underlying `make -C xavier_os validate`) | exit 0 or only the *expected* FAILs of section 2; no FAIL in the "must be green" list of section 3 | wrapper `[UNTESTED]`; underlying `[TESTED on our board by CURRENT: tier 1 mainline-l4 108/1 on 7.3.6-xavier1-gpu (PKG-01 fixed in R53), 109/0/12/1 on 6.18.63-xavier3-gpu]` |
| 2 | 5-10 | read the result: `<WORKDIR>/validation/` (JSON + text) | every FAIL explained by section 2, every WARN either in the maintainers' accepted list or understood | `[UNTESTED]` |
| 3 | 10-15 | `xavier-os validate --tier cuda --yes` (3-4 min: device query, vector add, SGEMM, cuda-extended without the stress) | all CUF checks pass; `[ERR] sm err state` lines in `dmesg` after the trap tests are expected (TROUBLESHOOTING 4.5) | wrapper `[UNTESTED]`; `[TESTED on our board by FEAT CU01-CU12, R50/R53: pure CUDA 12.6.85]` |
| 4 | 15-40 | `xavier-os validate --tier functional --yes` (about 22 min measured; `validate.mk` says 45-70 min) | 0 FAIL; it **acts on the board and restores it**: display modesets, containers, a 256 MiB file, CPU/GPU load, a 16 GiB CUDA stress only with `--deep`. Do not run it with a headless/no-TV board unprepared `[INFERENCE]` | wrapper `[UNTESTED]`; `[TESTED on our board by CURRENT: tier 2 52 pass / 0 fail on -xavier2-gpu; 51/1 on -xavier3-gpu, one VNC timing flake since fixed]` |
| 5 | 40-50 | manual items MAN-01..06 (section 4) | see below | `[UNTESTED]` on other hardware |
| 6 | 50-60 | three cold boots through the serial menu (INSTALL E4), then decide about `DEFAULT` (INSTALL G2) | ssh back in about a minute each time; the retry counter is back at 3 (`scripts/usb/retry_counter_read.sh`, read-only); no `[FAILED]` unit | `[TESTED on our board by R26 section 10, ADR 0013]` |

Exit codes of the suite (`xavier-os validate`): `0` no blocker failed, `1` at least one FAIL, `2` crash or usage error, `3` ssh/copy problem (`xavier_os/ship/lib/validate.sh`); the underlying tier runner also uses `4` for a refused reboot replay. `--profile auto` (default) picks the baseline from `uname -r` and the running label; force one with `--profile mainline-l4` etc. `--deep` adds the opt-in tests (desktop lock/logout, the 16 GiB stress); `REBOOTS=N` (reboot replays, needs serial and a human "go") is deliberately not exposed through the wrapper (ADR 0013).

## 2. Expected FAILs on a board that is not the maintainers'

The baselines `xavier_os/validate/baselines/{common,mainline-l4,primary,rescue,...}.json` hold the maintainers' identity. **Until the installer generates a per-site baseline** (`XAVIER_VALIDATE_BASELINE_OVERRIDE=FILE` overrides keys, `XAVIER_VALIDATE_BASELINES` relocates the directory; VAL "Baselines") the following will differ although nothing is wrong. Treat these as *identity-only*; compare the **actual** value in the result against your own board:

| Rows (examples) | Why they differ |
|---|---|
| IDENT-* (hostname, user, host-key fingerprint, machine-id) | your `<HOSTNAME>`, `<USER>`, ssh host key, machine-id |
| BOOT-07 (label roots point at the right partition), BOOT-08 (running root is the expected device), BOOT-10 (fstab by APP filesystem UUID), BOOT-12 (rescue key plugged in: expected FAIL/WARN when the key is unplugged), and similar (kernel/Image/DTB sha256, label digits) | your `<ROOT_PARTUUID>`, `<KEY_PARTUUID>`, ext4 UUID, **your own kernel build and signing key** (a different key changes every hash; ADR 0017 D2) |
| NET-03 and neighbours (MAC, address) | your `<BOARD_MAC>`, your DHCP lease |
| STOR-* (`nvme.model_contains`) | the maintainers' baseline names a KIOXIA NVMe; other SSD models fail the model-name match |
| USB / key checks (`usb.key_*`) | the baseline names the maintainers' USB key |
| KERN-* release/startup rows, BENCH-* / CUF numbers | kernel release string if you built another version; benchmark numbers are one board's measurements (pp512 ~150 / tg128 ~8.8 tok/s for Qwen3-8B at stock desktop clocks, `docs/status/cuda.md`) and vary with clocks, thermals and build |

(`xavier_os/ship/lib/validate.sh` help names BOOT-07/08/10/12, NET-03 and IDENT-*; the table is a reading aid, not an exhaustive list. The real rule: a FAIL whose **expected** value is one of the maintainers' constants is identity-only; any other FAIL is a finding.)

## 3. Must be green on any board

These check the product, not the owner. A FAIL here is a problem to report and fix **before** you change DEFAULT:

- the kernel is the one you built and **module signing is enforced** (`KERN-05`, signer is *your* key; `sig_enforce=Y`; FEAT K03);
- boot chain: extlinux has the labels you added, `TIMEOUT` > 0, no `metadata_csum_seed`, `primary` and `arch-usb` present (BOOT-*; ADR 0007, 0013);
- `nv-update-verifier.service` active and the retry counter 3 after boot;
- no failed systemd units (`SVC-*`), network up by your pinned MAC, sshd up;
- GPU/CUDA on the `-gpu` kernel: tier-1 `GPU-*` rows (nvgpu bound, device found) and the functional `CUF-*` rows (SGEMM, cuda-extended);
- Docker (functional `DKR-*`) running on the iptables backend, and ufw state as you configured it (`SEC-*`).

## 4. Known expected WARNs and manual items

- Known WARNs on the maintainers' board (12 in the reference run): journal warnings (`SVC-05`), partial-hardening rows (`SEC-01/05/10`: password ssh allowed on their board, permissive sysctls, device-node modes), pending package updates (`PKG-06`) (CURRENT, FEAT X01-X05). A WARN is not a failure; read it.
- Manual items (`xavier_os/validate/functional/catalogue.tsv` MAN-01..06): HDMI audio audible (MAN-01); TV picture sharp at 1080p60, no flicker (MAN-02); unplug/replug HDMI and USB (MAN-03, never exercised on hardware beyond the maintainers' one drill, FEAT D04); **cold boot without the key and with nothing pressed** reaches the desktop in about a minute (MAN-04; requires `DEFAULT` = GPU label, i.e. after INSTALL G2); typing on a physical USB keyboard (MAN-05); rescue and fallback entries boot (`arch-usb` then `primary`, serial attached, MAN-06).

## 5. What to keep (nothing is sent anywhere)

Keep the result directory `<WORKDIR>/validation/`, the output of `xavier-os doctor`, `uname -r`, and the serial log of the first three boots. **Remove anything personal before sharing it with anyone:** hostnames, addresses, MACs, serial numbers, the host key, the machine-id. There is no public destination for results yet: `<REPORT-DESTINATION: not decided>`.

## 6. If a row you must have green fails

Do not change `DEFAULT`. Re-read [SAFETY.md](SAFETY.md), then [TROUBLESHOOTING.md](TROUBLESHOOTING.md). Re-run only that row: `xavier-os validate --only <ID>` `[UNTESTED]`.
