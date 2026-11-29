#!/usr/bin/env bash
# publish_podman_cdi.sh - Derive a world-readable, rootless-compatible CDI spec (/run/cdi/xavier.json)
# from xavier-docker-cdi.service's /run/xavier-docker-cdi/xavier.json.
set -euo pipefail

SRC=${1:-/run/xavier-docker-cdi/xavier.json}
DST=${2:-/run/cdi/xavier.json}

[[ -r $SRC ]] || { echo "publish_podman_cdi.sh: missing readable $SRC" >&2; exit 2; }
mkdir -p "$(dirname "$DST")"
tmp=$(mktemp "$(dirname "$DST")/.xavier.json.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT

python3 - "$SRC" "$tmp" <<'PY'
import json, os, sys

src, dst = sys.argv[1], sys.argv[2]
with open(src, encoding="utf-8") as f:
    data = json.load(f)

for dev in data.get("devices", []):
    edits = dev.get("containerEdits", {})
    edits.pop("additionalGids", None)
    for node in edits.get("deviceNodes", []):
        node.pop("gid", None)

nvml = "/usr/local/lib/libnvidia-ml.so.1"
if os.path.exists(nvml):
    cedits = data.setdefault("containerEdits", {})
    mounts = cedits.setdefault("mounts", [])
    host_nvml = os.path.realpath(nvml)
    # Do not mount inside /usr/lib/aarch64-linux-gnu/nvidia (already a read-only directory bind-mount).
    for target in (
        "/usr/lib/aarch64-linux-gnu/libnvidia-ml.so.1",
        "/usr/local/lib/libnvidia-ml.so.1",
    ):
        if not any(m.get("containerPath") == target for m in mounts):
            mounts.append({
                "hostPath": host_nvml,
                "containerPath": target,
                "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"],
            })

smi = "/usr/local/bin/nvidia-smi"
if os.path.exists(smi):
    cedits = data.setdefault("containerEdits", {})
    mounts = cedits.setdefault("mounts", [])
    host_smi = os.path.realpath(smi)
    if not any(m.get("containerPath") == "/usr/bin/nvidia-smi" for m in mounts):
        mounts.append({
            "hostPath": host_smi,
            "containerPath": "/usr/bin/nvidia-smi",
            "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"],
        })

emc_pin = "/etc/xavier/emc-pin.conf"
if os.path.exists(emc_pin):
    cedits = data.setdefault("containerEdits", {})
    mounts = cedits.setdefault("mounts", [])
    host_emc = os.path.realpath(emc_pin)
    if not any(m.get("containerPath") == emc_pin for m in mounts):
        mounts.append({
            "hostPath": host_emc,
            "containerPath": emc_pin,
            "options": ["ro", "nosuid", "nodev", "rbind", "rprivate"],
        })

with open(dst, "w", encoding="utf-8") as f:
    json.dump(data, f, separators=(",", ":"))
    f.write("\n")
PY

chmod 0644 "$tmp"
mv -f "$tmp" "$DST"
trap - EXIT
