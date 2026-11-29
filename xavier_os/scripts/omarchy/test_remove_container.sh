#!/usr/bin/env bash
# test_remove_container.sh - prove remove_omarchy_desktop.sh in an aarch64 Arch Linux ARM container on the build host (never on the board).
# Purpose: install_omarchy_desktop.sh followed by remove_omarchy_desktop.sh must give the pre-install machine back, except for what is
#   listed as "cannot be undone" in the header of the remove script. This script runs that whole cycle off-board and compares the states.
# Why: the remove script was only syntax-checked; the board is not to be used as a test bed for an undo.
# Usage (on the workstation):
#   xavier_os/scripts/omarchy/test_remove_container.sh run [--from post-install] [--no-reinstall]   sync files to the build host, start the driver detached
#   xavier_os/scripts/omarchy/test_remove_container.sh wait                                          block (sleep 300 s between looks) until it ends
#   xavier_os/scripts/omarchy/test_remove_container.sh status                                         last timing lines + the running stage
#   xavier_os/scripts/omarchy/test_remove_container.sh fetch [DIR]                                    copy the logs back (default: docs/research/omarchy-port/25-evidence/remove-test)
# Stages (one persistent container, `docker exec` per stage; /rt-state/<name>/ inside the container holds each capture):
#   install phase (container rt-main, image xavier-omarchy-clean):
#     setup           (a) user user, [xavier-os] repo with the l4t packages the board has, systemctl shim, baseline capture
#     dry-install     (b) install --dry-run: a second capture must equal the baseline
#     install         (c) real install (--sync yes --autostart l2, user layer; falls back to --no-user-layer + a fixture when
#                         omarchy-provision-user cannot run without systemd, and says so); then `docker commit` -> rt-post-install
#   remove phase (container rt-rm from rt-post-install; rt-purge from the same image for --purge-user-layer):
#     remove-dry      (d) remove --dry-run: nothing may change
#     remove          (e) real remove;  compare   (f) against the baseline
#     reinstall       (g) install again, pacman -Q against the first install's pkglist-after.txt
#     purge           (e') --purge-user-layer in rt-purge: the user layer moved aside, user data kept
#     pacnew          (e'') fixture in rt-pn: a merged tpm2-tss profile (pacnew-old/) must be swapped back to .pacnew by the remove
# Prerequisites: the build host named by XOS_BUILDER_HOST (user@host or ssh alias; optional XOS_BUILDER_KEY = ssh identity file, XOS_BUILDER_DIR = work dir under its
#   home, default xavier-build; environment or ~/.config/xavier-os/config); on it the image
#   xavier-omarchy-clean (xavier_os/packages/omarchy/test/Dockerfile.*), docker + qemu-user for linux/arm64, ~25 GiB free, network to
#   pkgs.omarchy.org and the ALARM mirrors. Package sources on the build host (copied, never moved): ~/<XOS_BUILDER_DIR>/OmarchyFull/out (omarchy-desktop),
#   ~/<XOS_BUILDER_DIR>/DisplayCuda/xb/repo (omarchy-jetson-platform), ~/<XOS_BUILDER_DIR>/rootfs/repo (l4t-core, l4t-init, l4t-tools). Everything
#   lives in ~/<XOS_BUILDER_DIR>/DesktopFinish/remove-test/; containers run niced with --cpus 2 --memory 8g. The install under qemu takes
#   roughly an hour; re-runnable (containers and the rt-post-install image are replaced).
# Inside the container the same file runs as `test_remove_container.sh --stage NAME` (root, PATH with /opt/xshim first).
# Owner: DesktopFinish.RemoveTest.
set -uo pipefail
export LC_ALL=C

# ===================================================================================================================================
# container side
# ===================================================================================================================================
ST=/rt-state
OWN=/pkgs/own
stage_say() { printf '%s rt[%s]: %s\n' "$(date -u +%FT%TZ)" "${STAGE:-?}" "$*"; }
PASSES=0 FAILS=0
chk() { # DESCRIPTION CMD... : PASS/FAIL line
  local d=$1; shift
  if "$@" >/dev/null 2>&1; then PASSES=$((PASSES + 1)); echo "PASS $d"; else FAILS=$((FAILS + 1)); echo "FAIL $d"; fi
}

