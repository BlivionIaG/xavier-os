# Ansible stack — Jetson AGX Xavier

> Apply updates, install Docker, deploy the LLM stack — all declarative, all
> idempotent, all dry-runnable with `ansible-playbook --check`.

---

## Versions (verified 2026-08-03)

| Component | Version |
|---|---|
| Python (venv) | 3.14.3 |
| `ansible-core` | 2.19.11 |
| `community.docker` collection | 5.2.1 |
| `community.general` collection | 13.2.0 |
| `ansible.posix` collection | 2.2.2 |
| `geerlingguy.docker` role | 8.0.0 |
| `docker` Python SDK | 7.2.0 |
| `requests` | 2.34.2 |

### Why ansible-core 2.19.11 and not 2.21.2

`ansible-core` 2.20+ requires **Python 3.9+ on the target**. The Jetson has
Python 3.8.10 (Ubuntu 18.04 and 20.04 both ship 3.8). The latest 2.19.x
release — 2.19.11 — is the last that supports Python 3.8 targets. When/if we
move the Jetson to Ubuntu 22.04 (Python 3.10+), bump to 2.21.x.

`requirements.yml` pins all of these. Re-verify with the commands in that file.

---

## First-time bootstrap

```bash
cd <REPO>/ansible

# 1. Create the venv (Python 3.14 from system).
uv venv .venv --python 3.14

# 2. Activate and install Python deps.
source .venv/bin/activate
uv pip install ansible-core==2.21.2 docker==7.2.0 requests==2.34.2

# 3. Install Galaxy collections + roles.
ansible-galaxy collection install -r requirements.yml -p ./collections
ansible-galaxy role install -r requirements.yml -p ./roles_galaxy
```

Or, all-in-one:
```bash
uv venv .venv --python 3.14 && \
  source .venv/bin/activate && \
  uv pip install -r requirements.txt 2>/dev/null; \
  uv pip install ansible-core==2.21.2 docker==7.2.0 requests==2.34.2 && \
  ansible-galaxy install -r requirements.yml -p ./collections --force && \
  ansible-galaxy role install -r requirements.yml -p ./roles_galaxy --force
```

A `setup.sh` script in this directory automates the above.

---

## Which board (inventory)

`inventory/hosts.yml` holds no address. It reads the board from the environment, so export these first
(or keep them in `~/.config/xavier-os/config` and `export` them from there):

```bash
export XOS_BOARD_IP=<BOARD_IP>      # address of the board
export XOS_USER=<USER>              # login account on the board (also the `xavier_user` variable)
export XOS_SSH_KEY=<KEY_FILE>       # optional: private key; empty = ssh-agent / ssh config
```

Without `XOS_BOARD_IP` or `XOS_USER`, a playbook stops with a message naming the variable.

---

## Day-to-day use

```bash
# Always activate the venv first.
source ansible/.venv/bin/activate

# Test connectivity.
ansible xavier -m ansible.builtin.ping

# Snapshot current state (no mutation).
ansible-playbook playbooks/probe.yml

# Apply JUST the power + memory tweaks.
ansible-playbook playbooks/power.yml

# Apply JUST the LLM stack (Docker + llama.cpp).
ansible-playbook playbooks/llm.yml

# Apply everything.
ansible-playbook playbooks/site.yml

# Dry-run (no changes).
ansible-playbook playbooks/site.yml --check --diff

# Scope to a tag.
ansible-playbook playbooks/site.yml --tags power
```

---

## Roles

| Role | Purpose |
|---|---|
| `xavier_probe` | Run `scripts/probe/probe.sh` and write a snapshot. |
| `xavier_power` | `nvpmodel -m 0`, `jetson_clocks`, install `jetson-stats`. |
| `xavier_memory` | Disable zram; create NVMe swap file; set `vm.swappiness`. |
| `xavier_docker` | Install Docker (via `geerlingguy.docker`) + nvidia runtime config. |
| `xavier_llm` | Clone `jetson-containers`; pull `dustynv/llama_cpp`; smoke-test GPU. |

All roles are **idempotent** — re-running is a no-op once the state matches.

---

## Layout

```
ansible/
├── ansible.cfg
├── requirements.yml          # pinned versions
├── inventory/
│   ├── hosts.yml
│   └── group_vars/all.yml
├── playbooks/
│   ├── site.yml              # full stack
│   ├── probe.yml             # snapshot only
│   ├── power.yml             # power + memory
│   └── llm.yml               # docker + llm
├── roles/
│   ├── xavier_probe/
│   ├── xavier_power/
│   ├── xavier_memory/
│   ├── xavier_docker/
│   └── xavier_llm/
├── collections/              # gitignored — installed by ansible-galaxy
├── roles_galaxy/             # gitignored — installed by ansible-galaxy
└── .venv/                    # gitignored — Python venv (uv)
```

---

## Adding a new Jetson

1. Add a host entry to `inventory/hosts.yml` under `jetsons:`.
2. (Optional) Add `inventory/host_vars/<new-name>.yml` for per-host overrides.
3. Run `ansible-playbook playbooks/site.yml -l <new-name>`.

---

## Variables you can override

All variables live in `inventory/group_vars/all.yml`. Override at the CLI:

```bash
# Run in 10W mode instead of MAXN.
ansible-playbook playbooks/site.yml --extra-vars "nvpmodel_mode=1"

# Also install Ollama.
ansible-playbook playbooks/site.yml --extra-vars "llm_install_ollama=true"

# Bigger swap.
ansible-playbook playbooks/site.yml --extra-vars "swap_file_size=32G"
```

---

## What Ansible gives us over the existing shell scripts

| Feature | Bash scripts | Ansible |
|---|---|---|
| Idempotence | Mostly yes, but "always run" payload | Native, declarative |
| Dry-run | `bash -n` (syntax only) | `--check` (real semantic check) |
| State diff | No | `--diff` shows what changed |
| Restart gating | Hand-coded `creates:` | Native handlers |
| Multi-host | Per-host loop required | Inventory + grouping |
| Vault | No | Available when needed |

The shell scripts in `scripts/` remain as a fallback and a single-file "do the
thing" path for ad-hoc work.
