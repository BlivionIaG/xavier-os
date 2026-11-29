#!/usr/bin/env bash
# Purpose: generate a hook-free Xavier CDI spec from live R36 character devices.
# Why: CDI serializes device numbers and permissions that cannot be pinned across boots.
# Usage: root, bash publish_xavier_cdi.sh /run/xavier-docker-cdi
# Owner: Xavier OS. The caller owns the output directory and its teardown.

xavier_cdi_publish() (
  set -euo pipefail
  export LC_ALL=C
  umask 077
  local prefix=$1 out=$2 nvdir=$3 scratch tmp expected path major minor uid gid mode
  shift 3
  local -a node_rows=()
  if [[ ! -d $out || -L $out || $(stat -c %u -- "$out") != 0 ]]; then
    echo 'CDI output directory must be a real root-owned directory' >&2; exit 1
  fi
  mode=$(stat -c %a -- "$out")
  if (((8#$mode & 8#022) != 0)); then
    echo 'CDI output directory is writable by non-root' >&2; exit 1
  fi
  # nvidia-ctk writes its own temporary .json even when emitting to stdout.
  # Keep that scratch file writable in a hardened unit and outside CDI's scan.
  scratch=$(mktemp -d "$out/.xavier.XXXXXXXX")
  trap 'rm -rf -- "$scratch"' EXIT
  tmp=$scratch/spec.json
  TMPDIR=$scratch "$prefix/root/usr/bin/nvidia-ctk" cdi generate --mode csv --format json --disable-hook all \
    --nvidia-cdi-hook-path "$prefix/root/usr/bin/nvidia-cdi-hook" \
    --csv.file "$prefix/csv.d/devices.csv" --csv.file "$prefix/csv.d/drivers.csv" >"$tmp" || exit 1
  for path in "$@"; do
    if [[ ! -c $path || -L $path ]]; then
      echo "unavailable CDI character device: $path" >&2; exit 1
    fi
    read -r major minor uid gid mode < <(stat -c '%t %T %u %g %a' -- "$path") || exit 1
    node_rows+=("$path $((16#$major)) $((16#$minor)) $uid $gid $((8#$mode))")
  done
  expected=$(printf '%s\n' "${node_rows[@]}" | jq -Rn '
    [inputs | split(" ") | {path: .[0], major: (.[1] | tonumber),
     minor: (.[2] | tonumber), uid: (.[3] | tonumber),
     gid: (.[4] | tonumber), fileMode: (.[5] | tonumber)}] | sort_by(.path)') || exit 1
  jq -e --argjson nodes "$expected" --arg nvdir "$nvdir" '
    .kind == "nvidia.com/gpu" and ([.devices[].name] | sort) == ["0", "all"]
    and (.containerEdits | (.hooks // []) == [] and (.deviceNodes // []) == []
          and (.mounts | all(.hostPath == .containerPath and (.options | index("ro") != null)))
          and ([.mounts[].containerPath] | sort) == ["/etc/nv_tegra_release", $nvdir])
    and all(.devices[].containerEdits; (.hooks // []) == [] and (.mounts // []) == []
            and all(.deviceNodes[]; (.hostPath // .path) == .path
                    and (.type // "c") == "c" and .permissions == "rwm")
            and ([.deviceNodes[] | {path, major, minor: (.minor // 0),
                   uid: (.uid // 0), gid: (.gid // 0), fileMode}] | sort_by(.path)) == $nodes)
  ' "$tmp" >/dev/null || { echo 'generated CDI spec does not match live devices and expected read-only mounts' >&2; exit 1; }
  # Only a fully validated spec is visible; never overwrite another publisher's file.
  if ! ln -T -- "$tmp" "$out/xavier.json" 2>/dev/null; then
    if [[ -f $out/xavier.json && ! -L $out/xavier.json ]] && cmp -s "$tmp" "$out/xavier.json"; then
      echo "CDI spec is already current: $out/xavier.json"
      exit 0
    fi
    echo "could not publish CDI spec without overwriting $out/xavier.json" >&2
    exit 1
  fi
  sha256sum "$out/xavier.json"
)

xavier_cdi_main() {
  set -euo pipefail
  local prefix=/opt/xavier-nvidia-container-toolkit/1.20.1
  local nvdir=/usr/lib/aarch64-linux-gnu/nvidia
  local -a devices=()
  if [[ $# != 1 || $1 != /* || $EUID != 0 ]]; then
    echo 'usage (root): publish_xavier_cdi.sh /absolute/output/directory' >&2; exit 2
  fi
  if [[ ! -r /run/xavier/userland || $(</run/xavier/userland) != r36 || ! -f $nvdir/libcuda.so.1 ]]; then
    echo 'R36 CUDA driver is not active; no CDI spec published' >&2; exit 1
  fi
  (cd "$prefix" && sha256sum --status -c <<'PINS'
397f4fd3265aaaedba33fdca2663ea71002a7612b2e240bff030d9005f180e9b  root/usr/bin/nvidia-ctk
7b68812b863b5a9da2eb561bd5ac33da75c69c571959506e85838d08b15d43b3  root/usr/bin/nvidia-cdi-hook
196164517fbd4f628131e281c9810e659eeff93a8c2a314037ef0119516bd4bd  csv.d/devices.csv
1c18464c2f5e461ec8fff4e5653249d59f460b220e221090f14a682c99f7ca4e  csv.d/drivers.csv
PINS
  ) || { echo 'NVIDIA toolkit binaries or CSV inputs differ from the tested installation' >&2; exit 1; }
  mapfile -t devices < <(sed -n 's/^dev, //p' "$prefix/csv.d/devices.csv")
  xavier_cdi_publish "$prefix" "$1" "$nvdir" "${devices[@]}"
}

if [[ ${BASH_SOURCE[0]-} == "$0" ]]; then
  xavier_cdi_main "$@"
fi
