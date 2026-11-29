#!/usr/bin/env bash
# install_omarchy_desktop.sh - install the Omarchy desktop (Hyprland, CPU rendering) on the Xavier's NVMe Arch root.
# Purpose: one reproducible, idempotent, reversible step that turns the NVMe Arch Linux ARM root into an Omarchy desktop machine:
#   pins the repository order (Arch Linux ARM first, Omarchy last: patch 0009, Hyprland >= 0.57 for software-renderer detection),
#   registers our two packages in the board's local [xavier-os] repo, installs omarchy-desktop + omarchy-jetson-platform + the
#   165-name Jetson package set in two pacman transactions, adds the board-side overlay (below) and builds the user layer
#   (~/.config/omarchy, themes, Hyprland config, Jetson CPU-rendering toggles). Reverse: remove_omarchy_desktop.sh.
# Why: report 10 (package set, repo order, software-rendering profile), report 18 (what ran on the board). Everything this
#   script changes on the board is listed in the header of this file and recorded in /var/lib/xavier-omarchy/ (see "State").
# Usage: sudo bash install_omarchy_desktop.sh [--dry-run] [--pkg-dir DIR] [--user NAME] [--autostart off|l2]
#                                             [--sync yes|no] [--no-user-layer] [--allow-any-root] [--min-free-gib N] [--firewall auto|no]
#   --dry-run        read-only: preflight + a real dependency resolution against a COPY of the pacman database; changes nothing
#   --pkg-dir DIR    directory with omarchy-desktop-*.pkg.tar.* and omarchy-jetson-platform-*.pkg.tar.* (built by
#                    xavier_os/packages/omarchy-desktop/test/run-validation.sh on the build host); an optional SHA256SUMS there is checked.
#                    Omit it when the packages already are in /var/lib/xavier-repo (a re-run).
#   --user NAME      the owner of the desktop session and of the user layer (default: $TARGET_USER, else XOS_USER from the environment or ~/.config/xavier-os/config; required)
#   --monitor-mode M the TV mode written to the user's hypr/monitors.lua (default 1920x1080@60: 4K@60 on the CPU renderer keeps all 8 cores
#                    busy, report 18); `preferred` keeps Omarchy's own line (3840x2160@60 on the LG TV)
#   --autostart l2   enable SDDM with autologin for --user, ONLY on mainline "xavier" kernels (the L2 menu entry): the unit has
#                    ConditionKernelVersion=*xavier*, so the stock-kernel `primary` entry never starts it. off (default) = SDDM not enabled
#   --sync no        skip `pacman -Syu` when the databases are present (the second run of an idempotence check)
# Board-side mutations outside pacman's own file payloads (the complete list; remove_omarchy_desktop.sh undoes each one):
#   /etc/pacman.conf                          marked block "# BEGIN xavier-omarchy": [omarchy] appended LAST (first run backs the
#                                             file up to /var/lib/xavier-omarchy/pacman.conf.pre-omarchy)
#   /var/lib/xavier-repo/                     our two packages + repo-add'ed into xavier-os.db, SHA256SUMS regenerated
#   pacman keyring                            omarchy-keyring installed from the Omarchy repo, `pacman-key --populate omarchy`
#   /etc/systemd/system-preset/00-xavier-omarchy.preset   keeps `systemctl preset-all` from enabling NetworkManager, ufw, ... here
#   /etc/systemd/system/sddm.service.d/10-xavier-mainline.conf   ConditionKernelVersion=*xavier* (SDDM only on the mainline kernel)
#   /etc/xdg/uwsm/env.d/50-xavier-jetson      MESA_LOADER_DRIVER_OVERRIDE=kms_swrast on *xavier* kernels (without it Hyprland aborts: no GPU Mesa driver)
#   /etc/sddm.conf.d/20-xavier-greeter.conf   the SDDM greeter: Mesa override for its compositor only, LIBGL_ALWAYS_SOFTWARE=1 for the Qt greeter (it crashed on logout otherwise)
#   /etc/sddm.conf.d/20-xavier-autologin.conf (only --autostart l2)         autologin of --user into the omarchy session
#   systemctl enable sddm.service (only --autostart l2); systemctl mask linux-modules-cleanup.service (it deletes the other
#                                             kernel's /usr/lib/modules tree)
#   $HOME of --user                           /etc/skel seeded no-clobber, omarchy-provision-user --first-install (theme, Hyprland
#                                             config, Jetson toggles); an empty ~/.bashrc is replaced by Omarchy's
#                                             and a marked block at the end of ~/.config/hypr/monitors.lua (--monitor-mode)
#   /var/lib/xavier-omarchy/, /var/log/xavier-omarchy-install.log     state and log
#   /etc/ufw/*, ufw.service enabled, /etc/systemd/system/ufw.service.d/10-xavier-kernel.conf   (the firewall step, --firewall auto, only when the
#                                             running kernel loads ufw's real rules in a netns): `ufw allow 22/tcp comment xavier-ssh` FIRST, then Omarchy's
#                                             /usr/share/omarchy/install/config/firewall.sh unchanged (default deny incoming, LocalSend, allow-docker-dns,
#                                             ufw-docker's DOCKER-USER block, ENABLED=yes, systemctl enable ufw). Nothing is started now: ufw comes up at the
#                                             next boot; enable_ufw.sh (workstation) is the live, guarded, verified way. remove_omarchy_desktop.sh leaves the
#                                             firewall in place on purpose (removing the desktop must not open the board): enable_ufw.sh rollback undoes it.
# NOT done (on purpose): no NetworkManager/docker/cups/avahi/oomd/power-profiles-daemon enabling (networkd owns eth0 and the
#   DHCP lease by MAC), no ufw on a kernel that cannot load its rules (the stock 5.10 `primary` entry: --firewall auto skips it with a warning), none of
#   upstream's other install/config/* system scripts (sshd, docker, snapper; firewall.sh only through the firewall step above),
#   nothing under /boot (extlinux.conf, Image, initrd, /boot/omarchy are hashed before and after; a change aborts with an error),
#   no nvpmodel, no jetson_clocks, no UEFI variable, no partition.
# State: /var/lib/xavier-omarchy/{pre-pacman-Q.txt,pre-pkglist.txt,pacman.conf.pre-omarchy,files.manifest,installed.env,
#   pkglist-after.txt,boot.sha256}; first run writes the pre-* files, later runs never overwrite them.
# Owner: OmarchyInstall.
set -euo pipefail
export LC_ALL=C
PROG=install_omarchy_desktop.sh
# The user's values: the environment ($TARGET_USER, $XOS_USER, $XOS_KEY_PARTUUID) and, in a checkout, ~/.config/xavier-os/config. This script is usually
# copied to the board ALONE, where there is no lib and no config: then only the environment and --user are read (xavier-os passes --user).
_xe=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../ship/lib/xos-env.sh
if [[ -r $_xe ]]; then
  # shellcheck source=../../ship/lib/xos-env.sh
  . "$_xe"
