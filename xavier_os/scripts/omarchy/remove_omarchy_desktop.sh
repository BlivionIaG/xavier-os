#!/usr/bin/env bash
# remove_omarchy_desktop.sh - undo install_omarchy_desktop.sh on the NVMe Arch root (reversible-install note of report 18).
# Purpose: put the machine back to the state the install script snapshotted in /var/lib/xavier-omarchy/ (first run): remove every package
#   the install added, the pacman.conf [omarchy] block, our two packages from the local [xavier-os] repo, the Omarchy keys, the board
#   overlay (preset, SDDM drop-in/autologin, mask), the four /etc files the omarchy-desktop scriptlet replaced, and (opt-in) the user layer.
# Left in place on purpose: the firewall the install's firewall step configured (/etc/ufw rules, ufw.service, its kernel drop-in): removing the desktop
#   must not open the board. `xavier_os/scripts/omarchy/enable_ufw.sh rollback` undoes it (report 34).
# Why: "a reversible install" (Main, 2026-11-12): a rebuild from scratch is remove + install. What it cannot undo is listed below.
# Usage: sudo bash remove_omarchy_desktop.sh [--dry-run] [--user NAME] [--purge-user-layer] [--allow-any-root]
#   --dry-run            print every action, change nothing
#   --user NAME          owner of the user layer (default: $TARGET_USER, else XOS_USER from the environment or ~/.config/xavier-os/config; required)
#   --purge-user-layer   MOVE (never delete) what the user layer added to $HOME into ~/omarchy-removed-<timestamp>/ (pre-home.txt diff)
# Cannot be undone (measured by test_remove_container.sh, evidence in docs/research/omarchy-port/25-evidence/remove-test/):
#   - package UPGRADES the transaction made to packages that existed before (listed at the end as "changed"; Arch keeps no old versions:
#     the USB rescue key's root still has the pre-install versions) and the files those upgrades rewrote (openssl.cnf, ld.so.cache, ...);
#   - system users and groups sysusers created are removed only when they are new (pre-passwd.txt/pre-group.txt) and have no running process;
#   - what package hooks generated under /usr (icon-theme/mime caches and the empty directories around them, man pages of upgraded packages);
#   - /etc/*- backup files (passwd-, group-, shadow-, gshadow-) that shadow-utils rewrote;
#   - files you created under $HOME beyond the user layer stay; without --purge-user-layer the whole user layer (~/.local, ~/.config) stays.
# Undone by inference, not by a record: fstrim.timer (install log: its "Created symlink" line is newer than the last finished removal);
#   NetworkManager-wait-online mask, fontconfig/nvme-cli files (only when the package was added by the install).
# Never touches /boot, UEFI, partitions, nvpmodel, jetson_clocks.
# Owner: OmarchyInstall.
set -euo pipefail
export LC_ALL=C
PROG=remove_omarchy_desktop.sh
# The user's values: the environment ($TARGET_USER, $XOS_USER, $XOS_KEY_PARTUUID) and, in a checkout, ~/.config/xavier-os/config. This script is usually
# copied to the board ALONE, where there is no lib and no config: then only the environment and --user are read.
_xe=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../ship/lib/xos-env.sh
if [[ -r $_xe ]]; then
  # shellcheck source=../../ship/lib/xos-env.sh
  . "$_xe"
else
  xos_cfg() { local v=${1:-}; v=${!v:-}; [[ -n $v ]] && printf '%s' "$v"; }
  xos_need_cfg() { local v; v=$(xos_cfg "$2") && { printf '%s' "$v"; return 0; }; printf '%s: set %s in the environment (%s)\n' "${0##*/}" "$2" "$1" >&2; return 2; }
fi
DRY=0
TARGET_USER=${TARGET_USER:-}
PURGE_USER=0
ALLOW_ANY_ROOT=0
STATE_DIR=/var/lib/xavier-omarchy
LOCAL_REPO=/var/lib/xavier-repo
PACMAN_CONF=/etc/pacman.conf
LOG=/var/log/xavier-omarchy-install.log
KEY_PARTUUID=$(xos_cfg XOS_KEY_PARTUUID | tr 'A-F' 'a-f' || true)   # XOS_KEY_PARTUUID: the USB rescue key, never a target (unset: only the root-device guard applies)
APP_DEV=/dev/nvme0n1p1
MARK='managed by install_omarchy_desktop.sh'

