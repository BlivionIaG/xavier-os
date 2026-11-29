#!/usr/bin/env bash
# pull_board_inputs.sh - READ-ONLY pull of the board inputs prepare_usb.sh needs, to the build host:
#   * /lib/modules/5.10.216-tegra (the stock kernel's signed modules; the Arch rootfs needs them for udev/modprobe)
#   * /boot/extlinux/extlinux.conf (reference for the arch-usb snippet) and /proc/cmdline (for the record)
#   * the login user's public key
# Run on the operator machine that can ssh to the board and to the build host. Writes ONLY on the build host
# ($STATE, default ~/$XOS_BUILDER_DIR/usb). The board gets `tar`/`cat` reads, nothing else.
#   pull_board_inputs.sh
# Config (environment or ~/.config/xavier-os/config; no built-in defaults, a missing one stops the script and names the key):
#   XOS_BOARD_HOST (alias BOARD)   the board's ssh alias or user@host
#   XOS_BUILDER_HOST (BUILD_HOST)  the build host, user@host or alias;  XOS_BUILDER_KEY (BUILD_KEY) its ssh key, optional
#   XOS_BUILDER_DIR                work dir under the build host's HOME (default xavier-build)
#   XOS_SSH_PUBKEY (PUBKEY)        the login user's public key file;  KVER (5.10.216-tegra)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=/dev/null
. "$HERE/../../ship/lib/xos-env.sh"
BOARD=$(xos_need_cfg "the board's ssh alias or user@host" BOARD XAVIER_HOST XOS_BOARD_HOST) || exit 2
BUILD_HOST=$(xos_need_cfg "the build host (user@host or alias) that receives the inputs" BUILD_HOST XOS_BUILDER_HOST) || exit 2
BUILD_KEY=$(xos_cfg_any BUILD_KEY XOS_BUILDER_KEY || true)
PUBKEY=$(xos_need_cfg "the login user's public key file" PUBKEY SSH_PUBKEY_FILE XOS_SSH_PUBKEY) || exit 2
BDIR=$(xos_cfg XOS_BUILDER_DIR || echo xavier-build)
KVER=${KVER:-5.10.216-tegra}
# shellcheck disable=SC2029  # the remote command is meant to expand here
bh() { ssh ${BUILD_KEY:+-i "$BUILD_KEY"} "$BUILD_HOST" "$@"; }

[[ -s $PUBKEY ]] || { echo "public key $PUBKEY not found" >&2; exit 1; }
bh "mkdir -p ~/$BDIR/usb ~/$BDIR/serial"
echo "kernel on the board: $(ssh "$BOARD" uname -r) (expect $KVER)"
[[ $(ssh "$BOARD" uname -r) == "$KVER" ]] || { echo "board runs another kernel than $KVER; modules would not match" >&2; exit 1; }
ssh "$BOARD" "tar --numeric-owner -C /lib/modules -cf - $KVER" | bh "cat > ~/$BDIR/usb/modules-$KVER.tar && sha256sum ~/$BDIR/usb/modules-$KVER.tar"
ssh "$BOARD" 'cat /boot/extlinux/extlinux.conf' | bh "cat > ~/$BDIR/usb/extlinux.conf.board"
ssh "$BOARD" 'cat /proc/cmdline' | bh "cat > ~/$BDIR/usb/cmdline.board"
bh "cat > ~/$BDIR/usb/id_ed25519_xavier.pub" <"$PUBKEY"
bh "ls -la ~/$BDIR/usb"