else
  xos_cfg() { local v=${1:-}; v=${!v:-}; [[ -n $v ]] && printf '%s' "$v"; }
  xos_need_cfg() { local v; v=$(xos_cfg "$2") && { printf '%s' "$v"; return 0; }; printf '%s: set %s in the environment (%s)\n' "${0##*/}" "$2" "$1" >&2; return 2; }
fi

DRY=0
PKG_DIR=
TARGET_USER=${TARGET_USER:-}
AUTOSTART=off
SYNC=yes
USER_LAYER=1
MONITOR_MODE=1920x1080@60
ALLOW_ANY_ROOT=0
MIN_FREE_GIB=14
FIREWALL=auto                                           # auto = Omarchy's ufw rules + ssh first, only on a kernel that loads them; no = leave ufw alone
UFW_PRESET='disable ufw.service'                        # becomes 'enable ufw.service' once the firewall step configured ufw
LOCAL_REPO=/var/lib/xavier-repo
STATE_DIR=/var/lib/xavier-omarchy
LOG=/var/log/xavier-omarchy-install.log
PACMAN_CONF=/etc/pacman.conf
OMARCHY_SERVER='https://pkgs.omarchy.org/stable/$arch'
KEY_PARTUUID=$(xos_cfg XOS_KEY_PARTUUID | tr 'A-F' 'a-f' || true)   # XOS_KEY_PARTUUID: the USB rescue key, never a target (unset: only the root-device guard applies)
APP_DEV=/dev/nvme0n1p1                                  # the NVMe root: the only mutation target
# Names that exist in Arch Linux ARM AND in Omarchy's repository where a dependency wants Omarchy's build (a versioned depend of
# omarchy-desktop). The first repository wins for a bare name, so the bare name would pick Arch Linux ARM's older one and make
# the transaction unsatisfiable (found 2026-11-12: quickshell 0.3.2-1 vs >= 0.3.2.r7).
PINNED_FROM_OMARCHY=(quickshell)
# Packages this machine wants that Omarchy's package set does not name (report 25): smartmontools (NVMe health: the validation
# storage check reports n.a. without it), strace (the debug tool the bring-up used; kept on purpose, not by accident), ydotool
# (synthetic keyboard/mouse input over uinput: the board's only input device may be gpio-keys, so the desktop is proven with it).
EXTRA_PACKAGES=(smartmontools strace ydotool)
# tpm2-tss ships /etc/tpm2-tss/fapi-profiles/*.json as backup files; the Arch Linux ARM image carried the pre-4.2 defaults, so every
# upgrade left a .pacnew. These are the sha256 of the known-stale (unmodified-default) copies: only a file with exactly that digest
# is replaced by its .pacnew (the Xavier has no TPM, nothing can depend on the profile contents).
PACNEW_STALE_SHA256=(7f0a1d5529f987faf93be4baae05bf02f2619dbda4a9499b664c9cef46318e85 b13a1027cd41dc4dcef1b7dc326021421cfd2789a453807e20393374aac0f428)
MARK='managed by install_omarchy_desktop.sh'

while (($#)); do
  case $1 in
    --dry-run) DRY=1; shift ;;
    --pkg-dir) PKG_DIR=${2:?--pkg-dir needs a directory}; shift 2 ;;
    --user) TARGET_USER=${2:?--user needs a name}; shift 2 ;;
    --autostart) AUTOSTART=${2:?--autostart needs off|l2}; shift 2 ;;
    --monitor-mode) MONITOR_MODE=${2:?--monitor-mode needs WxH@Hz or preferred}; shift 2 ;;
    --sync) SYNC=${2:?--sync needs yes|no}; shift 2 ;;
    --no-user-layer) USER_LAYER=0; shift ;;
    --allow-any-root) ALLOW_ANY_ROOT=1; shift ;;
    --min-free-gib) MIN_FREE_GIB=${2:?--min-free-gib needs a number}; shift 2 ;;
    --firewall) FIREWALL=${2:?--firewall needs auto|no}; shift 2 ;;
    -h | --help) sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "$PROG: unknown option $1 (see --help)" >&2; exit 2 ;;
  esac
done
[[ -n $TARGET_USER ]] || TARGET_USER=$(xos_need_cfg "the account that owns the desktop session; or pass --user NAME" XOS_USER) || exit 2
[[ $AUTOSTART == off || $AUTOSTART == l2 ]] || { echo "$PROG: --autostart must be off or l2" >&2; exit 2; }
[[ $SYNC == yes || $SYNC == no ]] || { echo "$PROG: --sync must be yes or no" >&2; exit 2; }
[[ $FIREWALL == auto || $FIREWALL == no ]] || { echo "$PROG: --firewall must be auto or no" >&2; exit 2; }

say() { printf '%s %s: %s\n' "$(date -u +%FT%TZ)" "$PROG" "$*"; }
warn() { say "WARNING: $*" >&2; }
die() { say "ERROR: $*" >&2; exit 1; }
act() { if ((DRY)); then say "DRY-RUN: $*"; else "$@"; fi; }
CHANGED=0       # set when a file or a service state changed (drives daemon-reload)
REPO_UPDATED=0  # set when repo-add changed the local repository (forces `pacman -Sy` even with --sync no)
PLACED=()       # every file this run owns (written or kept), for files.manifest

((EUID == 0)) || die "run as root (sudo)"
if ((!DRY)); then
  install -d -m 755 "$STATE_DIR"
  exec > >(tee -a "$LOG") 2>&1
fi

pm() { OMARCHY_ALLOW_DIRECT_PACMAN=1 pacman --noconfirm --color never "$@"; }

