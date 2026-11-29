#!/bin/bash
# Adds (or removes) ONE extra SDDM/Wayland session entry, "Omarchy (GPU compositing, experimental)", next to the stock one.
# The stock entry, SDDM's default session and the autologin configuration are never modified.
#
#   install-session.sh                      dry run: prints the desktop file it would write
#   install-session.sh --apply [--source /usr/share/wayland-sessions/X.desktop]   (root)
#   install-session.sh --remove             (root) removes the entry and /opt/xavier-gpu/session
#
# PHASE 2 ONLY, after Main's BOARD GO. Needs aquamarine-xavier-gpu installed (libaquamarine in /opt/xavier-gpu/lib).
set -euo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=env.sh
. "$here/env.sh"

apply=0 remove=0 source_file=
while (($#)); do
  case $1 in
    --apply) apply=1 ;;
    --remove) remove=1 ;;
    --source) source_file=$2; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done

target=/usr/share/wayland-sessions/omarchy-gpu.desktop
dest=$GPUC_PREFIX/session

if ((remove)); then
  rm -vf "$target"
  # a package owns $dest (pacman removes it); only a repo-checkout install is cleaned here
  [[ $here == "$dest" ]] || rm -rvf "$dest"
  exit 0
fi

if [[ -z $source_file ]]; then
  for c in /usr/share/wayland-sessions/omarchy*.desktop /usr/share/wayland-sessions/hyprland*.desktop; do
    [[ -f $c && $c != "$target" ]] && { source_file=$c; break; }
  done
fi
[[ -f $source_file ]] || { echo "no stock Wayland session entry found; pass --source" >&2; exit 1; }

orig_exec=$(sed -n 's/^Exec=//p' "$source_file" | head -1)
[[ -n $orig_exec ]] || { echo "no Exec= in $source_file" >&2; exit 1; }

render() {
  while IFS= read -r line; do
    case $line in
      Name=*) echo "Name=Omarchy (GPU compositing, experimental)" ;;
      Name\[*) ;;                       # drop translated names
      Comment=*) echo "Comment=Opt-in: Hyprland rendered by the GV11B through NVIDIA EGL (xavier gpu-composite). The default session is unchanged." ;;
      Exec=*) echo "Exec=$dest/xavier-gpu-session $orig_exec" ;;
      TryExec=*) ;;
      *) echo "$line" ;;
    esac
  done <"$source_file"
}

echo "# source: $source_file"
echo "# would write: $target"
render
((apply)) || { echo "# dry run (use --apply as root)"; exit 0; }

[[ $EUID -eq 0 ]] || { echo "--apply needs root" >&2; exit 1; }
[[ -f $GPUC_PREFIX/lib/libaquamarine.so.15 ]] || { echo "aquamarine-xavier-gpu is not installed ($GPUC_PREFIX/lib/libaquamarine.so.15)" >&2; exit 1; }
# The xavier-gpu-session package already installs these files into $dest (and then $here == $dest); only a run from a repo checkout copies.
if [[ $here != "$dest" ]]; then
  install -d "$dest"
  install -m 0755 "$here/xavier-gpu-session" "$dest/xavier-gpu-session"
  install -m 0644 "$here/env.sh" "$dest/env.sh"
fi
render >"$target"
chmod 0644 "$target"
echo "installed $target and $dest"
