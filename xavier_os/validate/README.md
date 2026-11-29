# xavier-validate - base-system validation for the Xavier (Arch Linux ARM)

Read-only checklist of everything the Omarchy desktop depends on: boot chain, UEFI/bootloader slots, kernel, identity, network, NVMe, power/thermal,
GPU/CUDA, display, audio, USB, services, packages, security posture, Omarchy itself. Plain bash (>= 4), coreutils, awk (mawk ok), grep; no jq/python on
the board. Full documentation, checklist and run log: `docs/research/omarchy-port/19-base-validation.md` (history of the original board; not part of the export).

## Run

```sh
sudo xavier_os/validate/xavier-validate                    # profile auto-detected from the running kernel + cmdline
sudo xavier_os/validate/xavier-validate --profile primary --json /tmp/v.json
xavier_os/validate/xavier-validate --list --profile all    # the catalogue (id, severity, kind, description)
xavier_os/validate/run_on_board.sh --profile primary       # from the workstation: copies to /tmp on the board (XAVIER_HOST or XOS_BOARD_HOST, no built-in board), runs under sudo, fetches JSON+txt
```

Flags: `--profile primary|mainline-l1|mainline-l2|mainline-l3|rescue|auto`, `--json FILE`, `--only ID[,ID|GROUP]`, `--skip ID|GROUP`, `--list [--md]`,
`--bench MODEL.gguf` (adds GPU-06 llama-bench; binary from `$LLAMA_BENCH`), `--no-gpu`, `--deep` (opt-in checks that crash a daemon and so pollute the journal:
OMA-03 `Hyprland --verify-config`, which SIGSEGVs after loading the config on 0.57.2 aarch64), `--strict` (WARN also exits 1), `--quiet` (only non-PASS lines),
`--root DIR` (= `XAVIER_VALIDATE_ROOT`, fixture tree).
Exit codes: `0` no FAIL, `1` at least one FAIL (or a WARN with `--strict`), `2` a check crashed or bad usage. Statuses: PASS, FAIL (blocker deviation),
WARN (known/accepted or non-blocking deviation), SKIP (not applicable, tool missing, needs root), ERROR (the check itself broke).

