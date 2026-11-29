# shellcheck shell=bash
# 85-packages.sh - PKF group (tier 2): package and lock integrity of what is installed. Tier 1 (PKG-03/04, OMA-15) compares versions and config digests;
# this tier verifies the FILES on disk against pacman's own records (pacman -Qk) and the sync-database/local-database consistency (pacman -Dk), and
# re-runs the lock comparisons so one replay command covers the reproducibility story. Read-only (no -Sy, no install).

# pacman -Qk of our packages that are installed (names from baseline packages.ours + omarchy.packages): one "name: N total files, M missing files" line each
pkf_qk() {
  local want have='' p inst
  want="$(bl packages.ours) $(bl omarchy.packages)"
  inst=$(pacman -Qq 2>/dev/null)
  for p in $want; do grep -qx -- "$p" <<<"$inst" && have+="$p "; done
  [[ -n $have ]] || { echo "no packages installed from the list"; return 1; }
  # shellcheck disable=SC2086
  timeout 300 pacman -Qk $have 2>&1
}
pkf_dk() { timeout 120 pacman -Dk 2>&1; }
# tier 1 package checks re-run in-process: PKG-03 (base lock), PKG-04 (repo SigLevel + keyring), OMA-15 (omarchy lock + config digests)
pkf_lock() { XAVIER_LOCK_DIR="${XAVIER_LOCK_DIR:-}" timeout 120 "$XV_DIR/xavier-validate" --profile "$PROFILE" --only PKG-03,PKG-04,OMA-15 --quiet 2>&1; }

# PKF-01: no file of our packages is missing on disk
ft_PKF_01() {
  local o rc npk miss
  need_root || return 0
  XV_TIMEOUT=300 xrun o pkf_qk; rc=$?
  npk=$(grep -c ' total files' <<<"$o" || true)
  ((npk > 0)) || { bad "pacman -Qk printed no per-package line (rc $rc): ${o:0:120}"; return 0; }
  miss=$(awk -F', ' '/ total files/ { split($2, a, " "); if (a[1] > 0) { split($1, n, ":"); printf "%s(%d) ", n[1], a[1] } }' <<<"$o")
  [[ -z $miss ]] && ok "$npk of our packages verified, no file missing (pacman -Qk)" || bad "packages with missing files: ${miss:0:200}"
  info "pacman -Qk: $npk packages, $(grep -c 'warning' <<<"$o" || true) warnings"
}

# PKF-02: pacman's local/sync databases are consistent (dependencies satisfied, no conflicts)
ft_PKF_02() {
  local o
  need_root || return 0
  xrun o pkf_dk
  [[ $o == *"No database errors"* ]] && ok "pacman -Dk: no database errors" || bad "pacman -Dk: ${o:0:200}"
}

# PKF-03: the lock files still describe the installed system (tier 1 PKG-03, PKG-04, OMA-15 as one verdict)
ft_PKF_03() {
  local o rc
  XV_TIMEOUT=120 xrun o pkf_lock; rc=$?
  if ((rc == 0)); then ok "PKG-03 PKG-04 OMA-15: no FAIL ($(tail -n1 <<<"$o" | cut -c1-100))"
  else bad "lock/keyring checks failed (rc $rc): $(grep -E '^(FAIL|ERROR)' <<<"$o" | cut -c1-200 | head -n 3 | tr '\n' '|')"; fi
}
