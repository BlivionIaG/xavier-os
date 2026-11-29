#!/usr/bin/env bash
# Build the xavier_os pacman packages inside an Arch Linux ARM (aarch64) container and maintain the
# local pacman repo. Runs on any x86_64/arm64 Linux with docker (+ qemu-user-static binfmt for aarch64
# when the host is x86_64). Designed for a shared docker host (Fedora): nice'd, CPU/RAM-capped,
# works only below $XB.
#
#   build_packages.sh image                 create the builder image from the verified ALARM tarball
#   build_packages.sh build PKGDIR...       makepkg each PKGDIR (relative to xavier_os/packages/), then refresh the repo
#   build_packages.sh repo                  (re)create xavier-os.db + SHA256SUMS from $XB/repo/*.pkg.tar.zst
#   build_packages.sh shell                 interactive builder shell (debugging)
#
# Layout under $XB (default ~/xavier-build/rootfs):
#   dl/      ALARM tarball (+.md5/.sig), NVIDIA .deb sources (makepkg SRCDEST), apt Packages indexes
#   repo/    *.pkg.tar.zst, xavier-os.db(.tar.zst), xavier-os.files, SHA256SUMS
# Env: ONLY (restrict a split PKGBUILD to the named sub-packages, e.g. ONLY="cuda-nvcc-12-2"), XB, JOBS (make -j inside the container, default 3), CPUS (docker --cpus, default 4),
#      MEM (docker --memory, default 8g), BUILDER (image name), NOREPO=1 (skip repo refresh after a build),
#      SOURCE_DATE_EPOCH (passed to makepkg: clamps file mtimes and the .PKGINFO builddate; `make packages` sets it, ADR 0012),
#      ALARM_SNAPSHOT (pinned mirror dir: the builder's pacman reads it), LIVE_UPGRADE=1 (no snapshot: `pacman -Syu` from the live mirror, unpinned makedepends).
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
pkgroot=$(cd "$here/../packages" && pwd)
XB=${XB:-$HOME/xavier-build/rootfs}
JOBS=${JOBS:-3}
CPUS=${CPUS:-4}
MEM=${MEM:-8g}
BUILDER=${BUILDER:-xavier-alarm-builder}
BASE=${BASE:-xavier-alarm-base}
ALARM_URL=http://os.archlinuxarm.org/os/ArchLinuxARM-aarch64-latest.tar.gz
ALARM_KEY=68B3537F39A313B3E574D06777193F152BDBE6A6
DL=$XB/dl REPO=$XB/repo
mkdir -p "$DL" "$REPO"

# --security-opt label=disable: Fedora/SELinux hosts deny container access to bind-mounted home dirs otherwise
drun() { nice -n 19 docker run --rm --platform linux/arm64 --security-opt label=disable --cpus "$CPUS" --memory "$MEM" "$@"; }

cmd_fetch_alarm() {
  cd "$DL"
  local f=ArchLinuxARM-aarch64-latest.tar.gz
  [[ -s $f ]] || { curl -fsSLO "$ALARM_URL"; curl -fsSLO "$ALARM_URL.md5"; curl -fsSLO "$ALARM_URL.sig"; }
  md5sum -c "$f.md5"
  if command -v gpg >/dev/null; then
    local gh; gh=$(mktemp -d)
    GNUPGHOME=$gh gpg --quiet --keyserver hkps://keyserver.ubuntu.com --recv-keys "$ALARM_KEY" 2>/dev/null &&
      GNUPGHOME=$gh gpg --verify "$f.sig" "$f" 2>&1 | grep -E 'Good signature|BAD' || echo "WARN: gpg verification skipped/failed" >&2
    rm -rf "$gh"
  fi
}

cmd_image() {
  cmd_fetch_alarm
  docker image inspect "$BASE" >/dev/null 2>&1 ||
    nice -n 19 docker import --platform linux/arm64 "$DL/ArchLinuxARM-aarch64-latest.tar.gz" "$BASE:latest"
  docker rm -f xavier-builder-setup >/dev/null 2>&1 || true
  drun --name xavier-builder-setup --rm=false "$BASE:latest" bash -euxc '
    pacman-key --init
    pacman-key --populate archlinuxarm
    # no Landlock under qemu-user/docker
    sed -i "s/^#DisableSandboxFilesystem/DisableSandboxFilesystem/;s/^#DisableSandboxSyscalls/DisableSandboxSyscalls/" /etc/pacman.conf
    pacman -Syu --noconfirm --needed base-devel libarchive zstd xz git sudo bc
    userdel -r alarm || true     # ALARM tarball ships alarm:alarm as uid 1000; builder takes that uid
    useradd -m -u 1000 builder
    echo "builder ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/builder
  '
  docker commit xavier-builder-setup "$BUILDER:latest"
  docker rm xavier-builder-setup
}

