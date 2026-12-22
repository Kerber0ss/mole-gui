import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the Clean stage without the real Mole CLI: the scanner against
/// stubbed `mo` scripts with an isolated home (fresh, stale and missing target
/// lists, non-zero exit, cancellation reaping the child), the clean model
/// (grouping, totals, the flat preview, protect/unprotect against a real
/// whitelist file, the apply-time safety rules, a real Trash move of temp
/// files only), the local SQLite history, Mole's own history parse, the
/// overlapping-load guards of the shared workflow, the integer format
/// arguments of the summary templates and the localization tables.
///
/// Nothing here empties a real cache: the only Trash moves are the check's own
/// uniquely named temp files, removed from the Trash afterwards by exact path.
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
        print("Clean check passed: scanner stubs (fresh, stale, missing, exit, cancel), "
            + "model grouping and flat preview, protect/unprotect, overlapping loads, "
            + "safety rules, real Trash move, history store, Mole history parse, "
            + "format arguments, localization"
            + "\(live ? ", live dry run" : "").")
    }

    @MainActor
    private static func runAllChecks(resourcePath: String, live: Bool) async throws {
        try await labeled("scanner fresh list") { try await checkScannerFreshList() }
        try await labeled("scanner stale list") { try await checkScannerStaleList() }
        try await labeled("scanner missing list") { try await checkScannerMissingList() }
        try await labeled("scanner non-zero exit") { try await checkScannerNonZeroExit() }
        try await labeled("scanner cancel reaps child") { try await checkScannerCancel() }
        try await labeled("model grouping and flat preview") {
            try await checkModelGrouping(resourcePath: resourcePath)
        }
        try await labeled("model protect and unprotect") {
            try await checkModelWhitelist(resourcePath: resourcePath)
        }
        try await labeled("overlapping loads") { try await checkOverlappingLoads() }
        try await labeled("safety rules") { try checkSafetyRules() }
        try await labeled("real trash move") { try await checkRealTrashMove(resourcePath: resourcePath) }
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
    }

    /// A list that existed before and was not rewritten is stale: no
    /// categories, but the stdout text still arrives.
    private static func checkScannerStaleList() async throws {
        let fixture = try Fixture(name: "scan-stale")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let mole = home.appendingPathComponent(".config/mole", isDirectory: true)
        try FileManager.default.createDirectory(at: mole, withIntermediateDirectories: true)
        try "=== Old ===\n/old/path  # 1GB\n"
            .write(to: mole.appendingPathComponent("clean-list.txt"),
                   atomically: true, encoding: .utf8)
        let script = try fixture.script(named: "mo-quiet", body: "printf 'Dry run complete\\n'")

        let result = try await CleanScanner().scan(executable: script, home: home.path)
        try require(!result.listFresh, "an untouched list is stale")
        try require(result.categories.isEmpty, "a stale list is never parsed")
        try require(result.itemCount == 0 && result.totalBytes == 0)
        try require(result.summary == nil)
        try require(result.stdoutText == "Dry run complete\n")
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
        // full path as detail and the CLI's size label.
        try require(flat.items.count == 2)
        let first = try require(flat.items.first { $0.id == caches.path }, "the caches item")
        try require(first.label == "example", "label: \(first.label)")
        try require(first.detail == caches.path)
        try require(first.size == "127KB")
        let second = try require(flat.items.first { $0.id == cacheFile.path }, "the file item")
        try require(second.label == "cache-file.txt")
        try require(second.size == "4KB")
        try require(flat.heading == "Clean", "heading: \(flat.heading)")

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

    /// protect/unprotect manage the real whitelist file: comments and special
    /// tokens survive, duplicates are refused, removal drops only the exact
    /// line, and the model mirrors the file.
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

        // Protect: the pattern lands in the file next to the comments and the
        // special token; the model mirrors it.
        model.protect(path: target)
        try require(model.whitelist == ["FINDER_METADATA", target],
                    "after protect: \(model.whitelist)")
        var text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("# header") && text.contains("FINDER_METADATA"),
                    "comments and tokens survive: \(text)")
        try require(text.contains(target), "the pattern was appended")
        // Space the programmatic reloads: each completes (and consumes the
        // suppression flag) before the next is requested, the way separate
        // user taps would.
        try await Task.sleep(for: .milliseconds(250))

        // A duplicate is refused.
        model.protect(path: target)
        try require(model.whitelist == ["FINDER_METADATA", target],
                    "protect must not duplicate: \(model.whitelist)")
        try await Task.sleep(for: .milliseconds(250))

        // Unprotect: only the exact line goes.
        model.unprotect(pattern: target)
        try require(model.whitelist == ["FINDER_METADATA"],
                    "after unprotect: \(model.whitelist)")
        text = try String(contentsOf: whitelistFile, encoding: .utf8)
        try require(text.contains("FINDER_METADATA") && !text.contains(target),
                    "the file keeps everything else: \(text)")
        try await Task.sleep(for: .milliseconds(250))

        // Built-in tokens are shown, not edited; path patterns are editable.
        try require(!CleanModel.isUserPattern("FINDER_METADATA"))
        try require(CleanModel.isUserPattern("~/Library/Logs/old"))
        try require(CleanModel.isUserPattern("/Users/x/Library/Caches"))

        // The programmatic reloads (protect, unprotect above) mirror the
        // user's own action: they must not add another preview row. The
        // explicit load recorded exactly one. The stub records every scan,
        // so the wait below proves the last reload ran before the count is
        // checked (plus a short grace for the phase sink).
        let runsBefore = try runCount(of: runsFile)
        model.protect(path: target)
        _ = try await wait(upTo: deadline(5)) {
            ((try? runCount(of: runsFile)) ?? 0) >= runsBefore + 1 ? true : nil
        }
        try await Task.sleep(for: .milliseconds(250))
        history.refresh()
        let previewRows = history.records.filter { $0.status == "preview" }
        try require(previewRows.count == 1,
                    "programmatic reloads do not record previews: \(previewRows.count)")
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

    // MARK: Safety rules (no Trash moves)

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

        // Protected roots (canonical spelling): the deep roots and the exact
        // ones. The home roots are checked against the real home because the
        // fixture home lives in the open per-user temp directory.
        let realHome = FileManager.default.homeDirectoryForCurrentUser.path
        for protectedPath in [
            "/", "/Users",
            "/System/Library/LaunchDaemons", "/usr/lib", "/bin/ls", "/sbin/x",
            "/etc/hosts", "/private/tmp/x", "/Library/Caches",
            "/Applications/Mole GUI.app", "/var/log/system.log", "/tmp/scratch",
            "/Volumes/External/disk",
            realHome, realHome + "/Library", realHome + "/Library/Caches",
            realHome + "/Library/Logs", realHome + "/Library/Application Support",
            realHome + "/.Trash", realHome + "/.Trash/some file",
        ] {
            let homeForCheck = protectedPath.hasPrefix(realHome) ? realHome : homePath
            try require(CleanModel.isProtected(protectedPath, home: homeForCheck),
                        "\(protectedPath) must be protected")
        }
        // Children of the exact roots stay applicable — that is the clean
        // material itself.
        for openPath in [
            realHome + "/Desktop/x", realHome + "/Library/Caches/com.example.app",
            realHome + "/Library/Mail/x", realHome + "/Documents/x",
            "/Users/example/x", NSTemporaryDirectory() + "mole-safety-x",
        ] {
            try require(!CleanModel.isProtected(openPath, home: realHome),
                        "\(openPath) must stay applicable")
        }

        // The whole per-user temporary container stays trashable, including
        // the scratch directories beside the "T" one (the clang ModuleCache
        // lives under "C/").
        let tempRoot = NSTemporaryDirectory()
        let container = (tempRoot as NSString).deletingLastPathComponent
        try require(!CleanModel.isProtected(tempRoot + "mole-check-x", home: realHome),
                    "the temporary directory's contents stay applicable")
        try require(!CleanModel.isProtected(container + "/C/mole-check", home: realHome),
                    "the per-user container's other scratch directories stay applicable")
        try require(CleanModel.isProtected("/private/var/log", home: realHome),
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
        try require(CleanModel.trashSkipReason(item: item, snapshot: snapshot,
                                               whitelist: [], home: homePath) == nil,
                    "a matching snapshot passes every check")

        // No snapshot identity is a change, not a move.
        try require(CleanModel.trashSkipReason(item: item, snapshot: nil,
                                               whitelist: [], home: homePath) == .changed)
        try require(CleanModel.trashSkipReason(
            item: item,
            snapshot: CleanObjectSnapshot(identity: nil, isDirectory: false),
            whitelist: [], home: homePath) == .changed)

        // A replaced object (same path, different inode) is a change.
        try FileManager.default.removeItem(at: file)
        try "different content!".write(to: file, atomically: true, encoding: .utf8)
        try require(CleanModel.trashSkipReason(item: item, snapshot: snapshot,
                                               whitelist: [], home: homePath) == .changed,
                    "a replaced object must be refused")

        // A missing object is skipped, never an error.
        try FileManager.default.removeItem(at: file)
        try require(CleanModel.trashSkipReason(item: item, snapshot: nil,
                                               whitelist: [], home: homePath) == .missing)

        // A symbolic link is skipped before anything else reads it.
        try "content".write(to: file, atomically: true, encoding: .utf8)
        let link = fixture.directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let linkItem = OperationItem(id: link.path, label: "link.txt",
                                     detail: link.path, size: nil)
        try require(CleanModel.trashSkipReason(item: linkItem,
                                               snapshot: CleanModel.objectSnapshot(of: link.path),
                                               whitelist: [], home: homePath) == .symlink)

        // Protected locations and the Trash refuse in the full flow too.
        let applications = OperationItem(id: "/Applications", label: "Applications",
                                         detail: nil, size: nil)
        try require(CleanModel.trashSkipReason(item: applications,
                                               snapshot: CleanModel.objectSnapshot(of: "/Applications"),
                                               whitelist: [], home: homePath) == .protectedRoot)
        let trashDirectory = home.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)
        let trashFile = trashDirectory.appendingPathComponent("leftover.txt")
        try "old".write(to: trashFile, atomically: true, encoding: .utf8)
        let trashItem = OperationItem(id: trashFile.path, label: "leftover.txt",
                                      detail: nil, size: nil)
        try require(CleanModel.trashSkipReason(item: trashItem,
                                               snapshot: CleanModel.objectSnapshot(of: trashFile.path),
                                               whitelist: [], home: homePath) == .trash,
                    "Trash contents are never applied")

        // Whitelist patterns: exact, directory prefix, glob, tilde; a special
        // token matches no path; a prefix must end at a separator.
        let covered = homePath + "/Library/Caches/example"
        try require(CleanModel.whitelistCovers(covered, patterns: [covered], home: homePath))
        try require(CleanModel.whitelistCovers(covered + "/inner", patterns: [covered],
                                               home: homePath),
                    "a directory prefix covers its children")
        try require(!CleanModel.whitelistCovers(covered + "x", patterns: [covered],
                                                home: homePath))
        try require(CleanModel.whitelistCovers(homePath + "/Library/Mobile Documents/x",
                                               patterns: [homePath + "/Library/Mobile Documents*"],
                                               home: homePath),
                    "the glob spans spaces")
        try require(CleanModel.whitelistCovers(homePath + "/Library/Caches/x",
                                               patterns: ["~/Library/Caches/*"],
                                               home: homePath),
                    "tilde expands against the home")
        try require(!CleanModel.whitelistCovers(covered, patterns: ["FINDER_METADATA"],
                                                home: homePath),
                    "a special token matches no path")
        // A glob covers the contents of the directories it matches: the
        // documented pattern shape protects a cache directory and everything
        // inside it, while a sibling stays applicable.
        let globPattern = "/Users/*/Library/Caches/com.example.app"
        let globDir = "/Users/test/Library/Caches/com.example.app"
        try require(CleanModel.whitelistCovers(globDir, patterns: [globPattern],
                                               home: homePath),
                    "the glob covers the directory itself")
        try require(CleanModel.whitelistCovers(globDir + "/Cache.db", patterns: [globPattern],
                                               home: homePath),
                    "the glob covers the directory's contents")
        try require(!CleanModel.whitelistCovers("/Users/test/Library/Caches/other.db",
                                                patterns: [globPattern],
                                                home: homePath),
                    "a sibling stays applicable")
        // The whitelist compares lexically, the protection canonically: a
        // pattern matching either spelling covers the path.
        try require(CleanModel.whitelistCovers("/tmp/mole-check-x",
                                               patterns: ["/private/tmp/mole-check-x"],
                                               home: homePath),
                    "the canonical spelling covers the lexical path")
        // The pattern itself may be spelled through a symlinked prefix: a
        // non-glob pattern is also compared in its canonical form.
        try require(CleanModel.whitelistCovers("/private/tmp/mole-check-x",
                                               patterns: ["/tmp/mole-check-x"],
                                               home: homePath),
                    "the lexical pattern covers the canonical path")
        let finalSnapshot = try require(CleanModel.objectSnapshot(of: file.path),
                                        "the fixture file must snapshot again")
        try require(CleanModel.trashSkipReason(item: item, snapshot: finalSnapshot,
                                               whitelist: [file.path], home: homePath) == .whitelisted,
                    "a whitelisted path is skipped")
    }

    // MARK: Real Trash move

    /// The full confirmed apply on temp files only: the existing files move to
    /// the system Trash (the report carries them, the originals are gone), the
    /// missing file and the symlink skip with localized reasons, and the run
    /// is recorded as applied. The check removes its own Trash items by exact
    /// path afterwards; the rest of the Trash is untouched.
    @MainActor
    private static func checkRealTrashMove(resourcePath: String) async throws {
        let fixture = try Fixture(name: "trash")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let unique = UUID().uuidString
        let fileA = fixture.directory.appendingPathComponent("mole-clean-a-\(unique).txt")
        let fileB = fixture.directory.appendingPathComponent("mole-clean-b-\(unique).txt")
        try "alpha".write(to: fileA, atomically: true, encoding: .utf8)
        try "beta".write(to: fileB, atomically: true, encoding: .utf8)
        let missingPath = fixture.directory
            .appendingPathComponent("mole-clean-gone-\(unique).txt").path
        let linkPath = fixture.directory
            .appendingPathComponent("mole-clean-link-\(unique).txt").path
        try FileManager.default.createSymbolicLink(at: URL(fileURLWithPath: linkPath),
                                                   withDestinationURL: fileA)

        let script = try fixture.script(named: "mo-trash", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            mkdir -p "$HOME/.config/mole"
            cat > "$HOME/.config/mole/clean-list.txt" <<'MOLE_LIST'
            === User essentials ===
            \(fileA.path)  # 4KB
            \(fileB.path)  # 4KB
            \(missingPath)  # 0B
            \(linkPath)  # 0B
            MOLE_LIST
            printf 'Dry run complete\\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = CleanModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        guard case .previewReady(let flat) = model.controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(model.controller.phase)")
        }
        try require(flat.items.count == 4, "four preview items")

        model.controller.requestConfirmation()
        model.controller.applyConfirmed()
        let report = try await wait(upTo: deadline(10)) { () -> OperationReport? in
            switch model.controller.phase {
            case .completed(let report), .cancelled(let report):
                return report
            case .failedAfterChanges(let report, _):
                return report
            default:
                return nil
            }
        }
        try require(report.applied.count == 2,
                    "the two existing files move: \(report.applied)")
        try require(report.skipped.count == 2,
                    "the missing file and the symlink skip: \(report.skipped)")
        try require(report.failures.isEmpty, "no filesystem failures: \(report.failures)")
        try require(report.applied.contains(fileA.lastPathComponent))
        try require(report.applied.contains(fileB.lastPathComponent))

        // The apply loop really runs off the main actor: the probe records it
        // once per process (review item 13).
        try require(CleanModel.applyLoopRanOffMain == true,
                    "runApply must execute off the main actor")

        // The moved files are gone from their location...
        try require(!FileManager.default.fileExists(atPath: fileA.path))
        try require(!FileManager.default.fileExists(atPath: fileB.path))
        // ...and the skip reasons identify the items in the localized text.
        let english = L10n.table(language: "en", resourcePath: resourcePath)
        let symlinkReason = try require(english["clean.skip.symlink"], "the EN table covers this key")
        let missingReason = try require(english["clean.skip.missing"], "the EN table covers this key")
        try require(report.skipped.contains { $0.contains("mole-clean-link-\(unique)")
            && $0.contains(symlinkReason) }, "the symlink skip carries its reason")
        try require(report.skipped.contains { $0.contains("mole-clean-gone-\(unique)")
            && $0.contains(missingReason) }, "the missing skip carries its reason")

        // The run is recorded as applied with the real counts.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "applied" }
        }
        try require(record.appliedCount == 2, "recorded applied count")
        try require(record.skippedCount == 2, "recorded skipped count")
        try require(record.failedCount == 0)
        try require(record.itemCount == 4, "recorded item count")

        // Remove only this check's own items from the Trash.
        let trash = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".Trash")
        try? FileManager.default.removeItem(at: trash.appendingPathComponent(fileA.lastPathComponent))
        try? FileManager.default.removeItem(at: trash.appendingPathComponent(fileB.lastPathComponent))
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
            "clean.empty", "clean.inTrash", "clean.protect", "clean.unprotect",
            "clean.exclusions", "clean.exclusionsEmpty", "clean.builtinPattern",
            "clean.cliOutput", "clean.confirmNote", "clean.apply.failed",
            "clean.error.unavailable", "clean.error.timedOut", "clean.error.failed",
            "clean.error.launch", "clean.error.generic",
            "clean.skip.relativePath", "clean.skip.missing", "clean.skip.symlink",
            "clean.skip.protected", "clean.skip.trash", "clean.skip.changed",
            "clean.skip.whitelisted",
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
                    "clean.apply.failed", "history.storeError", "history.moleError",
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