import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the Clean stage without the real Mole CLI: the scanner against
/// stubbed `mo` scripts with an isolated home (fresh, stale and missing target
/// lists, non-zero exit, cancellation reaping the child, preview tokens — a
/// stale scan issues none), the clean model at full parity with `mo clean`
/// (grouping, totals, the flat preview, the run selection — unticked
/// checkboxes recompute the totals and the apply's exclusions locally, the
/// shield and the whitelist editor protect without rescanning, `~/` patterns
/// protect absolute paths through the home expansion — and the whitelist
/// editor itself against a real whitelist file, a failed preview keeping the CLI's
/// own «permission denied» text localized in both languages, Cyrillic paths
/// and the documented NFC/NFD non-normalization, the shared path rules, the
/// apply gate, the stale-list and stale-preview refusals, the report mapping
/// on `CleanApplyData` fixtures including the merged-stdout failure fallback,
/// end-to-end applies on stubs with the gate token — complete, cancelled,
/// interrupted, failed — the apply's exclusions reaching the CLI through the
/// per-run whitelist block, the scope-selection wiring, the termination
/// record), the local SQLite history, Mole's own history parse, the
/// overlapping-load guards of the shared workflow, the integer format
/// arguments of the summary templates and the localization tables.
///
/// Nothing here runs the real `mo` or sudo: the stub scripts in the check's
/// temporary home carry the invocation markers, and the gate-closed checks
/// prove the stub was never invoked. `--live` only adds a read-only real
/// dry run.
@main
struct CleanCheck {
    static func main() async throws {
        // Unbuffered stdout: the checks report progress as they run.
        setvbuf(stdout, nil, _IONBF, 0)
        guard CommandLine.arguments.count > 1 else {
            print("Usage: clean-check <resources-directory> [--live]")
            exit(2)
        }
        let resourcePath = CommandLine.arguments[1]
        let live = CommandLine.arguments.contains("--live")
        try await runAllChecks(resourcePath: resourcePath, live: live)
        print("Clean check passed: scanner stubs (fresh, stale, missing, exit, cancel, "
            + "preview tokens), model grouping and flat preview, run selection "
            + "(checkbox totals, shield and editor without a rescan, ~/ patterns), "
            + "protect/unprotect, "
            + "whitelist editor, localized CLI failure text, unicode paths, "
            + "overlapping loads, shared path rules, apply gate, "
            + "stale-list and stale-preview refusals, report mapping, stub applies "
            + "(complete, cancelled, interrupted, failed), apply exclusions through "
            + "the whitelist block, scope selection, "
            + "termination record, history store, Mole history parse, format "
            + "arguments, localization"
            + "\(live ? ", live dry run" : "").")
    }

    @MainActor
    private static func runAllChecks(resourcePath: String, live: Bool) async throws {
        try await labeled("scanner fresh list") { try await checkScannerFreshList() }
        try await labeled("scanner stale list") { try await checkScannerStaleList() }
        try await labeled("scanner missing list") { try await checkScannerMissingList() }
        try await labeled("scanner non-zero exit") { try await checkScannerNonZeroExit() }
        try await labeled("scanner cancel reaps child") { try await checkScannerCancel() }
        try await labeled("scanner preview tokens") { try await checkScannerPreviewTokens() }
        try await labeled("vanished count") { try checkVanishedCount() }
        try await labeled("apply progress feed") {
            try await checkApplyProgressFeed()
        }
        try await labeled("item sorting") {
            try await checkItemSorting(resourcePath: resourcePath)
        }
        try await labeled("privileged preview on stub pty") {
            try await checkScannerSystemPreview()
        }
        try await labeled("privileged refusal is localized") {
            try await checkSystemPreviewRefusal(resourcePath: resourcePath)
        }
        try await labeled("system scope selection") {
            try await checkSystemScopeSelection(resourcePath: resourcePath)
        }
        try await labeled("model grouping and flat preview") {
            try await checkModelGrouping(resourcePath: resourcePath)
        }
        try await labeled("model permission denied") {
            try await checkModelPermissionDenied(resourcePath: resourcePath)
        }
        try await labeled("model unicode paths") {
            try await checkModelUnicodePaths(resourcePath: resourcePath)
        }
        try await labeled("model protect and unprotect") {
            try await checkModelWhitelist(resourcePath: resourcePath)
        }
        try await labeled("whitelist editor") {
            try await checkWhitelistEditor(resourcePath: resourcePath)
        }
        try await labeled("checkbox totals") {
            try await checkCheckboxTotals(resourcePath: resourcePath)
        }
        try await labeled("tilde pattern protection") {
            try await checkTildePattern(resourcePath: resourcePath)
        }
        try await labeled("overlapping loads") { try await checkOverlappingLoads() }
        try await labeled("shared path rules") { try checkSafetyRules() }
        // The gate-closed checks run before any check opens the gate with
        // the MOLE_GUI_CLEAN_APPLY token.
        try await labeled("apply gate blocks the CLI") {
            try await checkApplyGate(resourcePath: resourcePath)
        }
        try await labeled("apply report mapping") {
            try checkApplyReportMapping(resourcePath: resourcePath)
        }
        try await labeled("apply runs the stub") {
            try await checkApplyStub(resourcePath: resourcePath)
        }
        try await labeled("apply carries the exclusions") {
            try await checkApplyExclusions(resourcePath: resourcePath)
        }
        try await labeled("cancelled apply records cancelled") {
            try await checkApplyCancelledStub(resourcePath: resourcePath)
        }
        try await labeled("stale list blocks the apply") {
            try await checkApplyStaleListGate(resourcePath: resourcePath)
        }
        try await labeled("interrupted apply records partial") {
            try await checkApplyInterruptedStub(resourcePath: resourcePath)
        }
        try await labeled("failed apply records failed") {
            try await checkApplyFailedStub(resourcePath: resourcePath)
        }
        try await labeled("apply scope selection") {
            try checkApplyScopeSelection()
        }
        try await labeled("termination record") {
            try await checkApplyTerminationRecord(resourcePath: resourcePath)
        }
        try await labeled("history store") { try checkHistoryStore() }
        try await labeled("mole history parsing") { try await checkMoleHistoryParsing(resourcePath: resourcePath) }
        try await labeled("format arguments") { try checkFormatArguments(resourcePath: resourcePath) }
        try await labeled("localization") { try checkLocalizationTables(resourcePath: resourcePath) }
        if live {
            try await labeled("live dry run") { try await checkLiveDryRun() }
        }
    }

    /// Runs one check, reporting which one fails instead of a bare timeout.
    private static func labeled(_ name: String,
                                _ work: @MainActor () async throws -> Void) async throws {
        do {
            try await work()
            print("clean-check: \(name) ok")
        } catch {
            print("clean-check: \(name) FAILED: \(error)")
            throw error
        }
    }

    // MARK: Scanner against stubs

    /// A fresh list this run produced is parsed: categories, paths (spaces
    /// included), sizes, totals, the summary line, the whitelist and the
    /// retained stdout text.
    private static func checkScannerFreshList() async throws {
        let fixture = try Fixture(name: "scan-fresh")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let spaced = home.appendingPathComponent("Library/Caches/My Cache").path
        let script = try fixture.script(named: "mo-fresh", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === User essentials ===
            \(caches)  # 127KB
            \(spaced)  # 4KB

            # Potential cleanup: 131KB
            MOLE_LIST
            printf 'FINDER_METADATA\\n%s/Library/Caches/example\\n' "$HOME" > "$HOME/.config/mole/whitelist"
            printf 'Clean Your Mac\\nPotential space: 131KB\\n'
            """)

        let result = try await CleanScanner().scan(executable: script, home: home.path)
        try require(result.listFresh, "the script produced the list during this run")
        try require(result.itemCount == 2, "two items: \(result.itemCount)")
        try require(result.totalBytes == 131_000, "127KB + 4KB: \(result.totalBytes)")
        try require(result.categories.count == 1)
        try require(result.categories[0].name == "User essentials")
        let items = result.categories[0].items
        try require(items[0].path == caches, "path: \(items[0].path)")
        try require(items[0].sizeBytes == 127_000)
        try require(items[0].sizeLabel == "127KB")
        try require(items[1].path == spaced, "a path with a space survives: \(items[1].path)")
        try require(items[1].sizeBytes == 4_000)
        try require(result.summary == "# Potential cleanup: 131KB",
                    "summary: \(String(describing: result.summary))")
        try require(result.whitelist == ["FINDER_METADATA", caches],
                    "whitelist: \(result.whitelist)")
        try require(result.stdoutText == "Clean Your Mac\nPotential space: 131KB\n",
                    "stdout kept: \(result.stdoutText)")
        // The scan issues the preview token the apply will spend, and the
        // system-section classification follows the CLI's own line.
        try require(!result.previewToken.isEmpty, "a successful scan issues a token")
        try require(!result.systemPreviewIncluded,
                    "the stub said nothing about the system section")
    }

    /// A list that existed before and was not rewritten is stale: no
    /// categories, but the stdout text still arrives — and no token either:
    /// the stale scan gives no working apply (nothing spawns) until a
    /// preview this run produced the list.
    private static func checkScannerStaleList() async throws {
        let fixture = try Fixture(name: "scan-stale")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let mole = home.appendingPathComponent(".config/mole", isDirectory: true)
        try FileManager.default.createDirectory(at: mole, withIntermediateDirectories: true)
        try "=== Old ===\n/old/path  # 1GB\n"
            .write(to: mole.appendingPathComponent("clean-list.txt"),
                   atomically: true, encoding: .utf8)
        let marker = fixture.directory.appendingPathComponent("marker")
        let script = try fixture.script(named: "mo-quiet", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf '=====\\nCleanup complete\\n=====\\n'
            fi
            """)

        let scanner = CleanScanner()
        let result = try await scanner.scan(executable: script, home: home.path)
        try require(!result.listFresh, "an untouched list is stale")
        try require(result.categories.isEmpty, "a stale list is never parsed")
        try require(result.itemCount == 0 && result.totalBytes == 0)
        try require(result.summary == nil)
        try require(result.stdoutText == "Dry run complete\n")
        try require(result.previewToken.isEmpty, "a stale scan issues no token")

        // The stale scan gives no working apply: the empty token is refused
        // before the gate and the stub never runs.
        do {
            _ = try await scanner.apply(executable: script, home: home.path,
                                        withAdmin: false, previewToken: "",
                                        exclusions: [])
            throw CheckFailure(description: "Expected StalePreview for the stale scan")
        } catch MoleError.StalePreview {
            // Expected.
        }
        try require(!FileManager.default.fileExists(atPath: marker.path),
                    "a stale scan never spawns the apply")
    }

    /// An absent list stays absent; an absent whitelist file is empty.
    private static func checkScannerMissingList() async throws {
        let fixture = try Fixture(name: "scan-missing")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-no-list", body: "printf 'nothing to clean\\n'")

        let result = try await CleanScanner().scan(executable: script, home: home.path)
        try require(!result.listFresh)
        try require(result.categories.isEmpty && result.whitelist.isEmpty)
        try require(result.stdoutText == "nothing to clean\n")
    }

