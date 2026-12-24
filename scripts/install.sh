#!/bin/bash
# Build the app, then copy it into /Applications (round-7 R7-4).
#
#   scripts/install.sh             build + copy
#   scripts/install.sh --resign    also re-sign the /Applications copy ad-hoc
#   scripts/install.sh --check     forward extra flags to the build gate
#
# The build itself ad-hoc signs the bundle; the copy keeps that signature.
# TCC note: the /Applications copy is a different bundle path, so privacy
# grants tied to the build/ copy may prompt again on first use there.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

resign=0
build_args=()
for arg in "$@"; do
    case "$arg" in
        --resign) resign=1 ;;
        *) build_args+=("$arg") ;;
    esac
done

./scripts/build.sh ${build_args[@]+"${build_args[@]}"}

app="$PWD/build/Mole GUI.app"
dest_dir="/Applications"

# A running /Applications copy keeps its old inode after the replace; quit it
# so the next launch picks up the new bundle.
if pgrep -x MoleGUI > /dev/null; then
    owner="$(ps -o comm= -p "$(pgrep -x MoleGUI | head -1)" 2>/dev/null || true)"
    case "$owner" in
        *"/Applications/Mole GUI.app"*)
            osascript -e 'tell application id "local.molegui.desktop" to quit' \
                2>/dev/null || true
            sleep 1
            ;;
    esac
fi

rm -rf "$dest_dir/Mole GUI.app"
cp -R "$app" "$dest_dir/"

if [[ "$resign" == 1 ]]; then
    codesign --force --deep --sign - "$dest_dir/Mole GUI.app"
fi
codesign --verify --strict "$dest_dir/Mole GUI.app"

echo "$dest_dir/Mole GUI.app"
