#!/usr/bin/env bash
# Copy the assembled rootfs from the build host (root-owned tree, so `sudo rsync`) to the board under
# /srv/alarm/root with ONE rsync, using the operator's forwarded ssh agent (the build host holds no
# board key). Run on the operator machine that has the board's key in its ssh-agent
# (`ssh-add <board key file>`). Writes only below $DEST on the board.
#
#   push_rootfs.sh            gate check, then rsync
#   GATE=0 push_rootfs.sh     skip the "board is idle" gate (only if the owner of the running jobs agrees)
# Values (environment first, then ~/.config/xavier-os/config; none has a built-in default, the script stops and names the missing key):
#   BUILD_HOST | XOS_BUILDER_HOST   the build host (user@host or ssh alias)
#   BUILD_KEY  | XOS_BUILDER_KEY    optional: ssh identity file for the build host (omitted when unset)
#   BOARD | XAVIER_HOST | XOS_BOARD_HOST   the board as the operator reaches it (ssh alias or user@host)
#   BOARD_ADDR | XOS_USER@XOS_BOARD_IP     the board as seen from the build host
#   TREE (default xavier-build/rootfs/rootfs-tree, relative to the build host's home; the first part is XOS_BUILDER_DIR), DEST (default /srv/alarm/root)
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../ship/lib/xos-env.sh
. "$here/../ship/lib/xos-env.sh"
BUILD_HOST=${BUILD_HOST:-}
[[ -n $BUILD_HOST ]] || BUILD_HOST=$(xos_need_cfg "the build host that holds the rootfs tree: user@host or an ssh alias" XOS_BUILDER_HOST) || exit 2
BUILD_KEY=${BUILD_KEY:-$(xos_cfg XOS_BUILDER_KEY || true)}
BOARD=${BOARD:-${XAVIER_HOST:-}}
[[ -n $BOARD ]] || BOARD=$(xos_need_cfg "the board's ssh alias or user@host" XOS_BOARD_HOST) || exit 2
BOARD_ADDR=${BOARD_ADDR:-}
if [[ -z $BOARD_ADDR ]]; then
  _u=$(xos_need_cfg "the account on the board" XOS_USER) || exit 2
  _ip=$(xos_need_cfg "the board's address as seen from the build host" XOS_BOARD_IP) || exit 2
  BOARD_ADDR=$_u@$_ip
fi
TREE=${TREE:-$(xos_cfg XOS_BUILDER_DIR || echo xavier-build)/rootfs/rootfs-tree}
DEST=${DEST:-/srv/alarm/root}
GATE=${GATE:-1}

if [[ $GATE = 1 ]]; then
  busy=$(ssh "$BOARD" 'pgrep -af "llama-bench|llama-server|cmake|nvcc|cc1plus|docker run" | grep -v pgrep || true')
  [[ -z $busy ]] || { echo "board busy, not copying:"; echo "$busy" | cut -c1-140; exit 3; }
fi
ssh "$BOARD" "sudo mkdir -p '$DEST' && df -h /srv | tail -1"
keyargs=()
[[ -z $BUILD_KEY ]] || keyargs=(-i "$BUILD_KEY")
ssh -A "${keyargs[@]+"${keyargs[@]}"}" "$BUILD_HOST" "
  sudo env SSH_AUTH_SOCK=\$SSH_AUTH_SOCK rsync -aHAX --numeric-ids --info=stats2,progress2 --exclude=/.xavier-rootfs-stamp \
    -e 'ssh -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/tmp/kh_rootfs_push' \
    --rsync-path='sudo nice -n 19 ionice -c3 rsync' \
    '$TREE/' '$BOARD_ADDR:$DEST/'"
ssh "$BOARD" "sudo du -sh '$DEST' | tail -1"
