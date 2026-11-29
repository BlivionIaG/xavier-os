# Scrub: what must not leave this repository, and how it is checked

Status: audit of 2026-11-13 on HEAD (248 commits) plus the working tree. Owner: ShipLicense. Nothing here was published, pushed or sent anywhere; the git history was **not** rewritten.

This document is the policy and the findings for the privacy / secret side of an export (the licence side is `LICENSES.md`). The tool is `xavier_os/ship/scrub/scrub_check.sh`; the exclusion list is `xavier_os/ship/manifest/export-exclude.txt`; the reviewed allowlist is `xavier_os/ship/scrub/allowlist.txt`.

## 1. Policy

1. **Secrets never ship, and are never printed.** Private keys, tokens, password files, signing keys, ssh private-key files, certificates with private parts. The scanner prints only the first two characters and the length of a match (`ab..(17)`), and `--history` prints commit ids only.
2. **Identity of a real machine, person, disk or account never ships.** The board's host name, its login account, its addresses and MAC, its disk and partition UUIDs, the build host's name and user, ssh key *file names*, device serial numbers. These are **rewritten in the source** (parameter, `<PLACEHOLDER>`, or a documented default), not allowlisted.
3. **NVIDIA-derived bytes never ship** (see `LICENSES.md`): no `*.deb`, no libcuda, no firmware, nothing extracted from the L4T userland, no dumps derived from NVIDIA's stock kernel Image.
4. **The allowlist holds only** network masks and RFC 5737/7042 documentation values, public constants (UUIDs, well-known MACs), placeholder e-mail addresses, public contact addresses in third-party patch headers, and reviewed synthetic test fixtures. Every entry has a comment saying why. `scrub_check.sh --check-allowlist` validates the file; the allowlist file itself is never scanned.
5. **A passing scrub is necessary, not sufficient.** Read the export MANIFEST before handing a tree to anyone; screenshots and binary files need a human.
6. **History is a separate problem.** An export is built from the committed tree at one revision, never from `.git`. Whoever clones this repository (as opposed to receiving an export) receives everything in section 4; if the repository is ever made public, a history rewrite or a fresh-root export is a decision for the owner, not something this audit did.

## 2. The tool

```
scrub_check.sh [options] DIR            scan a tree (a staged export, or the repository)
  --allowlist FILE | --no-allowlist      default: allowlist.txt next to the script
  --literals FILE                        extra exact strings to hunt (e.g. a known password), one per line
  --max-size BYTES  --summary            size limit for BIG_FILE; per-class totals and busiest directories
  --history DIR [--history-full]         commit ids per class over all refs (never values)
  --check-allowlist  --list-classes  --self-test
exit: 0 clean | 1 findings | 2 usage error or unreadable input
```

It needs bash 4 or newer (the system bash of macOS is 3.2 and exits 2 with a message). Classes (`--list-classes`):

| Severity | Classes |
|---|---|
| critical | PRIVATE_KEY, TOKEN, SECRET_FILE (a file whose *name* says secret: key, pem, id_*, known_hosts, authorized_keys, serial-password, signing key ...), LITERAL |
| high | PASSWORD, PASSWORD_HASH, SSH_PUBKEY, SERIAL_ID, BINARY_BLOB, NVIDIA_NAME, GIT_DIR |
| medium | HOSTKEY_FP, CERT_PEM, CLOUD_ID, MAC, PRIVATE_IP, HOSTNAME, USERNAME, BIG_FILE, MEDIA, SCRATCH, IGNORED_PRESENT, SYMLINK_OUT |
| low | UUID, EMAIL, SSH_KEYPATH, ODD_PATH |

Exercised: `bash xavier_os/ship/scrub/tests/run_tests.sh` ran the scrub self-test (synthetic trees with one trigger per class, masking, allowlist kinds, history), the allowlist check, a clean scan of the scrub directory itself, and the manifest checks: **all passed** on 2026-11-13 (macOS, bash 5.3, BSD grep/awk). Not exercised: Linux/GNU userland, bash 4.x, aarch64 hosts `[UNTESTED]`.

## 3. Findings (what the scan reports on this repository)

### 3.1 Whole working tree

`scrub_check.sh --summary .` (1483 files, allowlist applied, 38 s) - the working tree includes untracked work in progress of other agents and ignored local directories:

| Class | Findings | Files | Class | Findings | Files |
|---|---:|---:|---|---:|---:|
| USERNAME | 12466 | 257 | SSH_KEYPATH | 48 | 29 |
| HOSTNAME | 1636 | 317 | MEDIA | 26 | 13 |
| UUID | 1050 | 184 | IGNORED_PRESENT | 12 | 12 |
| PRIVATE_IP | 523 | 158 | SECRET_FILE | 10 | 10 |
| MAC | 165 | 85 | BINARY_BLOB | 6 | 5 |
| EMAIL | 82 | 62 | PASSWORD | 5 | 5 |
| HOSTKEY_FP | 62 | 54 | SERIAL_ID | 2 | 2 |
| SCRATCH | 2 | 2 | PRIVATE_KEY | 1 | 1 |
| BIG_FILE | 1 | 1 | GIT_DIR | 1 | 1 |

About 96 % of USERNAME, 92 % of UUID and 90 % of HOSTKEY_FP findings are under `docs/research/` (board evidence; excluded from exports). Zero findings for TOKEN, PASSWORD_HASH, SSH_PUBKEY, CERT_PEM, CLOUD_ID, NVIDIA_NAME, SYMLINK_OUT after review (the allowlist covers the reviewed fixtures).

Key facts:

- **No private key, token, certificate or cloud/VPN identifier** exists in the committed tree or in any commit. The one PRIVATE_KEY hit is the header string of a test fixture built by the installer test-suite (`xavier_os/ship/tests/run_tests.sh`, owner ShipInstaller) and must be assembled at run time from two pieces so the file itself does not match.
- **PASSWORD (5 hits, all reviewed, values not repeated here):** `AGENTS.md:241`, `docs/projects/post-recovery-runbook.md:87`, `docs/research/omarchy-port/07-phase-c-prep.md:154` (only names the file that holds the serial password, not the value), `scripts/flash/initrd_shell.sh:11` (a short credential in a comment, in an exported path), `xavier_os/scripts/omarchy/sweep_desktop.sh:401` (prose, false positive; reword so it stops matching). `AGENTS.md:241` and the post-recovery runbook describe a weak initial login credential of the board that, per `AGENTS.md`, the maintainer changed after flashing `[INFERENCE for the runbook]`; both are excluded paths.
- **The serial-console password** (a 20-character secret kept in a file on the build host) was compared with the whole working tree and with the full diff of the 247 commits that existed at the time (HEAD `02ef605`) by feeding it to `git grep` over stdin in memory only (never printed or written): **0 hits** in files, **0 hits** in history. The task brief called it "21-byte": the file is 20 bytes of text plus the line feed `[INFERENCE: that is the difference]`.
- **SERIAL_ID (2):** one monitor serial in an EDID dump (`docs/research/omarchy-port/28-evidence/`), one NVMe serial in a SMART report (`docs/research/state-snapshots/`). Both excluded.
- **PASSWORD_HASH / SSH_PUBKEY (allowlisted after review):** `xavier_os/scripts/migrate/test_migrate_fixture.sh` holds a synthetic hash with salt `fixturesalt`; `xavier_os/ansible/test/container-test.sh` holds a synthetic public key whose comment is `test@example` and which matches none of the maintainer's local public keys.
- **SECRET_FILE (10):** ten `passwd.txt.diff` evidence files under `docs/research/omarchy-port/25-evidence/remove-test/` (diffs of the system account table in a test; excluded with `docs/research/`).
- **BINARY_BLOB / BIG_FILE / MEDIA (all under `docs/research/`, excluded):** a gzip of probe traces (`benchmarks/probe-x1/probe-x1-traces.tar.gz`, 31 entries of traces and scripts), a 128 KiB dump of the board's UEFI variable store (`state-snapshots/uefi_variables-mmcblk0p39-pre-fix-20261110.bin`, strings show only firmware/board model names; unreviewed), three serial-console captures with control bytes, a 1.8 MB TV screenshot (`25-evidence/tv-boot-1080p.png`), 26 screenshots in total. Screenshots show the desktop, host names and addresses: **each must be viewed by a human** before any could be released; none is in an export.
- **IGNORED_PRESENT (12):** locally present, git-ignored: `.omo/`, four directories under `ansible/` (`.venv`, `collections`, `roles_galaxy`, `.facts_cache`), six validation `*.artifacts` directories under `docs/research/benchmarks/validation/`, `xavier_os/gpu-open/nvk-nvgpu/build/`. The exporter works from `git ls-files`, so they never travel; do not `cp -r` the working directory.
- **NVIDIA-derived tracked files:** no tracked `*.deb`, `*.so`, firmware or `*.pem`. `xavier_os/kernel/reports/image-symbols-only-in-stock.txt` is a symbol list derived from NVIDIA's stock Image (excluded with `xavier_os/kernel/reports/`). `xavier_os/gpu-open/nouveau-gv11b/reference/` holds third-party patch mails (e-mail addresses, someone else's work; excluded). Names such as nvgpu/gv11b in `gpu-open/nouveau-gv11b` and `gpu-open/nvhost-ctrl` are our own sources about NVIDIA hardware (allowlisted by path after review, NVIDIA_NAME).