# ---- helpers -------------------------------------------------------------------------------------------------------------
# write_managed DEST MODE < content : atomic, idempotent, refuses to overwrite a file we do not manage
write_managed() {
  local dest=$1 mode=$2 tmp
  tmp=$(mktemp)
  cat >"$tmp"
  PLACED+=("$dest")
  if [[ -e $dest || -L $dest ]]; then
    grep -q "$MARK" "$dest" 2>/dev/null || { rm -f "$tmp"; die "$dest exists and is not managed by this script; refusing to overwrite"; }
    if cmp -s "$tmp" "$dest"; then say "keep   $dest"; rm -f "$tmp"; return 0; fi
  fi
  if ((DRY)); then say "DRY-RUN: would write $dest ($mode)"; rm -f "$tmp"; return 0; fi
  install -d "$(dirname "$dest")"
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$dest"
  say "wrote  $dest"
  CHANGED=1
}
remove_managed() { # DEST: delete a file only if it carries our marker
  local dest=$1
  [[ -e $dest || -L $dest ]] || return 0
  grep -q "$MARK" "$dest" 2>/dev/null || { warn "$dest is not managed by this script; leaving it"; return 0; }
  act rm -f "$dest"
  ((DRY)) || { say "removed $dest"; CHANGED=1; }
}
root_partuuid() { blkid -s PARTUUID -o value "$(findmnt -no SOURCE /)" 2>/dev/null | tr 'A-F' 'a-f' || true; }
boot_digest() { # what L4TLauncher and both kernels read: must be identical before and after
  {
    local f
    for f in /boot/extlinux/extlinux.conf /boot/Image /boot/initrd; do
      if [[ -f $f ]]; then sha256sum "$f"; fi
    done
    if [[ -d /boot/omarchy ]]; then find /boot/omarchy -type f -print0 | sort -z | xargs -0 -r sha256sum; fi
  } | sha256sum | cut -d' ' -f1
}
latest_pkg() { # DIR NAME -> newest NAME-<ver>-<rel>-aarch64.pkg.tar.* in DIR (empty when none)
  { ls -1 "$1"/"$2"-[0-9]*-aarch64.pkg.tar.* 2>/dev/null || true; } | { grep -v '\.sig$' || true; } | sort -V | tail -n 1
}
omarchy_list() { # PATH-TO-/usr: print the Jetson package set (names), pins applied
  local root=$1 n
  OMARCHY_PATH=$root/share/omarchy PATH="$root/bin:$PATH" bash "$root/bin/omarchy-pkg-defaults" aarch64-jetson 2>/dev/null |
    while read -r n; do
      [[ -n $n ]] || continue
      case " ${PINNED_FROM_OMARCHY[*]} " in *" $n "*) n=omarchy/$n ;; esac
      printf '%s\n' "$n"
    done
}

# ---- 0. preflight ----------------------------------------------------------------------------------------------------------
preflight() {
  say "== preflight (dry-run=$DRY, user=$TARGET_USER, autostart=$AUTOSTART, sync=$SYNC)"
  [[ $(uname -m) == aarch64 ]] || die "not an aarch64 machine"
  getent passwd "$TARGET_USER" >/dev/null || die "user $TARGET_USER does not exist"
  local src ruuid
  src=$(findmnt -no SOURCE /); ruuid=$(root_partuuid)
  if ((!ALLOW_ANY_ROOT)); then
    [[ $src == "$APP_DEV" ]] || die "root is $src, not $APP_DEV (the NVMe Arch); the rescue key must stay untouched. --allow-any-root overrides (fixtures only)"
    if [[ -z $KEY_PARTUUID ]]; then say "XOS_KEY_PARTUUID is not set: the rescue-key PARTUUID compare is skipped (the root device must still be $APP_DEV)"
    else [[ $ruuid != "$KEY_PARTUUID" ]] || die "root PARTUUID is the rescue key's"; fi
  fi
  say "root $src (PARTUUID ${ruuid:-?}), kernel $(uname -r)"
  local avail_gib
  avail_gib=$(df --output=avail -B1G / | tail -n 1 | tr -d ' G')
  ((avail_gib >= MIN_FREE_GIB)) || die "only ${avail_gib} GiB free on /, need $MIN_FREE_GIB"
  say "free space ${avail_gib} GiB"
  [[ ! -e /var/lib/pacman/db.lck ]] || die "pacman lock /var/lib/pacman/db.lck exists"
  command -v repo-add >/dev/null && command -v pacman-key >/dev/null && command -v curl >/dev/null || die "need repo-add, pacman-key, curl"
  curl -fsI --max-time 20 "${OMARCHY_SERVER//\$arch/aarch64}/omarchy.db" >/dev/null || die "cannot reach ${OMARCHY_SERVER//\$arch/aarch64}/omarchy.db"
  say "network: Omarchy repository reachable"
  DESK_PKG= PLAT_PKG=
  if [[ -n $PKG_DIR ]]; then
    [[ -d $PKG_DIR ]] || die "--pkg-dir $PKG_DIR is not a directory"
    DESK_PKG=$(latest_pkg "$PKG_DIR" omarchy-desktop); PLAT_PKG=$(latest_pkg "$PKG_DIR" omarchy-jetson-platform)
    [[ -n $DESK_PKG && -n $PLAT_PKG ]] || die "$PKG_DIR needs omarchy-desktop-*.pkg.tar.* and omarchy-jetson-platform-*.pkg.tar.*"
    if [[ -f $PKG_DIR/SHA256SUMS ]]; then
      (cd "$PKG_DIR" && sha256sum -c --ignore-missing SHA256SUMS >/dev/null) || die "SHA256SUMS in $PKG_DIR does not match"
      say "SHA256SUMS in $PKG_DIR verified"
    fi
    say "packages: ${DESK_PKG##*/} ${PLAT_PKG##*/}"
  else
    pacman -Si xavier-os/omarchy-desktop xavier-os/omarchy-jetson-platform >/dev/null 2>&1 ||
      die "no --pkg-dir and the packages are not in the local [xavier-os] repo yet"
    say "packages: already in the local [xavier-os] repo"
  fi
}

