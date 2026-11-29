# shellcheck shell=bash
# 91-packages.sh - PKG group: pacman integrity of our packages, database, lock file, signing, holds, updates, forbidden packages.

# _pkg_list VAR: `pacman -Q` output (name version), cached for the run
_pkg_list() { xcache "$1" pacman -Q || { na "pacman not available"; return 1; }; }

chk_PKG_01() {
  local l ours inst=() p o altered=0 rc
  _pkg_list l || return 0
  ours=$(blr packages.ours) || return 0
  for p in $ours; do printf '%s\n' "$l" | awk -v p="$p" '$1==p{f=1} END{exit !f}' && inst+=("$p"); done
  ((${#inst[@]})) || { bad "none of our packages is installed (baseline packages.ours)"; return 0; }
  need_root || return 0
  XV_ERR=1 XV_TIMEOUT=300 xrun o pacman -Qkk "${inst[@]}"
  rc=$?
  # lines: "warning: pkg: /path (reason)" and "pkg: N total files, M altered files"; backup files under /etc are expected to differ
  local w
  w=$(printf '%s\n' "$o" | grep -E '^(warning|error):' | grep -Ev '^(warning|error): [^:]+: /etc/' | grep -v 'backup file' || true)
  altered=$(printf '%s\n' "$o" | awk '/altered files/{ if ($(NF-2)+0 > 0) n++ } END{print n+0}')
  if [[ -n $w ]]; then bad "pacman -Qkk: $(printf '%s\n' "$w" | head -3 | tr '\n' '|')"
  else ok "pacman -Qkk clean for ${#inst[@]} of our packages ($altered with only /etc backup differences; rc $rc)"; fi
}

chk_PKG_02() {
  local o
  xrun o pacman -Dk
  case $? in
    0) ok "pacman -Dk: database consistent" ;;
    127) na "pacman not available" ;;
    *) bad "pacman -Dk reports problems: $(printf '%s' "$o" | head -3 | tr '\n' '|')" ;;
  esac
}

# _find_lock GLOB: first lock file named GLOB in $XAVIER_LOCK_DIR, else the copy shipped with the suite (run_on_board.sh puts it in $XV_DIR/lock),
# else the repo checkout ($XV_DIR/../lock) or baseline packages.lock_dir_candidates
_find_lock() {
  local d f dirs=${XAVIER_LOCK_DIR:-"$XV_DIR/lock $XV_DIR/../lock $(bl packages.lock_dir_candidates)"}
  for d in $dirs; do
    for f in "$R$d"/$1; do [[ -f $f ]] && { printf '%s' "$f"; return 0; }; done
  done
  return 1
}

# PKG-03: the reference rootfs lock (packages-base.lock: name TAB version ...) must be installed at those versions. Anything else installed
# is fine once Omarchy is on top (OMA-15 locks that set); on a base-only system it is drift.
chk_PKG_03() {
  local l lock miss='' extra='' vmis='' n
  _pkg_list l || return 0
  lock=$(_find_lock 'packages*.lock') || { na "no packages*.lock file (xavier_os/lock/packages-base.lock is written by mkpkglock.py; run_on_board.sh ships it)"; return 0; }
  # lock rows: name TAB version ...; a header row "name version" and # comments are skipped
  miss=$(awk 'NR==FNR{ if ($1!="name" && $1 !~ /^#/ && NF>=2) want[$1]=$2; next } { have[$1]=$2 } END{ for (p in want) if (!(p in have)) printf "%s ", p }' "$lock" <(printf '%s\n' "$l"))
  vmis=$(awk 'NR==FNR{ if ($1!="name" && $1 !~ /^#/ && NF>=2) want[$1]=$2; next } { if (($1 in want) && want[$1]!=$2) printf "%s(%s!=%s) ", $1, $2, want[$1] }' "$lock" <(printf '%s\n' "$l"))
  extra=$(awk 'NR==FNR{ if ($1!="name" && $1 !~ /^#/ && NF>=2) want[$1]=1; next } { if (!($1 in want)) printf "%s ", $1 }' "$lock" <(printf '%s\n' "$l"))
  n=$(printf '%s\n' "$l" | grep -c . || true)
  if [[ -n $miss || -n $vmis ]]; then bad "differs from ${lock##*/}: missing [${miss:0:300}] version mismatch [${vmis:0:300}]"
  elif [[ -z $extra ]]; then ok "$n packages match ${lock##*/}"
  elif have_path /etc/omarchy-edition; then ok "all ${lock##*/} packages installed at the locked versions ($n installed: Omarchy adds the rest, see OMA-15)"
  else bad "packages not in ${lock##*/}: ${extra:0:300}"; fi
}