### 3.2 What an export would still contain

Simulation (2026-11-13): `git ls-files` at HEAD (1462 files), minus `export-exclude.txt` (41 rules) leaves **648 files, 814 excluded**. The scan of that staged tree gives **883 findings in 179 files** (EMAIL 11, HOSTKEY_FP 5, HOSTNAME 304, MAC 25, PASSWORD 2, PRIVATE_IP 89, SSH_KEYPATH 29, USERNAME 349, UUID 69) and exit code 1. **So an export built today fails the gate on purpose**; the findings below are files to rewrite. No critical class (keys, tokens, secret-named files) remains; PASSWORD (2: the flash-helper comment and the prose line) is the only high class left.

Files that must be **rewritten** (directory: files, findings):

| Path | Files | Findings | What is in it |
|---|---:|---:|---|
| `xavier_os/scripts/migrate` | 6 | 97 | board partition UUID defaults, account, host names |
| `xavier_os/scripts/omarchy` | 7 | 95 | account name, host names, addresses in sweep/install helpers |
| `xavier_os/scripts/usb` | 21 | 72 | host name, UUIDs, MAC defaults of the bootstrap key |
| `xavier_os/validate/tests` | 3 | 66 | fixtures with real account, addresses, names |
| `docs/decisions` | 11 | 55 | ADRs mention host names, MAC, accounts (ShipDesign decides which ADRs ship) |
| `scripts/llm` | 5 | 45 | Ubuntu-era LLM scripts (scope decision, see 3.3) |
| `scripts/flash` | 11 | 42 | flash helpers: account, build-host name, one credential comment |
| `xavier_os/lock` | 8 | 36 | `where` / `note` columns name the build host |
| `xavier_os/packages/omarchy-desktop` | 5 | 33 | patches and PKGBUILD mention the account |
| `xavier_os/validate` | 5 | 30 | runner defaults |
| `xavier_os/packages/omarchy` | 7 | 27 | boot fixtures with real PARTUUIDs, names |
| `xavier_os/kernel-mainline` | 6 | 25 | `MANIFEST.md` etc. name the build host |
| `docs/setup` | 2 | 21 | Ubuntu-era setup notes with addresses |
| `xavier_os/validate/baselines` | 7 | 19 | JSON baselines of one board (UUIDs, names): regenerate or placeholder |
| `xavier_os/kernel` | 5 | 19 | build notes and scripts naming the build host |
| `xavier_os/Makefile` | 1 | 16 | defaults for the build host and board (parameterise: variables, no default) |
| `scripts/post-install` | 5 | 16 | Ubuntu-era (scope decision) |
| `xavier_os/REPRODUCE.md` | 1 | 12 | names the build host, board address and key file |
| `xavier_lite/` | 8 | 31 | separate Python service (scope decision) |
| `README.md`, `CONTRIBUTING.md`, `LICENSE` | 3 | 9 | `LICENSE` carries the maintainer's login handle in the Apache boilerplate copyright line; owner decides the name to use |
| `ansible/inventory`, `xavier_os/ansible/{inventory,group_vars,roles,test}` | 6 | about 20 | inventory with the real board address, user and MAC; `group_vars/all.yml` with real PARTUUID, hostname, OUI |
| remaining `xavier_os/{gpu-composite,gpu-open,display-spec,validate/*}`, `scripts/{hacks,probe,ci}`, `docs/llm` | about 20 | about 60 | single mentions |

Constants that are **functional defaults today** and must become parameters (not merely redacted), otherwise a second user's migration guard refuses or targets the wrong disk: the NVMe root PARTUUID guard (`xavier_os/scripts/migrate/common.sh`, `xavier_os/ansible/group_vars/all.yml`, `xavier_os/validate/baselines/*.json`, `xavier_os/display-spec/tests/fixtures/extlinux.l4.conf`, `xavier_os/packages/omarchy/test/boot-fixture-test.sh`), the board host name and the NVIDIA OUI MAC prefix used as default (`build_rootfs.sh`, Ansible, validation), the board address and login in `xavier_os/ansible/inventory/hosts.yml`, the board login in the `scripts/` helpers. `xavier_os/packages/l4t-r36/xavier-userland-select/PKGBUILD` and `xavier_os/packages/omarchy/omarchy-jetson-platform/PKGBUILD` carry the maintainer's repository URL in `url=`; use the final project URL once one exists (not decided here).

### 3.3 Files to exclude (already in `export-exclude.txt`) and scope calls