# ---- 1. snapshot (first run only) ---------------------------------------------------------------------------------------------
# The omarchy-desktop scriptlet REPLACES four files other packages own (os-release symlink, nsswitch.conf, faillock.conf,
# /etc/skel/.bashrc; report 10 section 9a). Their pre-install state is kept so that remove_omarchy_desktop.sh can put them back.
PRE_ETC_FILES=(/etc/os-release /etc/nsswitch.conf /etc/security/faillock.conf /etc/skel/.bashrc)
snapshot() {
  say "== snapshot of the pre-install state (first run only)"
  if ((DRY)); then
    say "DRY-RUN: would keep/write $STATE_DIR/{pre-pacman-Q.txt,pre-pkglist.txt,pacman.conf.pre-omarchy,pre-etc/}"; return 0
  fi
  if [[ -e $STATE_DIR/pre-pacman-Q.txt ]]; then
    say "keep   $STATE_DIR/pre-pacman-Q.txt (first run's snapshot)"
  else
    pacman -Q | sort >"$STATE_DIR/pre-pacman-Q.txt"
    pacman -Qqe | sort >"$STATE_DIR/pre-pkglist.txt"
    cp -a "$PACMAN_CONF" "$STATE_DIR/pacman.conf.pre-omarchy"
    # sysusers creates system users and groups (sddm, avahi, polkitd, ...) that pacman never removes: remember the old ones
    getent passwd | cut -d: -f1,3 | sort >"$STATE_DIR/pre-passwd.txt"
    getent group | cut -d: -f1,3 | sort >"$STATE_DIR/pre-group.txt"
    say "wrote the snapshot: $(wc -l <"$STATE_DIR/pre-pacman-Q.txt") packages"
  fi
  if [[ -d $STATE_DIR/pre-etc ]]; then
    say "keep   $STATE_DIR/pre-etc"
  elif pacman -Qq omarchy-desktop >/dev/null 2>&1; then
    warn "omarchy-desktop is installed already and there is no pre-etc snapshot: remove_omarchy_desktop.sh will fall back to the owning packages"
  else
    local f
    for f in "${PRE_ETC_FILES[@]}"; do
      install -d "$STATE_DIR/pre-etc$(dirname "$f")"
      cp -a "$f" "$STATE_DIR/pre-etc$f"
    done
    say "wrote  $STATE_DIR/pre-etc (${#PRE_ETC_FILES[@]} files)"
  fi
}

# ---- 2. repository order -----------------------------------------------------------------------------------------------------
repo_config() {
  say "== pacman.conf: [omarchy] last (Arch Linux ARM first)"
  local block
  block=$(cat <<EOF
# BEGIN xavier-omarchy ($MARK; remove with remove_omarchy_desktop.sh)
# Omarchy's aarch64 repository is listed LAST: Arch Linux ARM (core, extra, alarm, aur) and [xavier-os] come first, so Hyprland >= 0.57
# (software-renderer detection, hyprwm/Hyprland#16343), aquamarine and Mesa follow Arch Linux ARM; Omarchy only supplies the names
# Arch Linux ARM lacks (patch 0009 of omarchy-desktop, report 10 section 3). Omarchy's stable repository FIRST fails to resolve.
[omarchy]
Server = $OMARCHY_SERVER
# END xavier-omarchy
EOF
)
  if grep -q '^# BEGIN xavier-omarchy' "$PACMAN_CONF"; then
    local cur
    cur=$(sed -n '/^# BEGIN xavier-omarchy/,/^# END xavier-omarchy/p' "$PACMAN_CONF")
    if [[ $cur == "$block" ]]; then say "keep   $PACMAN_CONF (block current)"; return 0; fi
    die "the xavier-omarchy block in $PACMAN_CONF differs from this script's; fix by hand or run remove_omarchy_desktop.sh first"
  fi
  grep -q '^\[omarchy\]' "$PACMAN_CONF" && die "$PACMAN_CONF already has an unmanaged [omarchy] section"
  # [omarchy] must stay after every Arch Linux ARM repository: it is appended at the end of the file
  if ((DRY)); then say "DRY-RUN: would append the [omarchy] block to $PACMAN_CONF"; return 0; fi
  { printf '\n%s\n' "$block"; } >>"$PACMAN_CONF"
  say "wrote  $PACMAN_CONF (block appended)"
}