capture() { # NAME: everything the comparison looks at
  local d=$ST/$1
  rm -rf "$d"; mkdir -p "$d"
  pacman -Q | sort >"$d/pacman-Q.txt"
  systemctl list-unit-files --no-legend --no-pager 2>/dev/null | awk '{print $1, $2}' | sort >"$d/units.txt"
  find /etc \( -path /etc/resolv.conf -o -path /etc/hosts -o -path /etc/hostname -o -path /etc/mtab -o -path /etc/pacman.d/gnupg \) -prune -o \
    -printf '%y %p %m %U:%G -> %l\n' | sort >"$d/etc-meta.txt"
  find /etc \( -path /etc/resolv.conf -o -path /etc/hosts -o -path /etc/hostname -o -path /etc/mtab -o -path /etc/pacman.d/gnupg \) -prune -o \
    -type f -exec sha256sum {} + 2>/dev/null | sort -k2 >"$d/etc-sha256.txt"
  getent passwd | sort >"$d/passwd.txt"
  getent group | sort >"$d/group.txt"
  cp -a /etc/pacman.conf "$d/pacman.conf"
  gpg --homedir /etc/pacman.d/gnupg --list-keys --with-colons 2>/dev/null | awk -F: '$1=="fpr"{print $10}' | sort >"$d/keyring-fpr.txt"
  { ls -la /var/lib/xavier-repo 2>&1 | awk '{print $1, $3, $4, $9, $10, $11}' | grep -v '^total'
    [[ -e /var/lib/xavier-repo/xavier-os.db.tar.zst ]] && tar -tf /var/lib/xavier-repo/xavier-os.db.tar.zst | sort
    cat /var/lib/xavier-repo/SHA256SUMS 2>/dev/null | sed 's/^[0-9a-f]*  //' | sort; } >"$d/xavier-repo.txt" 2>&1
  find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /run -o -path /tmp -o -path "$ST" -o -path /var/cache -o -path /var/log \
    -o -path /var/lib/pacman/sync -o -path /var/lib/pacman/local -o -path /etc -o -path /root/.cache -o -path /var/tmp \) -prune -o \
    -printf '%y %p\n' 2>/dev/null | sort >"$d/inventory.txt"
  find / -xdev \( -name '*.pacnew' -o -name '*.pacsave' \) 2>/dev/null | sort >"$d/pacnew.txt"
  { ls -la /home/user 2>&1; find /home/user -mindepth 1 2>/dev/null | sort; } >"$d/home.txt"
  stage_say "captured $1: $(wc -l <"$d/pacman-Q.txt") packages, $(wc -l <"$d/etc-meta.txt") /etc entries, $(wc -l <"$d/inventory.txt") other paths"
}

compare() { # BASE CUR OUT_PREFIX: prints a summary, writes the full diffs; returns 0 when there is no difference at all
  local b=$ST/$1 c=$ST/$2 o=$ST/$3 f rc=0
  mkdir -p "$o"
  for f in units.txt etc-meta.txt etc-sha256.txt passwd.txt group.txt keyring-fpr.txt xavier-repo.txt inventory.txt pacnew.txt; do
    if diff "$b/$f" "$c/$f" >"$o/$f.diff"; then echo "SAME $f"; else echo "DIFF $f ($(grep -c '^[<>]' "$o/$f.diff") lines)"; rc=1; fi
  done
  if cmp -s "$b/pacman.conf" "$c/pacman.conf"; then echo "SAME pacman.conf (byte-identical)"; else echo "DIFF pacman.conf"; diff "$b/pacman.conf" "$c/pacman.conf" >"$o/pacman.conf.diff"; rc=1; fi
  awk '{print $1}' "$b/pacman-Q.txt" >"$o/.nb"; awk '{print $1}' "$c/pacman-Q.txt" >"$o/.nc"
  comm -13 "$o/.nb" "$o/.nc" >"$o/pkgs-added.txt"
  comm -23 "$o/.nb" "$o/.nc" >"$o/pkgs-missing.txt"
  awk 'NR==FNR{v[$1]=$2; next} ($1 in v) && v[$1]!=$2 {print $1, v[$1], "->", $2}' "$b/pacman-Q.txt" "$c/pacman-Q.txt" >"$o/pkgs-changed.txt"
  rm -f "$o/.nb" "$o/.nc"
  echo "pacman -Q: $(wc -l <"$o/pkgs-added.txt") added, $(wc -l <"$o/pkgs-missing.txt") missing, $(wc -l <"$o/pkgs-changed.txt") version-changed (upgrades by the install)"
  [[ -s $o/pkgs-added.txt && -s $o/pkgs-missing.txt ]] && rc=1
  return $rc
}

