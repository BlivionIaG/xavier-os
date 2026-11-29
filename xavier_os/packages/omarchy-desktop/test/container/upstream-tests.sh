#!/bin/bash
# Runs inside xavier-omarchy-builder, after build.sh: the upstream shell tests that
# cover what the patches touch, against the patched tree makepkg prepared.
set -uo pipefail
src=$(echo "$HOME"/build/omarchy-desktop/src/omarchy-*/)
cd "$src" || exit 1
fail=0
if (( $# )); then tests=("$@"); else
  tests=(aarch64-jetson-dispatch server-edition hw-platform lifecycle-dispatch pacman-templates platform-packages
    image-target-platform jetson-software-rendering package-name hyprland-software-rendering region-pacman
    channel-switch bin-style version update-pacman-guard platform-setup nvidia-install-packages)
fi
for t in "${tests[@]}"; do
  f=test/shell.d/$t-test.sh
  echo "=== $f"
  if timeout 1200 bash "$f"; then echo "RESULT $t: ok"; else echo "RESULT $t: FAILED ($?)"; fail=1; fi
done
exit $fail
