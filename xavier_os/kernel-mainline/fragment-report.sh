#!/usr/bin/env bash
# fragment-report.sh <resolved .config> <fragment>... : one TSV line per requested symbol (the listing check-config.sh only summarises).
#   columns: fragment  symbol  wanted  resolved  status      status = ok | promoted (=m wanted, =y resolved) | FAIL
#   a symbol the kernel does not know resolves as "n" (renamed/removed/dependency not met) and FAILs when something else was wanted.
# The last line is a summary comment. Exit 0 = every requested symbol landed (promotions allowed), 1 = at least one FAIL.
# Used by container-build.sh (config step -> $OUT/fragment-symbols.tsv) and by hand: ./fragment-report.sh out/config-<krel> fragments/20-systemd-arch.config
set -u
cfg=${1:?usage: fragment-report.sh CONFIG FRAGMENT...}; shift
[ -r "$cfg" ] || { echo "fragment-report: cannot read $cfg" >&2; exit 2; }
n=0 ok=0 prom=0 fail=0
printf 'fragment\tsymbol\twanted\tresolved\tstatus\n'
for frag in "$@"; do
  [ -r "$frag" ] || { echo "fragment-report: cannot read $frag" >&2; exit 2; }
  while IFS= read -r line; do
    case $line in
      CONFIG_*=*) sym=${line%%=*}; want=${line#*=} ;;
      "# CONFIG_"*" is not set") sym=${line#\# }; sym=${sym%% *}; want=n ;;
      *) continue ;;
    esac
    n=$((n+1))
    got=$(grep -E "^${sym}=" "$cfg" | head -1 | cut -d= -f2-); [ -n "$got" ] || got=n
    if [ "$got" = "$want" ]; then st=ok; ok=$((ok+1))
    elif [ "$want" = m ] && [ "$got" = y ]; then st=promoted; prom=$((prom+1))
    else st=FAIL; fail=$((fail+1)); fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$(basename "$frag")" "$sym" "$want" "$got" "$st"
  done < "$frag"
done
printf '# %d requested: %d ok, %d promoted m->y, %d FAIL\n' "$n" "$ok" "$prom" "$fail"
[ "$fail" -eq 0 ]
