# Reproducible Setup — From Blank Board to Running LLM

> Note: reports and snapshots this document refers to (`docs/research/`, `docs/status/`, `docs/projects/`, `docs/upstream/`, `test/evidence/`, `kernel-mainline/results/`, `AGENTS.md`) are the authors' working records and are **not part of the export**; the facts that matter are stated here.

> Companion to [`AGENTS.md`](../../AGENTS.md) and
> [`docs/decisions/0001-jetpack-5.1.7-and-llama.cpp.md`](../decisions/0001-jetpack-5.1.7-and-llama.cpp.md).
> Every step references a script in `scripts/` and a playbook in `ansible/`
> so the entire procedure is idempotent and re-runnable.

**Target:** Jetson AGX Xavier 32 GB at `<USER>@<BOARD_IP>`.
**BSP:** JetPack 5.1.7 / L4T r35.6.5 / Ubuntu 20.04.
**LLM stack:** llama.cpp via `dustynv/llama_cpp:r35.4.1` container.

> ⚠️ **Do not run mutating playbooks (`power.yml`, `llm.yml`) while the BSP
> upgrade is in progress.** Only `probe.yml` is safe; see [§0.5](#05-board-state).

---

## 0.5 Board state

**Flashed and running.** As of 2026-08-05 the board is on JetPack 5.1.7
(L4T R35.6.5, kernel 5.10.216-tegra, Ubuntu 20.04.6) with the rootfs on
`/dev/nvme0n1p1` and 458 GB free (resized from the 28 GB flash default
via `scripts/post-install/grow_rootfs.sh`). LLM stack installed:
Docker + nvidia runtime + `dustynv/llama_cpp:r35.4.1` pulled, `/mnt/llm-models/`
exists, smoke test passes (`/dev/nvhost-as-gpu` visible in container,
`llama-cli` works).

User choices in effect:
- `nvpmodel` stays at `MODE_15W` (baseline). Do not run `power.yml`.
- NOPASSWD sudo is granted for `<USER>` — ansible runs without `--ask-become-pass`.
- `/usr/local/sbin/resize2fs.new` (e2fsprogs 1.47.3, built from source on
  the Jetson) is kept for any future `FEATURE_C12`-class filesystem resize.

See `docs/research/state-snapshots/post-flash-jp517-20260805.txt` and
`post-resize-nvme-app-20260805-064259Z.txt` for the before/after of the
flash and resize.

---

## 1. Snapshot the current state

```bash
cd <REPO>
./scripts/probe/probe.sh docs/research/state-snapshots/pre-action-$(date +%Y%m%d).txt
# Or via Ansible:
source ansible/.venv/bin/activate
ansible-playbook ansible/playbooks/probe.yml
```

This captures OS, kernel, JetPack, nvpmodel, tegrastats, llm-stack probe.

---

## 2. Flash JetPack 5.1.7 to NVMe

The full physical+host procedure is in **[`docs/setup/flash-playbook.md`](flash-playbook.md)**.
Steps in summary:

| Step | Where | What |
|---|---|---|
| 1 | host | `./scripts/flash/preflight_host.sh --strict` |
| 2 | host | `./scripts/flash/get_bsp.sh` (manual download via developer.nvidia.com) |
| 3 | **board (you)** | Power off → install NVMe M.2 SSD → power on |
| 4 | board | Verify NVMe visible: `ssh ... 'lsblk'` |
| 5 | **board (you)** | Power off → recovery-mode button + power → USB-C to host |
| 6 | host | `./scripts/flash/flash_xavier.sh --nvme` |
| 7 | host | `./scripts/flash/verify_post_flash.sh` |
| 8 | host | `git tag -a state/jp5.1.7-...` then Ansible playbooks |

After flash, the Jetson boots from eMMC (kernel + initrd) and pivots root to NVMe.

---

## 3. First-boot configuration

Once the board is reachable via SSH:

```bash
# 3.1 Re-snapshot post-flash
./scripts/probe/probe.sh docs/research/state-snapshots/post-flash-jp5.1.7-$(date +%Y%m%d).txt
# Or via Ansible:
source ansible/.venv/bin/activate
ansible-playbook ansible/playbooks/probe.yml

# 3.2 Grow the rootfs to fill the NVMe (28 GB → 458 GB)
# The flash leaves a 28 GB ext4 on /dev/nvme0n1p1 even when the NVMe
# is much bigger. The partition already spans the disk; only the
# filesystem needs growing. The script builds e2fsprogs 1.47.3 from
# source on the Jetson because focal's 1.45.5 can't read the
# FEATURE_C12 flag the host's mkfs.ext4 set.
./scripts/post-install/grow_rootfs.sh

# 3.3 Power mode + max clocks + swap + zram
# (Shell fallback)
./scripts/hacks/jetson-xavier-setup.sh
# (Ansible — preferred, idempotent + dry-runnable)
# SKIP if user wants to keep MODE_15W baseline.
ansible-playbook ansible/playbooks/power.yml

# 3.4 LLM stack bootstrap (Docker + jetson-containers + first llama.cpp run)
# (Shell fallback)
./scripts/post-install/bootstrap_llm.sh
# (Ansible — preferred)
ansible-playbook ansible/playbooks/llm.yml
```

The `bootstrap_llm.sh` script does:
1. Installs Docker + nvidia-container-runtime.
2. Configures Docker daemon to use the nvidia runtime.
3. Sets `vm.swappiness=10`.
4. Clones `dustynv/jetson-containers` and runs `install.sh`.
5. Pulls `dustynv/llama_cpp:r35.4.1`.
6. Pulls `dustynv/ollama:r35.4.1` (optional).
7. Snapshots final state.

The Ansible playbooks split this into discrete roles (`xavier_power`,
`xavier_memory`, `xavier_docker`, `xavier_llm`), each with `ansible.builtin`
and `community.docker` modules that are idempotent and produce a real diff
via `--check --diff`.

---

## 4. Download the default model

The pinned default is **Gemma 4 12B QAT Q4_0** (~7 GB main + ~175 MB
mmproj, fits the Xavier's 32 GB shared memory). One command downloads
both files into `/mnt/llm-models/` idempotently:

```bash
./scripts/llm/setup_default_model.sh
```

Override per-run via env vars:

```bash
LLM_HF_REPO=other/repo LLM_GGUF=other.gguf ./scripts/llm/setup_default_model.sh
```

The defaults live in `ansible/inventory/group_vars/all.yml` under
`llm_default_*`. See `docs/llm/gemma-4-12b.md` for the full model card
(why QAT Q4_0, memory budget, multimodal notes).

## 5. Run the model

```bash
# Text-only (uses defaults from group_vars: Gemma 4 12B, ctx=4096, 8 threads)
./scripts/llm/run_llama_cpp.sh --prompt "Explain sm_72 vs sm_89 in 2 sentences."

# Multimodal — describe an image
./scripts/llm/run_llama_cpp.sh --image /path/to/photo.jpg \
                                --prompt "What's in this image?"

# Override model or parameters
./scripts/llm/run_llama_cpp.sh --ctx 8192 --threads 8 --temp 0.3 \
  --prompt "Write a haiku about Volta"

# Benchmark prompt-eval + generation tok/s (5 reps, markdown table)
./scripts/llm/bench.sh
```

A successful first run writes a `state-snapshots/first-llama-*.txt` and
prints tok/s to stdout. `bench.sh` with no args uses the default model
at ctx=4096 — compare runs across quantizations, context sizes, and
power modes (MODE_15W vs MAXN).

---

## 6. Promote to a service (optional)

If you want the LLM listening on a port:

```bash
# Option A: llama.cpp server mode (OpenAI-compatible API on port 8080)
./scripts/llm/run_llama_cpp.sh --server --port 8080

# From any client on the LAN:
curl http://<BOARD_IP>:8080/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{
    "messages": [
      {"role": "user", "content": "Explain sm_72 vs sm_89 in one sentence."}
    ]
  }'

# Option B: Ollama (UX wrapper, different API)
docker run --runtime nvidia --rm -d -p 11434:11434 \
  -v /mnt/llm-models:/models \
  dustynv/ollama:r35.4.1
curl http://localhost:11434/api/generate -d '{
  "model": "llama3.1:8b-instruct-q4_K_M",
  "prompt": "Hello",
  "stream": false
}'
```

---

## 6. Tag the new state

```bash
git tag -a state/jp5.1.7-$(date +%Y%m%d) -m "JetPack 5.1.7, llama.cpp container, post-upgrade"
```

This makes the progression of board states inspectable.

---

## Reverting (if anything goes wrong)

The flash wrote to NVMe. The eMMC was **not** modified. To revert:

1. `ssh <USER>@<BOARD_IP> 'sudo nvbootctl -p emmc'` (or simply physically
   remove the NVMe SSD).
2. Reboot — falls back to eMMC with the original JetPack 4.3.

See `docs/research/state-snapshots/` for the original snapshot.

---

## What to do if JetPack 5.1.7 stops working

- Boot from NVMe fails → check `dmesg` for `tegra_memmap` errors; possibly a memory carveout issue ([hacks.md §1](../research/hacks.md)).
- llama.cpp is slow to load → verify `-DCMAKE_CUDA_ARCHITECTURES=72` (the build is in the container, but the slow-load path is fixed by dustynv's tag).
- Permission errors on `/sys/kernel/debug` → run as `sudo` or via `sudo -E` (jetpack-nixos approach).
- Newer JetPack 5.x release → re-run from §2 with the new tarball URL.

---

## Repeated runs

This whole procedure is idempotent. Re-run any step:

```bash
# Just re-snapshot (always safe)
./scripts/probe/probe.sh
# Or:
ansible-playbook ansible/playbooks/probe.yml

# Grow rootfs to fill NVMe (no-op if already at full size; rebuilds
# /usr/local/sbin/resize2fs.new only if missing)
./scripts/post-install/grow_rootfs.sh

# Re-apply power mode + clocks + swap (idempotent)
./scripts/hacks/jetson-xavier-setup.sh
# Or:
ansible-playbook ansible/playbooks/power.yml

# Re-run LLM stack install (idempotent — apt-get install and docker pull are safe)
./scripts/post-install/bootstrap_llm.sh
# Or:
ansible-playbook ansible/playbooks/llm.yml

# Download default model (no-op if files already in /mnt/llm-models)
./scripts/llm/setup_default_model.sh

# Dry-run: see what would change without applying
ansible-playbook ansible/playbooks/site.yml --check --diff --tags power
```

---

## References

- **[`docs/setup/flash-playbook.md`](flash-playbook.md)** — full step-by-step (physical + host) for the BSP flash
- [`docs/research/os-cuda.md`](../research/os-cuda.md) — version matrix
- [`docs/research/llm-inference.md`](../research/llm-inference.md) — engine ranking
- [`docs/research/hacks.md`](../research/hacks.md) — community tuning
- [`docs/research/reproducible.md`](../research/reproducible.md) — provisioning options
- [`docs/decisions/0001-jetpack-5.1.7-and-llama.cpp.md`](../decisions/0001-jetpack-5.1.7-and-llama.cpp.md) — decision rationale
- [NVIDIA L4T R35.6.5 release notes](https://docs.nvidia.com/jetson/archives/r35.6.5/ReleaseNotes/Jetson_Linux_Release_Notes_r35.6.5.pdf)
- [RidgeRun — Boot from NVMe](https://developer.ridgerun.com/wiki/index.php/How_to_flash_and_boot_a_Jetson_from_NVMe_SSD)
- [dusty-nv/jetson-containers](https://github.com/dusty-nv/jetson-containers)