chk_PKG_04() {
  local conf=$R/etc/pacman.conf bad_repos='' n
  [[ -r $conf ]] || { bad "/etc/pacman.conf unreadable"; return 0; }
  # per repo section: SigLevel (a repo without its own line inherits the global one)
  bad_repos=$(awk '
    /^\[options\]/ { sec="options"; next }
    /^\[/ { gsub(/[][]/,""); sec=$0; repos[sec]=1; next }
    /^SigLevel/ { sub(/^SigLevel[ \t]*=[ \t]*/,""); lvl[sec]=$0 }
    END { for (r in repos) { l = (r in lvl) ? lvl[r] : lvl["options"];
            if (l ~ /(^| )(Package)?Never/ || ((l ~ /(^| )(Package)?Optional/) && r != "xavier-os")) printf "%s(%s) ", r, l } }' "$conf")
  [[ -z $bad_repos ]] && ok "repository SigLevel: only the local xavier-os repo may be Optional" || bad "weak SigLevel on: $bad_repos"
  XV_ERR=0 xrun n pacman-key --list-keys
  case $? in
    127) na "pacman-key not available" ;;
    *) (($(printf '%s\n' "$n" | grep -c '^pub') > 0)) && ok "keyring has $(printf '%s\n' "$n" | grep -c '^pub') keys" || bad "pacman keyring is empty (pacman-key --init/--populate)" ;;
  esac
  :
}

chk_PKG_05() {
  local conf=$R/etc/pacman.conf ign exp x unexpected=
  ign=$(awk -F= '/^(HoldPkg|IgnorePkg|IgnoreGroup)[ \t]*=/{print $2}' "$conf" 2>/dev/null | tr '\n' ' ')
  exp=$(bl packages.ignore_expected) || exp=
  # HoldPkg lists pacman and glibc by default: those are protection, not an ignore
  for x in $ign; do word_in "$x" "$exp pacman glibc" || unexpected+="$x "; done
  [[ -z $unexpected ]] && ok "no unexpected Hold/Ignore entries" || bad "unexpected Hold/Ignore entries: $unexpected"
}

chk_PKG_06() {
  local o n max
  XV_ERR=0 xrun o pacman -Qu
  case $? in
    127) na "pacman not available" ;;
    *)
      n=$(printf '%s\n' "$o" | grep -c . || true)
      max=$(bl packages.updates_max) || max=400
      info "pending updates: $n"
      ((n <= max)) && ok "$n pending updates (limit $max; sync databases may be old)" || bad "$n pending updates (limit $max): the system is far behind; update fully (no partial upgrades)"
      ;;
  esac
}

chk_PKG_07() {
  local p
  [[ ! -e $R/var/lib/pacman/db.lck ]] || bad "pacman database lock /var/lib/pacman/db.lck present"
  p=$(find "$R/etc" -xdev \( -name '*.pacnew' -o -name '*.pacsave' \) 2>/dev/null | head -5 | tr '\n' ' ')
  [[ -z $p ]] || bad "unmerged config files: $p"
  settle "no pacman lock, no .pacnew/.pacsave"
}

chk_PKG_08() {
  local l forb p found=
  _pkg_list l || return 0
  forb=$(blr packages.forbidden) || return 0
  for p in $forb; do printf '%s\n' "$l" | awk -v p="$p" '$1==p{f=1} END{exit !f}' && found+="$p "; done
  [[ -z $found ]] && ok "no forbidden package installed" || bad "forbidden packages installed: $found(ADR 0006/0004: they rewrite /boot or pull a second CUDA)"
}