while (($#)); do
  case $1 in
    --dry-run) DRY=1; shift ;;
    --user) TARGET_USER=${2:?--user needs a name}; shift 2 ;;
    --purge-user-layer) PURGE_USER=1; shift ;;
    --allow-any-root) ALLOW_ANY_ROOT=1; shift ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "$PROG: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
[[ -n $TARGET_USER ]] || TARGET_USER=$(xos_need_cfg "the account whose user layer is removed; or pass --user NAME" XOS_USER) || exit 2

say() { printf '%s %s: %s\n' "$(date -u +%FT%TZ)" "$PROG" "$*"; }
warn() { say "WARNING: $*" >&2; }
die() { say "ERROR: $*" >&2; exit 1; }
act() { if ((DRY)); then say "DRY-RUN: $*"; else "$@"; fi; }
((EUID == 0)) || die "run as root (sudo)"
[[ -d $STATE_DIR && -e $STATE_DIR/pre-pacman-Q.txt ]] || die "no $STATE_DIR/pre-pacman-Q.txt: the install script never ran here"
if ((!DRY)); then exec > >(tee -a "$LOG") 2>&1; fi
pm() { OMARCHY_ALLOW_DIRECT_PACMAN=1 pacman --noconfirm --color never "$@"; }

if ((!ALLOW_ANY_ROOT)); then
  [[ $(findmnt -no SOURCE /) == "$APP_DEV" ]] || die "root is not $APP_DEV (the NVMe Arch); the rescue key must stay untouched"
  if [[ -z $KEY_PARTUUID ]]; then say "XOS_KEY_PARTUUID is not set: the rescue-key PARTUUID compare is skipped (the root device must still be $APP_DEV)"
  else [[ $(blkid -s PARTUUID -o value "$(findmnt -no SOURCE /)" | tr 'A-F' 'a-f') != "$KEY_PARTUUID" ]] || die "root is the rescue key"; fi
fi
boot_digest() {
  {
    local f
    for f in /boot/extlinux/extlinux.conf /boot/Image /boot/initrd; do
      if [[ -f $f ]]; then sha256sum "$f"; fi
    done
    if [[ -d /boot/omarchy ]]; then find /boot/omarchy -type f -print0 | sort -z | xargs -0 -r sha256sum; fi
  } | sha256sum | cut -d' ' -f1
}
BOOT_BEFORE=$(boot_digest)

# ---- 1. session off ------------------------------------------------------------------------------------------------------
say "== 1. session and display manager off"
if systemctl is-active --quiet sddm.service 2>/dev/null; then act systemctl stop sddm.service; fi
if [[ $(systemctl is-enabled sddm.service 2>/dev/null || true) == enabled ]]; then act systemctl disable sddm.service; fi
if systemctl is-active --quiet xavier-hyprland-manual.service 2>/dev/null; then act systemctl stop xavier-hyprland-manual.service; fi
if pgrep -u "$TARGET_USER" -x Hyprland >/dev/null && ((!DRY)); then die "$TARGET_USER still has a running Hyprland session: end it first (run_hyprland_manual.sh stop)"; fi
# daemons of packages that are about to go, running as users their sysusers config created (userdel would refuse otherwise)
for u in polkit.service rtkit-daemon.service avahi-daemon.service cups.service cups-browsed.service pcscd.service; do
  if systemctl is-active --quiet "$u" 2>/dev/null; then act systemctl stop "$u"; fi