# omarchy-desktop's PreTransaction hook 05-omarchy-passwordless-revoke runs /usr/bin/omarchy-sudo-passwordless, whose startup check reads
# /proc/<parent>/exe and cmdline and demands /usr/bin/bash -p: under qemu-user these name the emulator, so the hook always aborts the
# transaction ("Refusing an unsafe Bash startup", measured). On the board (native kernel) it passes. The test replaces the hook for the
# duration of the remove (same file name in /etc/pacman.d/hooks wins) and takes the replacement away again before the comparison.
run_remove() { # [remove args]
  local made=0 rc
  [[ -d /etc/pacman.d/hooks ]] || { install -d /etc/pacman.d/hooks; made=1; }
  printf '[Trigger]\nOperation = Upgrade\nOperation = Remove\nType = Package\nTarget = omarchy-desktop\n\n[Action]\nDescription = (test: qemu stand-in for the passwordless revoke)\nWhen = PreTransaction\nExec = /usr/bin/true\n' \
    >/etc/pacman.d/hooks/05-omarchy-passwordless-revoke.hook
  bash /scripts/remove_omarchy_desktop.sh --allow-any-root --user user "$@"
  rc=$?
  echo "remove exit $rc"
  rm -f /etc/pacman.d/hooks/05-omarchy-passwordless-revoke.hook
  if ((made)); then rmdir /etc/pacman.d/hooks; fi
  return $rc
}
shim_install() {
  install -d /opt/xshim
  cat >/opt/xshim/systemctl <<'EOF'
#!/bin/bash
# container shim: no systemd PID 1 here. enable/disable/mask/unmask/is-enabled/preset/list-* act on the files; the rest is a no-op.
a=
for x in "$@"; do case $x in -*) ;; *) a=$x; break ;; esac; done
case $a in
  daemon-reload | daemon-reexec | start | stop | restart | reload | try-restart | reset-failed) exit 0 ;;
  is-active) echo inactive; exit 3 ;;
  *) exec /usr/bin/systemctl "$@" ;;
esac
EOF
  chmod 755 /opt/xshim/systemctl
}

