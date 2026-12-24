#!/bin/bash
set -euo pipefail

# Release build of Mole GUI (PLAN.md stage 10): the same pipeline as
# scripts/build.sh (Rust core through cargo, UniFFI bindings, swiftc), but
# optimized (-O), stripped of debug symbols, ad-hoc signed, packed into
# build/release/Mole GUI.app and, by default, into a .dmg with an
# /Applications symlink.
#
# The real `mo clean` apply gate stays OFF: the core is built without the
# `destructive-clean` feature, so the shipped binary answers ApplyDisabled
# unless the runtime token MOLE_GUI_CLEAN_APPLY is set (plus
# MOLE_GUI_ALLOW_REAL_MOLE for the standard Homebrew paths). No check here
# ever runs the real `mo clean`.
#
# The regular build/Mole GUI.app from scripts/build.sh is never touched.

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [[ "$(uname -m)" != arm64 ]]; then
    echo "Build Mole GUI from a native arm64 shell." >&2
    exit 1
fi

usage() {
    cat <<'EOF'
Usage: scripts/release.sh [--check | --skip-dmg]

  (no flags)   Release build, ad-hoc signature, and the DMG.
  --check      Build, sign, verify the signature and the bundle structure;
               no DMG (quick smoke).
  --skip-dmg   Build and sign; no DMG.

Output: build/release/Mole GUI.app and
        build/release/Mole-GUI-<version>.dmg, where <version> is
        CFBundleShortVersionString from MoleGUI/App/Info.plist.
EOF
}

skip_dmg=0
check_mode=0
for arg in "$@"; do
    case "$arg" in
        --check)    check_mode=1 ;;
        --skip-dmg) skip_dmg=1 ;;
        -h|--help)  usage; exit 0 ;;
        *)          echo "Unknown flag: $arg" >&2; usage >&2; exit 1 ;;
    esac
done

export MACOSX_DEPLOYMENT_TARGET=27.0
rust_target=aarch64-apple-darwin
swift_target=arm64-apple-macosx27.0
sdk="$(xcrun --sdk macosx --show-sdk-path)"
build_dir="$PWD/build"
release_dir="$build_dir/release"
rust_dir="$build_dir/cargo/$rust_target/release"
bindings="$build_dir/bindings-release"
app="$release_dir/Mole GUI.app"
library="$rust_dir/libmole_core.a"
plist_src="MoleGUI/App/Info.plist"
icon_src="MoleGUI/Resources/AppIcon.icns"

version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$plist_src")"
if [[ -z "$version" ]]; then
    echo "CFBundleShortVersionString is empty in $plist_src." >&2
    exit 1
fi
echo "Mole GUI $version — release build (apply gate: off, no destructive-clean)."

# 1. Rust core in release mode. Same feature set as the regular build minus
#    the apply gate: `destructive-clean` is deliberately not enabled, so the
#    release binary cannot run the real `mo clean` without the runtime token.
cargo build --release --locked --manifest-path core/Cargo.toml \
    --target-dir "$build_dir/cargo" --target "$rust_target" --features bindgen

# 2. UniFFI Swift bindings generated from the release dylib.
mkdir -p "$bindings"
(
    cd core
    "$rust_dir/uniffi-bindgen" generate \
        "$rust_dir/libmole_core.dylib" --language swift --out-dir "$bindings" --no-format
)

# 3. Assemble the app bundle from scratch so a re-run never leaves stale
#    files behind. build/Mole GUI.app is left alone.
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"

swift_sources=(
    MoleGUI/App/MoleGUIApp.swift
    MoleGUI/Services/Localization.swift
    MoleGUI/Services/Settings.swift
    MoleGUI/Services/MoleCLI.swift
    MoleGUI/Services/StatusMonitor.swift
    MoleGUI/Services/LoginItem.swift
    MoleGUI/Services/HistoryModel.swift
    MoleGUI/Services/AppModel.swift
    MoleGUI/Components/TreemapLayout.swift
    MoleGUI/ViewModels/OperationFlow.swift
    MoleGUI/ViewModels/AnalyzeModel.swift
    MoleGUI/ViewModels/CleanModel.swift
    MoleGUI/ViewModels/AppsModel.swift
    MoleGUI/ViewModels/OptimizeModel.swift
    MoleGUI/Views/RootView.swift
    MoleGUI/Views/SectionViews.swift
    MoleGUI/Views/SettingsView.swift
    MoleGUI/Views/StatusView.swift
    MoleGUI/Views/AnalyzeView.swift
    MoleGUI/Views/CleanView.swift
    MoleGUI/Views/AppsView.swift
    MoleGUI/Views/OptimizeView.swift
    MoleGUI/MenuBar/MenuBarView.swift
    MoleGUI/Components/OperationPanel.swift
)
swift_flags=(
    -target "$swift_target" -sdk "$sdk" -parse-as-library
    -import-objc-header "$bindings/mole_coreFFI.h"
)

