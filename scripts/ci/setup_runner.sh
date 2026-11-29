#!/bin/bash
# Set up a self-hosted GitHub Actions runner on Jetson AGX Xavier.
#
# This script:
#   1. Verifies prerequisites (curl, tar, systemd)
#   2. Downloads the latest GitHub Actions runner for linux-arm64
#   3. Configures it with a runner token (from argument or GH_TOKEN env var)
#   4. Installs it as a systemd service that auto-starts on boot
#   5. Starts the service and verifies it's connected
#
# Prerequisites:
#   - Generate a runner token at:
#     https://github.com/<owner>/<repo>/settings/actions/runners/new
#   - Pass via: --token <TOKEN>  OR  export GH_RUNNER_TOKEN=<TOKEN>
#
# Usage:
#   bash scripts/ci/setup_runner.sh --token <TOKEN> --repo <owner/name> [--name xavier-ci] [--labels xavier,linux,ARM64]
#   bash scripts/ci/setup_runner.sh --help
#
# After setup, the runner will pick up jobs from .github/workflows/xavier-lite-tests.yml
# that target `runs-on: [self-hosted, xavier, linux, ARM64]`.

set -euo pipefail

REPO="${GITHUB_REPOSITORY:-}"   # owner/name; no built-in default (--repo or GITHUB_REPOSITORY)
RUNNER_VERSION="${RUNNER_VERSION:-2.319.1}"  # Matches GitHub-hosted
RUNNER_HOME="${RUNNER_HOME:-/opt/actions-runner}"
RUNNER_NAME="${RUNNER_NAME:-xavier-ci}"
RUNNER_LABELS="${RUNNER_LABELS:-xavier,linux,ARM64}"
RUNNER_TOKEN=""
RUNNER_REPLACE="${RUNNER_REPLACE:-false}"

# ─── arg parsing ───────────────────────────────────────────────────────────────

usage() {
    sed -n '2,18p' "$0"
    exit "${1:-0}"
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --token) RUNNER_TOKEN="$2"; shift 2 ;;
        --token=*) RUNNER_TOKEN="${1#*=}"; shift ;;
        --name) RUNNER_NAME="$2"; shift 2 ;;
        --name=*) RUNNER_NAME="${1#*=}"; shift ;;
        --labels) RUNNER_LABELS="$2"; shift 2 ;;
        --labels=*) RUNNER_LABELS="${1#*=}"; shift ;;
        --repo) REPO="$2"; shift 2 ;;
        --repo=*) REPO="${1#*=}"; shift ;;
        --replace) RUNNER_REPLACE="true"; shift ;;
        --runner-home) RUNNER_HOME="$2"; shift 2 ;;
        --runner-home=*) RUNNER_HOME="${1#*=}"; shift ;;
        --version) RUNNER_VERSION="$2"; shift 2 ;;
        --version=*) RUNNER_VERSION="${1#*=}"; shift ;;
        -h|--help) usage 0 ;;
        *) echo "ERROR: unknown argument: $1" >&2; usage 1 ;;
    esac
done

# Fall back to environment variable
RUNNER_TOKEN="${RUNNER_TOKEN:-${GH_RUNNER_TOKEN:-}}"

# ─── preflight checks ──────────────────────────────────────────────────────────

if [[ -z "$REPO" ]]; then
    echo "ERROR: the GitHub repository (owner/name) is required: --repo <owner/name> or export GITHUB_REPOSITORY" >&2
    exit 1
fi
if [[ -z "$RUNNER_TOKEN" ]]; then
    echo "ERROR: --token is required (or set GH_RUNNER_TOKEN env var)" >&2
    echo "Generate one at: https://github.com/${REPO}/settings/actions/runners/new" >&2
    exit 1
fi

for cmd in curl tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "ERROR: '$cmd' is required but not installed" >&2
        echo "Install with: sudo apt-get install -y curl tar" >&2
        exit 1
    fi
done

if ! command -v systemctl >/dev/null 2>&1; then
    echo "ERROR: systemd is required (this script only supports systemd-based systems)" >&2
    exit 1