stage_setup() {
  shim_install
  getent passwd user >/dev/null || useradd -m -u 1000 -U -G "$(for g in wheel video render; do getent group $g >/dev/null && printf '%s,' $g; done | sed 's/,$//')" user
  install -d -m 700 -o user -g user /home/user/.ssh
  echo 'ssh-ed25519 AAAAFIXTURE user@test' >/home/user/.ssh/authorized_keys
  echo 'ls -la' >/home/user/.bash_history
  echo 'user data that must survive' >/home/user/mydata.txt
  chown -R user:user /home/user
  # the board's own repo with what is installed from it before the Omarchy install: l4t-* (omarchy-jetson-platform depends on l4t-init, l4t-tools)
  install -d -m 755 /var/lib/xavier-repo
  cp /pkgs/l4t/*.pkg.tar.zst /var/lib/xavier-repo/
  (cd /var/lib/xavier-repo && repo-add -q xavier-os.db.tar.zst l4t-*.pkg.tar.zst &&
    { sha256sum -- *.pkg.tar.*; sha256sum -- xavier-os.db.tar.zst xavier-os.files.tar.zst; } >SHA256SUMS && chmod 644 ./*)
  printf '\n[xavier-os]\nSigLevel = Optional TrustAll\nServer = file:///var/lib/xavier-repo\n' >>/etc/pacman.conf
  pacman -Sy --noconfirm >/dev/null 2>&1 || stage_say "WARNING: pacman -Sy failed"
  # base-system tools the board has and the container image lacks (the scripts and this test use cmp/diff)
  pacman -S --noconfirm --needed diffutils 2>&1 | tail -3
  pacman -U --noconfirm --needed /var/lib/xavier-repo/l4t-core-*.zst /var/lib/xavier-repo/l4t-tools-*.zst /var/lib/xavier-repo/l4t-init-*.zst 2>&1 | tail -5
  uname -m; findmnt -no SOURCE /; df -h / | tail -1
  echo "fstrim.timer baseline: $(systemctl is-enabled fstrim.timer 2>&1)"
  ls -la /etc/tpm2-tss/fapi-profiles/ 2>&1; sha256sum /etc/tpm2-tss/fapi-profiles/*.json 2>&1
  capture baseline
}

stage_dry_install() {
  capture before-dry
  bash /scripts/install_omarchy_desktop.sh --dry-run --allow-any-root --pkg-dir $OWN --sync yes --autostart l2 --user user
  echo "install --dry-run exit $?"
  capture after-dry
  compare before-dry after-dry cmp-dry-install && echo "RESULT dry-install changed nothing" || echo "RESULT dry-install CHANGED something (see cmp-dry-install)"
}

stage_install() {
  local rc
  bash /scripts/install_omarchy_desktop.sh --allow-any-root --pkg-dir $OWN --sync yes --autostart l2 --user user
  rc=$?
  echo "install exit $rc"
  if ((rc != 0)); then
    stage_say "install failed with the user layer: retrying --no-user-layer, then the fixture"
    echo "USER_LAYER=fixture" >"$ST/user-layer-mode"
    bash /scripts/install_omarchy_desktop.sh --allow-any-root --pkg-dir $OWN --sync no --autostart l2 --user user --no-user-layer
    rc=$?
    echo "install --no-user-layer exit $rc"
    ((rc == 0)) || return 1
    # fixture for what omarchy-provision-user would add (it needs a user systemd session): seeded skel + state marker + a few config files
    runuser -u user -- cp -a --no-clobber /etc/skel/. /home/user/
    runuser -u user -- bash -c 'mkdir -p ~/.local/state/omarchy/done ~/.config/omarchy/current && : >~/.local/state/omarchy/done/finalize-user && echo fixture >~/.config/omarchy/current/theme'
  else
    echo "USER_LAYER=real" >"$ST/user-layer-mode"
  fi
  cp /var/lib/xavier-omarchy/pkglist-after.txt "$ST/first-pkglist-after.txt"
  capture post-install
  compare baseline post-install cmp-install-vs-baseline >/dev/null
  ls -la /var/lib/xavier-omarchy
}

stage_remove_dry() {
  capture before-rmdry
  bash /scripts/remove_omarchy_desktop.sh --dry-run --allow-any-root --user user "$@"
  echo "remove --dry-run exit $?"
  capture after-rmdry
  compare before-rmdry after-rmdry cmp-remove-dry && echo "RESULT remove --dry-run changed nothing" || echo "RESULT remove --dry-run CHANGED something (see cmp-remove-dry)"
}

stage_remove() { # [--purge-user-layer]
  run_remove "$@"
  echo "(rc of the remove above)"
  capture post-remove
}

stage_compare() { # OUT [expect-purge]
  local out=${1:-cmp-remove-vs-baseline}
  echo "=== comparison post-remove vs baseline"
  compare baseline post-remove "$out"
  echo "=== explicit checks"
  chk "/etc/pacman.conf byte-identical to the baseline" cmp /etc/pacman.conf "$ST/baseline/pacman.conf"
  chk "/etc/os-release is Arch Linux ARM's symlink again" bash -c '[[ $(readlink /etc/os-release) == /usr/lib/os-release ]] && grep -q "^ID=archarm" /etc/os-release'
  chk "/etc/nsswitch.conf has no omarchy marker" bash -c '! grep -qi omarchy /etc/nsswitch.conf'
  chk "/etc/security/faillock.conf restored" bash -c 'grep -q "^# *deny" /etc/security/faillock.conf || ! grep -qi omarchy /etc/security/faillock.conf'
  chk "/etc/skel/.bashrc has no omarchy marker" bash -c '! grep -qi omarchy /etc/skel/.bashrc'
  chk "no omarchy key left in the keyring" bash -c '! pacman-key --list-keys 2>/dev/null | grep -qi omarchy'
  chk "no .pacnew/.pacsave beyond the baseline" diff -q "$ST/baseline/pacnew.txt" "$ST/post-remove/pacnew.txt"
  chk "/var/lib/xavier-repo lists only the l4t packages" bash -c '! ls /var/lib/xavier-repo | grep -q omarchy'
  chk "no [omarchy] section in pacman.conf" bash -c '! grep -q "^\[omarchy\]" /etc/pacman.conf'
  chk "fstrim.timer is as in the baseline ($(awk '$1=="fstrim.timer"{print $2}' "$ST/baseline/units.txt"))" bash -c '[[ $(systemctl is-enabled fstrim.timer 2>/dev/null) == '"$(awk '$1=="fstrim.timer"{print $2}' "$ST/baseline/units.txt")"' ]]'
  chk "sddm.service is not enabled" bash -c '[[ $(systemctl is-enabled sddm.service 2>/dev/null || true) != enabled ]]'
  chk "user's own data survived" bash -c 'grep -q survive /home/user/mydata.txt && grep -q FIXTURE /home/user/.ssh/authorized_keys && [[ -s /home/user/.bash_history ]]'
  chk "state dir keeps the pre-install snapshots" test -e /var/lib/xavier-omarchy/pre-pacman-Q.txt
  echo "checks: $PASSES passed, $FAILS failed"
  echo "--- pacman -Q version-changed (upgrades the install made; not undoable): $(wc -l <"$ST/$out/pkgs-changed.txt")"
  echo "--- units diff";      cat "$ST/$out/units.txt.diff" | head -40
  echo "--- passwd/group diff"; cat "$ST/$out/passwd.txt.diff" "$ST/$out/group.txt.diff" | head -40
  echo "--- pacman.conf diff"; cat "$ST/$out/pacman.conf.diff" 2>/dev/null | head
  echo "--- keyring diff";    cat "$ST/$out/keyring-fpr.txt.diff" | head
  echo "--- xavier-repo diff"; cat "$ST/$out/xavier-repo.txt.diff" | head -20
  echo "--- /etc meta diff (first 150 lines of $(wc -l <"$ST/$out/etc-meta.txt.diff"))"; head -150 "$ST/$out/etc-meta.txt.diff"
  echo "--- /etc sha256 diff (first 100 lines of $(wc -l <"$ST/$out/etc-sha256.txt.diff"))"; head -100 "$ST/$out/etc-sha256.txt.diff"
  echo "--- leftover paths outside /etc (> only: $(grep -c '^>' "$ST/$out/inventory.txt.diff"), < only: $(grep -c '^<' "$ST/$out/inventory.txt.diff"))"
  grep '^>' "$ST/$out/inventory.txt.diff" | sed 's/^> . //' | awk -F/ '{print "/" $2 "/" $3 "/" $4}' | sort | uniq -c | sort -rn | head -60
}

stage_reinstall() {
  bash /scripts/install_omarchy_desktop.sh --allow-any-root --pkg-dir $OWN --sync yes --autostart l2 --user user
  echo "install (2nd) exit $?"
  pacman -Q | sort >"$ST/second-pacman-Q.txt"
  capture post-reinstall
  echo "=== pacman -Q second install vs first install's pkglist-after.txt"
  if diff "$ST/first-pkglist-after.txt" "$ST/second-pacman-Q.txt" >"$ST/second-vs-first.diff"; then echo "IDENTICAL"; else echo "DIFFERENT ($(grep -c '^[<>]' "$ST/second-vs-first.diff") lines):"; head -60 "$ST/second-vs-first.diff"; fi
  compare post-install post-reinstall cmp-reinstall-vs-install
}

stage_purge_checks() {
  local d
  echo "=== user layer purge"
  d=$(ls -d /home/user/omarchy-removed-* 2>/dev/null | head -1)
  echo "moved-aside dir: ${d:-none}"; [[ -n $d ]] && find "$d" -mindepth 1 -maxdepth 3 | sort | head -80
  chk "omarchy-removed-* exists" test -d "${d:-/nonexistent}"
  chk "mydata.txt, .ssh, .bash_history stayed" bash -c 'grep -q survive /home/user/mydata.txt && test -s /home/user/.ssh/authorized_keys && test -s /home/user/.bash_history'
  chk "\$HOME/.config/omarchy is gone" bash -c '! test -e /home/user/.config/omarchy'
  chk "finalize-user marker is gone from \$HOME" bash -c '! test -e /home/user/.local/state/omarchy/done/finalize-user'
  find /home/user -mindepth 1 -not -path '/home/user/omarchy-removed-*' -not -path '/home/user/.cache/*' | sort >"$ST/home-after-purge.txt"
  if diff <(sort /var/lib/xavier-omarchy/pre-home.txt) "$ST/home-after-purge.txt" >"$ST/home-vs-prehome.diff"; then echo "SAME \$HOME equals pre-home.txt"; else echo "DIFF \$HOME vs pre-home.txt:"; head -40 "$ST/home-vs-prehome.diff"; fi
  echo "checks (purge): $PASSES passed, $FAILS failed"
}

stage_pacnew() { # fixture for the tpm2-tss .pacnew merge (the container's profiles are not the known-stale ones, so install never merged): remove must swap back
  local f=/etc/tpm2-tss/fapi-profiles/P_RSA2048SHA256.json
  cp -a "$f" "$ST/pn-new.json"
  install -d /var/lib/xavier-omarchy/pacnew-old
  echo '{"stale": true}' >/var/lib/xavier-omarchy/pacnew-old/P_RSA2048SHA256.json
  run_remove
  echo "(rc of the remove above)"
  chk "the profile is the old copy again" grep -q stale "$f"
  chk "the .pacnew is the merged (new) one" cmp "$f.pacnew" "$ST/pn-new.json"
  chk "pacnew-old holds no profile any more" bash -c '! ls /var/lib/xavier-omarchy/pacnew-old/*.json'
  echo "checks (pacnew): $PASSES passed, $FAILS failed"
}

stage_main() {
  STAGE=$1; shift
  export PATH=/opt/xshim:/usr/local/sbin:/usr/local/bin:/usr/bin
  mkdir -p "$ST"
  stage_say "start $STAGE $*"
  case $STAGE in
    setup) stage_setup ;;
    dry-install) stage_dry_install ;;
    install) stage_install ;;
    remove-dry) stage_remove_dry "$@" ;;
    remove) stage_remove "$@" ;;
    compare) stage_compare "$@" ;;
    reinstall) stage_reinstall ;;
    purge-checks) stage_purge_checks ;;
    pacnew) stage_pacnew ;;
    *) echo "unknown stage $STAGE"; return 2 ;;
  esac
  local rc=$?
  stage_say "end $STAGE rc=$rc"
  return $rc
}

if [[ ${1:-} == --stage ]]; then shift; stage_main "$@"; exit $?; fi

# ===================================================================================================================================
# workstation side
# ===================================================================================================================================
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
repo=$(cd "$here/../../.." && pwd)
# shellcheck source=../../ship/lib/xos-env.sh
. "$here/../../ship/lib/xos-env.sh"
cmd=${1:-}; shift || true
host='' key='' BD=xavier-build
case $cmd in
  run | status | wait | fetch)
    host=$(xos_need_cfg "the build host that runs the aarch64 container: user@host or an ssh alias" XOS_BUILDER_HOST) || exit 2
    key=$(xos_cfg XOS_BUILDER_KEY || true)   # optional ssh identity file for the build host
    BD=$(xos_cfg XOS_BUILDER_DIR || echo xavier-build) ;;
esac
kopt=()
[[ -z $key ]] || kopt=(-i "$key")
W=$BD/DesktopFinish/remove-test
ssh_() { ssh "${kopt[@]+"${kopt[@]}"}" -o BatchMode=yes "$host" "$@"; }
case $cmd in
  run)
    ssh_ "mkdir -p $W/scripts $W/logs $W/pkgs/own $W/pkgs/l4t"
    rsync -a -e "ssh ${key:+-i $key}" "$here/install_omarchy_desktop.sh" "$here/remove_omarchy_desktop.sh" "$here/test_remove_container.sh" "$host:$W/scripts/"
    ssh_ "cd $W && cp -n ~/$BD/OmarchyFull/out/omarchy-desktop-0.1.0-4-aarch64.pkg.tar.xz ~/$BD/DisplayCuda/xb/repo/omarchy-jetson-platform-0.1.0-2-aarch64.pkg.tar.zst pkgs/own/ &&
      cp -n ~/$BD/rootfs/repo/l4t-{core,init,tools}-35.6.5-1-aarch64.pkg.tar.zst pkgs/l4t/ &&
      (cd pkgs/own && sha256sum -- *.pkg.tar.* >SHA256SUMS) && chmod -R a+rX pkgs scripts"
    ssh_ "cat >$W/driver.sh && chmod +x $W/driver.sh" <<'DRIVER'
#!/usr/bin/env bash
# runs on the build host, detached; args: [--from post-install] [--no-reinstall]
set -uo pipefail
cd "$(dirname "$(readlink -f "$0")")"
FROM=start REINSTALL=1
while (($#)); do case $1 in --from) FROM=$2; shift 2 ;; --no-reinstall) REINSTALL=0; shift ;; *) shift ;; esac; done
mkdir -p logs; : >logs/timings.txt
RUN="nice -n 19 docker run -d --platform linux/arm64 --cpus 2 --memory 8g -v $PWD/scripts:/scripts:ro,z -v $PWD/pkgs:/pkgs:ro,z"
stage() { # CONTAINER STAGE [args]  -> logs/<stage>.log, timing line
  local c=$1 s=$2 t0=$SECONDS; shift 2
  echo "$(date -u +%FT%TZ) start $c/$s" >>logs/timings.txt
  docker exec "$c" env PATH=/opt/xshim:/usr/local/sbin:/usr/local/bin:/usr/bin bash /scripts/test_remove_container.sh --stage "$s" "$@" >"logs/$c-$s.log" 2>&1
  echo "$(date -u +%FT%TZ) end   $c/$s rc=$? seconds=$((SECONDS - t0))" >>logs/timings.txt
}
fetch_state() { rm -rf "logs/state-$1"; docker cp "$1:/rt-state" "logs/state-$1" 2>/dev/null; }
if [[ $FROM == start ]]; then
  docker rm -f rt-main >/dev/null 2>&1
  $RUN --name rt-main xavier-omarchy-clean sleep infinity >/dev/null
  stage rt-main setup; stage rt-main dry-install; stage rt-main install
  docker commit rt-main rt-post-install >/dev/null && echo "$(date -u +%FT%TZ) committed rt-post-install" >>logs/timings.txt
  fetch_state rt-main
  docker rm -f rt-main >/dev/null
fi
docker rm -f rt-rm rt-purge rt-pn >/dev/null 2>&1
$RUN --name rt-rm rt-post-install sleep infinity >/dev/null
stage rt-rm remove-dry; stage rt-rm remove; stage rt-rm compare cmp-remove-vs-baseline
((REINSTALL)) && stage rt-rm reinstall
fetch_state rt-rm
docker rm -f rt-rm >/dev/null
$RUN --name rt-purge rt-post-install sleep infinity >/dev/null
stage rt-purge remove --purge-user-layer; stage rt-purge compare cmp-purge-vs-baseline; stage rt-purge purge-checks
fetch_state rt-purge
docker rm -f rt-purge >/dev/null
$RUN --name rt-pn rt-post-install sleep infinity >/dev/null
stage rt-pn pacnew
docker rm -f rt-pn >/dev/null
echo "$(date -u +%FT%TZ) ALL DONE" >>logs/timings.txt
DRIVER
    ssh_ "cd $W && setsid -f nohup ./driver.sh $* >logs/driver.out 2>&1 </dev/null; echo started driver"
    ;;
  status)
    ssh_ "cd $W && cat logs/timings.txt; docker ps --format '{{.Names}} {{.Status}}'"
    ;;
  wait)
    while ! ssh_ "grep -q 'ALL DONE' $W/logs/timings.txt" 2>/dev/null; do sleep 300; done
    echo "driver finished"
    ;;
  fetch)
    dest=${1:-$repo/docs/research/omarchy-port/25-evidence/remove-test}
    mkdir -p "$dest"
    # logs + the comparison outputs (cmp-*), every file capped at 200 kB; the raw captures (inventories, /etc hashes) stay on the build host
    ssh_ "cd $W && rm -rf fetch && mkdir fetch && cp logs/*.log logs/timings.txt fetch/ &&
      for d in logs/state-*/cmp-* logs/state-*/*.diff logs/state-*/first-pkglist-after.txt logs/state-*/user-layer-mode; do
        [ -e \$d ] || continue; o=fetch/\${d#logs/}; mkdir -p \$(dirname \$o)
        if [ -d \$d ]; then mkdir -p \$o; for f in \$d/*; do head -c 200000 \$f >\$o/\${f##*/}; done; else head -c 200000 \$d >\$o; fi
      done && tar -C fetch -cf - ." | tar -xf - -C "$dest"
    echo "logs in $dest"
    ;;
  *)
    sed -n '2,/^set -uo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
