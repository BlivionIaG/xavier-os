# shellcheck shell=bash
# 30-desktop.sh - DSK group (tier 2, mainline-l4): the Omarchy desktop driven with REAL input (ydotool over /dev/uinput), by the sweep of
# xavier_os/scripts/omarchy/sweep_desktop.sh (report 25). Each test runs one or two sweep groups as the desktop user and turns the sweep's
# `ID<TAB>PASS|FAIL|NA|SKIP<TAB>note` lines into one verdict: every FAIL is a deviation unless its ID is in baseline func.desktop_flaky (a timing-
# dependent item: the FAIL becomes a WARN, the ID is named in the detail). NA lines (no Wi-Fi, no battery, no microphone ...) never fail.
# The sweep itself puts everything back (windows closed, theme/wallpaper/volume/clipboard restored, ydotoold stopped, the PAM file restored by a trap).
# Stable subset = everything that passed on every L4 run of report 25; the rest is flagged flaky, see docs/status/REPLAY.md.

# dsk_sweep GROUP [extra sweep flags]: the sweep's TSV lines for one group, as the desktop user (30-420 s)
dsk_sweep() {
  local g=$1 s; shift
  s=$(xv_script sweep_desktop.sh)
  [[ -f $s ]] || { echo "sweep_desktop.sh not found"; return 127; }
  XV_TIMEOUT=${XV_SWEEP_TIMEOUT:-540} as_user bash "$s" --only "$g" --out /dev/null "$@" 2>&1 | awk -F'\t' '$1 ~ /^[A-Z]+[0-9]+$/ && $2 ~ /^(PASS|FAIL|NA|SKIP)$/ { print }'
}

# _dsk_group NAME GROUP... : run the groups, judge their lines
_dsk_group() {
  local name=$1 g o id res note flaky np=0 nn=0 fails='' flk='' total=0 sweep_flags=()
  shift
  need_root || return 0
  have_session || return 0
  flaky=$(bl func.desktop_flaky) || flaky=
  [[ $name == lock ]] && sweep_flags=(--with-lock)
  [[ $name == logout ]] && sweep_flags=(--with-logout)
  for g in "$@"; do
    xrun o dsk_sweep "$g" "${sweep_flags[@]}"
    printf '%s\n' "$o" >>"$(art "sweep-$name.tsv")"
    while IFS=$'\t' read -r id res note; do
      [[ -n $id ]] || continue
      [[ $id =~ ^${g}[0-9]+$ ]] || continue
      total=$((total + 1))
      case $res in
        PASS) np=$((np + 1)) ;;
        FAIL) if word_in "$id" "$flaky"; then flk+="$id(${note:0:70}) "; else fails+="$id(${note:0:90}) "; fi ;;
        *) nn=$((nn + 1)) ;;
      esac
    done <<<"$o"
  done
  if ((total == 0)); then bad "the sweep produced no result lines for $* (no session? tail: ${o:0:160})"; return 0; fi
  [[ -z $fails ]] || bad "sweep $*: FAIL $fails"
  [[ -z $flk ]] || warn "sweep $*: flaky item failed: $flk"
  [[ -n $fails || -n $flk ]] || ok "sweep $*: $np PASS, $nn NA/SKIP, 0 FAIL ($total items)"
}

ft_DSK_01() { _dsk_group session S; }
ft_DSK_02() { _dsk_group bindings K; }
ft_DSK_03() { _dsk_group apps A; }
ft_DSK_04() { _dsk_group capture C T; }
ft_DSK_05() { _dsk_group notifications N; }
ft_DSK_06() { _dsk_group menus OM; }
ft_DSK_07() { _dsk_group files FM; }
ft_DSK_08() { _dsk_group screensaver SC WR; }
ft_DSK_09() { _dsk_group lock L; }
ft_DSK_10() { _dsk_group misc AU NW R H U; }
ft_DSK_11() { _dsk_group logout B; }