done
if [[ $(systemctl is-enabled linux-modules-cleanup.service 2>/dev/null || true) == masked ]]; then act systemctl unmask linux-modules-cleanup.service; fi
# fstrim.timer: the install enables it only when it was not enabled before, and `systemctl enable` logs "Created symlink ..." into the
# install log. So it is disabled again only when that line is newer than the last finished removal (an unrelated, later enabling by the
# admin is not touched, and a timer that was enabled before the install never produced the line).
if [[ -f $LOG ]] && [[ $(systemctl is-enabled fstrim.timer 2>/dev/null || true) == enabled ]] &&
   awk '/Created symlink.*timers\.target\.wants\/fstrim\.timer/ {n = 1} /remove_omarchy_desktop\.sh: == done \(dry-run=0\)/ {n = 0} END {exit !n}' "$LOG"; then
  act systemctl disable fstrim.timer
fi

# ---- 2. user layer (before the package that owns /etc/skel goes) -------------------------------------------------------------------
if ((PURGE_USER)); then
  say "== 2. user layer of $TARGET_USER -> moved aside"
  home=$(getent passwd "$TARGET_USER" | cut -d: -f6)
  dest=$home/omarchy-removed-$(date -u +%Y%m%dT%H%M%SZ)
  # New paths = what exists now and did not exist before the user layer (pre-home.txt). When the first run did not record it, fall back
  # to "newer than the pre-install snapshot". Access and history are never moved, whatever the heuristic says.
  find "$home" -mindepth 1 -not -path "$home/.cache/*" -not -path "$home/omarchy-removed-*" | sort >/tmp/.xo-home-now.$$
  if [[ -e $STATE_DIR/pre-home.txt ]]; then
    comm -13 "$STATE_DIR/pre-home.txt" /tmp/.xo-home-now.$$ >/tmp/.xo-new.$$
  else
    warn "no pre-home.txt: using 'newer than $STATE_DIR/pre-pacman-Q.txt' as the definition of what the user layer added"
    find "$home" -mindepth 1 -newer "$STATE_DIR/pre-pacman-Q.txt" -not -path "$home/.cache/*" -not -path "$home/omarchy-removed-*" | sort >/tmp/.xo-new.$$
  fi
  while IFS= read -r p; do
    parent=${p%/*}
    grep -qxF "$parent" /tmp/.xo-new.$$ && continue          # only the top-most new paths
    rel=${p#"$home"/}
    case $rel in .ssh | .ssh/* | .gnupg | .gnupg/* | .bash_history | .nv | .nv/* | migrate | migrate/*) continue ;; esac
    [[ -e $p || -L $p ]] || continue
    act runuser -u "$TARGET_USER" -- mkdir -p "$dest/$(dirname "$rel")"
    act runuser -u "$TARGET_USER" -- mv "$p" "$dest/$rel"
  done </tmp/.xo-new.$$
  rm -f /tmp/.xo-new.$$ /tmp/.xo-home-now.$$
  say "moved the user layer into $dest (nothing deleted)"
else
  say "== 2. user layer kept (use --purge-user-layer to move it aside)"
fi

# ---- 3. board overlay --------------------------------------------------------------------------------------------------------
say "== 3. board overlay files"
for f in /etc/systemd/system-preset/00-xavier-omarchy.preset /etc/systemd/system/sddm.service.d/10-xavier-mainline.conf \
         /etc/sddm.conf.d/20-xavier-autologin.conf /etc/sddm.conf.d/20-xavier-greeter.conf /etc/xdg/uwsm/env.d/50-xavier-jetson; do
  if [[ -e $f ]]; then
    if grep -q "$MARK" "$f"; then act rm -f "$f"; else warn "$f is not managed by the install script: left in place"; fi
  fi
done
if ((!DRY)); then rmdir /etc/systemd/system/sddm.service.d /etc/sddm.conf.d /etc/xdg/uwsm/env.d /etc/xdg/uwsm 2>/dev/null || true; systemctl daemon-reload; fi

# ---- 3b. files of the upstream install/config subset (install_omarchy_desktop.sh upstream_config) -------------------------------------
say "== 3b. upstream config subset (lock-screen PAM, Chromium preferences/policy, ssh defaults)"
if [[ -f /etc/pam.d/omarchy-lock-password ]] && grep -q 'pam_faillock.so authsucc' /etc/pam.d/omarchy-lock-password; then act rm -f /etc/pam.d/omarchy-lock-password; fi
if [[ -f /usr/lib/chromium/initial_preferences ]] && grep -q '"require_eula":false' /usr/lib/chromium/initial_preferences; then act rm -f /usr/lib/chromium/initial_preferences; fi
for f in /etc/chromium/policies/managed/omarchy.json /etc/chromium/policies/managed/color.json /etc/ssh/ssh_config.d/20-omarchy-keepalive.conf; do
  if [[ -f $f ]]; then act rm -f "$f"; fi
done
if ((!DRY)); then rmdir /etc/chromium/policies/managed /etc/chromium/policies /etc/opt/chrome/policies /etc/opt/edge/policies /etc/brave/policies 2>/dev/null || true; fi
if grep -q '^# Omarchy: give SSH commands' /etc/security/pam_env.conf 2>/dev/null; then
  if ((DRY)); then say "DRY-RUN: would drop the Omarchy PATH block from /etc/security/pam_env.conf"; else
    awk '{l[NR]=$0} /^# Omarchy: give SSH commands/ {c=NR} END {for (i=1; i<=NR; i++) if (!(c && (i==c || i==c+1 || (i==c-1 && l[i]=="")))) print l[i]}' /etc/security/pam_env.conf >/tmp/.xo-pamenv.$$ && cat /tmp/.xo-pamenv.$$ >/etc/security/pam_env.conf; rm -f /tmp/.xo-pamenv.$$
  fi
fi

# ---- 4. Omarchy keys (needs the keyring package's file, so before the packages go) ---------------------------------------------------
say "== 4. Omarchy keys"
if [[ -f /usr/share/pacman/keyrings/omarchy.gpg ]]; then
  # the PRIMARY fingerprints only (a subkey's fingerprint is not found by pacman-key --delete); a throw-away GNUPGHOME so that even
  # --dry-run leaves no ~/.gnupg behind
  gh=$(mktemp -d)
  fprs=$(gpg --homedir "$gh" --show-keys --with-colons /usr/share/pacman/keyrings/omarchy.gpg 2>/dev/null | awk -F: '$1=="pub"{p=1; next} $1=="fpr"&&p{print $10; p=0}' | sort -u)
  rm -rf "$gh"
  for fpr in $fprs; do
    if pacman-key --list-keys "$fpr" >/dev/null 2>&1; then act pacman-key --delete "$fpr" || warn "could not delete key $fpr"; else say "key $fpr already absent"; fi
  done
else
  say "keyring file absent: no keys to delete"
fi

# ---- 5. packages -------------------------------------------------------------------------------------------------------------------
say "== 5. packages added by the install"
pacman -Q | sort >/tmp/.xo-now.$$
cut -d' ' -f1 "$STATE_DIR/pre-pacman-Q.txt" | sort >/tmp/.xo-pre-names.$$
cut -d' ' -f1 /tmp/.xo-now.$$ | sort >/tmp/.xo-now-names.$$
mapfile -t added < <(comm -13 /tmp/.xo-pre-names.$$ /tmp/.xo-now-names.$$)
say "${#added[@]} packages were added since the snapshot"
if ((${#added[@]})); then
  # omarchy-desktop's pre_remove revokes sudo grants; remove everything in one transaction so no dependency order has to be guessed
  act pm -Rn "${added[@]}"
fi

# ---- 5b. what the removed packages' scriptlets and hooks created outside their file lists ----------------------------------------------
say "== 5b. leftovers of the removed packages' scriptlets"
in_added() { printf '%s\n' "${added[@]}" | grep -qx "$1"; }
if ((!DRY)); then
  # omarchy-desktop's scriptlet masks NetworkManager-wait-online (networkmanager came with it; networkd owns the network here)
  if in_added networkmanager && [[ $(readlink /etc/systemd/system/NetworkManager-wait-online.service 2>/dev/null || true) == /dev/null ]]; then
    systemctl unmask NetworkManager-wait-online.service
  fi
  # fontconfig's scriptlet links its default snippets into /etc/fonts/conf.d; nvme-cli's generates the host NQN/ID
  if in_added fontconfig && [[ -d /etc/fonts/conf.d ]]; then
    find /etc/fonts/conf.d -type l -lname '/usr/share/fontconfig/conf.default/*' -exec sh -c 'for l; do [ -e "$l" ] || rm -f "$l"; done' _ {} +
  fi
  if in_added nvme-cli; then rm -f /etc/nvme/hostid /etc/nvme/hostnqn; fi
  # directories those packages leave empty and no installed package owns
  for d in /etc/fonts/conf.d /etc/fonts /etc/nvme /etc/chromium /etc/audisp/plugins.d /etc/audisp /etc/audit/plugins.d /etc/audit/rules.d /etc/systemd/system-preset; do
    if [[ -d $d ]] && ! pacman -Qo "$d" >/dev/null 2>&1; then rmdir "$d" 2>/dev/null || true; fi
  done
else
  say "DRY-RUN: would unmask NetworkManager-wait-online, drop dangling /etc/fonts/conf.d links, nvme host files and empty unowned directories"
fi

# ---- 6. files the scriptlet replaced -----------------------------------------------------------------------------------------------
say "== 6. /etc files the omarchy-desktop scriptlet replaced"
if [[ -d $STATE_DIR/pre-etc ]]; then
  while IFS= read -r f; do
    rel=${f#"$STATE_DIR/pre-etc"}
    act rm -f "$rel"
    act cp -a "$f" "$rel"
    say "restored $rel"
  done < <(find "$STATE_DIR/pre-etc" \( -type f -o -type l \) | sort)
else
  warn "no pre-etc snapshot: /etc/os-release, nsswitch.conf, faillock.conf, skel/.bashrc keep Omarchy's content; reinstall filesystem, pam, bash to refresh them"
fi

# ---- 6b. tpm2-tss .pacnew profiles the install merged ------------------------------------------------------------------------------
# The install replaced a known-stale /etc/tpm2-tss/fapi-profiles/X.json by its X.json.pacnew and kept the old copy in pacnew-old/:
# put it back as it was (old X.json, merged content as X.json.pacnew). Only when no X.json.pacnew exists (nothing to overwrite).
say "== 6b. tpm2-tss profiles merged from .pacnew"
for f in "$STATE_DIR"/pacnew-old/*.json; do
  [[ -e $f ]] || continue
  rel=/etc/tpm2-tss/fapi-profiles/${f##*/}
  if [[ ! -e $rel ]] || [[ -e $rel.pacnew ]]; then warn "$rel missing or already has a .pacnew: old copy left in $STATE_DIR/pacnew-old/"; continue; fi
  act mv -f "$rel" "$rel.pacnew"
  act cp -a "$f" "$rel"
  act rm -f "$f"
  say "restored $rel (stale default) and re-created $rel.pacnew"