    /// A non-zero exit becomes `Failed` with the ANSI-free stderr detail, or
    /// the stdout text when stderr carries nothing.
    private static func checkScannerNonZeroExit() async throws {
        let fixture = try Fixture(name: "scan-exit")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()

        let stderrScript = try fixture.script(named: "mo-fail", body: """
            printf '\\033[31mclean failed badly\\033[0m\\n' >&2
            exit 3
            """)
        do {
            _ = try await CleanScanner().scan(executable: stderrScript, home: home.path)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch MoleError.Failed(let status, let detail) {
            try require(status.contains("3"), "the exit status is kept: \(status)")
            try require(detail == "clean failed badly", "ANSI-free detail: \(detail)")
        }

        let stdoutScript = try fixture.script(named: "mo-quiet-fail", body: """
            printf 'warning: could not read X\\n'
            exit 1
            """)
        do {
            _ = try await CleanScanner().scan(executable: stdoutScript, home: home.path)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch MoleError.Failed(_, let detail) {
            try require(detail == "warning: could not read X",
                        "stdout feeds the detail: \(detail)")
        }
    }

    /// Cancelling kills the child: the scan returns `Cancelled` and the
    /// process the stub would have spawned is gone.
    private static func checkScannerCancel() async throws {
        let fixture = try Fixture(name: "scan-cancel")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let pidFile = fixture.directory.appendingPathComponent("child.pid")
        let script = try fixture.script(named: "mo-slow", body: """
            printf '%s' "$$" > "\(pidFile.path)"
            exec /bin/sleep 30
            """)

        let scanner = CleanScanner()
        let task = Task { try await scanner.scan(executable: script, home: home.path) }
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

    /// The preview token belongs to the scanner that issued it: every scan
    /// with a fresh target list issues one, and a superseded, empty or
    /// foreign token is `StalePreview` before anything spawns.
    private static func checkScannerPreviewTokens() async throws {
        let fixture = try Fixture(name: "scan-tokens")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let marker = fixture.directory.appendingPathComponent("marker")
        let script = try fixture.script(named: "mo-tokens", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                printf '=== C ===\\n%s/Library/Caches/example  # 4KB\\n' "$HOME" > "$HOME/.config/mole/clean-list.txt"
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf '=====\\nCleanup complete\\n=====\\n'
            fi
            """)

        let first = CleanScanner()
        let previewA = try await first.scan(executable: script, home: home.path)
        let previewB = try await first.scan(executable: script, home: home.path)
        try require(!previewA.previewToken.isEmpty, "the first scan issues a token")
        try require(previewA.previewToken != previewB.previewToken,
                    "every scan issues a fresh token")

        // A stale, empty or whitespace token is refused before the gate —
        // and the stub never runs.
        for stale in ["", "  ", previewA.previewToken] {
            do {
                _ = try await first.apply(executable: script, home: home.path,
                                          withAdmin: false, previewToken: stale,
                                          exclusions: [])
                throw CheckFailure(description:
                    "Expected StalePreview for \(stale.debugDescription)")
            } catch MoleError.StalePreview {
                // Expected.
            }
        }
        // Another scanner's fresh token is stale for this one too: the token
        // binds the preview to the very scanner that issued it.
        let other = CleanScanner()
        let previewC = try await other.scan(executable: script, home: home.path)
        do {
            _ = try await first.apply(executable: script, home: home.path,
                                      withAdmin: false, previewToken: previewC.previewToken,
                                      exclusions: [])
            throw CheckFailure(description: "Expected StalePreview for a foreign token")
        } catch MoleError.StalePreview {
            // Expected.
        }
        try require(!FileManager.default.fileExists(atPath: marker.path),
                    "a refused token never spawns the CLI")
    }

    /// The apply's live progress reads the confirmed plan: an object that
    /// left the filesystem counts, a still-present one does not.
    private static func checkVanishedCount() throws {
        let fixture = try Fixture(name: "vanished")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let paths = (0..<3).map { home.appendingPathComponent("item-\($0)").path }
        for path in paths {
            try "x".write(toFile: path, atomically: true, encoding: .utf8)
        }
        try require(CleanModel.vanishedCount(paths: paths) == 0,
                    "nothing removed yet")
        try FileManager.default.removeItem(atPath: paths[0])
        try FileManager.default.removeItem(atPath: paths[2])
        try require(CleanModel.vanishedCount(paths: paths) == 2,
                    "two objects vanished: \(CleanModel.vanishedCount(paths: paths))")
        try require(CleanModel.vanishedCount(paths: []) == 0, "an empty plan counts zero")
    }

    /// The live apply progress: the CLI's `Cleaning <section> i/n` spinner
    /// labels reach the interface through the uniffi callback while the run
    /// is still going — the bar no longer sits at zero until the end.
    private static func checkApplyProgressFeed() async throws {
        let fixture = try Fixture(name: "apply-progress")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let cache = home.appendingPathComponent("Library/Caches/example").path
        let script = try fixture.script(named: "mo-progress", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                printf '=== User essentials ===\n%s  # 4KB\n' "\(cache)" > "$HOME/.config/mole/clean-list.txt"
                printf 'Dry run complete\n'
            else
                printf '  \u{2816} Cleaning User essentials 1/3\r'
                printf '  \u{2832} Cleaning User essentials 2/3\r'
                printf '\n=====\nCleanup complete\nRemoved: 4KB · 3 items\n=====\n'
            fi
            """)
        let scanner = CleanScanner()
        let preview = try await scanner.scan(executable: script, home: home.path)
        try require(!preview.previewToken.isEmpty, "the preview issues a token")
        let probe = ProgressProbe()
        let data = try await scanner.applyWithProgress(
            executable: script, home: home.path, withAdmin: false,
            previewToken: preview.previewToken, exclusions: [], progress: probe)
        try require(data.status == .complete, "the stub apply completes")
        let samples = probe.recorded
        try require(!samples.isEmpty, "the live progress reached the interface")
        try require(samples.contains { $0.done > 0 && $0.label.contains("User essentials") },
                    "a running sample carries the section and its index: \(samples)")
    }

    /// B2: the preview list orders by name, byte size or modification date,
    /// deterministically, with the model keeping the choice and the dates
    /// measured from the real files (the CLI prints no dates).
    @MainActor
    private static func checkItemSorting(resourcePath: String) async throws {
        let fixture = try Fixture(name: "sorting")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let alpha = caches.appendingPathComponent("a-small.txt")
        let beta = caches.appendingPathComponent("b-medium.txt")
        let gamma = caches.appendingPathComponent("c-big.txt")
        for (url, body) in [(alpha, "a"), (beta, "bb"), (gamma, "ggg")] {
            try body.write(to: url, atomically: true, encoding: .utf8)
        }
        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now],
                                               ofItemAtPath: alpha.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)],
                                               ofItemAtPath: beta.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)],
                                               ofItemAtPath: gamma.path)
        let script = try fixture.script(named: "mo-sort", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === Caches ===
            \(alpha.path)  # 1KB
            \(beta.path)  # 2KB
            \(gamma.path)  # 3KB

            MOLE_LIST
            printf 'Dry run complete\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en",
                                   table: L10n.table(language: "en",
                                                     resourcePath: resourcePath)))
        await model.load(executableOverride: script, homeOverride: home.path)
        let items = try require(model.preview?.categories.first?.items,
                                "the preview lists one category")
        try require(items.count == 3, "three items")

        func names(_ items: [CleanItem]) -> [String] {
            items.map { CleanModel.displayName(of: $0.path) }
        }
        model.itemSortMode = .size
        try require(names(model.sortedItems(items))
                    == ["c-big.txt", "b-medium.txt", "a-small.txt"],
                    "size order: \(names(model.sortedItems(items)))")
        model.itemSortMode = .name
        try require(names(model.sortedItems(items))
                    == ["a-small.txt", "b-medium.txt", "c-big.txt"],
                    "name order: \(names(model.sortedItems(items)))")
        try require(model.itemDates[alpha.path] != nil,
                    "the dates were measured for the shown paths")
        model.itemSortMode = .date
        try require(names(model.sortedItems(items))
                    == ["a-small.txt", "c-big.txt", "b-medium.txt"],
                    "date order: \(names(model.sortedItems(items)))")

        // The shared preview sorter (Apps and Optimize) is deterministic too.
        let shared = [
            OperationItem(id: "/x/b", label: "b", detail: nil, size: "2KB", sizeBytes: 2_000),
            OperationItem(id: "/x/a", label: "a", detail: nil, size: nil),
            OperationItem(id: "/x/c", label: "c", detail: nil, size: "3KB", sizeBytes: 3_000),
        ]
        try require(sortedPreviewItems(shared, by: .size).map(\.label) == ["c", "b", "a"],
                    "unknown sizes go last")
        try require(sortedPreviewItems(shared, by: .name).map(\.label) == ["a", "b", "c"],
                    "name ties sort deterministically")
    }

    /// A privileged preview on a stub pty: `MOLE_GUI_SESSION_PATH` puts a
    /// stub `sudo` and a stub `mo` on the session's path, so the whole
    /// `forkpty` path runs without a real dialog. The session finishes
    /// normally (the acceptance bug B5 was a double-polled join handle that
    /// panicked on exactly that), the admin line of the CLI sets the system
    /// section, and both stubs leave their markers.
    private static func checkScannerSystemPreview() async throws {
        let fixture = try Fixture(name: "scan-system")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let cache = home.appendingPathComponent("Library/Caches/system").path
        let sudoMarker = fixture.directory.appendingPathComponent("sudo-invoked")
        let moMarker = fixture.directory.appendingPathComponent("mo-invoked")
        _ = try fixture.script(named: "sudo", body: """
            printf '%s' "$*" > "\(sudoMarker.path)"
            exit 0
            """)
        let mo = try fixture.script(named: "mo", body: """
            printf '%s' "$*" > "\(moMarker.path)"
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === System caches ===
            \(cache)  # 2MB

            MOLE_LIST
            printf '✓ Admin access available, system preview included\\n'
            """)

        try await withSessionPath(fixture.directory.path) {
            let result = try await CleanScanner().scanWithSystem(executable: mo,
                                                                 home: home.path)
            try require(result.systemPreviewIncluded,
                        "the admin line marks the system section included")
            try require(result.listFresh && result.itemCount == 1,
                        "the privileged list is fresh: \(result.listFresh) items=\(result.itemCount) text=\(result.stdoutText)")
            try require(result.categories.first?.name == "System caches",
                        "categories: \(result.categories.map(\.name))")
            try require(!result.previewToken.isEmpty,
                        "the privileged preview issues a token")
            try require(result.stdoutText
                .contains("Admin access available, system preview included"),
                "the session text arrives: \(result.stdoutText)")
        }
        try require(try String(contentsOf: sudoMarker, encoding: .utf8) == "-v",
                    "the session authenticated with sudo -v")
        try require(try String(contentsOf: moMarker, encoding: .utf8) == "clean --dry-run",
                    "the session ran the dry run, never an apply")
    }

    /// A refused sudo is a localized failure, not the generic «did not
    /// complete»: the session's merged text reaches `MoleError.Failed`, the
    /// model maps it to `clean.error.failed`, and the CLI never runs.
    @MainActor
    private static func checkSystemPreviewRefusal(resourcePath: String) async throws {
        let fixture = try Fixture(name: "scan-refusal")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let moMarker = fixture.directory.appendingPathComponent("mo-invoked")
        _ = try fixture.script(named: "sudo", body: """
            printf 'Sorry, try again.\\n' >&2
            exit 1
            """)
        // Only a session (a tty on stdout) marks the CLI as reached; the
        // ordinary preview before the refusal writes nothing.
        let mo = try fixture.script(named: "mo", body: """
            if [ -t 1 ]; then printf invoked > "\(moMarker.path)"; fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: mo, homeOverride: home.path)

        try await withSessionPath(fixture.directory.path) {
            await model.loadSystemPreview()
        }
        try require(model.scanState == .failed, "scan state: \(model.scanState)")
        guard case .failed(let detail)? = model.failure else {
            throw CheckFailure(description: "Expected a failed detail, got \(String(describing: model.failure))")
        }
        try require(detail.contains("Sorry, try again."),
                    "the CLI's own words: \(detail)")
        let generic = try require(englishTable["clean.error.generic"], "EN generic key")
        let failedTemplate = try require(englishTable["clean.error.failed"], "EN failed key")
        let shown = CleanModel.failureText(.failed(detail: detail), l10n: english)
        try require(shown != generic, "a refusal is not the generic error")
        try require(shown == String(format: failedTemplate, detail),
                    "the refusal is the localized failed template: \(shown)")
        try require(!FileManager.default.fileExists(atPath: moMarker.path),
                    "a refused sudo never runs the CLI")
    }

    /// The scope pop-up follows the model's resolved scope (B3): user-level
    /// after an ordinary preview, admin after a successful privileged one,
    /// and user-level again after the next ordinary preview. The apply scope
    /// follows the same resolved preview.
    @MainActor
    private static func checkSystemScopeSelection(resourcePath: String) async throws {
        let fixture = try Fixture(name: "scope-selection")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let cache = home.appendingPathComponent("Library/Caches/system").path
        _ = try fixture.script(named: "sudo", body: "exit 0")
        // A pty session's stdout is a tty; the plain preview's is a pipe.
        // The stub prints the CLI's admin line only on a tty, like the CLI.
        let mo = try fixture.script(named: "mo", body: """
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === System caches ===
            \(cache)  # 2MB

            MOLE_LIST
            if [ -t 1 ]; then
                printf '✓ Admin access available, system preview included\\n'
            else
                printf 'System caches need sudo\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en",
                                   table: L10n.table(language: "en",
                                                     resourcePath: resourcePath)))
        await model.load(executableOverride: mo, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        try require(!model.systemScopeActive,
                    "an ordinary preview resolves to user-level")

        try await withSessionPath(fixture.directory.path) {
            await model.loadSystemPreview()
        }
        try require(model.scanState == .ready, "privileged scan state: \(model.scanState)")
        try require(model.preview?.systemPreviewIncluded == true,
                    "the preview reports the system section")
        try require(model.systemScopeActive,
                    "a successful privileged preview resolves to admin")
        try require(CleanModel.applyRunsAdmin(for: model.preview),
                    "the apply runs at the same scope")

        await model.load()
        try require(!model.systemScopeActive,
                    "the next ordinary preview returns to user-level")
    }

    /// Runs `work` with the session-PATH test seam set, restoring the
    /// previous value afterwards.
    private static func withSessionPath<T>(_ path: String,
                                           _ work: () async throws -> T) async throws -> T {
        let previous = ProcessInfo.processInfo.environment["MOLE_GUI_SESSION_PATH"]
        setenv("MOLE_GUI_SESSION_PATH", path, 1)
        defer {
            if let previous {
                setenv("MOLE_GUI_SESSION_PATH", previous, 1)
            } else {
                unsetenv("MOLE_GUI_SESSION_PATH")
            }
        }
        return try await work()
    }

    // MARK: Model

    /// A successful scan groups the categories, sums the known sizes, keeps
    /// the stdout text, builds the flat preview (id = standardized path,
    /// label = name, detail = path, size = label) and records the preview.
    @MainActor
    private static func checkModelGrouping(resourcePath: String) async throws {
        let fixture = try Fixture(name: "model-group")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        let cacheFile = fixture.directory.appendingPathComponent("cache-file.txt")
        try "payload".write(to: cacheFile, atomically: true, encoding: .utf8)

        let script = try fixture.script(named: "mo-model", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === User essentials ===
            \(caches.path)  # 127KB
            === App caches ===
            \(cacheFile.path)  # 4KB

            # Potential cleanup: 131KB
            MOLE_LIST
            printf 'Clean Your Mac\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        guard case .previewReady(let flat) = model.controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(model.controller.phase)")
        }
        let preview = try require(model.preview, "the typed preview must be published")
        try require(preview.listFresh)
        try require(preview.itemCount == 2)
        try require(preview.totalBytes == 131_000)
        try require(preview.summary == "# Potential cleanup: 131KB")
        try require(preview.stdoutText == "Clean Your Mac\n")
        try require(preview.categories.count == 2, "two categories: \(preview.categories.count)")
        try require(preview.categories[0].name == "User essentials")
        try require(preview.categories[1].name == "App caches")
        try require(preview.categories[0].items[0].path == caches.path)
        try require(preview.categories[1].items[0].path == cacheFile.path)

        // The flat preview: one item per path, labelled by name, with the
        // full path as detail and the size in the locale's own units — the
        // shared localized rendering of the parsed bytes, not the CLI's raw
        // «127KB».
        try require(flat.items.count == 2)
        let first = try require(flat.items.first { $0.id == caches.path }, "the caches item")
        try require(first.label == "example", "label: \(first.label)")
        try require(first.detail == caches.path)
        try require(first.size
                    == ByteCountFormatter.string(fromByteCount: 127_000,
                                                 countStyle: .file))
        let second = try require(flat.items.first { $0.id == cacheFile.path }, "the file item")
        try require(second.label == "cache-file.txt")
        try require(second.size
                    == ByteCountFormatter.string(fromByteCount: 4_000,
                                                 countStyle: .file))
        try require(flat.heading == "Clean", "heading: \(flat.heading)")

        // The preview token and the scope travel with the preview: the apply
        // spends the token through the very scanner that issued it, and an
        // ordinary preview excludes the system section.
        try require(!preview.previewToken.isEmpty, "the preview carries its token")
        try require(model.previewToken == preview.previewToken,
                    "the model holds the fresh token")
        try require(!preview.systemPreviewIncluded,
                    "an ordinary preview excludes the system section")

        // The preview is recorded in the local history (the phase sink runs
        // through a task hop, so wait for it).
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "preview" }
        }
        try require(record.itemCount == 2, "recorded item count")
        try require(record.totalBytes == 131_000, "recorded total bytes")
        try require(record.section == "clean")
        try require(record.message == "# Potential cleanup: 131KB")
        // The preview record carries a compact per-category summary, not the
        // full path list (the database must not grow by thousands of rows).
        let details = Set(record.details)
        try require(details == Set(["User essentials: 1 items", "App caches: 1 items"]),
                    "recorded details: \(record.details)")
    }

    /// A preview that fails with the CLI's own «permission denied» stderr
    /// keeps the text end to end: the model failure carries the ANSI-free
    /// detail, and the controller's failure window shows the localized
    /// `clean.error.failed` message filled with the CLI text — in English
    /// and in Russian.
    @MainActor
    private static func checkModelPermissionDenied(resourcePath: String) async throws {
        let fixture = try Fixture(name: "model-denied")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-denied", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            printf '\\033[31mpermission denied\\033[0m\\n' >&2
            exit 1
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.scanState == .failed, "scan state: \(model.scanState)")
        guard case .failed(let detail)? = model.failure else {
            throw CheckFailure(description: "Expected .failed, got \(String(describing: model.failure))")
        }
        try require(detail == "permission denied",
                    "the ANSI-free CLI text is the detail: \(detail)")
        guard case .failed(let message) = model.controller.phase else {
            throw CheckFailure(description: "Expected a failed phase, got \(model.controller.phase)")
        }
        // The failure window shows the localized template filled with the
        // CLI's own text — in both shipped languages.
        let englishMessage = CleanModel.failureText(
            .failed(detail: "permission denied"),
            l10n: L10n(languageIdentifier: "en", table: englishTable))
        try require(message == englishMessage,
                    "the phase message is the localized failure: \(message)")
        try require(message.contains("permission denied"),
                    "the CLI text survives localization: \(message)")
        let russianTable = L10n.table(language: "ru", resourcePath: resourcePath)
        let russianMessage = CleanModel.failureText(
            .failed(detail: "permission denied"),
            l10n: L10n(languageIdentifier: "ru", table: russianTable))
        try require(russianMessage.contains("permission denied"),
                    "the CLI text survives the RU localization: \(russianMessage)")
    }

    /// Cyrillic paths and spaces travel through the stub list, the Rust
    /// parser and the model unchanged. The two Unicode forms of one name
    /// (NFC «Ёлка» and NFD «Е» + combining diaeresis + «лка») are kept as
    /// separate items: nothing normalizes them — a documented limitation,
    /// the interface shows what the CLI listed. Swift's String equality is
    /// canonical equivalence (the two forms compare equal), so the check
    /// identifies the items by their scalar sequences — what the parser
    /// actually preserved.
    @MainActor
    private static func checkModelUnicodePaths(resourcePath: String) async throws {
        let fixture = try Fixture(name: "model-unicode")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/Папка А",
                                                isDirectory: true)
        try FileManager.default.createDirectory(at: caches,
                                                withIntermediateDirectories: true)
        let nfcPath = "/Users/example/Кэш Ёлка"                // Ё = U+0401 (NFC)
        let nfdPath = "/Users/example/Кэш \u{0415}\u{0308}лка" // Е + U+0308 (NFD)
        func scalars(_ text: String) -> [Unicode.Scalar] { Array(text.unicodeScalars) }
        try require(scalars(nfcPath) != scalars(nfdPath),
                    "the two fixture forms really differ")

        let script = try fixture.script(named: "mo-unicode", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === Пользователь ===
            \(caches.path)  # 4KB
            \(nfcPath)  # 1KB
            \(nfdPath)  # 2KB
            \(nfcPath)  # 1KB
            MOLE_LIST
            printf 'Clean Your Mac\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        let preview = try require(model.preview, "the typed preview is published")
        // The exact duplicate is dropped once; the two Unicode forms are not.
        try require(preview.itemCount == 3, "three items: \(preview.itemCount)")
        let category = try require(
            preview.categories.first { $0.name == "Пользователь" },
            "the Cyrillic category name survives")
        let paths = category.items.map(\.path)
        try require(scalars(paths[0]) == scalars(caches.path),
                    "the Cyrillic path with a space: \(paths[0])")
        try require(scalars(paths[1]) == scalars(nfcPath))
        try require(scalars(paths[2]) == scalars(nfdPath),
                    "NFD is not normalized to NFC: both forms stay: \(paths)")

        guard case .previewReady(let flat) = model.controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(model.controller.phase)")
        }
        let nfcItem = try require(flat.items.first { scalars($0.id) == scalars(nfcPath) },
                                  "the NFC flat item")
        try require(nfcItem.label == "Кэш Ёлка", "label: \(nfcItem.label)")
        try require(scalars(nfcItem.detail ?? "") == scalars(nfcPath),
                    "detail: \(nfcItem.detail ?? "nil")")
        let nfdItem = try require(flat.items.first { scalars($0.id) == scalars(nfdPath) },
                                  "the NFD flat item")
        try require(nfdItem.label == "Кэш \u{0415}\u{0308}лка", "label: \(nfdItem.label)")
    }

    /// protect/unprotect manage the real whitelist file: comments and special
    /// tokens survive, duplicates are refused, removal drops only the exact
    /// line, and the model mirrors the file. The rows recompute their status
    /// and the totals locally — a protection change never rescans.
    @MainActor
    private static func checkModelWhitelist(resourcePath: String) async throws {
        let fixture = try Fixture(name: "model-whitelist")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let mole = home.appendingPathComponent(".config/mole", isDirectory: true)
        try FileManager.default.createDirectory(at: mole, withIntermediateDirectories: true)
        let whitelistFile = mole.appendingPathComponent("whitelist")
        try "# header\nFINDER_METADATA\n"
            .write(to: whitelistFile, atomically: true, encoding: .utf8)

        let target = home.appendingPathComponent("Library/Caches/example").path
        let runsFile = fixture.directory.appendingPathComponent("runs.txt")
        let script = try fixture.script(named: "mo-wl", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            echo run >> "\(runsFile.path)"
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(target)  # 4KB
            MOLE_LIST
            printf 'ok\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        // The explicit load's preview row is recorded through the phase sink;
        // give it a moment before the first programmatic reload sets its
        // suppression flag.
        try await Task.sleep(for: .milliseconds(300))
        history.refresh()
        try require(history.records.contains { $0.status == "preview" },
                    "the explicit load records its preview")
        try require(model.whitelist == ["FINDER_METADATA"],
                    "the scan reports the file's patterns: \(model.whitelist)")
        try require(model.includedBytes == 4_000 && model.includedCount == 1,
                    "the full preview counts: \(model.includedBytes)/\(model.includedCount)")

        // Protect: the pattern lands in the file next to the comments and the
        // special token; the model mirrors it. The row turns protected and
        // its bytes leave the totals — without a rescan.
        model.protect(path: target)
        try require(model.whitelist == ["FINDER_METADATA", target],
                    "after protect: \(model.whitelist)")
        var text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("# header") && text.contains("FINDER_METADATA"),
                    "comments and tokens survive: \(text)")
        try require(text.contains(target), "the pattern was appended")
        try require(model.itemStatus(of: target) == .inWhitelist,
                    "the row turns protected: \(model.itemStatus(of: target))")
        try require(model.includedBytes == 0 && model.includedCount == 0,
                    "the protected item leaves the totals: \(model.includedBytes)")
        try require(model.excludedCount == 1 && model.excludedBytes == 4_000,
                    "the exclusion line carries it: \(model.excludedCount)")

        // A duplicate is refused.
        model.protect(path: target)
        try require(model.whitelist == ["FINDER_METADATA", target],
                    "protect must not duplicate: \(model.whitelist)")

        // Unprotect: only the exact line goes; the row counts again.
        model.unprotect(pattern: target)
        try require(model.whitelist == ["FINDER_METADATA"],
                    "after unprotect: \(model.whitelist)")
        text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("FINDER_METADATA") && !text.contains(target),
                    "the file keeps everything else: \(text)")
        try require(model.itemStatus(of: target) == .included
                        && model.includedBytes == 4_000 && model.includedCount == 1,
                    "the unprotected row counts again: \(model.includedBytes)")

        // Built-in tokens are shown, not edited; path patterns are editable.
        try require(!CleanModel.isUserPattern("FINDER_METADATA"))
        try require(CleanModel.isUserPattern("~/Library/Logs/old"))
        try require(CleanModel.isUserPattern("/Users/x/Library/Caches"))

        // A protection change never rescans: the stub records every scan,
        // and neither the protect/unprotect above nor this one adds a run —
        // the explicit load's preview row stays the only one.
        let runsBefore = try runCount(of: runsFile)
        model.protect(path: target)
        try await Task.sleep(for: .milliseconds(300))
        try require(try runCount(of: runsFile) == runsBefore,
                    "protect must not rescan: \(try runCount(of: runsFile))")
        history.refresh()
        let previewRows = history.records.filter { $0.status == "preview" }
        try require(previewRows.count == 1,
                    "a protection change records no preview: \(previewRows.count)")
    }

    /// The editor's add flow — the typed field or the «Обзор…» panel: the
    /// strict validator checks the pattern (a path inside the home becomes
    /// `~/…`; `/`, the home itself, `..`, relative and empty values are
    /// refused), a duplicate is refused with a localized reason, the file is
    /// written next to the comments and the special token, and an accepted
    /// change never rescans — the rows recompute locally.
    @MainActor
    private static func checkWhitelistEditor(resourcePath: String) async throws {
        let fixture = try Fixture(name: "wl-editor")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let mole = home.appendingPathComponent(".config/mole", isDirectory: true)
        try FileManager.default.createDirectory(at: mole, withIntermediateDirectories: true)
        let whitelistFile = mole.appendingPathComponent("whitelist")
        try "# header\nFINDER_METADATA\n"
            .write(to: whitelistFile, atomically: true, encoding: .utf8)

        let target = home.appendingPathComponent("Library/Caches/example").path
        let runsFile = fixture.directory.appendingPathComponent("runs.txt")
        let script = try fixture.script(named: "mo-wl-editor", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            echo run >> "\(runsFile.path)"
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(target)  # 4KB
            MOLE_LIST
            printf 'ok\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        // Give the explicit load's preview row a moment before the first
        // programmatic reload sets its suppression flag.
        try await Task.sleep(for: .milliseconds(300))

        // The validator itself: the strict gate of the editor.
        try require(try validateWhitelistPattern(pattern: "~/Library/Caches/foo",
                                                 home: home.path)
                        == "~/Library/Caches/foo",
                    "a ~/… pattern keeps its shape")
        try require(try validateWhitelistPattern(pattern: target, home: home.path)
                        == "~/Library/Caches/example",
                    "a path inside the home normalizes to ~/…")
        try require(try validateWhitelistPattern(pattern: "/opt/homebrew/Cellar/x*",
                                                 home: home.path)
                        == "/opt/homebrew/Cellar/x*",
                    "a path outside the home stays absolute; globs survive")
        for bad in ["/", "", "   ", "relative/path", home.path, "~/Library/../.."] {
            do {
                _ = try validateWhitelistPattern(pattern: bad, home: home.path)
                throw CheckFailure(description:
                    "Expected a rejection for \(bad.debugDescription)")
            } catch MoleError.InvalidPath {
                // Expected: `/`, the home itself, `..`, relative and empty.
            }
        }

        // The editor's add flow: the panel's path lands in the file in its
        // short form, next to the comments and the special token.
        let stored = model.addPattern(target)
        try require(stored == "~/Library/Caches/example",
                    "stored pattern: \(String(describing: stored))")
        try require(model.patternError == nil,
                    "an accepted change carries no error: \(String(describing: model.patternError))")
        try require(model.whitelist == ["FINDER_METADATA", "~/Library/Caches/example"],
                    "the model mirrors the file: \(model.whitelist)")
        var text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("# header") && text.contains("FINDER_METADATA"),
                    "comments and tokens survive: \(text)")
        try require(text.contains("~/Library/Caches/example"),
                    "the short form was written: \(text)")

        // The accepted change never rescans (the stub records every scan)
        // and records no preview history row: the rows recompute locally.
        try await Task.sleep(for: .milliseconds(300))
        try require(try runCount(of: runsFile) == 1,
                    "the editor must not rescan: \(try runCount(of: runsFile))")
        history.refresh()
        try require(history.records.filter { $0.status == "preview" }.count == 1,
                    "the accepted change records no preview row")

        // A duplicate is refused with a localized reason — in both spellings
        // of the same pattern — and the file keeps exactly one line.
        let duplicate = try require(englishTable["clean.exclusionsDuplicate"],
                                    "the EN table covers the key")
        try require(model.addPattern(target) == nil, "the absolute duplicate is refused")
        try require(model.addPattern("~/Library/Caches/example") == nil,
                    "the short-form duplicate is refused")
        try require(model.patternError == duplicate,
                    "the duplicate reason: \(String(describing: model.patternError))")
        text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.components(separatedBy: "~/Library/Caches/example").count == 2,
                    "the duplicate never reaches the file: \(text)")

        // The duplicate gate folds the case of a non-glob path: the same
        // protection spelled differently is the same pattern (macOS paths
        // are case-insensitive).
        try require(model.addPattern("~/Library/CACHES/EXAMPLE") == nil,
                    "the case-variant duplicate is refused")
        try require(model.patternError == duplicate,
                    "the case variant carries the duplicate reason")

        // The rejected shapes leave the file untouched, with a localized
        // reason carrying the validator's detail.
        let invalidReason = try require(englishTable["clean.exclusionsInvalid"],
                                        "the EN table covers the key")
        let invalidPrefix = invalidReason.replacingOccurrences(of: "%@", with: "")
        for bad in ["/", "relative/path", "  "] {
            try require(model.addPattern(bad) == nil, "\(bad.debugDescription) must be refused")
            try require(model.patternError?.hasPrefix(invalidPrefix) == true,
                        "the refusal is localized: \(String(describing: model.patternError))")
        }
        text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(!text.contains("relative/path"), "the rejected shapes stay out: \(text)")

        // Removal drops only the exact pattern; the built-in token stays.
        model.unprotect(pattern: "~/Library/Caches/example")
        try require(model.whitelist == ["FINDER_METADATA"],
                    "after removal: \(model.whitelist)")
        text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("# header") && text.contains("FINDER_METADATA")
                        && !text.contains("Caches/example"),
                    "the file keeps everything else: \(text)")

        // A glob compares exactly — its case is the matcher's business — so
        // both spellings are distinct patterns and both reach the file.
        let globA = try require(model.addPattern("~/Library/Mobile Documents*"),
                                "the first glob is accepted")
        let globB = try require(model.addPattern("~/Library/Mobile documents*"),
                                "the case-variant glob is a different pattern")
        try require(globA != globB, "globs compare exactly: \(globA)/\(globB)")
        text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("~/Library/Mobile Documents*")
                        && text.contains("~/Library/Mobile documents*"),
                    "both glob spellings reach the file: \(text)")
    }

    /// The unticked checkbox: the item leaves this run's totals and lands in
    /// the apply's exclusions, the exclusion line carries it, and ticking it
    /// back restores the counts. A local decision only — the stub records no
    /// new scan — and the next preview forgets the selection: it belongs to
    /// one run, never saved.
    @MainActor
    private static func checkCheckboxTotals(resourcePath: String) async throws {
        let fixture = try Fixture(name: "checkbox-totals")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let first = home.appendingPathComponent("Library/Caches/example").path
        let second = home.appendingPathComponent("Library/Caches/other").path
        let runsFile = fixture.directory.appendingPathComponent("runs.txt")
        let script = try fixture.script(named: "mo-checkbox", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            echo run >> "\(runsFile.path)"
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(first)  # 127KB
            \(second)  # 4KB
            MOLE_LIST
            printf 'ok\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: [:]))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        try require(model.includedBytes == 131_000 && model.includedCount == 2,
                    "the full preview counts: \(model.includedBytes)/\(model.includedCount)")
        try require(model.excludedCount == 0 && model.excludedBytes == 0)
        try require(model.itemStatus(of: first) == .included)

        let runsBefore = try runCount(of: runsFile)
        model.toggle(path: first)
        // The row is excluded from this run only; the totals and the
        // exclusions recompute locally — no rescan.
        try require(model.itemStatus(of: first) == .excludedThisRun,
                    "the row's status: \(model.itemStatus(of: first))")
        try require(model.isDeselected(path: first))
        try require(model.includedBytes == 4_000 && model.includedCount == 1,
                    "the unticked item leaves the totals: \(model.includedBytes)")
        try require(model.excludedBytes == 127_000 && model.excludedCount == 1,
                    "the exclusion line carries it: \(model.excludedBytes)")
        try require(model.applyExclusions == [first],
                    "the apply excludes the unticked path: \(model.applyExclusions)")
        try require(model.itemStatus(of: second) == .included,
                    "the other row still counts")
        // The category subtotal is the same local recount: the unticked item
        // leaves the category's own count and bytes.
        let category = try require(model.preview?.categories.first, "the category")
        let counted = category.items.filter { model.isCounted(path: $0.path) }
        try require(counted.count == 1
                        && counted.reduce(0) { $0 + ($1.sizeBytes ?? 0) } == 4_000,
                    "the category recount follows the checkbox: \(counted)")
        try await Task.sleep(for: .milliseconds(300))
        try require(try runCount(of: runsFile) == runsBefore,
                    "the checkbox must not rescan: \(try runCount(of: runsFile))")

        // Ticking it back restores the counts.
        model.toggle(path: first)
        try require(model.itemStatus(of: first) == .included)
        try require(model.includedBytes == 131_000 && model.includedCount == 2)
        try require(model.applyExclusions.isEmpty)

        // The next preview forgets the selection: it belongs to one run.
        model.toggle(path: first)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.deselectedPaths.isEmpty,
                    "a fresh preview resets the selection: \(model.deselectedPaths)")
        try require(model.includedBytes == 131_000 && model.includedCount == 2)
    }

    /// A `~/…` whitelist pattern protects the absolute preview path: the GUI
    /// expands the pattern through the current home before the matcher —
    /// Mole's own loader expands it, and the Rust matcher leaves the
    /// expansion to the caller.
    @MainActor
    private static func checkTildePattern(resourcePath: String) async throws {
        let fixture = try Fixture(name: "tilde-pattern")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let mole = home.appendingPathComponent(".config/mole", isDirectory: true)
        try FileManager.default.createDirectory(at: mole, withIntermediateDirectories: true)
        try "~/Library/Caches/example\n"
            .write(to: mole.appendingPathComponent("whitelist"),
                   atomically: true, encoding: .utf8)
        let target = home.appendingPathComponent("Library/Caches/example").path
        let script = try fixture.script(named: "mo-tilde", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(target)  # 4KB
            MOLE_LIST
            printf 'ok\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: [:]))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.whitelist == ["~/Library/Caches/example"],
                    "the raw pattern is mirrored: \(model.whitelist)")
        try require(model.isWhitelisted(path: target),
                    "the ~/… pattern protects the absolute path")
        try require(model.itemStatus(of: target) == .inWhitelist,
                    "the row's status: \(model.itemStatus(of: target))")
        try require(model.includedBytes == 0 && model.includedCount == 0
                        && model.excludedCount == 1,
                    "the protected item leaves the totals")

        // The expansion itself: a leading ~ (any `~*` row) and every
        // $HOME/${HOME} occurrence fold through the home, exactly like
        // Mole's own loader; every other shape stays verbatim.
        try require(CleanModel.expandWhitelistPattern("~/Library/Caches/x", home: "/Users/x")
                        == "/Users/x/Library/Caches/x")
        try require(CleanModel.expandWhitelistPattern("~", home: "/Users/x") == "/Users/x")
        try require(CleanModel.expandWhitelistPattern("~foo/bar", home: "/Users/x")
                        == "/Users/xfoo/bar",
                    "the loader folds any leading ~")
        try require(CleanModel.expandWhitelistPattern("$HOME/Library/Caches/x", home: "/Users/x")
                        == "/Users/x/Library/Caches/x")
        try require(CleanModel.expandWhitelistPattern("${HOME}/Library/x", home: "/Users/x")
                        == "/Users/x/Library/x")
        try require(CleanModel.expandWhitelistPattern("/x/$HOME/y", home: "/Users/x")
                        == "/x//Users/x/y",
                    "the loader replaces every $HOME occurrence, mid-pattern included")
        try require(CleanModel.expandWhitelistPattern("/opt/x", home: "/Users/x") == "/opt/x")
        try require(CleanModel.expandWhitelistPattern("$HOMEOTHER/x", home: "/Users/x")
                        == "/Users/xOTHER/x",
                    "the replacement is plain text, not word-bounded")
    }

    /// The number of lines the stub `mo` scripts appended to `runs.txt`.
    private static func runCount(of url: URL) throws -> Int {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").filter { !$0.isEmpty }.count
    }

    /// Two overlapping loads: the controller adopts only the newest one. The
    /// slow first load must never publish over the newer result, and a newer
    /// failure must not be masked by a stale preview — the regression an
    /// unguarded out-of-band publication used to cause.
    @MainActor
    private static func checkOverlappingLoads() async throws {
        // Scenario 1: the first load is slow and would succeed; the second
        // starts mid-flight and fails. The stale first result must not be
        // adopted, and the failure must stay on screen.
        let sequence = LoadSequence()
        let controller = OperationController(loadPreview: {
            if sequence.next() == 1 {
                try await Task.sleep(for: .milliseconds(300))
                return OperationPreview(heading: "slow", summary: nil, items: [])
            }
            throw CheckFailure(description: "boom")
        })
        let firstLoad = Task { await controller.load() }
        _ = try await wait(upTo: deadline(5)) { sequence.current >= 1 ? true : nil }
        await controller.load()
        await firstLoad.value
        guard case .failed(let message) = controller.phase else {
            throw CheckFailure(description:
                "the stale preview must not mask the newer failure: \(controller.phase)")
        }
        try require(message.contains("boom"), "the failure text survives: \(message)")

        // Scenario 2: both loads succeed; the last one wins.
        let sequence2 = LoadSequence()
        let controller2 = OperationController(loadPreview: {
            if sequence2.next() == 1 {
                try await Task.sleep(for: .milliseconds(300))
                return OperationPreview(heading: "slow", summary: nil, items: [])
            }
            return OperationPreview(heading: "fast", summary: nil,
                                    items: [OperationItem(id: "/x", label: "x",
                                                          detail: nil, size: nil)])
        })
        let firstLoad2 = Task { await controller2.load() }
        _ = try await wait(upTo: deadline(5)) { sequence2.current >= 1 ? true : nil }
        await controller2.load()
        await firstLoad2.value
        guard case .previewReady(let final) = controller2.phase else {
            throw CheckFailure(description: "the last load must publish: \(controller2.phase)")
        }
        try require(final.heading == "fast", "the last load wins: \(final.heading)")
    }

    /// The integer format arguments really are integers: `String(format:)`
    /// under `%d` with a String prints garbage (the review caught
    /// "1892521715 items" instead of "1382"), so the three summary templates
    /// are pinned against real values in both languages.
    private static func checkFormatArguments(resourcePath: String) throws {
        let enTable = L10n.table(language: "en", resourcePath: resourcePath)
        let ruTable = L10n.table(language: "ru", resourcePath: resourcePath)
        try require(!enTable.isEmpty && !ruTable.isEmpty, "the tables must load")
        let english = L10n(languageIdentifier: "en", table: enTable)
        let russian = L10n(languageIdentifier: "ru", table: ruTable)

        // clean.previewSummary: "%1$@ potential · %2$d items" — the count
        // crosses as Int; a String under `%d` prints garbage.
        try require(english.string("clean.previewSummary", ["4.8 GB", 1382])
                        == "4.8 GB potential · 1382 items",
                    "EN previewSummary: \(english.string("clean.previewSummary", ["4.8 GB", 1382]))")
        try require(russian.string("clean.previewSummary", ["4.8 GB", 1382])
                        == "4.8 GB потенциально · объектов: 1382",
                    "RU previewSummary: \(russian.string("clean.previewSummary", ["4.8 GB", 1382]))")

        // clean.apply.exitOnly: "%d" — the exit code crosses as an integer.
        try require(english.string("clean.apply.exitOnly", [3])
                        == "The Mole CLI exited with code 3.",
                    "EN exitOnly: \(english.string("clean.apply.exitOnly", [3]))")
        try require(russian.string("clean.apply.exitOnly", [3])
                        == "Mole CLI завершился с кодом 3.",
                    "RU exitOnly: \(russian.string("clean.apply.exitOnly", [3]))")

        // history.mole.counts: "%1$d sessions · %2$d deletions"
        try require(english.string("history.mole.counts", [3, 7])
                        == "3 sessions · 7 deletions", "EN mole counts")
        try require(russian.string("history.mole.counts", [3, 7])
                        == "сессий: 3 · удалений: 7", "RU mole counts")

        // history.record.summary: "%1$d items · %2$d applied · %3$d skipped · %4$d failed"
        try require(english.string("history.record.summary", [10, 2, 3, 1])
                        == "10 items · 2 applied · 3 skipped · 1 failed",
                    "EN record summary")
        try require(russian.string("history.record.summary", [10, 2, 3, 1])
                        == "объектов: 10 · применено: 2 · пропущено: 3 · ошибок: 1",
                    "RU record summary")
    }

    // MARK: Shared path rules

    /// The shared path rules the Apps section borrows from this model: the
    /// absolute standardized path shape and the Trash membership. The Clean
    /// section itself applies through the CLI and checks nothing per item
    /// anymore — the protected roots, the whitelist coverage and the
    /// preview-time snapshot are the Apps model's own now.
    @MainActor
    private static func checkSafetyRules() throws {
        let fixture = try Fixture(name: "safety")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let homePath = home.path

        // Path shape.
        try require(CleanModel.standardizedApplyPath("relative/x") == nil)
        try require(CleanModel.standardizedApplyPath("") == nil)
        try require(CleanModel.standardizedApplyPath("   ") == nil)
        try require(CleanModel.standardizedApplyPath("/a/./b") == "/a/b")
        try require(CleanModel.standardizedApplyPath("/a/b/../c") == "/a/c")
        try require(CleanModel.standardizedApplyPath("/a//b/") == "/a/b")
        try require(CleanModel.standardizedApplyPath("/Users/x/My  Cache") == "/Users/x/My  Cache",
                    "inner spaces survive")

        // The Trash and everything inside it.
        try require(CleanModel.isInTrash(homePath + "/.Trash", home: homePath))
        try require(CleanModel.isInTrash(homePath + "/.Trash/x", home: homePath))
        try require(!CleanModel.isInTrash(homePath + "/Desktop/x", home: homePath))
    }

    // MARK: Apply

    /// The release gate, end to end: with the gate closed (no
    /// `MOLE_GUI_CLEAN_APPLY` token in this process) the model refuses the
    /// confirmed apply — the localized reason reaches the failure phase and
    /// the history, and the stub `mo` never runs (its marker stays absent).
    @MainActor
    private static func checkApplyGate(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-gate")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let marker = fixture.directory.appendingPathComponent("marker")
        let script = try fixture.script(named: "mo-gated", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(caches)  # 4KB
            MOLE_LIST
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf '=====\\nCleanup complete\\n=====\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        // The check build carries `destructive-clean`, so the gate is open
        // by default; the kill switch closes it for this check.
        setenv("MOLE_GUI_CLEAN_APPLY", "0", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        // The gate reports unavailable, and the interface explains the
        // disabled Apply button with the gate note.
        try require(!cleanApplyAvailable(), "the kill switch closes the gate")
        try require(!model.applyAvailable, "the model mirrors the gate")
        let gateNote = try require(englishTable["clean.apply.gateNote"],
                                   "the EN table covers the key")
        try require(model.applyGateNote(english) == gateNote,
                    "the gate note explains the disabled button")

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let message = try await wait(upTo: deadline(10)) { () -> String? in
            if case .failed(let message) = controller.phase { return message }
            return nil
        }
        let reason = try require(englishTable["clean.apply.disabled"],
                                 "the EN table covers the key")
        try require(message == reason,
                    "the refusal is the localized gate reason: \(message)")
        try require(!FileManager.default.fileExists(atPath: marker.path),
                    "the gated apply never invokes the CLI")

        // The run that never reached the CLI records zeroes and failed,
        // carrying the refusal as its message.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "failed" }
        }
        try require(record.section == "clean")
        try require(record.itemCount == 0 && record.totalBytes == 0,
                    "a gated run records zeroes")
        try require(record.message == reason,
                    "the record carries the refusal: \(String(describing: record.message))")
    }

    /// The report mapping on `CleanApplyData` fixtures: the «Removed: …»
    /// line becomes the applied entry (a singular count keeps its own word),
    /// the CLI's scope/system-section lines become skips, a failed run
    /// carries its stderr — or, when a pty session merged the streams and
    /// stderr is empty, its stdout tail — or its exit code when both are
    /// empty, and a complete run without a «Removed:» line falls back to
    /// the CLI's own completion heading (the report quotes the CLI).
    private static func checkApplyReportMapping(resourcePath: String) throws {
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)

        // A complete run: the applied entry is the CLI's own summary line.
        let complete = CleanApplyData(
            status: .complete,
            removedLabel: "1.2GB",
            removedBytes: 1_200_000_000,
            itemCount: 42,
            admin: false,
            summary: "Free space: 234.12GB (+1.2GB)",
            stdoutText: "=====\nCleanup complete\n"
                + "Removed: 1.2GB · 42 items\n"
                + "Free space: 234.12GB (+1.2GB)\n=====",
            stderrText: "",
            exitCode: 0)
        let entries = CleanModel.applyReportEntries(complete, l10n: english)
        try require(entries.applied == ["Removed: 1.2GB · 42 items"],
                    "the applied entry is the CLI summary: \(entries.applied)")
        try require(entries.skipped.isEmpty && entries.failures.isEmpty)

        // A singular count keeps its own word.
        let singular = CleanApplyData(status: .complete, removedLabel: "4KB",
                                      removedBytes: 4_000, itemCount: 1, admin: false,
                                      summary: nil, stdoutText: "", stderrText: "",
                                      exitCode: 0)
        try require(CleanModel.applyReportEntries(singular, l10n: english).applied
                        == ["Removed: 4KB · 1 item"],
                    "the singular count keeps its word")

        // The scope lines of a run become skips; a run without them has none.
        let scoped = CleanApplyData(
            status: .cancelled, removedLabel: nil, removedBytes: nil, itemCount: 0,
            admin: false, summary: nil,
            stdoutText: "System-level cleanup skipped, requires sudo\n"
                + "=====\nCleanup cancelled\n=====",
            stderrText: "", exitCode: 0)
        let cancelled = CleanModel.applyReportEntries(scoped, l10n: english)
        try require(cancelled.skipped == ["System-level cleanup skipped, requires sudo"],
                    "the system-section line is a skip: \(cancelled.skipped)")
        try require(cancelled.applied.isEmpty,
                    "a cancelled run without a «Removed:» line applied nothing")
        let enabled = CleanApplyData(
            status: .complete, removedLabel: "4KB", removedBytes: 4_000, itemCount: 1,
            admin: true, summary: nil,
            stdoutText: "System-level cleanup enabled, sudo session active\n"
                + "Cleanup complete\nRemoved: 4KB · 1 item\n",
            stderrText: "", exitCode: 0)
        try require(CleanModel.applyScopeLines(enabled).isEmpty,
                    "the enabled line is the admin confirmation, not a skip")

        // A failed run carries its stderr; an empty stderr carries the exit.
        let failed = CleanApplyData(status: .failed, removedLabel: nil, removedBytes: nil,
                                    itemCount: 0, admin: false, summary: nil,
                                    stdoutText: "refuse_cleanup_without_write_access\n",
                                    stderrText: "refuse_cleanup_without_write_access\n",
                                    exitCode: 1)
        let failedEntries = CleanModel.applyReportEntries(failed, l10n: english)
        try require(failedEntries.failures["mo clean"] == "refuse_cleanup_without_write_access",
                    "the failure carries the CLI's stderr: \(failedEntries.failures)")
        let silent = CleanApplyData(status: .failed, removedLabel: nil, removedBytes: nil,
                                    itemCount: 0, admin: false, summary: nil,
                                    stdoutText: "", stderrText: "", exitCode: 3)
        let exitReason = try require(englishTable["clean.apply.exitOnly"],
                                     "the EN table covers the key")
        try require(CleanModel.applyReportEntries(silent, l10n: english).failures["mo clean"]
                        == String(format: exitReason, 3),
                    "an empty stderr and stdout carry the exit code")

        // The stdout tail rule: the last meaningful line after the final
        // divider, blanks and dividers skipped; nothing when the tail is
        // empty. A pty session merges stdout and stderr, so an admin
        // apply's refusal arrives with an empty stderr and quotes its last
        // line instead of the bare exit code.
        let divided = CleanApplyData(status: .failed, removedLabel: nil, removedBytes: nil,
                                     itemCount: 0, admin: true, summary: nil,
                                     stdoutText: "noise\n=====\nmo: a password is required\n",
                                     stderrText: "", exitCode: 1)
        try require(CleanModel.lastStdoutLine(divided) == "mo: a password is required",
                    "the tail after the divider is the failure")
        let trailingDividers = CleanApplyData(status: .failed, removedLabel: nil,
                                              removedBytes: nil, itemCount: 0, admin: true,
                                              summary: nil, stdoutText: "=====\n=====\n",
                                              stderrText: "", exitCode: 1)
        try require(CleanModel.lastStdoutLine(trailingDividers) == nil,
                    "a divider-only tail carries nothing")
        let ptyFailed = CleanApplyData(status: .failed, removedLabel: nil, removedBytes: nil,
                                       itemCount: 0, admin: true, summary: nil,
                                       stdoutText: "sudo: a password is required\n",
                                       stderrText: "", exitCode: 1)
        try require(CleanModel.applyFailureDetail(ptyFailed, l10n: english)
                        == "sudo: a password is required",
                    "the merged stdout feeds the failure")

        // A complete run without a «Removed:» line falls back to the CLI's
        // own completion heading — the report quotes the CLI verbatim, so
        // the fallback is the CLI's wording too, never a localized mix; a
        // nil removed label carries no summary.
        let bare = CleanApplyData(status: .complete, removedLabel: nil, removedBytes: nil,
                                  itemCount: 0, admin: true, summary: nil,
                                  stdoutText: "Cleanup complete\n", stderrText: "",
                                  exitCode: 0)
        try require(CleanModel.applyReportEntries(bare, l10n: english).applied == ["Cleanup complete"],
                    "the completion fallback is the CLI heading")
        try require(CleanModel.removedSummary(bare) == nil)

        // A cancelled run without the summary block reports what the CLI
        // already removed — its own per-section result rows, verbatim.
        let cancelledPartial = CleanApplyData(
            status: .cancelled, removedLabel: nil, removedBytes: nil,
            itemCount: 0, admin: true, summary: nil,
            stdoutText: "  ✓ User essentials · 12 items, 2MB\n  ✓ App caches · 4KB\n"
                + "=====\nCleanup cancelled\n=====\n",
            stderrText: "", exitCode: 0)
        let cancelledEntries = CleanModel.applyReportEntries(cancelledPartial, l10n: english)
        try require(cancelledEntries.applied == ["✓ User essentials · 12 items, 2MB",
                                                 "✓ App caches · 4KB"],
                    "the partial rows are quoted: \(cancelledEntries.applied)")
    }

    /// The confirmed apply, end to end on a stub `mo` with the gate opened
    /// by the env token: the stub — not the real Mole — runs (the marker and
    /// the argv prove it), the report carries the CLI's summary and its
    /// scope skip, the run is recorded with the CLI's own numbers and facts,
    /// and the preview token is spent — a second apply needs a fresh
    /// preview.
    @MainActor
    private static func checkApplyStub(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-stub")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let marker = fixture.directory.appendingPathComponent("marker")
        let argvFile = fixture.directory.appendingPathComponent("argv")
        let script = try fixture.script(named: "mo-apply-stub", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(caches)  # 4KB
            MOLE_LIST
                printf 'System caches need sudo, run sudo -v && mo clean --dry-run for full preview\\n'
                printf 'Dry run complete\\n'
            else
                printf '%s\\n' "$@" > "\(argvFile.path)"
                printf invoked > "\(marker.path)"
                printf 'System-level cleanup skipped, requires sudo\\n'
                printf '=====\\nCleanup complete\\n'
                printf 'Removed: 1.2GB · 42 items\\n'
                printf 'Free space: 234.12GB (+1.2GB)\\n'
                printf '=====\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        try require(model.preview?.systemPreviewIncluded == false,
                    "the stub reported «need sudo»")
        try require(model.previewToken != nil, "the fresh preview token is held")
        try require(!FileManager.default.fileExists(atPath: marker.path),
                    "the preview is a dry run; the stub apply did not run")

        // Open the gate with the documented env token: the stub sits on a
        // non-Homebrew path, so the second token is not needed.
        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }
        try require(cleanApplyAvailable(), "the gate opens with the token")
        try require(model.applyAvailable, "the model mirrors the open gate")

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            switch controller.phase {
            case .completed(let report), .cancelled(let report),
                 .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        guard case .completed = controller.phase else {
            throw CheckFailure(description:
                "a complete report completes the run: \(controller.phase)")
        }
        try require(report.applied == ["Removed: 1.2GB · 42 items"],
                    "applied: \(report.applied)")
        try require(report.skipped == ["System-level cleanup skipped, requires sudo"],
                    "the scope skip: \(report.skipped)")
        try require(report.failures.isEmpty, "failures: \(report.failures)")

        // The stub — not the real Mole — ran, and the apply passes no
        // --dry-run.
        try require(FileManager.default.fileExists(atPath: marker.path),
                    "the stub ran")
        try require(try String(contentsOf: argvFile, encoding: .utf8) == "clean\n",
                    "the apply argv carries no --dry-run")

        // The preview token is spent: the Apply button goes stale until a
        // fresh preview.
        try require(model.previewToken == nil, "the token was spent")
        let staleNote = try require(englishTable["clean.apply.stalePreview"],
                                    "the EN table covers the key")
        try require(model.applyGateNote(english) == staleNote,
                    "the spent token disables the Apply button with the stale note")

        // The run is recorded with the CLI's own numbers and facts.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "applied" }
        }
        try require(record.section == "clean", "recorded section: \(record.section)")
        try require(record.itemCount == 42, "the CLI's item count: \(record.itemCount)")
        try require(record.totalBytes == 1_200_000_000,
                    "the removed bytes: \(record.totalBytes)")
        try require(record.appliedCount == 1 && record.skippedCount == 1
                        && record.failedCount == 0,
                    "recorded counts: \(record.appliedCount)/\(record.skippedCount)/\(record.failedCount)")
        let details = Set(record.details)
        try require(details.contains("status: complete"),
                    "the status travels: \(record.details)")
        try require(details.contains("admin: false"),
                    "the scope travels: \(record.details)")
        try require(details.contains("exit: 0"),
                    "the exit code travels: \(record.details)")
        try require(details.contains("summary: Free space: 234.12GB (+1.2GB)"),
                    "the free-space summary travels: \(record.details)")
        try require(details.contains("applied: Removed: 1.2GB · 42 items"),
                    "the report travels: \(record.details)")
        try require(details.contains("skipped: System-level cleanup skipped, requires sudo"),
                    "the scope skip travels: \(record.details)")
    }

    /// The apply carries the selection: the unticked path reaches the CLI
    /// through the per-run whitelist block (the capture during the run
    /// proves it), the shielded path is protected by the file itself and
    /// never duplicates into the exclusions, and after the run the
    /// selection is reset while the permanent protection stays.
    @MainActor
    private static func checkApplyExclusions(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-exclusions")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let mole = home.appendingPathComponent(".config/mole", isDirectory: true)
        try FileManager.default.createDirectory(at: mole, withIntermediateDirectories: true)
        let whitelistFile = mole.appendingPathComponent("whitelist")
        let original = "# header\nFINDER_METADATA\n"
        try original.write(to: whitelistFile, atomically: true, encoding: .utf8)
        let unticked = home.appendingPathComponent("Library/Caches/example").path
        let shielded = home.appendingPathComponent("Library/Caches/other").path
        let marker = fixture.directory.appendingPathComponent("marker")
        let capture = fixture.directory.appendingPathComponent("whitelist-during-apply")
        let script = try fixture.script(named: "mo-exclusions", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(unticked)  # 4KB
            \(shielded)  # 127KB
            MOLE_LIST
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                cp "$HOME/.config/mole/whitelist" "\(capture.path)" 2>/dev/null || true
                printf '=====\\nCleanup complete\\n'
                printf 'Removed: 131KB · 2 items\\n'
                printf '=====\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        // The selection: one item unticked, the other shielded.
        model.toggle(path: unticked)
        model.protect(path: shielded)
        try require(model.applyExclusions == [unticked],
                    "the shielded path never duplicates into the exclusions: "
                        + "\(model.applyExclusions)")

        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            if case .completed(let report) = controller.phase { return report }
            return nil
        }
        try require(report.applied == ["Removed: 131KB · 2 items"],
                    "applied: \(report.applied)")

        // The stub — not the real Mole — ran, and during it the whitelist
        // file held the untouched bytes from the run's start (the original
        // plus the shield's own line) with the marked block carrying the
        // unticked path appended.
        try require(FileManager.default.fileExists(atPath: marker.path),
                    "the stub ran")
        let during = try String(contentsOf: capture, encoding: .utf8)
        let openMarker = "# >>> mole-gui exclusions"
        let closeMarker = "# <<< mole-gui exclusions"
        guard let openStart = during.range(of: openMarker),
              let closeStart = during.range(of: closeMarker,
                                             range: openStart.upperBound..<during.endIndex)
        else {
            throw CheckFailure(description: "the block is there: \(during)")
        }
        try require(during.hasPrefix(original),
                    "the original bytes keep their place: \(during)")
        let block = during[openStart.upperBound..<closeStart.lowerBound]
        try require(block.contains(unticked),
                    "the unticked path is a block row: \(during)")
        try require(!block.contains(shielded),
                    "the shielded path stays a file line of its own: \(during)")
        try require(during.contains(shielded),
                    "the shield's pattern was written before the run: \(during)")

        // After the run: the selection is reset, the block is restored away,
        // and the permanent protection (the shield's pattern) stays.
        try require(model.deselectedPaths.isEmpty,
                    "the selection is reset: \(model.deselectedPaths)")
        let after = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(!after.contains(openMarker),
                    "the block is gone: \(after)")
        try require(after.hasPrefix(original) && after.contains(shielded),
                    "the file is the run-start bytes, protection included: \(after)")
    }

    /// A cancelled run: the CLI reports «Cleanup cancelled» (its own ESC or
    /// the GUI's cancellation) — the run records as cancelled with whatever
    /// the CLI already removed, the report carries the scope skip, and the
    /// history keeps the CLI's numbers.
    @MainActor
    private static func checkApplyCancelledStub(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-cancelled")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let marker = fixture.directory.appendingPathComponent("marker")
        let script = try fixture.script(named: "mo-cancelled", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(caches)  # 4KB
            MOLE_LIST
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf 'System-level cleanup skipped, requires sudo\\n'
                printf 'Removed: 4KB · 2 items\\n'
                printf '=====\\nCleanup cancelled\\n=====\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: [:]))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            if case .cancelled(let report) = controller.phase { return report }
            return nil
        }
        try require(report.cancelled, "the report is cancelled")
        try require(report.applied == ["Removed: 4KB · 2 items"],
                    "what the CLI removed stays in the report: \(report.applied)")
        try require(report.skipped == ["System-level cleanup skipped, requires sudo"],
                    "the scope skip: \(report.skipped)")
        try require(FileManager.default.fileExists(atPath: marker.path),
                    "the stub ran")

        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "cancelled" }
        }
        try require(record.section == "clean", "recorded section: \(record.section)")
        try require(record.itemCount == 2, "the CLI's item count: \(record.itemCount)")
        try require(record.totalBytes == 4_000, "the removed bytes: \(record.totalBytes)")
        try require(record.appliedCount == 1 && record.skippedCount == 1
                        && record.failedCount == 0,
                    "recorded counts: \(record.appliedCount)/\(record.skippedCount)/\(record.failedCount)")
        let details = Set(record.details)
        try require(details.contains("status: cancelled"),
                    "the status travels: \(record.details)")
        try require(details.contains("exit: 0"),
                    "the exit code travels: \(record.details)")
    }

    /// A stale target list blocks the apply end to end even with the gate
    /// open: the scanner issued no token for it, the model's gate note
    /// explains the refusal, the confirmed apply fails with the localized
    /// stale-list reason and the stub never runs (its marker stays absent).
    @MainActor
    private static func checkApplyStaleListGate(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-stale-list")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let marker = fixture.directory.appendingPathComponent("marker")
        // The dry run never produces the list: the preview is stale.
        let script = try fixture.script(named: "mo-stale-list", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf '=====\\nCleanup complete\\n=====\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        try require(model.preview?.listFresh == false, "the list is stale")
        try require(model.previewToken == nil, "a stale scan carries no token")

        // The gate is open, but the stale list is what stands in the way.
        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }
        let staleNote = try require(englishTable["clean.apply.staleList"],
                                    "the EN table covers the key")
        try require(model.applyGateNote(english) == staleNote,
                    "the stale-list note explains the disabled button")

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let message = try await wait(upTo: deadline(10)) { () -> String? in
            if case .failed(let message) = controller.phase { return message }
            return nil
        }
        try require(message == staleNote,
                    "the refusal is the localized stale-list reason: \(message)")
        try require(!FileManager.default.fileExists(atPath: marker.path),
                    "the stale list never spawns the CLI")

        // The refusal records as a failed run with zeroes and the reason.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "failed" }
        }
        try require(record.section == "clean")
        try require(record.itemCount == 0 && record.totalBytes == 0,
                    "a stale-list run records zeroes")
        try require(record.message == staleNote,
                    "the record carries the refusal: \(String(describing: record.message))")
    }

    /// An interrupted run: the CLI reports «Cleanup interrupted» (a signal
    /// ended it) — the run records as partial with the CLI's own numbers,
    /// the report keeps what was already removed, and the phase message is
    /// the localized interruption notice.
    @MainActor
    private static func checkApplyInterruptedStub(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-interrupted")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let marker = fixture.directory.appendingPathComponent("marker")
        let script = try fixture.script(named: "mo-interrupted", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(caches)  # 4KB
            MOLE_LIST
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf 'System-level cleanup skipped, requires sudo\\n'
                printf 'Removed: 4KB · 2 items\\n'
                printf '=====\\nCleanup interrupted\\n=====\\n'
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            if case .failedAfterChanges(let report, _) = controller.phase { return report }
            return nil
        }
        try require(report.applied == ["Removed: 4KB · 2 items"],
                    "what the CLI removed stays in the report: \(report.applied)")
        try require(report.skipped == ["System-level cleanup skipped, requires sudo"],
                    "the scope skip: \(report.skipped)")
        try require(FileManager.default.fileExists(atPath: marker.path),
                    "the stub ran")

        // The phase message is the localized interruption notice.
        guard case .failedAfterChanges(_, let message) = controller.phase else {
            throw CheckFailure(description: "the interrupted run failed after changes")
        }
        let interruption = try require(englishTable["clean.apply.interrupted"],
                                       "the EN table covers the key")
        try require(message == interruption,
                    "the message is the interruption notice: \(message)")

        // The history keeps the CLI's numbers as a partial run.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "partial" }
        }
        try require(record.section == "clean", "recorded section: \(record.section)")
        try require(record.itemCount == 2, "the CLI's item count: \(record.itemCount)")
        try require(record.totalBytes == 4_000, "the removed bytes: \(record.totalBytes)")
        try require(record.appliedCount == 1 && record.skippedCount == 1
                        && record.failedCount == 0,
                    "recorded counts: \(record.appliedCount)/\(record.skippedCount)/\(record.failedCount)")
        let details = Set(record.details)
        try require(details.contains("status: interrupted"),
                    "the status travels: \(record.details)")
        try require(details.contains("applied: Removed: 4KB · 2 items"),
                    "the report travels: \(record.details)")
    }

    /// A failed run: the CLI exits 1 with its own stderr — the run records
    /// as failed with zeroes (nothing was removed), and the report and the
    /// phase message carry the CLI's stderr, not the bare exit code.
    @MainActor
    private static func checkApplyFailedStub(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-failed")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let marker = fixture.directory.appendingPathComponent("marker")
        let script = try fixture.script(named: "mo-failed", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(caches)  # 4KB
            MOLE_LIST
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                printf 'mo: clean failed badly\\n' >&2
                exit 1
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: [:]))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        let message = try await wait(upTo: deadline(10)) { () -> String? in
            switch controller.phase {
            case .failed(let message), .failedAfterChanges(_, let message):
                return message
            default:
                return nil
            }
        }
        try require(message == "mo: clean failed badly",
                    "the message carries the CLI's stderr: \(String(describing: message))")
        try require(FileManager.default.fileExists(atPath: marker.path),
                    "the stub ran")

        // The recorded failure keeps a report with the failure entry.
        guard case .failedAfterChanges(let report, _) = controller.phase else {
            throw CheckFailure(description:
                "the recorded failure keeps a report: \(controller.phase)")
        }
        try require(report.failures["mo clean"] == "mo: clean failed badly",
                    "the report carries the stderr: \(report.failures)")

        // The history: failed, zeroes (nothing removed), the stderr as the
        // message, the CLI's facts in the details.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "failed" }
        }
        try require(record.section == "clean", "recorded section: \(record.section)")
        try require(record.itemCount == 0 && record.totalBytes == 0,
                    "a failed run records zeroes")
        try require(record.message == "mo: clean failed badly",
                    "the record carries the stderr: \(String(describing: record.message))")
        let details = Set(record.details)
        try require(details.contains("status: failed"),
                    "the status travels: \(record.details)")
        try require(details.contains("exit: 1"),
                    "the exit code travels: \(record.details)")
        try require(details.contains("failed: mo clean: mo: clean failed badly"),
                    "the failure travels: \(record.details)")
    }

    /// The apply's scope wiring: the privileged (pty sudo) session exactly
    /// when the preview included the system section — a pure decision on
    /// both values and on the missing preview.
    private static func checkApplyScopeSelection() throws {
        func preview(included: Bool) -> CleanPreviewData {
            CleanPreviewData(categories: [], totalBytes: 0, itemCount: 0,
                             listFresh: true, summary: nil, stdoutText: "",
                             whitelist: [], previewToken: "t",
                             systemPreviewIncluded: included)
        }
        try require(CleanModel.applyRunsAdmin(for: preview(included: true)),
                    "the system preview applies at the admin scope")
        try require(!CleanModel.applyRunsAdmin(for: preview(included: false)),
                    "the ordinary preview applies at the user scope")
        try require(!CleanModel.applyRunsAdmin(for: nil),
                    "a missing preview applies at the user scope")
    }

    /// Exiting the app mid-apply: the termination record — the same call the
    /// `willTerminate` observer makes synchronously before the cancellation
    /// kills the CLI — lands the partial run in the history with the
    /// confirmed preview counts instead of a silent hole. A run that never
    /// reached the CLI records nothing.
    @MainActor
    private static func checkApplyTerminationRecord(resourcePath: String) async throws {
        let fixture = try Fixture(name: "apply-terminate")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let caches = home.appendingPathComponent("Library/Caches/example").path
        let marker = fixture.directory.appendingPathComponent("marker")
        // The stub apply starts (the marker proves it) and then sleeps: the
        // run is still in flight when the termination record happens.
        let script = try fixture.script(named: "mo-terminate", body: """
            if [ "$1" = "clean" ] && [ "$2" = "--dry-run" ]; then
                mkdir -p "$HOME/.config/mole"
                cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === C ===
            \(caches)  # 4KB
            MOLE_LIST
                printf 'Dry run complete\\n'
            else
                printf invoked > "\(marker.path)"
                /bin/sleep 20
            fi
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready, "scan state: \(model.scanState)")

        setenv("MOLE_GUI_CLEAN_APPLY", "1", 1)
        defer { unsetenv("MOLE_GUI_CLEAN_APPLY") }

        let controller = model.controller
        controller.requestConfirmation()
        controller.applyConfirmed()
        // The CLI really started, so the termination record applies.
        _ = try await wait(upTo: deadline(10)) {
            FileManager.default.fileExists(atPath: marker.path) ? true : nil
        }
        model.recordTerminatedApply()
        history.refresh()
        let record = try require(history.records.first { $0.status == "cancelled" },
                                 "the terminated run is recorded")
        try require(record.section == "clean")
        try require(record.itemCount == 1 && record.totalBytes == 4_000,
                    "the confirmed preview counts: \(record.itemCount)/\(record.totalBytes)")
        let interruption = try require(englishTable["clean.apply.interrupted"],
                                       "the EN table covers the key")
        try require(record.message == interruption,
                    "the record carries the interruption: \(String(describing: record.message))")
        let details = Set(record.details)
        try require(details.contains("status: interrupted"),
                    "the status travels: \(record.details)")

        // A model whose CLI never started records nothing.
        let idle = CleanModel(history: history)
        idle.setLocalization(english)
        await idle.load(executableOverride: script, homeOverride: home.path)
        idle.recordTerminatedApply()
        history.refresh()
        try require(history.records.filter { $0.status == "cancelled" }.count == 1,
                    "a run that never started records nothing")
        controller.cancel()
    }

    // MARK: History

    /// The local store: record, read (newest first), limit, clear, and a soft
    /// failure when the path is not a database.
    @MainActor
    private static func checkHistoryStore() throws {
        let fixture = try Fixture(name: "history")
        defer { fixture.cleanup() }
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        try require(history.storeFailure == nil,
                    "the store must open: \(String(describing: history.storeFailure))")

        history.record(section: "clean", status: "preview",
                       startedAt: "2026-12-22T10:00:00Z",
                       finishedAt: "2026-12-22T10:00:01Z",
                       itemCount: 3, totalBytes: 127_000,
                       appliedCount: 0, skippedCount: 0, failedCount: 0,
                       message: "# Potential cleanup: 127KB",
                       details: ["/a", "/b", "/c"])
        history.record(section: "clean", status: "applied",
                       startedAt: "2026-12-22T11:00:00Z",
                       finishedAt: "2026-12-22T11:00:05Z",
                       itemCount: 2, totalBytes: 8_000,
                       appliedCount: 2, skippedCount: 0, failedCount: 0,
                       message: nil,
                       details: ["applied: a", "applied: b"])
        history.refresh()
        try require(history.records.count == 2, "both records load")
        try require(history.records.first?.status == "applied", "newest first")
        let preview = try require(history.records.last { $0.status == "preview" },
                                  "the preview record")
        try require(preview.itemCount == 3 && preview.totalBytes == 127_000)
        try require(preview.details == ["/a", "/b", "/c"], "details round-trip")
        try require(preview.message == "# Potential cleanup: 127KB")

        // The Rust store honours the limit.
        let store = try HistoryStore(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        try require(store.recent(limit: 1).count == 1)
        try require(store.recent(limit: 0).isEmpty)

        // Clear keeps the store working.
        history.clear()
        history.refresh()
        try require(history.records.isEmpty)
        history.record(section: "clean", status: "failed",
                       startedAt: "2026-12-22T12:00:00Z",
                       finishedAt: nil,
                       itemCount: 0, totalBytes: 0,
                       appliedCount: 0, skippedCount: 0, failedCount: 0,
                       message: "boom", details: [])
        history.refresh()
        try require(history.records.count == 1 && history.records[0].status == "failed")

        // A path that is not a database surfaces a soft failure and never
        // crashes the interface.
        let plain = fixture.directory.appendingPathComponent("plain.txt")
        try "not sqlite".write(to: plain, atomically: true, encoding: .utf8)
        let broken = HistoryModel(path: plain.path)
        try require(broken.storeFailure != nil, "a non-database path must fail softly")
        broken.refresh()
        broken.record(section: "clean", status: "preview",
                      startedAt: "2026-12-22T13:00:00Z", finishedAt: nil,
                      itemCount: 0, totalBytes: 0,
                      appliedCount: 0, skippedCount: 0, failedCount: 0,
                      message: nil, details: [])
        try require(broken.records.isEmpty)
    }

    // MARK: Mole history

    /// The export parse: counters and log paths from the packaged fixture,
    /// graceful degradation on unknown shapes, known-field lines versus
    /// compact JSON, and the typed failure of a non-zero exit.
    @MainActor
    private static func checkMoleHistoryParsing(resourcePath: String) async throws {
        let fixtureText = try String(
            contentsOfFile: fixturesDirectory(resourcePath: resourcePath)
                + "/history-empty.json",
            encoding: .utf8)
        let empty = HistoryModel.parseMoleHistory(fixtureText)
        try require(empty.sessionCount == 0 && empty.deletionCount == 0)
        try require(empty.logPaths["operations"] != nil && empty.logPaths["deletions"] != nil)
        try require(empty.limit == 5)

        let junk = HistoryModel.parseMoleHistory("not json at all")
        try require(junk.sessionCount == 0 && junk.deletionCount == 0)
        try require(junk.sessionEntries.isEmpty && junk.deletionEntries.isEmpty)
        try require(junk.rawText == "not json at all")
        try require(HistoryModel.parseMoleHistory("[1,2,3]").sessionCount == 0,
                    "a non-object top level degrades")

        let mixed = HistoryModel.parseMoleHistory("""
            {"logs":{},"limit":20,
             "sessions":[{"timestamp":"2026-12-21T10:00:00Z","action":"clean","path":"/Users/x/Caches"}],
             "deletions":[{"surprise":{"a":1}},"plain string",42]}
            """)
        try require(mixed.sessionCount == 1 && mixed.deletionCount == 3)
        let session = try require(mixed.sessionEntries.first, "the session line")
        try require(session.text.contains("2026-12-21T10:00:00Z"),
                    "known fields become a line: \(session.text)")
        try require(session.text.contains("/Users/x/Caches"))
        try require(session.text.contains("clean"))
        let firstDeletion = try require(mixed.deletionEntries.first, "the deletion lines")
        try require(firstDeletion.text.contains("surprise"),
                    "an unknown record shows compact JSON: \(firstDeletion.text)")
        try require(mixed.deletionEntries[1].text.contains("plain string"))
        try require(mixed.deletionEntries[2].text.contains("42"))

        // The live export through a stub: ANSI stripped on success, typed
        // failure on a non-zero exit.
        let fixture = try Fixture(name: "mole-history")
        defer { fixture.cleanup() }
        let okScript = try fixture.script(named: "mo-hist-ok", body: """
            [ "$1" = "history" ] && [ "$2" = "--json" ] && [ "$3" = "--limit" ] && [ "$4" = "20" ] || exit 2
            printf '\\033[32m{"logs":{},"limit":20,"sessions":[{"timestamp":"t","path":"/p"}],"deletions":[]}\\033[0m\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("h.sqlite3").path)
        await history.refreshMoleHistory(executable: okScript)
        try require(history.moleFailure == nil, "the export must parse")
        let report = try require(history.moleReport, "the parsed report")
        try require(report.sessionCount == 1)
        try require(report.sessionEntries.first?.text.contains("t") == true)

        let failScript = try fixture.script(named: "mo-hist-fail",
                                            body: "printf 'no history\\n' >&2\nexit 1")
        await history.refreshMoleHistory(executable: failScript)
        try require(history.moleReport == nil)
        try require(history.moleFailure != nil, "a failed export is a soft failure")
    }

    // MARK: Live (opt-in)

    /// One real `mo clean --dry-run` through the scanner: read-only, the
    /// stdout text arrives, and nothing is applied.
    private static func checkLiveDryRun() async throws {
        guard let executable = MoleCLI.detectExecutable() else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let result = try await CleanScanner().scan(executable: executable, home: home)
        try require(!result.stdoutText.isEmpty, "the live dry run must print something")
        print("live: dry run captured (\(result.stdoutText.count) chars, "
            + "list fresh: \(result.listFresh), \(result.itemCount) items)")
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
            "clean.heading", "clean.idle", "clean.rescan", "clean.cancelled",
            "clean.previewAgain", "clean.previewSummary", "clean.staleList",
            "clean.empty", "clean.scopeAdmin", "clean.scopeUser",
            "clean.systemPreviewNote",
            "clean.protect", "clean.unprotect",
            "clean.checkboxHint", "clean.statusProtected", "clean.statusExcluded",
            "clean.excludedSummary", "clean.excludedNoRescan",
            "clean.exclusions", "clean.exclusionsEmpty",
            "clean.exclusionsPlaceholder", "clean.exclusionsBrowse",
            "clean.exclusionsAdd", "clean.exclusionsInvalid",
            "clean.exclusionsDuplicate", "clean.builtinPattern",
            "clean.cliOutput", "clean.confirmNote", "clean.confirmExcluded",
            "clean.apply.gateNote", "clean.apply.disabled",
            "clean.apply.stalePreview", "clean.apply.staleList",
            "clean.apply.interrupted", "clean.apply.incomplete",
            "clean.apply.exitOnly",
            "clean.error.unavailable", "clean.error.timedOut", "clean.error.failed",
            "clean.error.launch", "clean.error.generic",
            "history.local", "history.refresh", "history.clearLocal",
            "history.clearConfirm", "history.record.summary", "history.record.size",
            "history.details", "history.section.clean", "history.status.preview",
            "history.status.applied", "history.status.cancelled",
            "history.status.failed", "history.status.partial", "history.mole",
            "history.moleLoading", "history.mole.empty", "history.mole.counts",
            "history.mole.logOperations", "history.mole.logDeletions",
            "history.storeError", "history.moleError",
        ]
        for key in required {
            try require(english[key] != nil && russian[key] != nil, "Missing key \(key)")
        }

        // The keys the interface formats really take arguments.
        for key in ["clean.previewSummary", "history.record.summary",
                    "history.mole.counts", "clean.error.failed", "clean.error.launch",
                    "clean.apply.exitOnly", "clean.exclusionsInvalid",
                    "clean.excludedSummary",
                    "history.storeError", "history.moleError",
                    "history.record.size"] {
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
    /// argument (`<repo>/MoleGUI/Resources`), following AnalyzeCheck.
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
        throw CheckFailure(description: "Timed out waiting for the clean check")
    }
}

/// A scratch directory with `mo` stand-in scripts and isolated homes,
/// following the AnalyzeCheck fixture pattern.
/// Collects the live progress samples of an apply (the uniffi callback is
/// called from the scanner's thread).
private final class ProgressProbe: CleanApplyProgress, @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [(done: UInt32, total: UInt32, label: String)] = []

    func progress(done: UInt32, total: UInt32, label: String) {
        lock.lock()
        samples.append((done, total, label))
        lock.unlock()
    }

    var recorded: [(done: UInt32, total: UInt32, label: String)] {
        lock.lock()
        defer { lock.unlock() }
        return samples
    }
}

private struct Fixture {
    let directory: URL

    init(name: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-clean-\(name)-\(UUID())")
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

/// Lock-guarded call counter for the overlapping-load checks: the test needs
/// to know the first load's preview handler has started before it launches
/// the second, so the call order is deterministic.
private final class LoadSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}