Excluded as private or board evidence: `AGENTS.md` (agent instructions with the board's address, credential notes and key file name; replaced by `xavier_os/ship/export/AGENTS-public.md`), `.omo/`, `.codegraph/`, `.env*`, `docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, the `test/evidence`, `test/results`, `results`, `evidence` and `reports` directories under `xavier_os/` listed in the file, `xavier_os/gpu-open/nouveau-gv11b/reference/`, and the name-based safety net (`*.deb`, `*.tbz2`, `*.gguf`, `*.pem`, `*.key`, `libcuda*`, `*.ko`, `*.so*`, `*.eml` evidence ...).

Not excluded by the scrub because they are scope decisions for ShipDesign (they are public-safe once rewritten, but belong to the Ubuntu-era product, not the Arch/Omarchy path): root `ansible/` (Ubuntu), `xavier_lite/`, `scripts/post-install`, `scripts/llm`, `docs/setup`, `docs/llm`, and which `docs/decisions/` ADRs ship. If they are dropped, add them to `export-exclude.txt` and roughly a third of the residual findings disappear.

## 4. Git history (commit ids only)

A clone carries these. 248 commits on all refs, author and committer of every commit is the placeholder `agent@local`, so no personal e-mail address is in commit metadata. `scrub_check.sh --history .`, 41 s.

| Class | Commits | Ids (oldest first where more than three) |
|---|---:|---|
| PRIVATE_KEY, TOKEN, CERT_PEM, CLOUD_ID | 0 | none |
| PASSWORD | 5 | `be8df73` `9ab5634` `9629b1e` `2c2382a` `ef96803` |
| PASSWORD_HASH (synthetic fixture) | 1 | `c56130d` |
| SSH_PUBKEY (synthetic fixture) | 1 | `dda76d4` |
| SERIAL_ID | 2 | `3945038` `6c09282` |
| HOSTKEY_FP | 19 | `2275ac4` `a039812` `9ab5634` ... `ae99109` `eaa8043` `b23b914` |
| MAC | 28 | `9ab5634` `66ea7d4` `1fbea9d` ... `34b7af5` `ae99109` `eaa8043` |
| PRIVATE_IP | 75 | `73ced2c` `71bf574` `f7eb144` ... `34b7af5` `3aed962` `b2a6260` |
| HOSTNAME | 105 | `d67ccbb` `15b1ee6` `f7eb144` ... `34b7af5` `1b75ef8` `3aed962` |
| USERNAME | 87 | `73ced2c` `71bf574` `f7eb144` ... `34b7af5` `1b75ef8` `3aed962` |
| UUID | 44 | `4f447d5` `1fbea9d` `e9c810a` ... `34b7af5` `ae99109` `eaa8043` |
| EMAIL | 31 | `c63dc6f` `4f447d5` `57d7d57` ... `ae99109` `eaa8043` `dc2e5bb` |
| SSH_KEYPATH | 24 | `1fbea9d` `ef96803` `d2e75d6` ... `34b7af5` `b2a6260` `ae99109` |

Mapping of the PASSWORD commits to files (all reviewed): `ef96803` (`AGENTS.md`, Aug 2026), `2c2382a` (the post-recovery runbook) and `9629b1e` (a flash-helper comment) each contain a short, weak credential; whether any of them still applies is for the maintainer to say; `9ab5634` names the serial-password file (not its value); `be8df73` is prose.

Binary or secret-named files ever added: `9629b1e` the UEFI variable-store dump; `a80d57e` the probe-traces archive; `dbfde8a` ten `passwd.txt.diff` files; `e747cdb` third-party patch mails with e-mail addresses; `4f2f565` the nvhost-ctrl sources (our code, named like NVIDIA code). Only blob over 1 MiB anywhere in history: `docs/research/omarchy-port/25-evidence/tv-boot-1080p.png` (1,786,582 bytes).

Not rewritten, by instruction. **Consequence:** a *clone* of this repository must never be handed to another person; only an export (`xavier-os export`) is shareable. If the repository itself is ever to be published, rotate or retire the board's initial credential and decide between history rewrite and a fresh-root repository first.

## 5. Procedure before any export

1. `bash xavier_os/ship/scrub/tests/run_tests.sh` (tool and manifest self-tests).
2. `xavier-os export --out DIR` (it stages `git ls-files`, applies `export-exclude.txt`, runs `scrub_check.sh` on the staged tree and fails on exit 1).
3. Read `DIR/MANIFEST`; for any file not previously reviewed, read it.
4. `bash xavier_os/ship/manifest/check_manifest.sh --verify-lock` (every hashed pin in `inputs.lock` has a licence row, nothing NVIDIA is SHIP-OK).
5. Re-run the serial-password and any other known-secret check with `--literals FILE` (the file stays outside the tree).

Residual risk `[INFERENCE]`: regex classes cannot find a secret they were not written for (an unusual token format, a password in prose, a base64 blob); the 20-character serial password check above is by exact value, the rest is by pattern.