cmd_repo() {
  drun -v "$REPO:/repo" "$BUILDER:latest" bash -euc '
    cd /repo
    rm -f xavier-os.db* xavier-os.files*
    shopt -s nullglob
    p=(*.pkg.tar.zst)
    [[ ${#p[@]} -gt 0 ]] || { echo "no packages in /repo" >&2; exit 1; }
    repo-add -q xavier-os.db.tar.zst "${p[@]}"
    chown -R 1000:1000 /repo
  '
  (cd "$REPO" && sha256sum -- *.pkg.tar.zst > SHA256SUMS && sha256sum -- xavier-os.db.tar.zst xavier-os.files.tar.zst >> SHA256SUMS)
  echo "repo: $REPO ($(ls "$REPO"/*.pkg.tar.zst | wc -l) packages)"
}

# runs inside the container as root; $1 = package dir name under /pkgsrc
inner_build='
set -euo pipefail
d=$1
sed -i "s/^#DisableSandboxFilesystem/DisableSandboxFilesystem/;s/^#DisableSandboxSyscalls/DisableSandboxSyscalls/" /etc/pacman.conf
if [[ -s /repo/xavier-os.db.tar.zst ]] && ! grep -q "^\[xavier-os\]" /etc/pacman.conf; then
  printf "\n[xavier-os]\nSigLevel = Optional TrustAll\nServer = file:///repo\n" >> /etc/pacman.conf
fi
# pinned snapshot (ALARM_SNAPSHOT, lock/alarm-snapshot.sh): makedepends come from the mirrored files, not from today'"'"'s rolling mirror (a moved [core]
# db against the image'"'"'s older libraries makes `pacman -S` refuse, e.g. openssl 4.x vs libcrypto.so=3 on 2026-11-12)
if [[ -d /snap ]]; then
  cat > /tmp/snap.awk <<"AWK"
/^\[/ { sec = substr($0, 2, length($0) - 2); skip = (sec == "alarm" || sec == "aur") }
skip { next }
/^Include = \/etc\/pacman.d\/mirrorlist/ { print "Server = file:///snap/aarch64/" sec; next }
{ print }
AWK
  awk -f /tmp/snap.awk /etc/pacman.conf > /tmp/pacman-snap.conf && cp /tmp/pacman-snap.conf /etc/pacman.conf
fi
# LIVE_UPGRADE=1 (without ALARM_SNAPSHOT): full `pacman -Syu` from the live mirror first, for PKGBUILDs whose makedepends are not in the snapshot (omarchy-desktop: imagemagick)
if [[ ${LIVE_UPGRADE:-0} = 1 ]]; then pacman -Syu --noconfirm >/dev/null; else pacman -Sy --noconfirm >/dev/null; fi
# ALARM makepkg.conf defaults to .pkg.tar.xz: far too slow for ~3 GB of CUDA under qemu-user; zstd -3.
sed -i "s/^#\?PKGEXT=.*/PKGEXT=\x27.pkg.tar.zst\x27/; s/^#\?COMPRESSZST=.*/COMPRESSZST=(zstd -c -T0 -3 -)/" /etc/makepkg.conf
grep -E "^(PKGEXT|COMPRESSZST)" /etc/makepkg.conf
install -d -o builder -g builder "/home/builder/b/$d"
cp -aL "/pkgsrc/$d/." "/home/builder/b/$d/"   # -L: omarchy-desktop/*.patch are symlinks into ../omarchy/omarchy-lite (the whole packages/ tree is mounted)
chown -R builder:builder "/home/builder/b/$d"
chown builder:builder /srcdest /repo 2>/dev/null || true
mk=$(cd "/home/builder/b/$d" && bash -c "source PKGBUILD; echo \${makedepends[*]}")
[[ -z $mk ]] || pacman -S --needed --noconfirm $mk
cd "/home/builder/b/$d"
[[ -z ${ONLY:-} ]] || sed -i "/^pkgname=(/{N;s/^pkgname=(.*)/pkgname=($ONLY)/}" PKGBUILD   # layout: 2-line pkgname array
# 1) sources into SRCDEST + sha256 check (network only here), 2) build from the verified files.
sudo -u builder env SRCDEST=/srcdest PKGDEST=/repo makepkg -f --verifysource --noconfirm
sudo -u builder env ${SOURCE_DATE_EPOCH:+SOURCE_DATE_EPOCH=$SOURCE_DATE_EPOCH} LANG=C.UTF-8 LC_ALL=C.UTF-8 SRCDEST=/srcdest PKGDEST=/repo MAKEFLAGS="-j$JOBS" makepkg -f --nodeps --noconfirm --noprogressbar
'

cmd_build() {
  [[ $# -gt 0 ]] || { echo "usage: $0 build PKGDIR..." >&2; exit 2; }
  docker image inspect "$BUILDER" >/dev/null 2>&1 || cmd_image
  local d
  for d in "$@"; do
    [[ -f $pkgroot/$d/PKGBUILD ]] || { echo "no PKGBUILD in $pkgroot/$d" >&2; exit 1; }
    echo "=== building $d"
    # reuse the freshly-built repo so later packages can `pacman -S` earlier ones (makedepends only; runtime
    # deps are not resolved because split packages depend on each other: makepkg --nodeps)
    drun -e JOBS="$JOBS" -e ONLY="${ONLY:-}" -e LIVE_UPGRADE="${LIVE_UPGRADE:-0}" ${SOURCE_DATE_EPOCH:+-e SOURCE_DATE_EPOCH="$SOURCE_DATE_EPOCH"} ${ALARM_SNAPSHOT:+-v "$(readlink -f "$ALARM_SNAPSHOT"):/snap:ro"} -v "$pkgroot:/pkgsrc:ro" -v "$DL:/srcdest" -v "$REPO:/repo" \
      "$BUILDER:latest" bash -c "$inner_build" _ "$d"
    [[ ${NOREPO:-0} = 1 ]] || cmd_repo
  done
}

case ${1:-} in
  image) cmd_image ;;
  build) shift; cmd_build "$@" ;;
  repo)  cmd_repo ;;
  shell) drun -it -v "$pkgroot:/pkgsrc:ro" -v "$DL:/srcdest" -v "$REPO:/repo" "$BUILDER:latest" bash ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
