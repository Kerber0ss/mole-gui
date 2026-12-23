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

# The release gate for the real `mo clean` is a compile-time feature. It is
# off in every normal build; `--apply-gate` compiles it in so the acceptance
# run can unlock apply with the env tokens (PLAN.md 06.1, stage 10). The
# tokens alone are not enough without this flag.
cargo_features=bindgen
if [[ "${1:-}" == "--apply-gate" ]]; then
    cargo_features=bindgen,destructive-clean
    echo "WARNING: destructive-clean compiled in; apply unlocks only with MOLE_GUI_CLEAN_APPLY (and MOLE_GUI_ALLOW_REAL_MOLE for Homebrew Mole)." >&2
    shift
fi

# Homebrew Rust ships its std built for the same macOS 27.0 deployment target,
# so the prebuilt standard library is linked without rebuilding it.
cargo build --locked --manifest-path core/Cargo.toml \
    --target-dir "$build_dir/cargo" --target "$rust_target" --features "$cargo_features"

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
    shift
    # Extra flags (for example --live) are forwarded to the live-capable checks.
    check_extra=("$@")

    # The localization gate runs before the checks build their artifacts:
    # every literal `l10n.string("…")` key must exist in both tables, every
    # dynamic key prefix must have at least one entry per table, and no table
    # key may be left over. Stdlib-only Python; see the script for the
    # heuristics.
    python3 scripts/check-l10n-keys.py

    # The checks exercise the real apply gate from both sides: rebuild the
    # core with the `destructive-clean` feature so CleanCheck can open the
    # gate with the MOLE_GUI_CLEAN_APPLY token and run its stub `mo`. The
    # app binary above keeps the default gated build — the env token is the
    # release switch — and no check ever runs the real `mo clean`.
    cargo build --locked --manifest-path core/Cargo.toml \
        --target-dir "$build_dir/cargo" --target "$rust_target" \
        --features bindgen,destructive-clean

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
    # localization tables. No real CLI unless --live is passed manually —
    # `--live` reaches this check like every other live-capable one.
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name StatusCheck \
        tests/StatusCheck.swift MoleGUI/Services/StatusMonitor.swift \
        MoleGUI/Services/Settings.swift MoleGUI/Services/Localization.swift \
        MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/status-check"
    if [[ ${#check_extra[@]} -gt 0 ]]; then
        "$build_dir/status-check" MoleGUI/Resources ${check_extra[@]+"${check_extra[@]}"}
    else
        "$build_dir/status-check" MoleGUI/Resources
    fi

    # The quick scan check drives the menu-bar scan model against stubbed CLI
    # scripts: the preview publication (with the argv marker), cancellation
    # reaping the child, the verbatim garbage frame, the failing run's stderr
    # detail and the launch outcomes. The menu-bar view is not compiled — the
    # model only. No real CLI, live or otherwise.
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name QuickScanCheck \
        tests/QuickScanCheck.swift MoleGUI/Services/QuickScan.swift \
        MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/quickscan-check"
    "$build_dir/quickscan-check"

    # The analyze check covers the treemap layout geometry, the analyze model
    # against stubbed CLI scripts (success, error, cancellation, stale results,
    # drill-down) and fixture parsing through the real Rust bridge, plus the
    # localization tables. No real CLI unless --live is passed manually.
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name AnalyzeCheck \
        tests/AnalyzeCheck.swift MoleGUI/ViewModels/AnalyzeModel.swift \
        MoleGUI/Components/TreemapLayout.swift MoleGUI/Services/Localization.swift \
        MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/analyze-check"
    if [[ ${#check_extra[@]} -gt 0 ]]; then
        # The ${arr[@]+...} form keeps an empty array safe under `set -u` on
        # the bash 3.2 that ships with macOS.
        "$build_dir/analyze-check" MoleGUI/Resources ${check_extra[@]+"${check_extra[@]}"}
    else
        "$build_dir/analyze-check" MoleGUI/Resources
    fi

    # The clean check drives the clean model and the local history store
    # against stubbed CLI scripts and isolated fixture data: fresh, stale and
    # missing target lists, non-zero exit, cancellation, preview tokens,
    # protect/unprotect and the whitelist editor, the shared path rules, the
    # apply gate (the stub is never invoked, the reason is localized), the
    # stale-preview refusal, the report mapping on CleanApplyData fixtures,
    # end-to-end applies on stubs with the gate token (complete, cancelled),
    # the SQLite history, Mole's own history parse, the format arguments and
    # the localization tables. No real `mo` and no sudo: the stub scripts in
    # a temporary home carry the invocation markers. `--live` only adds a
    # read-only real dry run.
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name CleanCheck \
        tests/CleanCheck.swift MoleGUI/ViewModels/CleanModel.swift \
        MoleGUI/ViewModels/OperationFlow.swift MoleGUI/Services/HistoryModel.swift \
        MoleGUI/Services/Localization.swift MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/clean-check"
    if [[ ${#check_extra[@]} -gt 0 ]]; then
        "$build_dir/clean-check" MoleGUI/Resources ${check_extra[@]+"${check_extra[@]}"}
    else
        "$build_dir/clean-check" MoleGUI/Resources
    fi

    # The apps check drives the apps model and the removal workflow against
    # stubbed CLI scripts and isolated fixture data: the catalog list (the
    # fixture, unknown fields, a missing bundle id, broken JSON), the removal
    # preview (the fixture with its `~` paths and ANSI, the Cask marker, a
    # missing application), cancellation reaping the child, search and
    # ordering, selection and the flat preview, the apply-time safety rules,
    # the Cask and running gates, a real Trash move of the check's own temp
    # fixtures only, the SQLite history with section apps and the
    # localization tables. No real CLI unless --live is passed manually (the
    # live check is a read-only `mo uninstall --list`).
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name AppsCheck \
        tests/AppsCheck.swift MoleGUI/ViewModels/AppsModel.swift \
        MoleGUI/ViewModels/CleanModel.swift \
        MoleGUI/ViewModels/OperationFlow.swift MoleGUI/Services/HistoryModel.swift \
        MoleGUI/Services/Localization.swift MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/apps-check"
    if [[ ${#check_extra[@]} -gt 0 ]]; then
        "$build_dir/apps-check" MoleGUI/Resources ${check_extra[@]+"${check_extra[@]}"}
    else
        "$build_dir/apps-check" MoleGUI/Resources
    fi

    # The optimize check drives the optimize model and the report workflow
    # against stubbed CLI scripts and the packaged fixture: the dry-run
    # fixture through the real Rust bridge (19 tasks, notes, summary, ANSI),
    # a non-zero apply exit whose report survives, a failed run with nothing
    # to parse, empty output, cancellation reaping the child (also through
    # the panel's cancel phase), the report classification
    # (applied/unchanged/skipped/failed), the SQLite history with section
    # optimize and the localization tables. No real CLI unless --live is
    # passed manually (the live check is a read-only `mo optimize --dry-run`;
    # a real apply never runs in the checks).
    xcrun swiftc -target "$swift_target" -sdk "$sdk" -parse-as-library \
        -import-objc-header "$bindings/mole_coreFFI.h" \
        -module-name OptimizeCheck \
        tests/OptimizeCheck.swift MoleGUI/ViewModels/OptimizeModel.swift \
        MoleGUI/ViewModels/OperationFlow.swift MoleGUI/Services/HistoryModel.swift \
        MoleGUI/Services/Localization.swift MoleGUI/Services/MoleCLI.swift \
        "$bindings/mole_core.swift" "$library" \
        -o "$build_dir/optimize-check"
    if [[ ${#check_extra[@]} -gt 0 ]]; then
        "$build_dir/optimize-check" MoleGUI/Resources ${check_extra[@]+"${check_extra[@]}"}
    else
        "$build_dir/optimize-check" MoleGUI/Resources
    fi
fi

echo "$app"
