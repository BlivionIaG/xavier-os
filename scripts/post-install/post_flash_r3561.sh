#!/bin/bash
# Post-flash setup for Xavier after re-flash to r35.6.1
# Run this AFTER scripts/flash/reflash_r3561.sh completes
# This script runs ON THE JETSON (via ssh)

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

echo "=========================================="
echo "  Xavier Post-Flash Setup (r35.6.1)"
echo "=========================================="
echo

# Step 1: Verify L4T version
echo "=== Step 1: Verify r35.6.1 ==="
cat /etc/nv_tegra_release
echo

# Step 2: Resize rootfs to fill NVMe
echo "=== Step 2: Resize rootfs (458 GB) ==="
if [ ! -f /usr/local/sbin/resize2fs.new ]; then
    echo "Building resize2fs 1.47.3 (system 1.45.5 can't handle FEATURE_C12)..."
    sudo apt-get install -y build-essential libext2fs-dev 2>&1 | tail -5
    cd /tmp
    wget -q https://download.kernel.org/pub/linux/kernel/people/tytso/e2fsprogs/v1.47.3/e2fsprogs-1.47.3.tar.xz
    tar -xf e2fsprogs-1.47.3.tar.xz
    cd e2fsprogs-1.47.3
    ./configure --prefix=/usr/local 2>&1 | tail -3
    make -j8 2>&1 | tail -3
    sudo make install
    sudo cp /usr/local/sbin/resize2fs /usr/local/sbin/resize2fs.new
    cd /
fi
echo "Running grow_rootfs.sh..."
sudo "$REPO_DIR/scripts/post-install/grow_rootfs.sh"
echo

# Step 3: Reboot to apply rootfs resize
echo "=== Step 3: Reboot for rootfs resize ==="
sudo reboot
echo "Board rebooting... wait 30s then reconnect"
sleep 30
echo

# Step 4: NOPASSWD sudo (for the account running this script)
ME="$(id -un)"
echo "=== Step 4: NOPASSWD sudo for $ME ==="
echo "$ME ALL=(ALL) NOPASSWD: ALL" | sudo tee "/etc/sudoers.d/90-$ME-nopasswd"
sudo chmod 440 "/etc/sudoers.d/90-$ME-nopasswd"
echo

# Step 5: Install CUDA 12.4 toolkit (corupta confirmed on r35.6.1)
echo "=== Step 5: Install CUDA 12.4 toolkit ==="
wget -q https://developer.download.nvidia.com/compute/cuda/repos/ubuntu2004/arm64/cuda-keyring_1.1-1_all.deb
sudo dpkg -i cuda-keyring_1.1-1_all.deb
sudo apt update
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    cuda-toolkit-12-4 cuda-cudnn-9-4 2>&1 | tail -10
echo
echo "Verify CUDA 12.4 nvcc:"
/usr/local/cuda-12.4/bin/nvcc --version
echo
echo "Verify CUDA 12.4 runtime (deviceQuery):"
/usr/local/cuda-12.4/extras/demo_suite/deviceQuery 2>&1 | head -15
echo

# Step 6: Re-install llama.cpp via Ansible
echo "=== Step 6: Re-install llama.cpp via Ansible ==="
# Need to copy Ansible stack to the new system
# (run from HOST after this script completes)
echo "TODO: Run from HOST: ansible-playbook -i ansible/inventory/hosts.yml ansible/playbooks/build_llama_cpp.yml"
echo

# Step 7: Re-download model
echo "=== Step 7: Re-download Gemma 4 12B model ==="
echo "TODO: Run from HOST: bash $REPO_DIR/scripts/llm/setup_default_model.sh"
echo

echo "=========================================="
echo "  Post-flash setup complete!"
echo "=========================================="
echo
echo "Remaining tasks (run from HOST):"
echo "  1. ansible-playbook -i ansible/inventory/hosts.yml ansible/playbooks/probe.yml"
echo "  2. ansible-playbook -i ansible/inventory/hosts.yml ansible/playbooks/build_llama_cpp.yml"
echo "  3. bash scripts/llm/setup_default_model.sh"
echo "  4. bash scripts/llm/bench.sh  (verify perf matches pre-reflash)"
echo "  5. Build PyTorch 2.7+ from source against CUDA 12.4 (see docs/projects/xavier-modern-stack.md)"