# 4. Optimized Swift build. `strip -S` then removes any debug symbols the
#    linked Rust static library may carry (swiftc emits no DWARF by default).
# The imported header makes the UniFFI functions available without installing
# a module, exactly like scripts/build.sh.
xcrun swiftc "${swift_flags[@]}" -O -module-name MoleGUI \
    "${swift_sources[@]}" "$bindings/mole_core.swift" "$library" \
    -o "$app/Contents/MacOS/MoleGUI"
strip -S "$app/Contents/MacOS/MoleGUI"

cp "$plist_src" "$app/Contents/Info.plist"
# Pack the localization tables next to the executable so the Command Line
# Tools build needs no Xcode resource pipeline.
cp -R MoleGUI/Resources/. "$app/Contents/Resources/"

# 5. Icon: when MoleGUI/Resources/AppIcon.icns exists, copy it into the
#    bundle and register it in the plist copy. When it is missing, warn and
#    ship without one — the script never invents a binary icon.
if [[ -f "$icon_src" ]]; then
    cp "$icon_src" "$app/Contents/Resources/AppIcon.icns"
    # Set, not Add: the base Info.plist already carries the key so the debug
    # bundle shows the icon too; Set replaces it instead of duplicating it.
    /usr/libexec/PlistBuddy -c 'Set :CFBundleIconFile string AppIcon' \
        "$app/Contents/Info.plist"
    echo "Icon: Contents/Resources/AppIcon.icns copied, CFBundleIconFile set."
else
    echo "warning: $icon_src is missing — building without an app icon." >&2
fi

# 6. Ad-hoc signature. There is no Developer ID certificate, so there is no
#    notarization: Gatekeeper will treat the app as unverified on first
#    launch (right-click → Open, or Privacy & Security → Open Anyway).
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "codesign: ad-hoc signature verified (codesign --verify --strict: OK)."
echo "notarization: none — no Developer ID; Gatekeeper may block the first launch."

# 7. Bundle structure smoke check (executable, plist, localizations).
structure_check() {
    local ok=1
    local exe
    exe="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist" 2>/dev/null)" || ok=0
    if [[ -z "$exe" || ! -x "$app/Contents/MacOS/$exe" ]]; then
        echo "structure: missing executable Contents/MacOS/${exe:-?}" >&2
        ok=0
    fi
    plutil -lint "$app/Contents/Info.plist" >/dev/null 2>&1 || {
        echo "structure: Info.plist failed plutil -lint" >&2
        ok=0
    }
    local loc
    for loc in en ru; do
        [[ -d "$app/Contents/Resources/$loc.lproj" ]] || {
            echo "structure: missing Contents/Resources/$loc.lproj" >&2
            ok=0
        }
    done
    [[ $ok -eq 1 ]] && echo "structure: bundle layout, Info.plist and localizations OK."
    return $((1 - ok))
}
structure_check

dmg="$release_dir/Mole-GUI-$version.dmg"

if [[ $skip_dmg -eq 1 || $check_mode -eq 1 ]]; then
    if [[ $check_mode -eq 1 ]]; then
        echo "DMG: skipped (--check smoke: build, signature and structure only)."
        echo "release --check: OK ($app)."
    else
        echo "DMG: skipped (--skip-dmg)."
    fi
else
    # 8. DMG with the app and an /Applications symlink for drag-install.
    #    -ov overwrites an existing image, so re-runs stay idempotent.
    stage="$release_dir/dmg-root"
    rm -rf "$stage"
    mkdir -p "$stage"
    cp -R "$app" "$stage/"
    ln -s /Applications "$stage/Applications"
    hdiutil create -volname "Mole GUI $version" -srcfolder "$stage" -ov -format UDZO "$dmg"
    rm -rf "$stage"
    echo "DMG: $dmg (app + Applications symlink)."
fi

echo "Artifacts:"
echo "  $app — $(du -sh "$app" | cut -f1)"
if [[ $skip_dmg -eq 0 && $check_mode -eq 0 ]]; then
    echo "  $dmg — $(du -sh "$dmg" | cut -f1)"
fi
