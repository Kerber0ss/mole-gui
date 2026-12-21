#!/bin/bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."

if [[ "$(uname -m)" != arm64 ]]; then
    echo "Build Mole GUI from a native arm64 shell." >&2
    exit 1
fi

export MACOSX_DEPLOYMENT_TARGET=27.0
rust_target=aarch64-apple-darwin
swift_target=arm64-apple-macosx27.0
sdk="$(xcrun --sdk macosx --show-sdk-path)"
build_dir="$PWD/build"
rust_dir="$build_dir/cargo/$rust_target/debug"
bindings="$build_dir/bindings"
app="$build_dir/Mole GUI.app"
library="$rust_dir/libmole_core.a"

# Homebrew Rust ships its std built for the same macOS 27.0 deployment target,
# so the prebuilt standard library is linked without rebuilding it.
cargo build --locked --manifest-path core/Cargo.toml \
    --target-dir "$build_dir/cargo" --target "$rust_target" --features bindgen

mkdir -p "$bindings" "$app/Contents/MacOS"
(
    cd core
    "$rust_dir/uniffi-bindgen" generate \
        "$rust_dir/libmole_core.dylib" --language swift --out-dir "$bindings" --no-format
)

swift_sources=(
    MoleGUI/App/MoleGUIApp.swift
    MoleGUI/Services/Localization.swift
    MoleGUI/Services/Settings.swift
    MoleGUI/Services/MoleCLI.swift
    MoleGUI/Services/StatusMonitor.swift
    MoleGUI/Services/QuickScan.swift
    MoleGUI/Services/LoginItem.swift
    MoleGUI/Services/AppModel.swift
    MoleGUI/ViewModels/OperationFlow.swift
    MoleGUI/Views/RootView.swift
    MoleGUI/Views/SectionViews.swift
    MoleGUI/Views/SettingsView.swift
    MoleGUI/Views/StatusView.swift
    MoleGUI/MenuBar/MenuBarView.swift
    MoleGUI/Components/OperationPanel.swift
)
swift_flags=(
    -target "$swift_target" -sdk "$sdk" -parse-as-library
    -import-objc-header "$bindings/mole_coreFFI.h"
)
# The imported header makes the UniFFI functions available without installing a module.
xcrun swiftc "${swift_flags[@]}" -module-name MoleGUI \
    "${swift_sources[@]}" "$bindings/mole_core.swift" "$library" \
    -o "$app/Contents/MacOS/MoleGUI"
cp MoleGUI/App/Info.plist "$app/Contents/Info.plist"
# Pack the localization tables next to the executable so the Command Line Tools
# build needs no Xcode resource pipeline.
mkdir -p "$app/Contents/Resources"
cp -R MoleGUI/Resources/. "$app/Contents/Resources/"
codesign --force --sign - "$app"
codesign --verify --strict "$app"

if [[ "${1:-}" == "--check" ]]; then
    xcrun swiftc "${swift_flags[@]}" -module-name BridgeCheck \
        tests/BridgeCheck.swift MoleGUI/Services/MoleCLI.swift "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/bridge-check"
    "$build_dir/bridge-check"

    # The workflow check exercises the shared preview/confirm/apply state
    # machine against isolated fixture data, without SwiftUI or the real CLI.
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -module-name WorkflowCheck \
        tests/WorkflowCheck.swift MoleGUI/ViewModels/OperationFlow.swift \
        MoleGUI/Services/Settings.swift MoleGUI/Services/Localization.swift \
        -o "$build_dir/workflow-check"
    "$build_dir/workflow-check" MoleGUI/Resources

    # The status check drives the monitor model with a fixture NDJSON stream
    # (null first frame, break, wake, stop) plus settings persistence and the
    # localization tables. No real CLI unless --live is passed manually.
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name StatusCheck \
        tests/StatusCheck.swift MoleGUI/Services/StatusMonitor.swift \
        MoleGUI/Services/Settings.swift MoleGUI/Services/Localization.swift \
        MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/status-check"
    "$build_dir/status-check" MoleGUI/Resources
fi

echo "$app"