done

# ---- 7. repository configuration and the local repo -------------------------------------------------------------------------------------
say "== 7. pacman.conf and the local repo"
if grep -q '^# BEGIN xavier-omarchy' "$PACMAN_CONF"; then
  if ((DRY)); then
    say "DRY-RUN: would delete the xavier-omarchy block from $PACMAN_CONF"
  else
    awk 'BEGIN{skip=0} /^# BEGIN xavier-omarchy/{skip=1; next} /^# END xavier-omarchy/{skip=0; next} !skip{print}' "$PACMAN_CONF" >/tmp/.xo-conf.$$
    # the install appended "\n<block>\n": drop the blank line it added so the file is byte-identical to the snapshot when nothing else changed
    if [[ -e $STATE_DIR/pacman.conf.pre-omarchy ]]; then
      if cmp -s <(cat /tmp/.xo-conf.$$) "$STATE_DIR/pacman.conf.pre-omarchy"; then :; elif cmp -s <(sed '$d' /tmp/.xo-conf.$$) "$STATE_DIR/pacman.conf.pre-omarchy"; then sed -i '$d' /tmp/.xo-conf.$$; fi
    fi
    cat /tmp/.xo-conf.$$ >"$PACMAN_CONF"; rm -f /tmp/.xo-conf.$$
    if cmp -s "$PACMAN_CONF" "$STATE_DIR/pacman.conf.pre-omarchy" 2>/dev/null; then say "pacman.conf is byte-identical to the snapshot"; else warn "pacman.conf differs from the snapshot beyond the block (edited since?)"; fi
  fi
