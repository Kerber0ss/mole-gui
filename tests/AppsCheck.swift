import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the Apps stage without the real Mole CLI: the scanner against
/// stubbed `mo` scripts (the catalog fixture with unknown fields and a
/// missing bundle id, broken JSON, the preview fixture with its `~` paths and
/// ANSI, a missing application, cancellation reaping the child), the apps
/// model (search, ordering, selection, the flat preview with the home
/// expanded, the Cask controller without an apply handler), the failed list
/// and preview keeping the CLI's own «permission denied» text localized in
/// both languages, the Cyrillic catalog path, search and flat preview, the
/// apply-time safety rules, the Cask and running gates, ambiguous multi-app
/// matches (the preview refused, the heading taken from the CLI's own name),
/// the per-item running gate, a real Trash move of the check's own temp
/// fixtures only, the local SQLite history with section apps and the
/// localization tables.
///
/// Nothing here touches a real application: the only Trash moves are the
/// check's own uniquely named temp files, removed from the Trash afterwards
/// by exact path.
@main
struct AppsCheck {
    static func main() async throws {
        // Unbuffered stdout: the checks report progress as they run.
        setvbuf(stdout, nil, _IONBF, 0)
        guard CommandLine.arguments.count > 1 else {
            print("Usage: apps-check <resources-directory> [--live]")
            exit(2)
        }
        let resourcePath = CommandLine.arguments[1]
        let live = CommandLine.arguments.contains("--live")
        try await runAllChecks(resourcePath: resourcePath, live: live)
        print("Apps check passed: scanner stubs (list fixture, broken JSON, preview fixture, "
            + "missing app, cancel), model search and ordering, selection and flat preview, "
            + "localized CLI failure text, cyrillic catalog and search, "
            + "Cask and running gates, ambiguous match and CLI heading, per-item running gate, "
            + "safety rules, real Trash move, history section apps, localization"
            + "\(live ? ", live list" : "").")
    }

    @MainActor
    private static func runAllChecks(resourcePath: String, live: Bool) async throws {
        try await labeled("scanner list fixture") { try await checkScannerList() }
        try await labeled("scanner broken JSON") { try await checkScannerBrokenJSON() }
        try await labeled("scanner preview fixture") {
            try await checkScannerPreview(resourcePath: resourcePath)
        }
        try await labeled("scanner missing app") { try await checkScannerMissingApp(resourcePath: resourcePath) }
        try await labeled("scanner cancel reaps child") { try await checkScannerCancel() }
        try await labeled("model search and ordering") {
            try await checkModelSearchOrdering(resourcePath: resourcePath)
        }
        try await labeled("model selection and flat preview") {
            try await checkModelPreview(resourcePath: resourcePath)
        }
        try await labeled("model permission denied") {
            try await checkModelPermissionDenied(resourcePath: resourcePath)
        }
        try await labeled("model cyrillic catalog") {
            try await checkModelCyrillicCatalog(resourcePath: resourcePath)
        }
        try await labeled("safety rules") { try checkSafetyRules(resourcePath: resourcePath) }
        try await labeled("cask and running gates") { try await checkGates(resourcePath: resourcePath) }
        try await labeled("ambiguous match and heading") {
            try await checkAmbiguousMatch(resourcePath: resourcePath)
        }
        try await labeled("per-item running gate") {
            try await checkPerItemRunningGate(resourcePath: resourcePath)
        }
        try await labeled("real trash move") { try await checkRealTrashMove(resourcePath: resourcePath) }
        try await labeled("duplicate report labels") {
            try checkDuplicateReportLabels()
        }
        try await labeled("admin rights preview") {
            try await checkAdminRightsPreview(resourcePath: resourcePath)
        }
        try await labeled("admin rights apply") {
            try await checkAdminRightsApply(resourcePath: resourcePath)
        }
        try await labeled("admin rights refusal") {
            try await checkAdminRightsRefusal(resourcePath: resourcePath)
        }
        try await labeled("localization") { try checkLocalizationTables(resourcePath: resourcePath) }
        if live {
            try await labeled("live list") { try await checkLiveList() }
        }
    }

    /// Runs one check, reporting which one fails instead of a bare timeout.
    private static func labeled(_ name: String,
                                _ work: @MainActor () async throws -> Void) async throws {
        do {
            try await work()
            print("apps-check: \(name) ok")
        } catch {
            print("apps-check: \(name) FAILED: \(error)")
            throw error
        }
    }

    // MARK: Scanner against stubs

    /// A successful list: the child receives `uninstall --list` as argv, the
    /// ANSI-painted JSON comes back typed (sizes in bytes, paths with spaces
    /// intact), unknown fields are ignored and a missing bundle id stays nil.
    private static func checkScannerList() async throws {
        let fixture = try Fixture(name: "apps-list")
        defer { fixture.cleanup() }
        let argvFile = fixture.directory.appendingPathComponent("argv")
        let script = try fixture.script(named: "mo-list", body: """
            [ "$1" = "uninstall" ] && [ "$2" = "--list" ] || exit 2
            printf '%s %s' "$1" "$2" > "\(argvFile.path)"
            printf '\\033[32m%s\\033[0m\\n' '[
              {"name":"Mole Research Fixture","bundle_id":"org.example.mole-research-fixture",
               "source":"App","uninstall_name":"Mole Research Fixture",
               "path":"/Users/example/Applications/Mole Research Fixture.app","size":"139KB"},
              {"name":"Example Cask","bundle_id":"org.example.cask","source":"Homebrew",
               "uninstall_name":"example-cask","path":"/Applications/Example Cask.app",
               "size":"153.6MB"},
              {"name":"Sparse","path":"/Applications/Sparse.app","future_field":{"a":[1]}}
            ]'
            """)

        let entries = try await AppsScanner().list(executable: script)
        try require(try String(contentsOf: argvFile, encoding: .utf8)
                        == "uninstall --list", "the argv array reaches the child")
        try require(entries.count == 3, "three entries: \(entries.count)")

        let first = try require(entries.first { $0.name == "Mole Research Fixture" })
        try require(first.bundleId == "org.example.mole-research-fixture")
        try require(first.source == "App")
        try require(first.uninstallName == "Mole Research Fixture")
        try require(first.path == "/Users/example/Applications/Mole Research Fixture.app",
                    "a path with spaces survives: \(first.path)")
        try require(first.sizeLabel == "139KB")
        try require(first.sizeBytes == 139_000, "the size maps to bytes: \(String(describing: first.sizeBytes))")

        let cask = try require(entries.first { $0.name == "Example Cask" })
        try require(cask.source == "Homebrew")
        try require(cask.uninstallName == "example-cask")
        try require(cask.sizeBytes == 153_600_000)

        let sparse = try require(entries.first { $0.name == "Sparse" },
                                 "an unknown field does not break the array")
        try require(sparse.bundleId == nil, "a missing bundle_id is nil")
        try require(sparse.uninstallName == "Sparse", "the uninstall name falls back to the name")
        try require(sparse.sizeBytes == nil && sparse.sizeLabel.isEmpty)
    }