Error budgets (SVC-03 kernel, SVC-04 journal, SVC-05 warnings): every line outside `allowlists/journal.allow` is an unknown line and the budget is 0. The one exception is nvgpu's `gv11b_gr_intr_record_sm_error_state ... sm err state` line:
nvgpu logs every GPU exception at error level, so the planted out-of-bounds kernel of `cuda-extended` CUDX-14 and any CUDA fault of a user program produce it. It is reported as a WARN with its count ("check it is not from an
application you care about"), never as a FAIL and never hidden; every other nvgpu error line still FAILs. DISP-07 reads `journalctl -k -b` first and falls back to dmesg, because dmesg's ring buffer rotates the boot-time fbcon line out after hours.

Profiles: `primary` (stock 5.10.216 + CUDA 12.2), `rescue` (USB key rootfs, reads the NVMe boot tree from `$XAVIER_APP_ROOT`, default
`/mnt/xavier-nvme-app`), `mainline-l1` (boot only), `mainline-l2` (display/audio/USB), `mainline-l3` (E3, OOT nvgpu; GPU-2x checks are `planned`).

## Tier 2: functional tests (replay)

Tier 1 above reads state. Tier 2 **does things** on the board and judges the result (modesets with a screenshot, DPMS, the desktop sweep with real uinput keys,
Docker run/build/compose, LAN/NVMe throughput, an audio stream on the TV sink, thermal under load, CUDA sanity + the extended CUDA suite). Every test has a
timeout and idempotent cleanup. Feature -> test ids -> command, runtimes and the manual items: `functional/catalogue.tsv` (the original author's replay table, `docs/status/REPLAY.md`, is not part of the export).

```sh
xavier_os/validate/run_on_board.sh --tier functional --profile mainline-l4 [--only GROUP|ID,..] [--deep] [--with-modesets] [--with-reboots N] [--dry-run]
make -C xavier_os validate-functional | validate-cuda | validate-all      # same, from the Makefile (validate/validate.mk)
sudo xavier-validate --tier functional --cleanup                           # on the board: restore the display, remove leftover containers and temp files
```

Catalogue `functional/catalogue.tsv` = tier 1's 8 columns + `timeout_s` + `flags` (`deep` needs `--deep`, `modeset` needs `--with-modesets`, `gpu` honours `--no-gpu`,
`flaky` turns a FAIL into a WARN, `desktop` needs the Hyprland session). Kinds: `func` (read/measure), `mut` (changes state, cleans up), `reboot` (host-driven, `--with-reboots`),
`manual` (printed as SKIP with the instruction), `planned`. Test functions `ft_<GROUP>_<NN>` live in `functional/tests.d/`, helpers in `functional/lib-func.sh`; every live
command is a small wrapper function called through `xrun`, so a fixture tree answers it by key. Thresholds: `baselines/*.json` (keys `func.*`, `display.*`, `storage.*`, `net.*`, `thermal.*`).
Each test runs in a watchdog (TERM, then KILL after 5 s, then its `defer`red cleanups); FAIL on timeout. Per-run artifacts (screenshots, sweep TSVs, raw tool output, CmaFree per test)
stay on the board in `/var/tmp/xavier-functional/<UTC>/`; only the summary JSON/TXT are committed (`docs/research/benchmarks/validation/<UTC>-<kernel>-<profile>-functional.*`).

## Per-board baselines (identity checks)

Checks that compare the board with one machine's identity (IDENT-01/03/04/05, BOOT-04/05/07/08/10/12/13, NET-03/04, STOR-01/02/09, KERN-04, GPU-06, CUDX-20, OMA-03/06/07/09/10/11, ...)
take hostname, login user, ssh host-key fingerprint, machine-id, root and rescue-key PARTUUIDs, filesystem UUID, MAC, IP, NVMe model, USB key id, boot-file hashes and benchmark numbers
from a **per-board baseline written for YOUR board** and kept outside the repository: `~/.config/xavier-os/baselines/common.env` (board-wide) and `<profile>.env` (per boot entry),
mode 600, format `dotted.key=value`. The tracked `baselines/*.json` carry only structure and generic expectations; where they point at per-board values they use `@{key}` (e.g.
`root=PARTUUID=@{boot.app_partuuid}`). Lookup order: `XAVIER_VALIDATE_BASELINE_OVERRIDE` (tests) > `<profile>.env` > `common.env` > tracked json. Directory: `XAVIER_BOARD_BASELINES`, else
`~/.config/xavier-os/baselines`, else `/etc/xavier-validate/baselines` on the board (`run_on_board.sh` ships your `*.env` for the run). Fixture mode reads only `XAVIER_BOARD_BASELINES`.

```sh
xavier_os/validate/capture_baseline.sh --host BOARD --profile auto          # read-only probe over ssh; writes common.env and <profile>.env (values are not printed)
xavier_os/validate/capture_baseline.sh --host BOARD --profile primary --bench-pp512 N --bench-tg128 N   # + your own llama-bench reference (GPU-06, CUDX-20)
xavier-os validate --capture-baseline                                      # the same through the CLI
```

Capture from a boot you consider good, once per boot entry you validate, and again after a re-flash, a new kernel build or a new disk. Without a baseline the identity checks report
SKIP "no baseline ...: run capture_baseline.sh" (never PASS, never FAIL), so a stranger's board is judged only on the generic checks until it is captured.

## Layout

| path | what |
| --- | --- |
| `xavier-validate` | runner: profile detection, check loop, text + JSON output, exit codes |
| `lib.sh` | helpers: `ok/bad/warn/na/info/settle/eq`, `rf/rv`, `xrun/xcache` (command access, fixture-aware), `bl/blr` (baselines), `allow_filter` |
| `catalogue.tsv` | the checklist: id, group, profiles, severity, kind, description, how, pass condition (TAB separated; `planned` rows are never executed) |
| `checks.d/NN-<group>.sh` | one `chk_<GROUP>_<NN>` function per catalogue row |
| `baselines/{common,<profile>}.json` | tracked, board-independent expectations (flat JSON, one key per line, `_comment` explains each); per-board values come from the `.env` files above |
| `capture_baseline.sh`, `capture_probe.sh` | workstation command and the read-only probe it sends over ssh; writes the per-board `.env` files |
| `allowlists/` | known-benign journal/dmesg patterns (with max counts), expected listeners, expected world-writable `/dev` nodes |
| `data/cuda_sanity.cu` | device + vector-add + cuBLAS SGEMM used by GPU-03/04/05 (built by the suite with `cuda-12.2-env nvcc -arch=sm_72`, cached in `/var/tmp`) |
| `systemd/` | `xavier-validate.service` + `.timer` (per-boot JSON, **disabled by default, not installed anywhere**) |
| `run_on_board.sh` | host-side wrapper (scp to /tmp, `sudo -n`, fetch result, clean up); `--tier functional` adds the LAN server, helper scripts, artifacts and the guarded `--with-reboots` replay |
| `functional/` | tier 2: `catalogue.tsv`, `lib-func.sh`, `tests.d/NN-<group>.sh` |
| `validate.mk` | the `make validate*` targets (included by `xavier_os/Makefile`) |
| `tests/` | fixture tests: `fixtures.sh` (tier 1 golden trees + one mutation per check), `fixtures_func.sh` + `functional_section.sh` (tier 2: the same plus runner mechanics), `run_tests.sh`, `container_test.sh` |

## Fixture mode and tests

`XAVIER_VALIDATE_ROOT=DIR` prefixes every file read (`DIR/proc/...`, `DIR/sys/...`, `DIR/etc/...`) and answers commands from
`DIR/cmds/<key>.out` (+ optional `<key>.rc`; no file = tool unavailable = rc 127 = SKIP), `key` = the command line with every non-alphanumeric run
turned into `_`. `XAVIER_VALIDATE_BASELINE_OVERRIDE=FILE` overrides baseline keys (the tests use it for the sha256 of the tiny fixture boot files),
`XAVIER_LOCK_DIR` points PKG-03 at a package lock directory, `XAVIER_VALIDATE_BASELINES` / `XAVIER_VALIDATE_ALLOWLISTS` relocate those directories.

```sh
xavier_os/validate/tests/run_tests.sh                       # static (bash -n, shellcheck), golden trees x 6 profiles, one mutation per check (tier 1 and tier 2)
xavier_os/validate/tests/container_test.sh                  # the same in ubuntu:22.04 and archlinux containers (any docker host, nice -n 19)
```

## Adding or changing a check

1. Add the row to `catalogue.tsv` (unique id `GROUP-NN`, profiles, severity, kind, description, how, pass condition).
2. Add `chk_GROUP_NN()` to `checks.d/NN-<group>.sh`: record with `ok`/`bad`/`warn`/`na` (a `bad` is FAIL for a blocker row and WARN for a warn row; `warn`
   is always WARN); read the system only through `rf/rv/have_path/xrun/xcache` and expected values only through `bl/blr` so fixtures and baselines apply.
3. Add the matching golden data to `tests/fixtures.sh` (`g_<group>`) and a `mutate` case that breaks exactly that check. `run_tests.sh` fails when a
   catalogue ID has no function, a function has no row, a golden tree is not all-PASS, or a mutation is not detected.
4. A new baseline value goes into `baselines/*.json` with its source in the `_comment`; a known-benign log line goes into `allowlists/journal.allow`
   with a reason and a max count.

Adding a functional test: row in `functional/catalogue.tsv`, `ft_<GROUP>_<NN>()` in `functional/tests.d/`, every live command in a wrapper function called with
`xrun VAR wrapper args`, its golden answer in `tests/fixtures_func.sh:g_func` and a one-answer failing case in `mutate_func`. `run_tests.sh` fails when a row has no function, a
function has no row, a golden tree is not all-PASS or a test has no detected mutation.

## Per-boot timer

`systemd/xavier-validate.{service,timer}` run the suite 3 min after boot (`--profile auto --no-gpu`) and write `/var/log/xavier-validate/<boot-id>.{json,txt}`.
Install/undo commands are in the service file header. It is not installed on the board; Ansible (the canonical deployment path) can install it from
this directory when the base is declared stable.