fi
if [[ -e $LOCAL_REPO/xavier-os.db.tar.zst ]]; then
  if ((DRY)); then
    say "DRY-RUN: would repo-remove omarchy-desktop and omarchy-jetson-platform from $LOCAL_REPO and delete their package files"
  else
    (cd "$LOCAL_REPO" && { repo-remove -q xavier-os.db.tar.zst omarchy-desktop omarchy-jetson-platform || true; })
    rm -f "$LOCAL_REPO"/omarchy-desktop-*.pkg.tar.* "$LOCAL_REPO"/omarchy-jetson-platform-*.pkg.tar.*
    rm -f "$LOCAL_REPO"/xavier-os.db.tar.zst.old "$LOCAL_REPO"/xavier-os.files.tar.zst.old   # repo-add/-remove backups
    (cd "$LOCAL_REPO" && { sha256sum -- *.pkg.tar.*; sha256sum -- xavier-os.db.tar.zst xavier-os.files.tar.zst; } >SHA256SUMS)
    chmod 644 "$LOCAL_REPO"/*
  fi
fi
act pm -Sy

# ---- 8. system users and groups created by the packages --------------------------------------------------------------------------------
say "== 8. system users and groups created since the snapshot"
if [[ -e $STATE_DIR/pre-passwd.txt && -e $STATE_DIR/pre-group.txt ]]; then
  getent passwd | cut -d: -f1,3 | sort >/tmp/.xo-pw.$$
  getent group | cut -d: -f1,3 | sort >/tmp/.xo-gr.$$
  while IFS=: read -r name uid; do
    ((uid < 1000)) || { say "keep   user $name (uid $uid >= 1000)"; continue; }
    if pgrep -u "$name" >/dev/null 2>&1; then warn "user $name still has processes; kept"; continue; fi
    act userdel "$name" || warn "userdel $name failed"
  done < <(comm -13 "$STATE_DIR/pre-passwd.txt" /tmp/.xo-pw.$$)
  while IFS=: read -r name gid; do
    ((gid < 1000)) || { say "keep   group $name (gid $gid >= 1000)"; continue; }
    if ((!DRY)) && ! getent group "$name" >/dev/null; then say "group $name went with its user"; continue; fi   # userdel removes the same-named primary group
    act groupdel "$name" || warn "groupdel $name failed"
  done < <(comm -13 "$STATE_DIR/pre-group.txt" /tmp/.xo-gr.$$)
  rm -f /tmp/.xo-pw.$$ /tmp/.xo-gr.$$
else
  warn "no pre-passwd/pre-group snapshot: system users and groups left alone"
fi

# ---- 9. result -------------------------------------------------------------------------------------------------------------------
say "== 9. result"
pacman -Q | sort >/tmp/.xo-after.$$
if ((!DRY)); then
  if cmp -s /tmp/.xo-after.$$ "$STATE_DIR/pre-pacman-Q.txt"; then
    say "pacman -Q is identical to the pre-install snapshot"
  else
    say "pacman -Q differs from the snapshot (changed = upgraded by the install and not undone):"
    diff "$STATE_DIR/pre-pacman-Q.txt" /tmp/.xo-after.$$ | sed 's/^/    /' || true
  fi
  rm -f "$STATE_DIR"/{installed.env,pkglist-after.txt,files.manifest,package-set.txt,boot.sha256}
fi
rm -f /tmp/.xo-*.$$
BOOT_AFTER=$(boot_digest)
[[ $BOOT_AFTER == "$BOOT_BEFORE" ]] || die "/boot changed during the removal (before $BOOT_BEFORE, after $BOOT_AFTER)"
say "/boot digest unchanged: $BOOT_AFTER"
say "== done (dry-run=$DRY). The pre-install snapshots in $STATE_DIR are kept for the next install."