# ---- 3. our packages into the local repo -----------------------------------------------------------------------------------
local_repo() {
  say "== local repository $LOCAL_REPO"
  [[ -n $PKG_DIR ]] || { say "no --pkg-dir: packages are expected in the repo already"; return 0; }
  local f dest changed=0
  for f in "$DESK_PKG" "$PLAT_PKG"; do
    dest=$LOCAL_REPO/${f##*/}
    if [[ -f $dest ]] && cmp -s "$f" "$dest"; then say "keep   $dest"; continue; fi
    act install -m 644 "$f" "$dest"; changed=1
  done
  if ((changed)); then
    if ((DRY)); then say "DRY-RUN: would repo-add the packages to $LOCAL_REPO/xavier-os.db.tar.zst and regenerate SHA256SUMS"; return 0; fi
    (cd "$LOCAL_REPO" && repo-add -q xavier-os.db.tar.zst "${DESK_PKG##*/}" "${PLAT_PKG##*/}")
    (cd "$LOCAL_REPO" && { sha256sum -- *.pkg.tar.*; sha256sum -- xavier-os.db.tar.zst xavier-os.files.tar.zst; } >SHA256SUMS)
    chmod 644 "$LOCAL_REPO"/*
    say "repo-add done: xavier-os.db now lists $(tar -tf "$LOCAL_REPO/xavier-os.db.tar.zst" | grep -c '/$') packages"
    CHANGED=1; REPO_UPDATED=1    # pacman reads its own copy of the db: it needs -Sy to see the new packages
  fi
}

# ---- 4. databases and keyring --------------------------------------------------------------------------------------------------
sync_and_keyring() {
  say "== databases, keyring"
  if [[ $SYNC == yes ]] || ((REPO_UPDATED)) || [[ ! -e /var/lib/pacman/sync/omarchy.db || ! -e /var/lib/pacman/sync/xavier-os.db ]]; then
    act pm -Sy
  else
    say "--sync no: databases kept"
  fi
  if pacman -Qq omarchy-keyring >/dev/null 2>&1 && pacman-key --list-keys 2>/dev/null | grep -qi omarchy; then
    say "keep   omarchy-keyring (installed, keys imported)"
    return 0
  fi
  if ((DRY)); then say "DRY-RUN: would bootstrap omarchy-keyring (download, install with SigLevel Optional, pacman-key --populate omarchy)"; return 0; fi
  local url tmpd
  tmpd=$(mktemp -d)
  url=$(pacman -Sp omarchy-keyring 2>/dev/null | tail -n 1)
  [[ $url == https://* ]] || die "cannot resolve the omarchy-keyring URL (got '$url')"
  curl -fsSL -o "$tmpd/keyring.pkg.tar.zst" "$url"
  # The keyring that vouches for the repository cannot be verified by the repository: the one bootstrap install is unsigned-OK,
  # over HTTPS from pkgs.omarchy.org, as the ISO does it.
  sed 's/^SigLevel.*/SigLevel = Optional TrustAll/' "$PACMAN_CONF" >"$tmpd/boot.conf"
  pm --config "$tmpd/boot.conf" -U "$tmpd/keyring.pkg.tar.zst"
  pacman-key --populate omarchy
  rm -rf "$tmpd"
  CHANGED=1
}

# ---- 5. packages --------------------------------------------------------------------------------------------------------------
install_missing() {
  local n need=()
  for n in "$@"; do pacman -Qq "${n#*/}" >/dev/null 2>&1 || need+=("$n"); done
  if ((${#need[@]})); then act pm -S --needed "${need[@]}"; else say "keep   all $# packages installed"; fi
}

packages() {
  say "== packages"
  if [[ $SYNC == yes ]]; then act pm -Su; fi
  act pm -S --needed omarchy-desktop omarchy-jetson-platform
  local list
  list=$(mktemp)
  omarchy_list /usr >"$list"
  [[ -s $list ]] || die "omarchy-pkg-defaults aarch64-jetson printed nothing"
  say "Jetson package set: $(wc -l <"$list") names ($(grep -c '^omarchy/' "$list") pinned to Omarchy's repository)"
  # Only names that are NOT installed: `-S --needed` would also upgrade every installed member whose sync-database version is newer, a partial
  # upgrade when --sync no (measured on L4: it pulled openssl 4.1.0 and broke the transaction on libcrypto.so=3). The two own packages above
  # still go through --needed (the local repo is the one place whose newer version must win).
  install_missing $(cat "$list")
  cp "$list" "$STATE_DIR/package-set.txt" 2>/dev/null || true
  rm -f "$list"
  say "extra packages: ${EXTRA_PACKAGES[*]}"
  install_missing "${EXTRA_PACKAGES[@]}"
}

# ---- 5b. firewall ------------------------------------------------------------------------------------------------------------
# Omarchy's install/config/firewall.sh (default deny incoming, LocalSend 53317, allow-docker-dns, ufw-docker, ENABLED=yes + `systemctl enable ufw`)
# allows NO ssh: applied alone it locks this headless board out (report 34). So `ufw allow 22/tcp` (comment xavier-ssh; IPv4 + IPv6 with IPV6=yes; not
# `limit`: rate limiting breaks tooling that opens many sessions) runs FIRST, and firewall.sh runs only when the RUNNING kernel loads ufw's real rules
# (a throw-away netns + `ufw-init --datadir` on a COPY of /etc/ufw: the test of report 30 section 10). The stock 5.10 `primary` kernel is what that
# protects. Nothing starts now: ufw comes up at the next boot. ufw.service gets ConditionKernelVersion=*xavier* so a boot on the stock kernel skips it
# instead of half-loading rules. enable_ufw.sh on the workstation is the live way (lockout guard, verification, rollback).
ufw_loads_here() { # 0 = the running kernel accepts ufw's whole IPv4 + IPv6 rule set
  local ns=xufwcap$$ t rc=0 v4 v6
  t=$(mktemp -d); mkdir -p "$t/etc/default"
  cp -a /etc/ufw "$t/etc/"; cp /etc/default/ufw "$t/etc/default/"
  sed -i 's/^ENABLED=.*/ENABLED=yes/' "$t/etc/ufw/ufw.conf"
  if ! ip netns add "$ns" 2>/dev/null; then rm -rf "$t"; return 1; fi
  ip netns exec "$ns" /usr/lib/ufw/ufw-init --datadir "$t" force-reload >"$t/out" 2>&1 || rc=$?
  v4=$(ip netns exec "$ns" iptables-save 2>/dev/null | grep -c '^-A' || true)
  v6=$(ip netns exec "$ns" ip6tables-save 2>/dev/null | grep -c '^-A' || true)
  ip netns del "$ns" 2>/dev/null || true
  if ((rc != 0)); then say "ufw-init in a netns failed (rc $rc): $(tail -n2 "$t/out" | tr '\n' ' ')"; fi
  rm -rf "$t"
  ((rc == 0 && v4 > 40 && v6 > 40))
}
firewall() {
  say "== firewall (Omarchy's ufw rules; ssh allowed first)"
  local fw=/usr/share/omarchy/install/config/firewall.sh
  if [[ $FIREWALL == no ]]; then say "skip: --firewall no"; return 0; fi
  if ! command -v ufw >/dev/null || ! command -v ufw-docker >/dev/null || [[ ! -r $fw ]]; then
    if ((DRY)); then say "DRY-RUN: ufw, ufw-docker and $fw come with the packages; the kernel test and the rules would run after the install"; return 0; fi
    warn "ufw, ufw-docker or $fw missing: firewall not configured"; return 0
  fi
  if ! ufw_loads_here; then
    warn "kernel $(uname -r) does not load ufw's rules (xtables modules missing): firewall NOT configured on this kernel (never on the stock 5.10 primary entry); re-run on an xavier mainline kernel or use enable_ufw.sh"
    return 0
  fi
  say "kernel $(uname -r) loads ufw's real IPv4 + IPv6 rules in a netns"
  [[ $(sed -n 's/^IPV6=//p' /etc/default/ufw) == yes ]] || warn "/etc/default/ufw IPV6 is not yes: IPv6 stays unfiltered"
  act ufw allow 22/tcp comment 'xavier-ssh'
  act bash "$fw"
  write_managed /etc/systemd/system/ufw.service.d/10-xavier-kernel.conf 644 <<EOF
# $MARK (report 34). ufw loads its rules from the xtables modules of the mainline xavier kernels; on the stock 5.10 kernel the unit is skipped
# (no failed unit, no half-loaded rule set) instead of failing at boot.
[Unit]
ConditionKernelVersion=*xavier*
EOF
  UFW_PRESET='enable ufw.service'
  CHANGED=1
}

# ---- 6. board overlay ---------------------------------------------------------------------------------------------------------
overlay() {
  say "== board overlay (presets, SDDM, services)"
  write_managed /etc/systemd/system-preset/00-xavier-omarchy.preset 644 <<EOF
# $MARK (report 18). 00- sorts before omarchy-desktop's 80-omarchy-desktop.preset, so a later \`systemctl preset-all\` does not turn
# these on here: NetworkManager and the systemd-networkd config own eth0 and the DHCP lease by MAC (a second manager would break
# ssh), ufw is enabled only by the firewall step (ssh allowed first, kernel proven), linux-modules-cleanup deletes the other
# kernel's /usr/lib/modules tree, power-profiles-daemon has no ACPI profile on a Jetson, docker/cups/avahi/oomd are not wanted
# on a desktop that is only a display for now.
disable NetworkManager.service
$UFW_PRESET
disable linux-modules-cleanup.service
disable power-profiles-daemon.service
disable docker.socket
disable cups.service
disable avahi-daemon.service
disable systemd-oomd.service
EOF
  if [[ -e /usr/lib/systemd/system/sddm.service ]] || ((DRY)); then
    write_managed /etc/systemd/system/sddm.service.d/10-xavier-mainline.conf 644 <<EOF
# $MARK (report 18). SDDM (the Omarchy desktop on the TV) starts only on the mainline kernel (the L2 menu entry, 6.18.x-xavier*):
# the stock-kernel \`primary\` entry has no tegra-drm and stays a headless server.
[Unit]
ConditionKernelVersion=*xavier*
EOF
  fi
  # Hyprland (aquamarine) opens the tegra-drm device itself: Mesa's EGL picks the "tegra" gallium driver, which has no GPU behind it
  # ("DRI2: failed to create screen") and Hyprland aborts. MESA_LOADER_DRIVER_OVERRIDE=kms_swrast makes it render with llvmpipe into
  # KMS dumb buffers (report 18). Its clients need LIBGL_ALWAYS_SOFTWARE=1 instead, which Hyprland itself cannot have: the
  # omarchy-desktop package adds it at hyprland.start for what Hyprland spawns (patch 0011), not here.
  write_managed /etc/xdg/uwsm/env.d/50-xavier-jetson 644 <<EOF
# $MARK (report 18). Sourced by uwsm for every graphical session (XDG config hierarchy).
# Jetson AGX Xavier on the mainline kernel (tegra-drm): the GV11B has no Mesa driver. Without this, Mesa's EGL fails
# "DRI2: failed to create screen" on the KMS device and Hyprland aborts at start.
case "\$(uname -r)" in
  *xavier*)
    export MESA_LOADER_DRIVER_OVERRIDE=kms_swrast
    # owe-render (the video wallpaper renderer) opens mpv with every hwdec interop: the "cuda" one dlopens the stock-kernel
    # L4T libcuda, whose NvRmGpuLibOpen dereferences NULL when there is no nvgpu (SIGSEGV, report 25). No hardware decode exists
    # on a CPU-rendered desktop anyway.
    export OWE_HWDEC=no
    export OWE_MPV_OPTIONS=gpu-hwdec-interop=no
    ;;
esac
EOF
  write_managed /etc/sddm.conf.d/20-xavier-greeter.conf 644 <<EOF
# $MARK (reports 18 and 25). The SDDM greeter is two processes that need opposite Mesa settings on the tegra-drm device (same split as
# the session, patch 0011): the compositor (start-hyprland --config /usr/share/sddm/hyprland.lua) needs MESA_LOADER_DRIVER_OVERRIDE=kms_swrast
# and breaks with LIBGL_ALWAYS_SOFTWARE; the Qt greeter (sddm-greeter-qt6) gets the render node and SIGSEGVs in dri2_query_image under the
# override (measured: after every logout the login screen died), and works with LIBGL_ALWAYS_SOFTWARE=1. GreeterEnvironment reaches both,
# so the compositor command removes the software variable and sets the override for itself only.
[General]
GreeterEnvironment=LIBGL_ALWAYS_SOFTWARE=1

[Wayland]
CompositorCommand=env -u LIBGL_ALWAYS_SOFTWARE MESA_LOADER_DRIVER_OVERRIDE=kms_swrast start-hyprland -- --config /usr/share/sddm/hyprland.lua
EOF
  # the unit that deletes /usr/lib/modules/<kernel> trees it does not own would remove the other kernel's modules
  if [[ $(systemctl is-enabled linux-modules-cleanup.service 2>/dev/null || true) != masked ]] &&
     [[ -e /usr/lib/systemd/system/linux-modules-cleanup.service ]]; then
    act systemctl mask linux-modules-cleanup.service
  else
    say "keep   linux-modules-cleanup.service masked/absent"
  fi
  # weekly TRIM for the NVMe root (the image ships fstrim.timer disabled)
  if [[ $(systemctl is-enabled fstrim.timer 2>/dev/null || true) != enabled ]]; then
    act systemctl enable fstrim.timer
  else
    say "keep   fstrim.timer enabled"
  fi
  # stale tpm2-tss profile copies: replace by the .pacnew (known-stale digests only; the old copy is kept under STATE_DIR)
  local pn old sum k stale
  for pn in /etc/tpm2-tss/fapi-profiles/*.json.pacnew; do
    [[ -e $pn ]] || continue
    old=${pn%.pacnew}
    sum=$(sha256sum "$old" 2>/dev/null | cut -d' ' -f1)
    stale=0
    for k in "${PACNEW_STALE_SHA256[@]}"; do [[ $sum == "$k" ]] && stale=1; done
    if ((stale)); then
      if ((DRY)); then say "DRY-RUN: would replace $old by $pn (old copy to $STATE_DIR/pacnew-old/)"; continue; fi
      install -d "$STATE_DIR/pacnew-old"
      cp -a "$old" "$STATE_DIR/pacnew-old/"
      mv -f "$pn" "$old"
      say "merged $pn into $old (stale default; old copy in $STATE_DIR/pacnew-old/)"
    else
      warn "$pn left for review: $old is not a known-stale default"
    fi
  done
  if [[ $AUTOSTART == l2 ]]; then
    write_managed /etc/sddm.conf.d/20-xavier-autologin.conf 644 <<EOF
# $MARK (report 18). Log $TARGET_USER straight into the Omarchy session; SDDM itself only runs on the mainline kernel.
[Autologin]
User=$TARGET_USER
Session=omarchy
EOF
    if [[ $(systemctl is-enabled sddm.service 2>/dev/null || true) != enabled ]]; then act systemctl enable sddm.service; CHANGED=1; else say "keep   sddm.service enabled"; fi
  else
    remove_managed /etc/sddm.conf.d/20-xavier-autologin.conf
    if [[ $(systemctl is-enabled sddm.service 2>/dev/null || true) == enabled ]]; then act systemctl disable sddm.service; CHANGED=1; else say "keep   sddm.service not enabled"; fi
  fi
  if ((CHANGED && !DRY)); then systemctl daemon-reload; fi
}

# ---- 6b. upstream install/config scripts (a vetted subset) ---------------------------------------------------------------------
# Upstream's image builder runs install/config/all.sh; this installer did not, and the sweep (report 25) found what that costs:
# no /etc/pam.d/omarchy-lock-password (the Quickshell lock screen refuses to lock: "missing-pam"), no Chromium initial_preferences
# (the "Chromium Additional Terms of Service" dialog on first start), no browser policy directory. These are idempotent, so they
# run every time; "wrote" is logged only when the digest of the files they own changed. Deliberately NOT run: increase-lockout-limit
# (sed on system-auth/sddm-autologin: a bad edit there breaks autologin or ssh), docker (no-op), locale/language (the image already
# has en_US.UTF-8), snapper (ext4 root, no btrfs) and enable-services (NetworkManager/cups/avahi would take over eth0); firewall.sh runs in firewall().
UPSTREAM_CONFIG=(theme-system browser-policy lockscreen-pam ssh-command-path ssh-keepalive)
upstream_config_state() { # digest of every file the vetted scripts own
  local f
  {
    for f in /etc/pam.d/omarchy-lock-password /usr/lib/chromium/initial_preferences /etc/security/pam_env.conf \
             /etc/ssh/ssh_config.d/20-omarchy-keepalive.conf /usr/share/icons/Yaru/scalable/actions/go-previous-symbolic.svg; do
      if [[ -e $f || -L $f ]]; then printf '%s %s\n' "$f" "$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1 || true)"; fi
    done
    if [[ -d /etc/chromium/policies/managed ]]; then find /etc/chromium/policies/managed -type f -exec sha256sum {} + 2>/dev/null || true; fi
  } | sort | sha256sum | cut -d' ' -f1
}
upstream_config() {
  say "== upstream install/config subset (${UPSTREAM_CONFIG[*]})"
  local s before after
  if ((DRY)); then
    for s in "${UPSTREAM_CONFIG[@]}"; do say "DRY-RUN: would run /usr/share/omarchy/install/config/$s.sh"; done
    return 0
  fi
  [[ -d /usr/share/omarchy/install/config ]] || die "/usr/share/omarchy/install/config missing: omarchy-desktop is not installed"
  before=$(upstream_config_state)
  for s in "${UPSTREAM_CONFIG[@]}"; do
    [[ -f /usr/share/omarchy/install/config/$s.sh ]] || die "upstream install/config/$s.sh not found"
    env OMARCHY_PATH=/usr/share/omarchy OMARCHY_INSTALL=/usr/share/omarchy/install OMARCHY_INSTALL_USER="$TARGET_USER" \
      PATH=/usr/share/omarchy/bin:/usr/local/sbin:/usr/local/bin:/usr/bin bash -euo pipefail -c \
      'source "$1"' _ "/usr/share/omarchy/install/config/$s.sh" || die "install/config/$s.sh failed (see $LOG)"
  done
  after=$(upstream_config_state)
  if [[ $before == "$after" ]]; then say "keep   upstream config files (digest unchanged)"; else say "wrote  upstream config files (lock-screen PAM, Chromium preferences/policy, ssh defaults)"; fi
}

# ---- 7. user layer ------------------------------------------------------------------------------------------------------------
user_layer() {
  ((USER_LAYER)) || { say "== user layer skipped (--no-user-layer)"; return 0; }
  say "== user layer for $TARGET_USER"
  local home uid
  home=$(getent passwd "$TARGET_USER" | cut -d: -f6); uid=$(id -u "$TARGET_USER")
  if ((DRY)); then
    say "DRY-RUN: would seed /etc/skel into $home (no clobber), replace an empty .bashrc, run omarchy-provision-user --first-install as $TARGET_USER"
    return 0
  fi
  [[ -d /etc/skel/.config/omarchy || -d /etc/skel/.config/hypr ]] || die "/etc/skel has no Omarchy config: omarchy-desktop is not installed"
  # what the user layer adds to $HOME, so that remove_omarchy_desktop.sh --purge-user-layer can move exactly that aside
  if [[ ! -e $STATE_DIR/pre-home.txt && ! -f $home/.local/state/omarchy/done/finalize-user ]]; then
    find "$home" -mindepth 1 -not -path "$home/.cache/*" | sort >"$STATE_DIR/pre-home.txt"
    say "wrote  $STATE_DIR/pre-home.txt ($(wc -l <"$STATE_DIR/pre-home.txt") paths under $home before the user layer)"
  fi
  if [[ -f $home/.bashrc && ! -s $home/.bashrc ]]; then
    runuser -u "$TARGET_USER" -- cp -f /etc/skel/.bashrc "$home/.bashrc"
    say "replaced the empty $home/.bashrc with Omarchy's"
  fi
  runuser -u "$TARGET_USER" -- cp -a --no-clobber /etc/skel/. "$home/"
  say "seeded $home from /etc/skel (existing files kept)"
  if [[ -f $home/.local/state/omarchy/done/finalize-user ]]; then
    say "keep   user finalization done (~/.local/state/omarchy/done/finalize-user)"
  else
    runuser -u "$TARGET_USER" -- env -i HOME="$home" USER="$TARGET_USER" LOGNAME="$TARGET_USER" SHELL=/bin/bash LANG=C.UTF-8 \
      PATH=/usr/share/omarchy/bin:/usr/local/sbin:/usr/local/bin:/usr/bin OMARCHY_PATH=/usr/share/omarchy \
      OMARCHY_SETUP_CONTEXT=provision-owner XDG_RUNTIME_DIR="/run/user/$uid" \
      omarchy-provision-user --first-install
  fi
  # TV mode: measured (report 18), 3840x2160@60 on llvmpipe keeps all 8 cores busy (Hyprland ~590 % + Quickshell ~170 %), 1920x1080@60
  # idles at ~2 %. A marked block at the END of the user's monitors.lua (the last hl.monitor for an output wins; `preferred` removes it).
  # It names HDMI-A-1 as well as the wildcard: Omarchy's scaler (Super+/) persists an output-specific 'mode = "preferred"' rule, which beats a
  # wildcard rule and silently put the TV back on its 4K preferred mode (board, 2026-11-12, report 25 section 11).
  local mon=$home/.config/hypr/monitors.lua tmp
  if [[ -f $mon ]]; then
    tmp=$(mktemp)
    awk '/^-- BEGIN xavier-omarchy monitor/{skip=1} !skip{print} /^-- END xavier-omarchy monitor/{skip=0}' "$mon" >"$tmp"
    if [[ $MONITOR_MODE != preferred ]]; then
      printf -- '-- BEGIN xavier-omarchy monitor (install_omarchy_desktop.sh --monitor-mode; report 18: 4K on the CPU renderer pegs every core)\nhl.monitor({ output = "", mode = "%s", position = "auto", scale = 1 })\nhl.monitor({ output = "HDMI-A-1", mode = "%s", position = "auto", scale = 1 })\n-- END xavier-omarchy monitor\n' "$MONITOR_MODE" "$MONITOR_MODE" >>"$tmp"
    fi
    if cmp -s "$tmp" "$mon"; then say "keep   $mon (monitor mode $MONITOR_MODE)"; else cat "$tmp" >"$mon"; say "wrote  monitor mode $MONITOR_MODE into $mon"; fi
    rm -f "$tmp"
  fi
}

# ---- 8. record + boot-chain guard -----------------------------------------------------------------------------------------------
record() {
  ((!DRY)) || { say "== record skipped (dry-run)"; return 0; }
  say "== record"
  pacman -Q | sort >"$STATE_DIR/pkglist-after.txt"
  : >"$STATE_DIR/files.manifest"
  local f
  for f in "${PLACED[@]}"; do [[ -f $f ]] && sha256sum "$f" >>"$STATE_DIR/files.manifest"; done
  sort -u -o "$STATE_DIR/files.manifest" "$STATE_DIR/files.manifest"
  {
    echo "date=$(date -u +%FT%TZ)"
    echo "user=$TARGET_USER"
    echo "autostart=$AUTOSTART"
    echo "kernel=$(uname -r)"
    echo "omarchy_desktop=$(pacman -Q omarchy-desktop | cut -d' ' -f2)"
    echo "hyprland=$(pacman -Q hyprland | cut -d' ' -f2)"
  } >"$STATE_DIR/installed.env"
  say "recorded: $(wc -l <"$STATE_DIR/pkglist-after.txt") packages, $(wc -l <"$STATE_DIR/files.manifest") managed files"
}

# ---- dry-run: resolve everything against a COPY of the pacman database ---------------------------------------------------------
plan_resolve() {
  say "== dry-run resolution (copy of the pacman database; nothing on this system changes)"
  local t d desk plat
  t=$(mktemp -d); chmod 755 "$t"; trap 'rm -rf "$t"' RETURN   # the download user (alpm) must read the temporary repo
  desk=${DESK_PKG:-}; plat=${PLAT_PKG:-}
  if [[ -z $desk ]]; then say "no --pkg-dir: the resolution of the local packages is not previewed"; return 0; fi
  mkdir -p "$t/db" "$t/repo" "$t/x"
  cp -a /var/lib/pacman/. "$t/db/"
  cp "$desk" "$plat" "$t/repo/"
  (cd "$t/repo" && repo-add -q xavier-os-plan.db.tar.gz "${desk##*/}" "${plat##*/}")
  { sed '/^# BEGIN xavier-omarchy/,/^# END xavier-omarchy/d' "$PACMAN_CONF"
    printf '\n[omarchy]\nSigLevel = Optional TrustAll\nServer = %s\n\n[xavier-os-plan]\nSigLevel = Never\nServer = file://%s\n' "$OMARCHY_SERVER" "$t/repo"
  } >"$t/pacman.conf"
  d=(pacman --config "$t/pacman.conf" --dbpath "$t/db")
  "${d[@]}" -Sy >"$t/sync.out" 2>&1 || { cat "$t/sync.out" >&2; die "dry-run: pacman -Sy against the copy failed"; }
  tar -xf "$desk" -C "$t/x" usr/bin usr/share/omarchy/install
  local list
  list=$(omarchy_list "$t/x/usr")
  [[ -n $list ]] || die "dry-run: no package set from the package"
  say "package set: $(wc -l <<<"$list") names, pinned to Omarchy's repository: ${PINNED_FROM_OMARCHY[*]}"
  # shellcheck disable=SC2046
  if "${d[@]}" -Sp --needed --print-format '%r/%n %v %s' omarchy-desktop omarchy-jetson-platform $(tr '\n' ' ' <<<"$list") >"$t/plan.txt" 2>"$t/plan.err"; then
    say "resolution OK: $(wc -l <"$t/plan.txt") packages would be installed or upgraded, $(awk '{s+=$3} END {printf "%.0f", s/1048576}' "$t/plan.txt") MiB to download"
    cut -d/ -f1 "$t/plan.txt" | sort | uniq -c | sed 's/^/    /'
    { grep -E '^[a-z0-9-]+/(hyprland|aquamarine|quickshell|mesa|sddm|uwsm|omarchy-desktop|omarchy-jetson-platform) ' "$t/plan.txt" || true; } | sed 's/^/    /'
    if grep -qE '/(linux-aarch64[a-z0-9-]*|linux-rpi[a-z0-9-]*|cuda|nvidia-utils|nvidia-open-dkms|limine[a-z-]*|grub) ' "$t/plan.txt"; then
      die "the transaction would pull a kernel/NVIDIA package the Jetson guard refuses"
    fi
  else
    cat "$t/plan.err" >&2
    die "dry-run: the package set does not resolve"
  fi
}

# ---- main ---------------------------------------------------------------------------------------------------------------------
preflight
BOOT_BEFORE=$(boot_digest)
say "/boot digest before: $BOOT_BEFORE"
if ((DRY)); then
  snapshot; repo_config; local_repo
  plan_resolve
  firewall; overlay; user_layer
  say "== dry-run complete: nothing was changed"
  exit 0
fi
snapshot
repo_config
local_repo
sync_and_keyring
packages
firewall
overlay
upstream_config
user_layer
record
BOOT_AFTER=$(boot_digest)
if [[ $BOOT_AFTER != "$BOOT_BEFORE" ]]; then
  die "/boot changed during the install (before $BOOT_BEFORE, after $BOOT_AFTER): something touched extlinux/Image/initrd; compare with the pre-install copy and STOP"
fi
echo "$BOOT_AFTER" >"$STATE_DIR/boot.sha256"
say "/boot digest unchanged: $BOOT_AFTER"
say "== done. Omarchy desktop installed for $TARGET_USER; start it by hand first (xavier_os/scripts/omarchy/run_hyprland_manual.sh) or boot menu digit 3 with --autostart l2"
