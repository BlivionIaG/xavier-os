#!/usr/bin/env bash
# Compare the .ko set of a staged module tree with a reference list (one relative path per line,
# e.g. reports/board-modules.txt captured read-only on the board with
#   ssh xavier 'cd /lib/modules/5.10.216-tegra && find . -name "*.ko" | sed "s#^\./##" | sort').
# Usage: compare-modules.sh <stage/lib/modules/<rel>> <reference-list>
set -euo pipefail
tree=$1; ref=$2
(cd "$tree" && find . -name '*.ko' | sed 's#^\./##' | sort) > /tmp/cm.$$.built
echo "built: $(wc -l < /tmp/cm.$$.built)  reference: $(wc -l < "$ref")"
echo "--- only in reference (missing from build):"; comm -13 /tmp/cm.$$.built "$ref"
echo "--- only in build:"; comm -23 /tmp/cm.$$.built "$ref"
rm -f /tmp/cm.$$.built
