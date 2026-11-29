#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
FILES_DIR="$REPO_ROOT/files"

cmd="${1:-install}"
case "$cmd" in
  install)
    install -Dm755 "$FILES_DIR/xavier-cve-watch" /usr/local/bin/xavier-cve-watch
    install -Dm644 "$FILES_DIR/xavier-cve-watch.service" /etc/systemd/system/xavier-cve-watch.service
    install -Dm644 "$FILES_DIR/xavier-cve-watch.timer" /etc/systemd/system/xavier-cve-watch.timer
    systemctl daemon-reload
    systemctl enable --now xavier-cve-watch.timer
    systemctl start xavier-cve-watch.service
    systemctl is-enabled xavier-cve-watch.timer
    tail -n 20 /var/log/xavier-cve-watch.log
    ;;
  status)
    systemctl is-enabled xavier-cve-watch.timer || true
    systemctl status xavier-cve-watch.timer --no-pager || true
    [[ -f /var/log/xavier-cve-watch.log ]] && tail -n 20 /var/log/xavier-cve-watch.log || true
    ;;
  uninstall)
    systemctl disable --now xavier-cve-watch.timer 2>/dev/null || true
    rm -f /etc/systemd/system/xavier-cve-watch.timer /etc/systemd/system/xavier-cve-watch.service /usr/local/bin/xavier-cve-watch
    systemctl daemon-reload
    ;;
  *)
    echo "usage: $0 [install|status|uninstall]" >&2
    exit 2
    ;;
esac
