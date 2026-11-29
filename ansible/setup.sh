#!/usr/bin/env bash
# ansible/setup.sh — bootstrap the ansible stack for the first time.
# Creates the uv venv, installs Python deps, installs Galaxy collections/roles.
# Idempotent: re-running just refreshes pinned versions.

set -euo pipefail

cd "$(dirname "$0")"

echo "=== Ansible stack bootstrap ==="

# 1. venv
if [ ! -d .venv ]; then
  echo "[1/4] creating uv venv (Python 3.14)..."
  uv venv .venv --python 3.14
else
  echo "[1/4] .venv already exists"
fi

# 2. activate + Python deps
# ansible-core 2.19.x is the latest with Python 3.8 target support.
# 2.20+ requires Python 3.9+ on the target (Jetson is 3.8.10).
echo "[2/4] installing Python deps (ansible-core 2.19.11, docker 7.2.0, requests 2.34.2)..."
# shellcheck disable=SC1091
source .venv/bin/activate
uv pip install --quiet --upgrade \
  "ansible-core==2.19.11" \
  "docker==7.2.0" \
  "requests==2.34.2"

# 3. Galaxy collections
echo "[3/4] installing Galaxy collections to ./collections..."
mkdir -p collections
ansible-galaxy collection install -r requirements.yml -p ./collections --force

# 4. Galaxy roles
echo "[4/4] installing Galaxy roles to ./roles_galaxy..."
mkdir -p roles_galaxy
ansible-galaxy role install -r requirements.yml -p ./roles_galaxy --force

# 5. verify
echo
echo "=== Verification ==="
ansible --version | head -1
ansible-galaxy collection list 2>&1 | grep -E '(community\.(docker|general)|ansible\.posix)' | head -5
ls roles_galaxy/

echo
echo "Done. To activate:  source ansible/.venv/bin/activate"
echo "Then run:          ansible-playbook playbooks/probe.yml"