    /// Broken payloads on a successful exit become a typed `Parse` error
    /// through the bridge: not JSON at all and a non-array top level.
    private static func checkScannerBrokenJSON() async throws {
        let fixture = try Fixture(name: "apps-broken")
        defer { fixture.cleanup() }
        let notJSON = try fixture.script(named: "mo-broken", body: "printf 'not json\\n'")
        do {
            _ = try await AppsScanner().list(executable: notJSON)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch let error as MoleError {
            guard case .Parse = error else {
                throw CheckFailure(description: "Expected Parse, got \(error)")
            }
        }

        let objectTopLevel = try fixture.script(named: "mo-object",
                                                body: "printf '{\"apps\":[]}\\n'")
        do {
            _ = try await AppsScanner().list(executable: objectTopLevel)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch let error as MoleError {
            guard case .Parse = error else {
                throw CheckFailure(description: "Expected Parse, got \(error)")
            }
        }
    }

    /// A successful preview: the child receives `uninstall --dry-run NAME`,
    /// the fixture plan comes back typed — the app name, the `~` paths kept
    /// verbatim, the sizes in bytes, the summed total and the ANSI-free text.
    private static func checkScannerPreview(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-preview")
        defer { fixture.cleanup() }
        let argvFile = fixture.directory.appendingPathComponent("argv")
        let fixturePath = fixturesDirectory(resourcePath: resourcePath)
            + "/apps-preview.stdout.txt"
        let script = try fixture.script(named: "mo-preview", body: """
            [ "$1" = "uninstall" ] && [ "$2" = "--dry-run" ] || exit 2
            printf '%s %s %s' "$1" "$2" "$3" > "\(argvFile.path)"
            [ "$3" = "Mole Research Fixture" ] || exit 3
            cat "\(fixturePath)"
            """)

        let preview = try await AppsScanner().preview(executable: script,
                                                      uninstallName: "Mole Research Fixture")
        try require(try String(contentsOf: argvFile, encoding: .utf8)
                        == "uninstall --dry-run Mole Research Fixture")
        try require(preview.appName == "Mole Research Fixture",
                    "the `◎ Matched …` line is not the name: \(preview.appName)")
        try require(preview.items.count == 2, "two items: \(preview.items.count)")
        try require(preview.items[0].path == "~/Applications/Mole Research Fixture.app",
                    "the `~/` spelling is kept: \(preview.items[0].path)")
        try require(preview.items[0].sizeBytes == 139_000)
        try require(preview.items[1].path == "~/Library/Caches/org.example.mole-research-fixture")
        try require(preview.items[1].sizeBytes == 4_000)
        try require(preview.totalBytes == 143_000, "the total sums the items: \(preview.totalBytes)")
        try require(!preview.stdoutText.contains("\u{1b}"), "ANSI is stripped")
        try require(preview.stdoutText.contains("Dry run complete"),
                    "the plan text is kept: \(preview.stdoutText)")
    }

    /// A missing application is exit 1 with a warning on stdout: `Failed`
    /// carries that warning as its detail.
    private static func checkScannerMissingApp(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-missing")
        defer { fixture.cleanup() }
        let fixturePath = fixturesDirectory(resourcePath: resourcePath)
            + "/apps-missing.stdout.txt"
        let script = try fixture.script(named: "mo-missing", body: """
            [ "$1" = "uninstall" ] && [ "$2" = "--dry-run" ] || exit 2
            cat "\(fixturePath)"
            exit 1
            """)
        do {
            _ = try await AppsScanner().preview(executable: script,
                                                uninstallName: "Mole GUI Missing 42efc556")
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch MoleError.Failed(let status, let detail) {
            try require(status.contains("1"), "the exit status is kept: \(status)")
            try require(detail.contains("No application found matching"),
                        "the stdout warning feeds the detail: \(detail)")
        }
    }

    /// Cancelling kills the child: the list returns `Cancelled` and the
    /// process the stub would have spawned is gone.
    private static func checkScannerCancel() async throws {
        let fixture = try Fixture(name: "apps-cancel")
        defer { fixture.cleanup() }
        let pidFile = fixture.directory.appendingPathComponent("child.pid")
        let script = try fixture.script(named: "mo-slow", body: """
            printf '%s' "$$" > "\(pidFile.path)"
            exec /bin/sleep 30
            """)

        let scanner = AppsScanner()
        let task = Task { try await scanner.list(executable: script) }
        let pid = try await wait(upTo: deadline(10)) { () -> Int32? in
            guard let text = try? String(contentsOfFile: pidFile.path, encoding: .utf8) else {
                return nil
            }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try require(processAlive(pid), "the stub child must run before cancel")

        scanner.cancel()
        do {
            _ = try await task.value
            throw CheckFailure(description: "Cancellation must surface")
        } catch let error as MoleError {
            guard case .Cancelled = error else {
                throw CheckFailure(description: "Expected Cancelled, got \(error)")
            }
        }
        _ = try await wait(upTo: deadline(5)) { processAlive(pid) ? nil : true }
    }

    // MARK: Model — search and ordering

    /// The catalog loads, the search matches the name and the bundle
    /// identifier, the name order is localized-standard and the size order
    /// puts the largest first and the unknown size last.
    @MainActor
    private static func checkModelSearchOrdering(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-order")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-catalog", body: """
            [ "$1" = "uninstall" ] && [ "$2" = "--list" ] || exit 2
            printf '%s' '[
              {"name":"Zebra","bundle_id":"com.example.zebra","source":"App",
               "uninstall_name":"Zebra","path":"/Applications/Zebra.app","size":"10MB"},
              {"name":"apple","bundle_id":"com.example.apple","source":"App",
               "uninstall_name":"apple","path":"/Applications/apple.app","size":"2GB"},
              {"name":"Mango","source":"App","uninstall_name":"Mango",
               "path":"/Applications/Mango.app","size":"--"},
              {"name":"Finder","source":"App","uninstall_name":"Finder",
               "path":"/System/Library/CoreServices/Finder.app","size":"500MB"},
              {"name":"Casky","source":"Homebrew","uninstall_name":"casky",
               "path":"/Applications/Casky.app","size":"5MB"}
            ]'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        try require(model.apps.count == 5, "the catalog loaded: \(model.apps.count)")

        // The default order is the name, localized-standard (case- and
        // diacritic-insensitive): "apple" sorts with the A names.
        try require(model.visibleApps.map(\.name)
                        == ["apple", "Casky", "Finder", "Mango", "Zebra"],
                    "name ordering: \(model.visibleApps.map(\.name))")

        // The size order: the largest first, the unknown size (`--`) last.
        model.sortMode = .size
        try require(model.visibleApps.map(\.name)
                        == ["apple", "Finder", "Zebra", "Casky", "Mango"],
                    "size ordering: \(model.visibleApps.map(\.name))")

        // The search matches the name...
        model.sortMode = .name
        model.searchText = "zeb"
        try require(model.visibleApps.map(\.name) == ["Zebra"],
                    "the name search: \(model.visibleApps.map(\.name))")
        // ...and the bundle identifier.
        model.searchText = "com.example.apple"
        try require(model.visibleApps.map(\.name) == ["apple"],
                    "the bundle-id search: \(model.visibleApps.map(\.name))")
        // A query that matches nothing empties the list; clearing restores it.
        model.searchText = "zzz-no-match"
        try require(model.visibleApps.isEmpty)
        model.searchText = ""
        try require(model.visibleApps.count == 5)

        // The badges: the Homebrew source, the system path, the running set.
        let casky = try require(model.apps.first { $0.name == "Casky" })
        let finder = try require(model.apps.first { $0.name == "Finder" })
        let zebra = try require(model.apps.first { $0.name == "Zebra" })
        try require(model.isHomebrew(casky) && !model.isHomebrew(zebra))
        try require(model.isSystem(finder) && !model.isSystem(zebra))
        model.setRunningApps(RunningAppsSnapshot(bundleIDs: ["com.example.zebra"],
                                                 canonicalPaths: []))
        try require(model.isRunning(zebra), "the injected bundle id marks the app running")
        try require(!model.isRunning(finder))
        model.setRunningApps(nil)
    }

    // MARK: Model — selection and the flat preview

    /// The selection builds the controller (an ordinary app with an apply
    /// handler, a Cask without), the preview expands the `~` paths against
    /// the home and builds the flat `OperationPreview`, the typed preview is
    /// published with the CLI text, and the preview is recorded in the local
    /// history with section apps.
    @MainActor
    private static func checkModelPreview(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-preview-model")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let appDir = home.appendingPathComponent("Applications/Mole GUI Check.app",
                                                 isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let cacheDir = home.appendingPathComponent(
            "Library/Caches/org.example.mole-gui-check", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

        // The catalog lists the app; the preview stub prints a fixture-shaped
        // plan with `~` paths — the model expands the home.
        let script = try fixture.script(named: "mo-preview-model", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              printf '%s' '[{"name":"Mole GUI Check",
               "bundle_id":"org.example.mole-gui-check","source":"App",
               "uninstall_name":"Mole GUI Check","path":"\(appDir.path)","size":"139KB"}]'
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Mole GUI Check · 143KB\\n'
            printf '  ✓ ~/Applications/Mole GUI Check.app · 139KB\\n'
            printf '  ✓ ~/Library/Caches/org.example.mole-gui-check · 4KB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready)
        let entry = try require(model.apps.first, "the catalog lists the app")

        model.select(entry)
        let controller = try require(model.controller, "the selection builds a controller")
        try require(controller.canApply, "an ordinary app gets an apply handler")
        await controller.load()
        guard case .previewReady(let flat) = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        try require(flat.heading == "Mole GUI Check", "heading: \(flat.heading)")
        try require(flat.items.count == 2, "two preview items")
        let bundleItem = try require(flat.items.first { $0.id == appDir.path },
                                     "the home-expanded bundle item")
        try require(bundleItem.label == "Mole GUI Check.app", "label: \(bundleItem.label)")
        try require(bundleItem.detail == appDir.path)
        let cacheItem = try require(flat.items.first { $0.id == cacheDir.path },
                                    "the home-expanded cache item")
        // The preview carries the size in the locale's own units: the shared
        // localized rendering of the removal plan's parsed bytes, with the
        // CLI's raw label as the fallback.
        let removalItems = try require(model.removalPreview?.items,
                                       "the typed removal plan")
        let bundleRemoval = try require(
            removalItems.first { $0.path.hasSuffix("Mole GUI Check.app") },
            "the bundle's removal item")
        try require(bundleItem.size
                    == (bundleRemoval.sizeBytes
                        .map { ByteCountFormatter.string(fromByteCount: $0,
                                                         countStyle: .file) }
                        ?? bundleRemoval.sizeLabel))
        let cacheRemoval = try require(
            removalItems.first { $0.path.contains("Caches") },
            "the cache's removal item")
        try require(cacheItem.size
                    == (cacheRemoval.sizeBytes
                        .map { ByteCountFormatter.string(fromByteCount: $0,
                                                         countStyle: .file) }
                        ?? cacheRemoval.sizeLabel))

        // The typed preview is published with the CLI's own text.
        let removal = try require(model.removalPreview, "the typed preview is published")
        try require(removal.appName == "Mole GUI Check")
        try require(removal.stdoutText.contains("Dry run complete"))

        // The preview is recorded in the local history (the phase sink runs
        // through a task hop, so wait for it).
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "preview" }
        }
        try require(record.section == "apps", "recorded section: \(record.section)")
        try require(record.itemCount == 2, "recorded item count")
        try require(record.totalBytes == 143_000, "recorded total bytes")
        try require(record.message == "Mole GUI Check", "recorded message")
        try require(Set(record.details) == Set([appDir.path, cacheDir.path]),
                    "recorded details: \(record.details)")

        // A Homebrew Cask selection builds a controller without an apply
        // handler: the panel never offers applying it.
        let cask = AppEntry(name: "Casky", bundleId: "com.example.casky",
                            source: "Homebrew", uninstallName: "casky",
                            path: "/Applications/Casky.app",
                            sizeLabel: "5MB", sizeBytes: 5_000_000)
        model.select(cask)
        let caskController = try require(model.controller)
        try require(!caskController.canApply, "a Cask controller has no apply handler")
        try require(model.removalPreview == nil, "a new selection clears the preview")

        // Re-selecting the ordinary app rebuilds the controller.
        model.select(entry)
        let rebuilt = try require(model.controller, "the re-selection builds a controller")
        try require(rebuilt !== caskController, "the controller is rebuilt per selection")
        try require(rebuilt.canApply)
    }

    // MARK: Model — failures and Unicode

    /// A catalog list that fails with the CLI's own «permission denied»
    /// stderr keeps the text: the model failure carries the ANSI-free
    /// detail, and the localized `apps.error.failed` message fills with it —
    /// in English and in Russian. The preview of a selected app fails the
    /// same way: the controller's failure window shows the localized message
    /// with the CLI text.
    @MainActor
    private static func checkModelPermissionDenied(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-denied")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let russianTable = L10n.table(language: "ru", resourcePath: resourcePath)

        // The list: exit 1 with the ANSI-painted «permission denied» stderr.
        let listScript = try fixture.script(named: "mo-denied-list", body: """
            [ "$1" = "uninstall" ] && [ "$2" = "--list" ] || exit 2
            printf '\\033[31mpermission denied\\033[0m\\n' >&2
            exit 1
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history-list.sqlite3").path)
        let model = AppsModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: listScript, homeOverride: home.path)

        try require(model.scanState == .failed, "scan state: \(model.scanState)")
        guard case .failed(let detail)? = model.failure else {
            throw CheckFailure(description: "Expected .failed, got \(String(describing: model.failure))")
        }
        try require(detail == "permission denied",
                    "the ANSI-free CLI text is the detail: \(detail)")
        for (language, table) in [("en", englishTable), ("ru", russianTable)] {
            let message = AppsModel.failureText(.failed(detail: "permission denied"),
                                                l10n: L10n(languageIdentifier: language,
                                                           table: table))
            try require(message.contains("permission denied"),
                        "the CLI text survives the \(language) localization: \(message)")
        }

        // The preview: the catalog succeeds, the dry run of the selected app
        // fails with the same CLI text; the selection's controller shows the
        // localized failure.
        let previewScript = try fixture.script(named: "mo-denied-preview", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              printf '%s' '[{"name":"Mole GUI Check",
               "bundle_id":"org.example.mole-gui-check","source":"App",
               "uninstall_name":"Mole GUI Check",
               "path":"/Applications/Mole GUI Check.app","size":"139KB"}]'
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '\\033[31mpermission denied\\033[0m\\n' >&2
            exit 1
            """)
        let previewHistory = HistoryModel(path: fixture.directory
            .appendingPathComponent("history-preview.sqlite3").path)
        let previewModel = AppsModel(history: previewHistory)
        previewModel.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await previewModel.load(executableOverride: previewScript, homeOverride: home.path)
        try require(previewModel.scanState == .ready,
                    "the catalog still loads: \(previewModel.scanState)")
        let entry = try require(previewModel.apps.first, "the catalog lists the app")
        previewModel.select(entry)
        let controller = try require(previewModel.controller,
                                     "the selection builds a controller")
        await controller.load()
        guard case .failed(let message) = controller.phase else {
            throw CheckFailure(description: "Expected a failed phase, got \(controller.phase)")
        }
        let expected = AppsModel.failureText(.failed(detail: "permission denied"),
                                             l10n: L10n(languageIdentifier: "en",
                                                        table: englishTable))
        try require(message == expected,
                    "the phase message is the localized failure: \(message)")
        try require(message.contains("permission denied"),
                    "the CLI text survives: \(message)")
    }

    /// A Cyrillic catalog path survives the JSON parse, the model and the
    /// search, and the flat preview keeps the exact bundle path: names and
    /// paths with spaces and Cyrillic arrive unchanged from the child.
    @MainActor
    private static func checkModelCyrillicCatalog(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-cyrillic")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let appPath = "/Applications/Приложение Ёлка.app"
        let script = try fixture.script(named: "mo-cyrillic", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              printf '%s' '[{"name":"Приложение Ёлка",
               "bundle_id":"org.example.prilozhenie","source":"App",
               "uninstall_name":"Приложение Ёлка",
               "path":"\(appPath)","size":"5MB"}]'
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Приложение Ёлка · 9MB\\n'
            printf '  ✓ %s · 5MB\\n' "\(appPath)"
            printf '  ✓ ~/Library/Caches/org.example.prilozhenie · 4MB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history-cyrillic.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        let entry = try require(model.apps.first { $0.name == "Приложение Ёлка" },
                                "the Cyrillic name survives the JSON parse")
        try require(entry.path == appPath,
                    "the Cyrillic path with a space survives: \(entry.path)")

        // The search matches the Cyrillic name case-insensitively and the
        // bundle identifier.
        model.searchText = "ёлка"
        try require(model.visibleApps.map(\.name) == ["Приложение Ёлка"],
                    "the search finds the app: \(model.visibleApps.map(\.name))")
        model.searchText = "prilozhenie"
        try require(model.visibleApps.map(\.name) == ["Приложение Ёлка"],
                    "the bundle-id search finds the app")
        model.searchText = ""

        model.select(entry)
        let controller = try require(model.controller,
                                     "the selection builds a controller")
        await controller.load()
        guard case .previewReady(let flat) = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        let bundle = try require(flat.items.first { $0.id == appPath },
                                 "the bundle item keeps the exact path")
        try require(bundle.label == "Приложение Ёлка.app", "label: \(bundle.label)")
        try require(bundle.detail == appPath)
        let cache = try require(
            flat.items.first { $0.id == home.appendingPathComponent(
                "Library/Caches/org.example.prilozhenie").path },
            "the home-expanded cache item")
        // The localized rendering of the removal plan's parsed bytes, with
        // the CLI's raw label as the fallback.
        let cacheRemoval = try require(
            model.removalPreview?.items.first { $0.path.contains("Caches") },
            "the cache's removal item")
        try require(cache.size
                    == (cacheRemoval.sizeBytes
                        .map { ByteCountFormatter.string(fromByteCount: $0,
                                                         countStyle: .file) }
                        ?? cacheRemoval.sizeLabel))
    }

    // MARK: Safety rules (no Trash moves)

    @MainActor
    private static func checkSafetyRules(resourcePath: String) throws {
        let fixture = try Fixture(name: "apps-safety")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let homePath = home.path
        let realHome = FileManager.default.homeDirectoryForCurrentUser.path

        // Protected roots (canonical spelling): the deep roots and the exact
        // ones. The home roots are checked against the real home because the
        // fixture home lives in the open per-user temp directory.
        for protectedPath in [
            "/", "/Applications", "/Users",
            "/System/Library/CoreServices/Finder.app", "/usr/lib", "/bin/ls",
            "/sbin/x", "/etc/hosts", "/private/tmp/x", "/var/log/system.log",
            "/tmp/scratch", "/Volumes/External/disk",
            realHome, realHome + "/.Trash", realHome + "/.Trash/some app",
        ] {
            let homeForCheck = protectedPath.hasPrefix(realHome) ? realHome : homePath
            try require(AppsModel.isProtected(protectedPath, home: homeForCheck),
                        "\(protectedPath) must be protected")
        }
        // Children of the exact roots stay applicable — that is the app
        // material of this section (unlike Clean, `/Applications` and the
        // home `Library` are not deep roots here).
        for openPath in [
            realHome + "/Applications/Mole GUI.app",
            "/Users/example/x",
            realHome + "/Library/Caches/com.example.app",
            realHome + "/Desktop/x",
            NSTemporaryDirectory() + "mole-apps-check-x",
        ] {
            try require(!AppsModel.isProtected(openPath, home: realHome),
                        "\(openPath) must stay applicable")
        }

        // The whole per-user temporary container stays trashable, including
        // the scratch directories beside the "T" one.
        let tempRoot = NSTemporaryDirectory()
        let container = (tempRoot as NSString).deletingLastPathComponent
        try require(!AppsModel.isProtected(tempRoot + "mole-check-x", home: realHome),
                    "the temporary directory's contents stay applicable")
        try require(!AppsModel.isProtected(container + "/C/mole-check", home: realHome),
                    "the per-user container's other scratch directories stay applicable")
        try require(AppsModel.isProtected("/private/var/log", home: realHome),
                    "the generic /var roots stay protected")

        // The Trash and everything inside it.
        try require(CleanModel.isInTrash(homePath + "/.Trash", home: homePath))
        try require(CleanModel.isInTrash(homePath + "/.Trash/x", home: homePath))
        try require(!CleanModel.isInTrash(homePath + "/Desktop/x", home: homePath))

        // The decision function on real temp files (read-only).
        let file = fixture.directory.appendingPathComponent("target.txt")
        try "content".write(to: file, atomically: true, encoding: .utf8)
        let item = OperationItem(id: file.path, label: "target.txt",
                                 detail: file.path, size: nil)
        let snapshot = try require(CleanModel.objectSnapshot(of: file.path),
                                   "the fixture file must snapshot")
        try require(snapshot.identity != nil, "the identity must be readable")
        try require(AppsModel.trashSkipReason(item: item, snapshot: snapshot,
                                              home: homePath) == nil,
                    "a matching snapshot passes every check")

        // No snapshot identity is a change, not a move.
        try require(AppsModel.trashSkipReason(item: item, snapshot: nil,
                                              home: homePath) == .changed)

        // A replaced object (same path, different inode) is a change.
        try FileManager.default.removeItem(at: file)
        try "different content!".write(to: file, atomically: true, encoding: .utf8)
        try require(AppsModel.trashSkipReason(item: item, snapshot: snapshot,
                                              home: homePath) == .changed,
                    "a replaced object must be refused")

        // A missing object is skipped, never an error.
        try FileManager.default.removeItem(at: file)
        try require(AppsModel.trashSkipReason(item: item, snapshot: nil,
                                              home: homePath) == .missing)

        // A symbolic link is skipped before anything else reads it.
        try "content".write(to: file, atomically: true, encoding: .utf8)
        let link = fixture.directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linkItem = OperationItem(id: link.path, label: "link.txt",
                                     detail: link.path, size: nil)
        try require(AppsModel.trashSkipReason(item: linkItem,
                                              snapshot: CleanModel.objectSnapshot(of: link.path),
                                              home: homePath) == .symlink)

        // A relative path shape is refused first.
        let relative = OperationItem(id: "relative/x", label: "x",
                                     detail: nil, size: nil)
        try require(AppsModel.trashSkipReason(item: relative, snapshot: nil,
                                              home: homePath) == .relativePath)

        // A protected location refuses in the full flow too (an existing
        // deep-root object with a matching snapshot).
        let usrItem = OperationItem(id: "/usr/lib", label: "lib",
                                    detail: nil, size: nil)
        try require(AppsModel.trashSkipReason(item: usrItem,
                                              snapshot: CleanModel.objectSnapshot(of: "/usr/lib"),
                                              home: homePath) == .protectedRoot)

        // Trash contents are never applied.
        let trashDirectory = home.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDirectory,
                                                withIntermediateDirectories: true)
        let trashFile = trashDirectory.appendingPathComponent("leftover.txt")
        try "old".write(to: trashFile, atomically: true, encoding: .utf8)
        let trashItem = OperationItem(id: trashFile.path, label: "leftover.txt",
                                      detail: nil, size: nil)
        try require(AppsModel.trashSkipReason(item: trashItem,
                                              snapshot: CleanModel.objectSnapshot(of: trashFile.path),
                                              home: homePath) == .trash,
                    "Trash contents are never applied")

        // The app-level gates: the Cask reason wins over the running one.
        try require(AppsModel.appSkipReason(source: "Homebrew", running: false) == .cask)
        try require(AppsModel.appSkipReason(source: "App", running: true) == .running)
        try require(AppsModel.appSkipReason(source: "Homebrew", running: true) == .cask)
        try require(AppsModel.appSkipReason(source: "App", running: false) == nil)

        // The running check matches by bundle id or canonical bundle path.
        let entry = AppEntry(name: "X", bundleId: "com.x", source: "App",
                             uninstallName: "X", path: "/Applications/X.app",
                             sizeLabel: "", sizeBytes: nil)
        try require(AppsModel.isEntryRunning(
            entry, snapshot: RunningAppsSnapshot(bundleIDs: ["com.x"], canonicalPaths: [])))
        try require(AppsModel.isEntryRunning(
            entry,
            snapshot: RunningAppsSnapshot(bundleIDs: [],
                                          canonicalPaths: [CleanModel.canonicalPath("/Applications/X.app")])))
        try require(!AppsModel.isEntryRunning(
            entry, snapshot: RunningAppsSnapshot(bundleIDs: [], canonicalPaths: [])))

        // Every skip reason is localized (the report carries the text).
        let english = L10n(languageIdentifier: "en",
                           table: L10n.table(language: "en", resourcePath: resourcePath))
        for reason in [AppsSkipReason.relativePath, .missing, .symlink, .protectedRoot,
                       .trash, .changed, .cask, .running] {
            let text = AppsModel.skipReasonText(reason, l10n: english)
            try require(!text.isEmpty && text != String(describing: reason),
                        "the reason is localized: \(reason)")
        }
    }

    // MARK: Cask and running gates (end to end)

    /// The running gate: a confirmed apply on a running app skips every item
    /// with the localized reason and moves nothing. The Cask gate: the
    /// controller carries no handler, so the confirmation step never applies.
    @MainActor
    private static func checkGates(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-gates")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let appDir = home.appendingPathComponent("Gate Check.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)

        let script = try fixture.script(named: "mo-gates", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              printf '%s' '[{"name":"Gate Check","bundle_id":"org.example.gate",
               "source":"App","uninstall_name":"Gate Check",
               "path":"\(appDir.path)","size":"139KB"}]'
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Gate Check · 139KB\\n'
            printf '  ✓ \(appDir.path) · 139KB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first, "the catalog lists the app")

        // The running gate: the injected set marks the app running, so the
        // confirmed apply skips the item and the bundle stays put.
        model.setRunningApps(RunningAppsSnapshot(bundleIDs: ["org.example.gate"],
                                                 canonicalPaths: []))
        try require(model.isRunning(entry))
        model.select(entry)
        let controller = try require(model.controller)
        try require(controller.canApply)
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            switch controller.phase {
            case .completed(let report), .cancelled(let report):
                return report
            case .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        try require(report.applied.isEmpty,
                    "a running app moves nothing: \(report.applied)")
        try require(report.skipped.count == 1, "the item skips: \(report.skipped)")
        let runningReason = try require(englishTable["apps.skip.running"],
                                        "the EN table covers this key")
        try require(report.skipped[0].contains("Gate Check.app")
                        && report.skipped[0].contains(runningReason),
                    "the skip carries the running reason: \(report.skipped)")
        try require(FileManager.default.fileExists(atPath: appDir.path),
                    "the bundle stayed put")

        // The Cask gate: no handler, so the confirmation step cannot apply.
        let cask = AppEntry(name: "Casky", bundleId: nil, source: "Homebrew",
                            uninstallName: "casky", path: "/Applications/Casky.app",
                            sizeLabel: "5MB", sizeBytes: 5_000_000)
        model.select(cask)
        let caskController = try require(model.controller)
        try require(!caskController.canApply)
        await caskController.load()
        guard case .previewReady = caskController.phase else {
            throw CheckFailure(description: "Expected a ready Cask preview, got \(caskController.phase)")
        }
        caskController.requestConfirmation()
        caskController.applyConfirmed()
        guard case .confirming = caskController.phase else {
            throw CheckFailure(description:
                "a Cask confirmation must not apply: \(caskController.phase)")
        }
        try require(AppsModel.skipReasonText(.cask, l10n: english)
                        == (englishTable["apps.skip.cask"] ?? ""),
                    "the Cask reason is localized")
    }

    // MARK: Ambiguous multi-app matches and the CLI's own heading

    /// A name that matches several applications is refused: the preview fails
    /// with the localized ambiguous notice, the previously published preview
    /// is neither replaced nor re-snapshotted, and the confirmation step is
    /// unreachable (apply impossible). A single-header preview whose `◎`
    /// name differs from the catalog entry names the panel after the CLI.
    @MainActor
    private static func checkAmbiguousMatch(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-ambiguous")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let appDir = home.appendingPathComponent("Catalog Name.app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let cacheDir = home.appendingPathComponent("Library/Caches/org.example.catalog",
                                                   isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let flag = fixture.directory.appendingPathComponent("ambiguous").path

        // The dry-run stub answers with the single-app plan until the flag
        // appears, then with a two-header (ambiguous) plan.
        let script = try fixture.script(named: "mo-ambiguous", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              printf '%s' '[{"name":"Catalog Name","bundle_id":"org.example.catalog",
               "source":"App","uninstall_name":"Catalog Name",
               "path":"\(appDir.path)","size":"143KB"}]'
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            if [ -f "\(flag)" ]; then
              printf '◎ Matched 2 app(s):\\n'
              printf '◎ First App · 10MB\\n'
              printf '  ✓ /Applications/First App.app · 10MB\\n'
              printf '◎ Second App · 20MB\\n'
              printf '  ✓ /Applications/Second App.app · 20MB\\n'
              printf 'Dry run complete\\n'
            else
              printf '◎ Real CLI Name · 143KB\\n'
              printf '  ✓ \(appDir.path) · 139KB\\n'
              printf '  ✓ \(cacheDir.path) · 4KB\\n'
              printf 'Dry run complete\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first, "the catalog lists the app")

        model.select(entry)
        let controller = try require(model.controller)
        await controller.load()
        guard case .previewReady(let flat) = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        // The heading names the CLI's own match, not the catalog entry.
        try require(flat.heading == "Real CLI Name",
                    "the heading comes from the CLI header: \(flat.heading)")
        let firstPreview = try require(model.removalPreview, "the preview is published")

        // The ambiguous plan: the flag flips the stub to a two-header output.
        try "go".write(toFile: flag, atomically: true, encoding: .utf8)
        await controller.load()
        guard case .failed(let message) = controller.phase else {
            throw CheckFailure(description: "Expected the ambiguous failure, got \(controller.phase)")
        }
        let ambiguous = try require(englishTable["apps.error.ambiguous"],
                                    "the EN table covers this key")
        try require(message == String(format: ambiguous, 2),
                    "the failure carries the localized count: \(message)")
        // The previously published preview is neither replaced nor
        // re-snapshotted, and the confirmation step is unreachable.
        try require(model.removalPreview?.appName == firstPreview.appName
                        && model.removalPreview?.items.count == firstPreview.items.count,
                    "the failed run leaves the stale preview untouched")
        controller.requestConfirmation()
        guard case .failed = controller.phase else {
            throw CheckFailure(description:
                "a failed preview cannot be confirmed: \(controller.phase)")
        }
    }

    // MARK: Per-item running gate

    /// The belt-and-braces gate inside the apply loop: a plan carrying
    /// another application's running bundle skips that item with the running
    /// reason while the selected entry's own items still move. The pure
    /// helper is asserted first.
    @MainActor
    private static func checkPerItemRunningGate(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-peritem")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let unique = UUID().uuidString
        let appA = home.appendingPathComponent("Gate A \(unique).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appA, withIntermediateDirectories: true)
        let appB = home.appendingPathComponent("Gate B \(unique).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appB, withIntermediateDirectories: true)

        // The pure helper: canonical-path membership decides; the selected
        // entry is irrelevant.
        let snapshot = RunningAppsSnapshot(bundleIDs: ["org.example.b"],
                                           canonicalPaths: [CleanModel.canonicalPath(appB.path)])
        try require(AppsModel.itemIsRunning(path: appB.path, snapshot: snapshot))
        try require(!AppsModel.itemIsRunning(path: appA.path, snapshot: snapshot))

        // One header, two bundles: the plan carries the other application's
        // (running) bundle next to the selected one.
        let script = try fixture.script(named: "mo-peritem", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              printf '%s' '[{"name":"Gate A \(unique)","bundle_id":"org.example.a",
               "source":"App","uninstall_name":"Gate A \(unique)",
               "path":"\(appA.path)","size":"139KB"}]'
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Gate A \(unique) · 278KB\\n'
            printf '  ✓ \(appA.path) · 139KB\\n'
            printf '  ✓ \(appB.path) · 139KB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first { $0.name == "Gate A \(unique)" },
                                "the catalog lists the entry")

        // B runs (by canonical path); the selected entry A does not.
        model.setRunningApps(snapshot)
        try require(!model.isRunning(entry), "the selected entry is not running")
        model.select(entry)
        let controller = try require(model.controller)
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            switch controller.phase {
            case .completed(let report), .cancelled(let report):
                return report
            case .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        // The entry's own bundle moves; the other running bundle skips with
        // the running reason and stays put.
        try require(report.applied.count == 1
                        && report.applied[0].contains("Gate A \(unique).app"),
                    "only the entry's own bundle moves: \(report.applied)")
        let runningReason = try require(englishTable["apps.skip.running"],
                                        "the EN table covers this key")
        try require(report.skipped.count == 1
                        && report.skipped[0].contains("Gate B \(unique).app")
                        && report.skipped[0].contains(runningReason),
                    "the running bundle of the other app skips: \(report.skipped)")
        try require(FileManager.default.fileExists(atPath: appB.path),
                    "the running bundle stayed put")
        try require(!FileManager.default.fileExists(atPath: appA.path),
                    "the entry's bundle moved")

        // Remove only this check's own item from the Trash.
        let trash = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash")
        try? FileManager.default.removeItem(
            at: trash.appendingPathComponent("Gate A \(unique).app"))
    }

    // MARK: Real Trash move

    /// The full confirmed apply on the check's own temp fixtures: the fake
    /// `.app` bundle and the cache directory (listed through a `~` path) move
    /// to the system Trash, the missing path and the symlink skip with
    /// localized reasons, the run is recorded as applied with section apps,
    /// and dismissing the report refreshes the catalog — the stub stops
    /// listing the removed bundle, so the model deselects it. The check
    /// removes its own Trash items by exact path afterwards; the rest of the
    /// Trash is untouched.
    @MainActor
    private static func checkRealTrashMove(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-trash")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let unique = UUID().uuidString
        let appDir = fixture.directory
            .appendingPathComponent("Mole Apps Check \(unique).app", isDirectory: true)
        try FileManager.default.createDirectory(
            at: appDir.appendingPathComponent("Contents/MacOS", isDirectory: true),
            withIntermediateDirectories: true)
        let cacheDir = home.appendingPathComponent("Library/Caches/mole-apps-cache-\(unique)",
                                                   isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let missingPath = fixture.directory
            .appendingPathComponent("mole-apps-gone-\(unique).txt").path
        let linkPath = fixture.directory
            .appendingPathComponent("mole-apps-link-\(unique).txt").path
        try FileManager.default.createSymbolicLink(at: URL(fileURLWithPath: linkPath),
                                                   withDestinationURL: appDir)

        // The stub lists the bundle only while it exists: after the Trash
        // move the catalog comes back empty.
        let script = try fixture.script(named: "mo-trash", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
              if [ -d "\(appDir.path)" ]; then
                printf '%s' '[{"name":"Mole Apps Check",
                 "bundle_id":"org.example.apps-check","source":"App",
                 "uninstall_name":"Mole Apps Check","path":"\(appDir.path)","size":"139KB"}]'
              else
                printf '%s' '[]'
              fi
              exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Mole Apps Check · 143KB\\n'
            printf '  ✓ \(appDir.path) · 139KB\\n'
            printf '  ✓ ~/Library/Caches/mole-apps-cache-\(unique) · 4KB\\n'
            printf '  ✓ \(missingPath) · 0B\\n'
            printf '  ✓ \(linkPath) · 0B\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first { $0.name == "Mole Apps Check" },
                                "the catalog lists the bundle")
        model.select(entry)
        let controller = try require(model.controller)
        await controller.load()
        guard case .previewReady(let flat) = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        try require(flat.items.count == 4, "four preview items")

        controller.requestConfirmation()
        controller.applyConfirmed()

        // The apply guard: while the apply runs, a selection (including
        // clearing it) and a catalog load are ignored, so the running
        // controller keeps its selection, report and history record. The
        // handler's first hop needs the main actor, which this synchronous
        // block holds, so the phase is still `.applying` here — the checks
        // are deterministic.
        model.select(nil)
        try require(model.selectedApp?.path == entry.path,
                    "a selection during the apply is ignored")
        model.select(entry)
        try require(model.controller === controller,
                    "the running controller survives a re-selection")
        let scanStateDuringApply = model.scanState
        await model.load()
        try require(model.scanState == scanStateDuringApply,
                    "a catalog load during the apply is ignored")

        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            switch controller.phase {
            case .completed(let report), .cancelled(let report):
                return report
            case .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        try require(report.applied.count == 2,
                    "the bundle and the cache move: \(report.applied)")
        try require(report.skipped.count == 2,
                    "the missing path and the symlink skip: \(report.skipped)")
        try require(report.failures.isEmpty, "no filesystem failures: \(report.failures)")
        try require(report.applied.contains("Mole Apps Check \(unique).app"))
        try require(report.applied.contains("mole-apps-cache-\(unique)"))

        // The apply loop really runs off the main actor.
        try require(AppsModel.applyLoopRanOffMain == true,
                    "runApply must execute off the main actor")

        // The moved objects are gone from their location...
        try require(!FileManager.default.fileExists(atPath: appDir.path))
        try require(!FileManager.default.fileExists(atPath: cacheDir.path))
        // ...and the skip reasons identify the items in the localized text.
        let symlinkReason = try require(englishTable["apps.skip.symlink"],
                                        "the EN table covers this key")
        let missingReason = try require(englishTable["apps.skip.missing"],
                                        "the EN table covers this key")
        try require(report.skipped.contains { $0.contains("mole-apps-link-\(unique)")
            && $0.contains(symlinkReason) }, "the symlink skip carries its reason")
        try require(report.skipped.contains { $0.contains("mole-apps-gone-\(unique)")
            && $0.contains(missingReason) }, "the missing skip carries its reason")

        // The run is recorded as applied with the real counts, section apps.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "applied" }
        }
        try require(record.section == "apps", "recorded section: \(record.section)")
        try require(record.appliedCount == 2, "recorded applied count")
        try require(record.skippedCount == 2, "recorded skipped count")
        try require(record.failedCount == 0)
        try require(record.itemCount == 4, "recorded item count")
        try require(record.totalBytes == 143_000,
                    "recorded total bytes: \(record.totalBytes)")

        // Dismissing the report refreshes the catalog: the stub no longer
        // lists the removed bundle, so the model drops the stale selection.
        controller.reset()
        _ = try await wait(upTo: deadline(5)) {
            model.scanState == .ready && model.apps.isEmpty ? true : nil
        }
        try require(model.selectedApp == nil, "the removed app is deselected")
        try require(model.controller == nil, "the deselection clears the controller")

        // Remove only this check's own items from the Trash.
        let trash = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash")
        try? FileManager.default.removeItem(at:
            trash.appendingPathComponent("Mole Apps Check \(unique).app"))
        try? FileManager.default.removeItem(at:
            trash.appendingPathComponent("mole-apps-cache-\(unique)"))
    }

    /// The report wording of repeated names: leftovers that share a last path
    /// component carry their own path, so «Применено» never lists one name
    /// three times for different objects.
    private static func checkDuplicateReportLabels() throws {
        let home = "/Users/tester"
        let first = OperationItem(id: home + "/Library/Containers/com.example.app",
                                  label: "com.example.app", detail: nil, size: nil)
        let second = OperationItem(id: home + "/Library/Preferences/com.example.app.plist",
                                   label: "com.example.app.plist", detail: nil, size: nil)
        let repeated = OperationItem(id: home + "/Library/Caches/Cache",
                                     label: "Cache", detail: nil, size: nil)
        try require(AppsModel.reportLabel(for: first, duplicating: false, home: home)
                    == "com.example.app", "a unique label stays short")
        let shown = AppsModel.reportLabel(for: repeated, duplicating: true, home: home)
        try require(shown == "Cache — ~/Library/Caches/Cache",
                    "a repeated label carries its shortened path: \(shown)")
        let other = AppsModel.reportLabel(
            for: OperationItem(id: "/tmp/other/Cache", label: "Cache", detail: nil, size: nil),
            duplicating: true, home: home)
        try require(shown != other, "two same-named objects produce distinct entries")
        try require(AppsModel.reportLabel(for: first, duplicating: true, home: home)
                    .contains("~/Library/Containers/com.example.app"),
                    "an outside-home path stays absolute")
    }

    /// B1: an object the user cannot write (the fixture's 000-mode file
    /// stands for a root-owned container) is measured as needing admin
    /// rights at preview time and named before the apply.
    @MainActor
    private static func checkAdminRightsPreview(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-admin-preview")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let unique = UUID().uuidString
        let appDir = fixture.directory
            .appendingPathComponent("Mole Admin Preview \(unique).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let locked = home.appendingPathComponent("Library/Caches/locked-\(unique).txt")
        try FileManager.default.createDirectory(at: locked.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try "payload".write(to: locked, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                               ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                        ofItemAtPath: locked.path) }

        let script = try fixture.script(named: "mo-admin-preview", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
                printf '%s' '[{"name":"Mole Admin Preview","source":"App",
                "uninstall_name":"Mole Admin Preview","path":"\(appDir.path)","size":"139KB"}]'
                exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Mole Admin Preview · 143KB\\n'
            printf '  ✓ \(appDir.path) · 139KB\\n'
            printf '  ✓ ~/Library/Caches/locked-\(unique).txt · 4KB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first, "the catalog lists the app")
        model.select(entry)
        let controller = try require(model.controller)
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }

        try require(model.adminRequiredPaths == [locked.path],
                    "the unwritable object is measured as needing admin: \(model.adminRequiredPaths)")
        // The confirmation wording exists in both tables and carries the count.
        let neededNote = try require(englishTable["apps.confirmNeedsAdmin"],
                                     "the EN table covers the confirmation key")
        try require(neededNote.contains("%d"), "the confirmation line carries the count")
        let notice = try require(englishTable["apps.adminNotice"],
                                 "the EN table covers the notice key")
        try require(notice.contains("%d"), "the notice line carries the count")
        try require(String(format: notice, 1).contains("1"),
                    "the notice renders the count")
    }

    /// B1: the admin-needed object moves through the privileged pty session —
    /// the stub `sudo` on the session path proves it — while the ordinary
    /// objects keep the plain Trash move. The report counts the move and the
    /// object lands in the home Trash.
    @MainActor
    private static func checkAdminRightsApply(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-admin-apply")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let unique = UUID().uuidString
        let appDir = fixture.directory
            .appendingPathComponent("Mole Admin Apply \(unique).app", isDirectory: true)
        try FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        let locked = home.appendingPathComponent("Library/Caches/locked-apply-\(unique).txt")
        try FileManager.default.createDirectory(at: locked.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try "payload".write(to: locked, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                               ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                        ofItemAtPath: locked.path) }
        let sudoMarker = fixture.directory.appendingPathComponent("sudo-invoked")
        _ = try fixture.script(named: "sudo", body: """
            printf '%s' "$*" > "\(sudoMarker.path)"
            exit 0
            """)
        let script = try fixture.script(named: "mo-admin-apply", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
                printf '%s' '[{"name":"Mole Admin Apply","source":"App",
                "uninstall_name":"Mole Admin Apply","path":"\(appDir.path)","size":"139KB"}]'
                exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Mole Admin Apply · 143KB\\n'
            printf '  ✓ \(appDir.path) · 139KB\\n'
            printf '  ✓ ~/Library/Caches/locked-apply-\(unique).txt · 4KB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en",
                                   table: L10n.table(language: "en",
                                                     resourcePath: resourcePath)))
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first, "the catalog lists the app")
        model.select(entry)
        let controller = try require(model.controller)
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        try require(model.adminRequiredPaths.count == 1,
                    "one object needs admin: \(model.adminRequiredPaths)")

        let markerBefore = FileManager.default.fileExists(atPath: sudoMarker.path)
        try require(!markerBefore, "no sudo before the apply")
        let previousPath = ProcessInfo.processInfo.environment["MOLE_GUI_SESSION_PATH"]
        setenv("MOLE_GUI_SESSION_PATH", fixture.directory.path, 1)
        defer {
            if let previousPath {
                setenv("MOLE_GUI_SESSION_PATH", previousPath, 1)
            } else {
                unsetenv("MOLE_GUI_SESSION_PATH")
            }
        }
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(15)) { () -> OperationReport? in
            switch controller.phase {
            case .completed(let report), .cancelled(let report),
                 .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        try require(try String(contentsOf: sudoMarker, encoding: .utf8) == "-v",
                    "the admin batch authenticated with sudo -v")
        try require(report.applied.contains("locked-apply-\(unique).txt"),
                    "the admin object is reported applied: applied=\(report.applied) skipped=\(report.skipped) failures=\(report.failures)")
        try require(report.applied.contains("Mole Admin Apply \(unique).app"),
                    "the ordinary object still moves on the plain path: \(report.applied)")
        try require(!FileManager.default.fileExists(atPath: locked.path),
                    "the admin object left its location")
        let trashed = home.appendingPathComponent(".Trash/locked-apply-\(unique).txt")
        try require(FileManager.default.fileExists(atPath: trashed.path),
                    "the admin object landed in the home Trash")

        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "applied" }
        }
        try require(record.appliedCount == 2,
                    "recorded applied count: \(record.appliedCount)")

        // Remove only this check's own fixtures from the Trash.
        try? FileManager.default.removeItem(at: trashed)
        try? FileManager.default.removeItem(at: FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash/Mole Admin Apply \(unique).app"))
    }

    /// B1: a refused sudo dialog leaves the object in place and the report
    /// marks it skipped with the localized admin reason — no generic failure,
    /// no silent loss.
    @MainActor
    private static func checkAdminRightsRefusal(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apps-admin-refusal")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let unique = UUID().uuidString
        let locked = home.appendingPathComponent("Library/Caches/locked-refusal-\(unique).txt")
        try FileManager.default.createDirectory(at: locked.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try "payload".write(to: locked, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000],
                                               ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644],
                                                        ofItemAtPath: locked.path) }
        let sudoMarker = fixture.directory.appendingPathComponent("sudo-attempted")
        _ = try fixture.script(named: "sudo", body: """
            printf invoked > "\(sudoMarker.path)"
            printf 'Sorry, try again.\\n' >&2
            exit 1
            """)
        let script = try fixture.script(named: "mo-admin-refusal", body: """
            if [ "$1" = "uninstall" ] && [ "$2" = "--list" ]; then
                printf '%s' '[{"name":"Mole Admin Refusal","source":"App",
                "uninstall_name":"Mole Admin Refusal","path":"\(locked.path)","size":"4KB"}]'
                exit 0
            fi
            [ "$2" = "--dry-run" ] || exit 2
            printf '◎ Mole Admin Refusal · 4KB\\n'
            printf '  ✓ \(locked.path) · 4KB\\n'
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = AppsModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        let entry = try require(model.apps.first, "the catalog lists the app")
        model.select(entry)
        let controller = try require(model.controller)
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        try require(model.adminRequiredPaths == [locked.path],
                    "the object needs admin: \(model.adminRequiredPaths)")

        let previousPath = ProcessInfo.processInfo.environment["MOLE_GUI_SESSION_PATH"]
        setenv("MOLE_GUI_SESSION_PATH", fixture.directory.path, 1)
        defer {
            if let previousPath {
                setenv("MOLE_GUI_SESSION_PATH", previousPath, 1)
            } else {
                unsetenv("MOLE_GUI_SESSION_PATH")
            }
        }
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(15)) { () -> OperationReport? in
            switch controller.phase {
            case .completed(let report), .cancelled(let report),
                 .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        try require(FileManager.default.fileExists(atPath: sudoMarker.path),
                    "the session attempted the authentication")
        let reason = try require(englishTable["apps.skip.adminRequired"],
                                 "the EN table covers the admin reason")
        try require(report.skipped.contains { $0.contains(reason) },
                    "the refusal is a skip with its reason: \(report.skipped)")
        try require(report.failures.isEmpty, "a refusal is not a filesystem failure")
        try require(FileManager.default.fileExists(atPath: locked.path),
                    "the refused object stays in place")
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "applied" }
        }
        try require(record.skippedCount == 1,
                    "recorded skipped count: \(record.skippedCount)")
        try require(record.appliedCount == 0, "nothing was applied")
    }

    // MARK: Live (opt-in)

    /// One real `mo uninstall --list`: read-only, the catalog arrives typed,
    /// and nothing is applied.
    private static func checkLiveList() async throws {
        guard let executable = MoleCLI.detectExecutable() else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let entries = try await AppsScanner().list(executable: executable)
        print("live: catalog listed (\(entries.count) applications, read-only)")
    }

    // MARK: Localization

    private static func checkLocalizationTables(resourcePath: String) throws {
        let english = L10n.table(language: "en", resourcePath: resourcePath)
        let russian = L10n.table(language: "ru", resourcePath: resourcePath)
        try require(!english.isEmpty && !russian.isEmpty,
                    "Localization tables must not be empty")
        try require(Set(english.keys) == Set(russian.keys),
                    "EN and RU tables must share the same keys")
        try require(english.values.allSatisfy { !$0.isEmpty }, "EN table has empty values")
        try require(russian.values.allSatisfy { !$0.isEmpty }, "RU table has empty values")

        // Every key keeps the same format specifiers in both languages.
        for (key, enValue) in english {
            guard let ruValue = russian[key] else { continue }
            let enSpecifiers = specifiers(of: enValue)
            let ruSpecifiers = specifiers(of: ruValue)
            try require(enSpecifiers == ruSpecifiers,
                        "\(key): specifier mismatch \(enSpecifiers) vs \(ruSpecifiers)")
        }

        let required = [
            "apps.idle", "apps.refresh", "apps.scanning",
            "apps.empty", "apps.search", "apps.sort", "apps.sort.name",
            "apps.sort.size", "apps.source.homebrew", "apps.running",
            "apps.system", "apps.detail.path", "apps.detail.bundleId",
            "apps.detail.source", "apps.detail.sizeApp", "apps.totalToRemove",
            "apps.previewOnly",
            "apps.confirmNote", "apps.cliOutput", "apps.cancelled",
            "apps.error.unavailable", "apps.error.timedOut", "apps.error.failed",
            "apps.error.launch", "apps.error.generic", "apps.apply.failed",
            "apps.skip.relativePath", "apps.skip.missing", "apps.skip.symlink",
            "apps.skip.protected", "apps.skip.trash", "apps.skip.changed",
            "apps.skip.cask", "apps.skip.running",
            "history.section.apps",
        ]
        for key in required {
            try require(english[key] != nil && russian[key] != nil, "Missing key \(key)")
        }

        // The keys the interface formats really take arguments.
        for key in ["apps.error.failed", "apps.error.launch", "apps.apply.failed"] {
            try require((english[key] ?? "").contains("%"), "\(key) takes arguments in EN")
            try require((russian[key] ?? "").contains("%"), "\(key) takes arguments in RU")
        }

        try require(russian.values.contains { value in
            value.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
        }, "The RU table must contain translated text")
    }

    /// The format specifiers of a localized template (`%@`, `%1$d`, `%.2f`,
    /// …), sorted so the two languages can be compared as sets.
    private static func specifiers(of text: String) -> [String] {
        let pattern = "%(\\d+\\$)?[-+0 #]*\\d*(\\.\\d+)?[@dDuUiIxXeEfgGscF]"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range])
        }
        .sorted()
    }

    // MARK: Helpers

    private static func deadline(_ seconds: UInt64) -> ContinuousClock.Instant {
        ContinuousClock().now + .seconds(Int(seconds))
    }

    private static func processAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    /// The `docs/cli-fixtures/1.77.0` directory, derived from the resources
    /// argument (`<repo>/MoleGUI/Resources`), following CleanCheck.
    private static func fixturesDirectory(resourcePath: String) -> String {
        let moleGUI = (resourcePath as NSString).deletingLastPathComponent
        let repositoryRoot = (moleGUI as NSString).deletingLastPathComponent
        return (repositoryRoot as NSString).appendingPathComponent("docs/cli-fixtures/1.77.0")
    }

    private static func require<T>(_ value: T?,
                                    _ message: String = "a nil value") throws -> T {
        guard let value else { throw CheckFailure(description: message) }
        return value
    }

    private static func require(_ condition: Bool,
                                 _ message: String = "a false condition") throws {
        guard condition else { throw CheckFailure(description: message) }
    }

    @MainActor
    private static func wait<T>(upTo deadline: ContinuousClock.Instant,
                                for condition: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        while clock.now < deadline {
            if let result = condition() { return result }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CheckFailure(description: "Timed out waiting for the apps check")
    }
}

/// A scratch directory with `mo` stand-in scripts and isolated homes,
/// following the CleanCheck fixture pattern.
private struct Fixture {
    let directory: URL

    init(name: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-apps-\(name)-\(UUID())")
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: false)
    }

    /// An isolated `$HOME` for the scanner and the model.
    func makeHome(named name: String = "home") throws -> URL {
        let home = directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        return home
    }

    func script(named name: String, body: String) throws -> String {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true,
                                                 encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: url.path)
        return url.path
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}