fi

if [[ $EUID -ne 0 ]]; then
    echo "ERROR: this script must be run as root (needs to create systemd service)" >&2
    echo "Re-run with: sudo bash $0 --token <TOKEN>" >&2
    exit 1
fi

# ─── install runner ────────────────────────────────────────────────────────────

echo "=== Installing GitHub Actions runner v${RUNNER_VERSION} ==="
echo "Repo:    $REPO"
echo "Name:    $RUNNER_NAME"
echo "Labels:  $RUNNER_LABELS"
echo "Home:    $RUNNER_HOME"
echo

if [[ -d "$RUNNER_HOME" ]]; then
    echo "Runner home already exists at $RUNNER_HOME"
    if [[ ! -x "$RUNNER_HOME/run.sh" ]]; then
        echo "ERROR: $RUNNER_HOME exists but is not a runner installation" >&2
        exit 1
    fi
    echo "Reusing existing installation"
else
    mkdir -p "$RUNNER_HOME"
    cd "$RUNNER_HOME"

    TAR="actions-runner-linux-arm64-${RUNNER_VERSION}.tar.gz"
    URL="https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/${TAR}"

    echo "Downloading $URL ..."
    curl -fsSL -o "$TAR" "$URL"
    echo "Extracting ..."
    tar xzf "$TAR"
    rm "$TAR"

    echo "Installing dependencies (libicu)..."
    ./bin/installdependencies.sh 2>&1 | tail -5 || true
fi

# ─── configure runner ──────────────────────────────────────────────────────────

echo
echo "=== Configuring runner ==="
cd "$RUNNER_HOME"

# If --replace is set, remove the existing runner with the same name first
if [[ "$RUNNER_REPLACE" == "true" ]]; then
    echo "Removing existing runner with name '$RUNNER_NAME' (if any)..."
    ./config.sh remove --token "$RUNNER_TOKEN" --name "$RUNNER_NAME" 2>&1 || true
fi

./config.sh \
    --url "https://github.com/${REPO}" \
    --token "$RUNNER_TOKEN" \
    --name "$RUNNER_NAME" \
    --labels "$RUNNER_LABELS" \
    --work "_work" \
    --replace \
    --unattended \
    --runasservice

# ─── install systemd service ───────────────────────────────────────────────────

echo
echo "=== Installing systemd service ==="

SERVICE_FILE="/etc/systemd/system/actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"

# svc.sh generates the systemd unit file; just reload and enable
"${RUNNER_HOME}/svc.sh" install "${RUNNER_USER:-root}"

systemctl daemon-reload
systemctl enable "actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"
systemctl start "actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"

echo
echo "=== Verifying runner is online ==="
sleep 5
if systemctl is-active --quiet "actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"; then
    echo "PASS: runner service is active"
else
    echo "FAIL: runner service is not active" >&2
    echo "Check: sudo systemctl status actions.runner.${REPO//\//-}.${RUNNER_NAME}.service" >&2
    exit 1
fi

echo
echo "=== Summary ==="
echo "Runner installed at: $RUNNER_HOME"
echo "Service name:        actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"
echo "Repo:                $REPO"
echo "Name:                $RUNNER_NAME"
echo "Labels:              $RUNNER_LABELS"
echo
echo "Next steps:"
echo "  1. Verify the runner is online at:"
echo "     https://github.com/${REPO}/settings/actions/runners"
echo "  2. Trigger the kernel-build job:"
echo "     https://github.com/${REPO}/actions/workflows/xavier-lite-tests.yml"
echo "     (Run workflow > skip_kernel_build=false > Run)"
echo "  3. Subsequent jobs will auto-trigger on push to main"
echo
echo "Useful commands:"
echo "  sudo systemctl status actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"
echo "  sudo journalctl -u actions.runner.${REPO//\//-}.${RUNNER_NAME}.service -f"
echo "  sudo systemctl restart actions.runner.${REPO//\//-}.${RUNNER_NAME}.service"
