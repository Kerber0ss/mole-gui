import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the Optimize stage without the real Mole CLI: the scanner against
/// stubbed `mo` scripts and the packaged fixture (the dry-run fixture through
/// the real Rust bridge, a non-zero apply exit whose report survives, a failed
/// run with nothing to parse, empty output, a missing executable, cancellation
/// reaping the child), the optimize model (preview publication, the flat
/// preview, a failed dry run keeping the CLI's own «permission denied» text
/// localized in both languages, the apply report classification end to end,
/// the cancellation that kills the CLI through the panel's cancel phase), the
/// pure classification rules, the local SQLite history with section optimize
/// and the localization tables.
///
/// Nothing here touches a real optimize run: a real apply never runs in the
/// checks; `--live` adds one read-only `mo optimize --dry-run`.
@main
struct OptimizeCheck {
    static func main() async throws {
        // Unbuffered stdout: the checks report progress as they run.
        setvbuf(stdout, nil, _IONBF, 0)
        guard CommandLine.arguments.count > 1 else {
            print("Usage: optimize-check <resources-directory> [--live]")
            exit(2)
        }
        let resourcePath = CommandLine.arguments[1]
        let live = CommandLine.arguments.contains("--live")
        try await runAllChecks(resourcePath: resourcePath, live: live)
        print("Optimize check passed: scanner stubs (fixture, exit-1 report kept, "
            + "nothing to parse, empty output, missing executable, cancel), "
            + "model preview and flat preview, localized CLI failure text, "
            + "apply classification end to end, "
            + "apply notice, interrupted apply partial, duplicate task names, "
            + "cancellation kills the CLI, pure classification rules, "
            + "history section optimize, localization"
            + "\(live ? ", live dry run" : "").")
    }

    @MainActor
    private static func runAllChecks(resourcePath: String, live: Bool) async throws {
        try await labeled("scanner dry-run fixture") {
            try await checkScannerFixture(resourcePath: resourcePath)
        }
        try await labeled("scanner apply keeps report on exit 1") {
            try await checkScannerApplyExitKeepsReport()
        }
        try await labeled("scanner nothing to parse fails") {
            try await checkScannerNothingToParse()
        }
        try await labeled("scanner empty output") { try await checkScannerEmptyOutput() }
        try await labeled("scanner missing executable") { try await checkScannerMissingExecutable() }
        try await labeled("scanner cancel reaps child") { try await checkScannerCancel() }
        try await labeled("scanner path validation") { try await checkScannerPaths() }
        try await labeled("model preview and history") {
            try await checkModelPreview(resourcePath: resourcePath)
        }
        try await labeled("model permission denied") {
            try await checkModelPermissionDenied(resourcePath: resourcePath)
        }
        try await labeled("model apply classification") {
            try await checkModelApply(resourcePath: resourcePath)
        }
        try await labeled("interrupted apply records partial") {
            try await checkInterruptedApply(resourcePath: resourcePath)
        }
        try await labeled("duplicate task names") {
            try await checkDuplicateTaskNames(resourcePath: resourcePath)
        }
        try await labeled("cancellation kills the CLI") {
            try await checkApplyCancellation(resourcePath: resourcePath)
        }
        try checkClassificationRules()
        try checkLocalizationTables(resourcePath: resourcePath)
        try checkDisplayNameMapping(resourcePath: resourcePath)
        if live {
            try await labeled("live dry run") { try await checkLiveDryRun() }
        }
    }

    /// Runs one check, reporting which one fails instead of a bare timeout.
    private static func labeled(_ name: String,
                                _ work: @MainActor () async throws -> Void) async throws {
        do {
            try await work()
            print("optimize-check: \(name) ok")
        } catch {
            print("optimize-check: \(name) FAILED: \(error)")
            throw error
        }
    }

    // MARK: Scanner against stubs

    /// The packaged dry-run fixture parses through the real Rust bridge: the
    /// child receives `optimize --dry-run` as argv, the 19 task blocks arrive
    /// with their glyph kinds, the notes block and the summary lines survive,
    /// and the text is ANSI-free.
    private static func checkScannerFixture(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-fixture")
        defer { fixture.cleanup() }
        let argvFile = fixture.directory.appendingPathComponent("argv")
        let fixturePath = fixturesDirectory(resourcePath: resourcePath)
            + "/optimize.stdout.txt"
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-dry", body: """
            [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ] || exit 2
            printf '%s %s' "$1" "$2" > "\(argvFile.path)"
            cat "\(fixturePath)"
            """)

        let data = try await OptimizeScanner().run(executable: script,
                                                   home: home.path,
                                                   dryRun: true)
        try require(try String(contentsOf: argvFile, encoding: .utf8)
                        == "optimize --dry-run", "the argv array reaches the child")
        try require(data.isDryRun, "the run is a dry run")
        try require(data.exitStatus == nil, "a successful exit carries no status")
        try require(data.stderrText.isEmpty, "no stderr: \(data.stderrText)")

        try require(data.tasks.count == 19, "the fixture has 19 tasks: \(data.tasks.count)")
        let finder = try require(data.tasks.first { $0.name == "Finder Cache Refresh" },
                                 "the first task")
        try require(finder.lines.count == 2)
        try require(finder.lines[0].kind == .planned, "the dry-run marker is planned")
        try require(finder.lines[0].text == "QuickLook thumbnails refreshed")

        let database = try require(data.tasks.first { $0.name == "Database Optimization" },
                                   "the attention task")
        try require(database.lines[0].kind == .attention)
        try require(database.lines[0].text.hasPrefix("Close these apps"))

        let notifications = try require(data.tasks.first { $0.name == "Notifications" },
                                        "the unavailable task")
        try require(notifications.lines[0].kind == .unavailable)

        // The notes block keeps the CLI's own lines as printed.
        try require(data.notes.count == 6, "the notes block: \(data.notes)")
        try require(data.notes.contains("Performance diagnosis"))
        try require(data.notes.contains { $0.hasPrefix("◎ Memory is tight") })
        try require(data.notes.contains { $0.hasPrefix("⚙ System") })
        try require(data.notes.contains { $0.hasPrefix("○ DRY RUN MODE") })

        try require(data.summaryLines == [
            "Dry Run Complete, No Changes Made",
            "Would apply 2 optimizations",
            "12 unchanged | 2 skipped | 2 unavailable | 1 failed",
            "Run without --dry-run to apply these changes",
        ], "the summary block: \(data.summaryLines)")
        try require(!data.stdoutText.contains("\u{1b}"), "ANSI is stripped")
        try require(data.stdoutText.contains("Dry Run Complete"),
                    "the CLI text is kept: \(data.stdoutText)")
    }

    /// An apply run that exits 1 over a failed task keeps its report: the
    /// data arrives with the exit status and stderr, not as an error.
    private static func checkScannerApplyExitKeepsReport() async throws {
        let fixture = try Fixture(name: "optimize-exit1")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-apply-fail", body: """
            [ "$1" = "optimize" ] || exit 2
            [ "$2" != "--dry-run" ] || exit 3
            printf '➤ Changed Task\\n  ✓ QuickLook thumbnails refreshed\\n'
            printf '➤ Attention Task\\n  ◎ Close these apps first\\n'
            printf '➤ Failed Task\\n  ☻ something broke\\n'
            printf '=====\\nApply Complete\\n'
            printf 'warned on stderr\\n' >&2
            exit 1
            """)

        let data = try await OptimizeScanner().run(executable: script,
                                                   home: home.path,
                                                   dryRun: false)
        try require(!data.isDryRun, "the apply run is not a dry run")
        try require(data.exitStatus?.contains("1") == true,
                    "the exit status travels with the data: \(String(describing: data.exitStatus))")
        try require(data.tasks.count == 3, "the report is parsed: \(data.tasks.count)")
        let failed = try require(data.tasks.first { $0.name == "Failed Task" })
        try require(failed.lines[0].kind == .failed)
        try require(failed.lines[0].text == "something broke")
        try require(data.summaryLines == ["Apply Complete"])
        try require(data.stderrText.contains("warned on stderr"),
                    "stderr travels with the data: \(data.stderrText)")
    }

    /// A non-zero exit with nothing to parse becomes `Failed` with the
    /// (ANSI-free) stderr detail.
    private static func checkScannerNothingToParse() async throws {
        let fixture = try Fixture(name: "optimize-broken")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-broken", body: """
            printf 'optimize could not run\\n'
            printf '\\033[31mbroke badly\\033[0m\\n' >&2
            exit 1
            """)
        do {
            _ = try await OptimizeScanner().run(executable: script,
                                                home: home.path,
                                                dryRun: true)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch MoleError.Failed(let status, let detail) {
            try require(status.contains("1"), "the exit status is kept: \(status)")
            try require(detail == "broke badly", "ANSI-free stderr detail: \(detail)")
        }
    }

    /// Empty output on a successful exit is not an error: it is simply
    /// nothing to show.
    private static func checkScannerEmptyOutput() async throws {
        let fixture = try Fixture(name: "optimize-empty")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-quiet", body: "printf ''")

        let data = try await OptimizeScanner().run(executable: script,
                                                   home: home.path,
                                                   dryRun: true)
        try require(data.tasks.isEmpty && data.notes.isEmpty && data.summaryLines.isEmpty)
        try require(data.stdoutText.isEmpty && data.exitStatus == nil)
    }

    /// A missing executable is the typed `NotFound`, never a panic.
    private static func checkScannerMissingExecutable() async throws {
        let fixture = try Fixture(name: "optimize-missing")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        do {
            _ = try await OptimizeScanner().run(executable: fixture.directory
                .appendingPathComponent("no-such-mo").path,
                home: home.path,
                dryRun: true)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch MoleError.NotFound {
            // The missing executable is the interface's "unavailable" case.
        }
    }

    /// Cancelling kills the child: the run returns `Cancelled` and the
    /// process the stub would have spawned is gone.
    private static func checkScannerCancel() async throws {
        let fixture = try Fixture(name: "optimize-cancel")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let pidFile = fixture.directory.appendingPathComponent("child.pid")
        let script = try fixture.script(named: "mo-slow", body: """
            printf '%s' "$$" > "\(pidFile.path)"
            exec /bin/sleep 30
            """)

        let scanner = OptimizeScanner()
        let task = Task { try await scanner.run(executable: script,
                                                home: home.path,
                                                dryRun: false) }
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

    /// Path validation happens before anything launches.
    private static func checkScannerPaths() async throws {
        let fixture = try Fixture(name: "optimize-paths")
        defer { fixture.cleanup() }
        let scanner = OptimizeScanner()
        do {
            _ = try await scanner.run(executable: "relative/mo", home: "/home", dryRun: true)
            throw CheckFailure(description: "Expected RelativePath")
        } catch MoleError.RelativePath {
            // Expected.
        }
        do {
            _ = try await scanner.run(executable: "/bin/mo", home: "relative/home", dryRun: true)
            throw CheckFailure(description: "Expected InvalidPath")
        } catch MoleError.InvalidPath {
            // Expected.
        }
        do {
            _ = try await scanner.run(executable: "/bin/mo", home: "", dryRun: true)
            throw CheckFailure(description: "Expected InvalidPath")
        } catch MoleError.InvalidPath {
            // Expected.
        }
    }

    // MARK: Model — preview and history

    /// The model loads the fixture-shaped preview, publishes the typed data,
    /// builds the flat `OperationPreview` (one item per task) and records the
    /// preview in the local history with section optimize, the task count and
    /// the task lines.
    @MainActor
    private static func checkModelPreview(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-model")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-model", body: """
            [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ] || exit 2
            printf 'Optimize\\n○ DRY RUN MODE, No files will be modified\\n\\n'
            printf '➤ Alpha Task\\n  ○ QuickLook thumbnails refreshed\\n'
            printf '➤ Beta Task\\n  ○ Beta index rebuilt\\n'
            printf '=====\\n'
            printf 'Dry Run Complete, No Changes Made\\n'
            printf '=====\n'
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = OptimizeModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)

        try require(model.scanState == .ready, "scan state: \(model.scanState)")
        let preview = try require(model.preview, "the typed preview is published")
        try require(preview.tasks.count == 2)
        try require(preview.summaryLines == ["Dry Run Complete, No Changes Made"])

        guard case .previewReady(let flat) = model.controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(model.controller.phase)")
        }
        try require(flat.heading == "Optimize", "heading: \(flat.heading)")
        try require(flat.items.count == 2, "one item per task: \(flat.items.count)")
        let alpha = try require(flat.items.first { $0.id == "Alpha Task" },
                                "the alpha task item")
        try require(alpha.label == "Alpha Task")
        try require(alpha.detail == "QuickLook thumbnails refreshed",
                    "the task lines are the detail: \(String(describing: alpha.detail))")

        // The preview is recorded in the local history (the phase sink runs
        // through a task hop, so wait for it).
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "preview" }
        }
        try require(record.section == "optimize", "recorded section: \(record.section)")
        try require(record.itemCount == 2, "recorded item count")
        try require(record.totalBytes == 0, "optimize records no volume")
        try require(record.message == "Dry Run Complete, No Changes Made",
                    "recorded message")
        let details = Set(record.details)
        try require(details.contains("Alpha Task: QuickLook thumbnails refreshed")
                        && details.contains("Beta Task: Beta index rebuilt"),
                    "the task lines are recorded: \(record.details)")
    }

    // MARK: Model — a failed dry run keeps the CLI text

    /// A dry run that fails with the CLI's own «permission denied» stderr
    /// keeps the text: the model failure carries the ANSI-free detail, and
    /// the controller's failure window shows the localized
    /// `optimize.error.failed` message filled with the CLI text — in English
    /// and in Russian.
    @MainActor
    private static func checkModelPermissionDenied(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-denied")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-denied", body: """
            [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ] || exit 2
            printf '\\033[31mpermission denied\\033[0m\\n' >&2
            exit 1
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = OptimizeModel(history: history)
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
        let englishMessage = OptimizeModel.failureText(
            .failed(detail: "permission denied"),
            l10n: L10n(languageIdentifier: "en", table: englishTable))
        try require(message == englishMessage,
                    "the phase message is the localized failure: \(message)")
        try require(message.contains("permission denied"),
                    "the CLI text survives localization: \(message)")
        let russianTable = L10n.table(language: "ru", resourcePath: resourcePath)
        let russianMessage = OptimizeModel.failureText(
            .failed(detail: "permission denied"),
            l10n: L10n(languageIdentifier: "ru", table: russianTable))
        try require(russianMessage.contains("permission denied"),
                    "the CLI text survives the RU localization: \(russianMessage)")
    }

    // MARK: Model — apply classification

    /// The confirmed apply runs one CLI call and sorts its report: a success
    /// with a change is applied, a success whose text says nothing changed is
    /// a skipped-unchanged, attention/unavailable are skips with their
    /// localized reasons, an error line is a failure. The run is recorded with
    /// section optimize and the real counts.
    @MainActor
    private static func checkModelApply(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-apply")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-apply", body: """
            if [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ]; then
              printf '➤ Alpha Task\\n  ○ QuickLook thumbnails refreshed\\n'
              printf '➤ Beta Task\\n  ○ Beta index rebuilt\\n'
              printf '➤ Gamma Task\\n  ◎ Close these apps before gamma cleanup\\n'
              printf '➤ Delta Task\\n  - Delta cache unavailable (no supported path)\\n'
              printf '➤ Epsilon Task\\n  ☻ Epsilon database could not be read\\n'
              printf '=====\\nDry Run Complete, No Changes Made\\n'
              printf '=====\\n'
              exit 0
            fi
            [ "$1" = "optimize" ] || exit 2
            printf '➤ Alpha Task\\n  ✓ QuickLook thumbnails refreshed\\n'
            printf '➤ Beta Task\\n  ✓ Beta index already optimal\\n'
            printf '➤ Gamma Task\\n  ◎ Close these apps before gamma cleanup\\n'
            printf '➤ Delta Task\\n  - Delta cache unavailable (no supported path)\\n'
            printf '➤ Epsilon Task\\n  ☻ Epsilon database could not be rebuilt\\n'
            printf '=====\\nApply Complete, 1 task failed\\n'
            printf '=====\\n'
            printf 'warned on stderr\\n' >&2
            exit 1
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = OptimizeModel(history: history)
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        model.setLocalization(english)
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready)

        let controller = model.controller
        try require(controller.canApply, "the model carries an apply handler")
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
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
                "a parsed report completes the run: \(controller.phase)")
        }
        // The success with a change is applied...
        try require(report.applied == ["Alpha Task"], "applied: \(report.applied)")
        // ...a success whose text says nothing changed is a skipped-unchanged,
        // attention and unavailable are skips with their localized reasons,
        // and the error line is a failure.
        try require(report.skipped.contains("Beta Task: unchanged"),
                    "unchanged: \(report.skipped)")
        let attentionReason = try require(englishTable["optimize.skip.needsAttention"],
                                          "the EN table covers this key")
        try require(report.skipped.contains("Gamma Task: "
                        + String(format: attentionReason,
                                "Close these apps before gamma cleanup")),
                    "attention: \(report.skipped)")
        let unavailableReason = try require(englishTable["optimize.skip.unavailable"],
                                            "the EN table covers this key")
        try require(report.skipped.contains("Delta Task: "
                        + String(format: unavailableReason,
                                "Delta cache unavailable (no supported path)")),
                    "unavailable: \(report.skipped)")
        try require(report.failures == ["Epsilon Task":
                                            "Epsilon database could not be rebuilt"],
                    "failures: \(report.failures)")
        try require(!report.cancelled)

        // The exit status and stderr of the non-zero apply travel as a
        // separate notice — not another failure.
        let notice = try require(model.applyNotice, "the apply notice is published")
        try require(notice.contains("1"), "the notice carries the exit status: \(notice)")
        try require(notice.contains("warned on stderr"),
                    "the notice carries stderr: \(notice)")

        // The run is recorded with section optimize and the real counts; the
        // details carry the confirmed task lines next to the report.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "applied" }
        }
        try require(record.section == "optimize", "recorded section: \(record.section)")
        try require(record.itemCount == 5, "recorded item count")
        try require(record.totalBytes == 0)
        try require(record.appliedCount == 1 && record.skippedCount == 3
                        && record.failedCount == 1,
                    "recorded counts: \(record.appliedCount)/\(record.skippedCount)/\(record.failedCount)")
        let details = Set(record.details)
        try require(details.contains("applied: Alpha Task")
                        && details.contains("skipped: Beta Task: unchanged")
                        && details.contains("failed: Epsilon Task: Epsilon database could not be rebuilt"),
                    "the report is recorded: \(record.details)")
        try require(details.contains("Beta Task: Beta index rebuilt"),
                    "the confirmed task lines are recorded: \(record.details)")
        // The notice travels with the record (message and details); the
        // failed-task counter is not doubled by it.
        try require(record.message == notice,
                    "the record carries the notice: \(String(describing: record.message))")
        try require(details.contains("notice: \(notice)"),
                    "the record details carry the notice: \(record.details)")
    }

    // MARK: Interrupted apply

    /// An apply whose CLI runs but produces no report (a timeout, a killed
    /// run) records as partial with the confirmed task count — the tasks it
    /// may have applied — while an error before the CLI launches still
    /// records zeroes and failed.
    @MainActor
    private static func checkInterruptedApply(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-interrupted")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        // The dry run succeeds; the apply dies with an unparseable stdout
        // and a non-zero exit — nothing to parse, nothing to record.
        let script = try fixture.script(named: "mo-interrupted", body: """
            if [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ]; then
              printf '➤ Alpha Task\\n  ○ step\\n'
              printf '➤ Beta Task\\n  ○ step\\n'
              exit 0
            fi
            [ "$1" = "optimize" ] || exit 2
            printf 'optimize could not run\\n'
            printf 'broke mid-run\\n' >&2
            exit 2
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = OptimizeModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready)

        let controller = model.controller
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        controller.requestConfirmation()
        controller.applyConfirmed()
        _ = try await wait(upTo: deadline(10)) {
            if case .failed = controller.phase { return true }
            return nil
        }

        // The CLI ran, so the confirmed tasks are the record's items —
        // partial, with the failure reason as the message.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "partial" }
        }
        try require(record.section == "optimize")
        try require(record.itemCount == 2,
                    "the confirmed tasks are recorded: \(record.itemCount)")
        try require(record.appliedCount == 0 && record.skippedCount == 0
                        && record.failedCount == 0)
        try require(record.message?.contains("broke mid-run") == true,
                    "the record carries the failure reason: \(String(describing: record.message))")
        let details = Set(record.details)
        try require(details.contains("Alpha Task: step")
                        && details.contains("Beta Task: step"),
                    "the confirmed task lines are recorded: \(record.details)")

        // An error before the CLI launches (the preview scan itself fails)
        // still records zeroes and failed.
        let brokenScript = try fixture.script(named: "mo-broken-preview", body: """
            printf 'could not run\\n'
            printf 'preview broke\\n' >&2
            exit 1
            """)
        let second = HistoryModel(path: fixture.directory
            .appendingPathComponent("history2.sqlite3").path)
        let otherModel = OptimizeModel(history: second)
        otherModel.setLocalization(L10n(languageIdentifier: "en", table: englishTable))
        await otherModel.load(executableOverride: brokenScript, homeOverride: home.path)
        try require(otherModel.scanState == .failed)
        let failedRecord = try await wait(upTo: deadline(5)) {
            second.refresh()
            return second.records.first { $0.status == "failed" }
        }
        try require(failedRecord.section == "optimize")
        try require(failedRecord.itemCount == 0,
                    "a run that never reached the CLI records zeroes")
    }

    // MARK: Duplicate task names

    /// Repeated task names stay distinct: the preview items carry unique
    /// ids and both failure entries are recorded.
    @MainActor
    private static func checkDuplicateTaskNames(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-dup-names")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let script = try fixture.script(named: "mo-dup", body: """
            if [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ]; then
              printf '➤ Dup Task\\n  ○ first step\\n'
              printf '➤ Dup Task\\n  ○ second step\\n'
              exit 0
            fi
            [ "$1" = "optimize" ] || exit 2
            printf '➤ Dup Task\\n  ☻ first broke\\n'
            printf '➤ Dup Task\\n  ☻ second broke\\n'
            exit 1
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = OptimizeModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: [:]))
        await model.load(executableOverride: script, homeOverride: home.path)

        let controller = model.controller
        await controller.load()
        guard case .previewReady(let flat) = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        try require(flat.items.count == 2)
        try require(Set(flat.items.map(\.id)).count == 2,
                    "the item ids are unique: \(flat.items.map(\.id))")
        try require(flat.items.contains { $0.id == "Dup Task" }
                        && flat.items.contains { $0.id == "Dup Task · #2" },
                    "the second occurrence carries the suffix: \(flat.items.map(\.id))")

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
        try require(report.failures.count == 2,
                    "both failures are recorded: \(report.failures)")
        try require(report.failures["Dup Task"] == "first broke"
                        && report.failures["Dup Task · #2"] == "second broke",
                    "the failure keys are unique: \(report.failures)")
    }

    // MARK: Cancellation during apply

    /// Cancelling a running apply kills the CLI child: the phase sink reaches
    /// the scanner box, the child dies, the run records as cancelled and the
    /// tasks the CLI already finished are not rolled back (only their report
    /// is lost with the killed process).
    @MainActor
    private static func checkApplyCancellation(resourcePath: String) async throws {
        let fixture = try Fixture(name: "optimize-apply-cancel")
        defer { fixture.cleanup() }
        let home = try fixture.makeHome()
        let pidFile = fixture.directory.appendingPathComponent("child.pid")
        let script = try fixture.script(named: "mo-slow-apply", body: """
            if [ "$1" = "optimize" ] && [ "$2" = "--dry-run" ]; then
              printf '➤ Alpha Task\\n  ○ step\\n'
              exit 0
            fi
            [ "$1" = "optimize" ] || exit 2
            printf '%s' "$$" > "\(pidFile.path)"
            exec /bin/sleep 30
            """)
        let history = HistoryModel(path: fixture.directory
            .appendingPathComponent("history.sqlite3").path)
        let model = OptimizeModel(history: history)
        model.setLocalization(L10n(languageIdentifier: "en", table: [:]))
        await model.load(executableOverride: script, homeOverride: home.path)
        try require(model.scanState == .ready)

        let controller = model.controller
        await controller.load()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        controller.requestConfirmation()
        controller.applyConfirmed()

        let pid = try await wait(upTo: deadline(10)) { () -> Int32? in
            guard let text = try? String(contentsOfFile: pidFile.path, encoding: .utf8) else {
                return nil
            }
            return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        try require(processAlive(pid), "the CLI child must run before cancel")

        controller.cancel()
        _ = try await wait(upTo: deadline(10)) {
            if case .cancelled = controller.phase { return true }
            return nil
        }
        _ = try await wait(upTo: deadline(5)) { processAlive(pid) ? nil : true }

        // The cancelled run is recorded: the confirmed task count, nothing
        // applied, section optimize.
        let record = try await wait(upTo: deadline(5)) {
            history.refresh()
            return history.records.first { $0.status == "cancelled" }
        }
        try require(record.section == "optimize", "recorded section: \(record.section)")
        try require(record.itemCount == 1, "recorded item count")
        try require(record.appliedCount == 0 && record.skippedCount == 0
                        && record.failedCount == 0,
                    "the killed run records nothing applied")
    }

    // MARK: Classification rules (pure)

    /// The pure classification: failed lines win over everything; attention,
    /// unavailable and planned are skips with their CLI texts; a success
    /// whose text reports no change (the heuristic's vocabulary, case
    /// insensitive) is unchanged; a success with a change is applied; a task
    /// with only information — or none — is unchanged.
    private static func checkClassificationRules() throws {
        func task(_ name: String, _ lines: [(OptimizeLineKind, String)]) -> OptimizeTask {
            OptimizeTask(name: name,
                         lines: lines.map { OptimizeLine(kind: $0.0, text: $0.1) })
        }

        // A failed line is a failure, and it wins over an attention line.
        try require(OptimizeModel.classifyTask(
            task("T", [(.failed, "boom")])) == .failed(detail: "boom"))
        try require(OptimizeModel.classifyTask(
            task("T", [(.attention, "careful"), (.failed, "boom")]))
            == .failed(detail: "boom"))
        // Several failed lines join.
        try require(OptimizeModel.classifyTask(
            task("T", [(.failed, "one"), (.failed, "two")]))
            == .failed(detail: "one · two"))

        // Attention, unavailable and planned are skips with their texts.
        try require(OptimizeModel.classifyTask(
            task("T", [(.attention, "close apps")]))
            == .needsAttention(detail: "close apps"))
        try require(OptimizeModel.classifyTask(
            task("T", [(.unavailable, "no path")]))
            == .unavailable(detail: "no path"))
        try require(OptimizeModel.classifyTask(
            task("T", [(.planned, "would run")]))
            == .planned(detail: "would run"))

        // A success with a change is applied; a success mixed with unchanged
        // lines is still applied.
        try require(OptimizeModel.classifyTask(
            task("T", [(.success, "QuickLook thumbnails refreshed")])) == .applied)
        try require(OptimizeModel.classifyTask(
            task("T", [(.success, "index rebuilt"), (.success, "cache already clean")]))
            == .applied)

        // The markers cover the CLI's real "nothing changed" phrasings.
        for text in ["All preference files valid",
                     "Spotlight index verified",
                     "No legacy App Nap or disk-image overrides found",
                     "Network stack up to date",
                     "Login items none",
                     "Index unchanged",
                     "Settings already current",
                     "Nothing to do"] {
            try require(OptimizeModel.isUnchangedMessage(text),
                        "\"\(text)\" must read as unchanged")
        }
        // Every marker word reports no change, case-insensitively.
        for text in ["already enabled", "all healthy (3 checked)", "already optimal",
                     "already clean", "database not found", "maintenance skipped",
                     "ALREADY DONE", "ALL HEALTHY"] {
            try require(OptimizeModel.isUnchangedMessage(text),
                        "\"\(text)\" must read as unchanged")
        }
        try require(!OptimizeModel.isUnchangedMessage("thumbnails refreshed"))
        // Matching is whole-word: "cleaned" is a change, "clean" is not.
        try require(!OptimizeModel.isUnchangedMessage("1.2 GB cleaned"))
        try require(!OptimizeModel.isUnchangedMessage("Cleaned 1.2 GB of caches"))
        try require(OptimizeModel.classifyTask(
            task("T", [(.success, "Beta index already optimal")])) == .unchanged)

        // The priority: a success with a change wins over the softer
        // signals — ✓ beside a ◎ is still applied...
        try require(OptimizeModel.classifyTask(
            task("T", [(.success, "Database optimized"),
                       (.attention, "close apps first")])) == .applied)
        // ...while an error still wins over everything...
        try require(OptimizeModel.classifyTask(
            task("T", [(.success, "Database optimized"), (.failed, "boom")]))
            == .failed(detail: "boom"))
        // ...and an unchanged success does not beat an attention line.
        try require(OptimizeModel.classifyTask(
            task("T", [(.success, "already optimal"), (.attention, "close apps")]))
            == .needsAttention(detail: "close apps"))

        // A task with only information — or none — is unchanged.
        try require(OptimizeModel.classifyTask(
            task("T", [(.info, "note")])) == .unchanged)
        try require(OptimizeModel.classifyTask(task("T", [])) == .unchanged)

        // Repeated task names get unique labels.
        try require(OptimizeModel.taskLabels(["Same", "Same", "Other", "Same"])
                        == ["Same", "Same · #2", "Other", "Same · #3"])
    }

    // MARK: Live (opt-in)

    /// One real `mo optimize --dry-run`: read-only (the dry run modifies no
    /// files), the recommendations arrive typed, and nothing is applied.
    private static func checkLiveDryRun() async throws {
        guard let executable = MoleCLI.detectExecutable() else {
            print("live: Mole CLI not found, skipped")
            return
        }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let data = try await OptimizeScanner().run(executable: executable,
                                                   home: home,
                                                   dryRun: true)
        try require(!data.stdoutText.isEmpty, "the live dry run printed something")
        print("live: dry run parsed (\(data.tasks.count) tasks, read-only)")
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
            "optimize.heading", "optimize.idle", "optimize.rescan",
            "optimize.cancelled", "optimize.previewAgain", "optimize.empty",
            "optimize.diagnostics", "optimize.summary", "optimize.cliOutput",
            "optimize.effectsNote", "optimize.confirmNote",
            "optimize.summaryHeuristicNote", "optimize.unrecognized",
            "optimize.apply.exitNotice", "optimize.apply.stderrNotice",
            "optimize.error.unavailable", "optimize.error.timedOut",
            "optimize.error.failed", "optimize.error.launch",
            "optimize.error.generic", "optimize.skip.unchanged",
            "optimize.skip.needsAttention", "optimize.skip.unavailable",
            "optimize.skip.planned", "history.section.optimize",
        ]
        for key in required {
            try require(english[key] != nil && russian[key] != nil, "Missing key \(key)")
        }

        // The keys the interface formats really take arguments.
        for key in ["optimize.error.failed", "optimize.error.launch",
                    "optimize.skip.needsAttention", "optimize.skip.unavailable",
                    "optimize.skip.planned", "optimize.apply.exitNotice",
                    "optimize.apply.stderrNotice"] {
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
    /// argument (`<repo>/MoleGUI/Resources`), following AppsCheck.
    private static func fixturesDirectory(resourcePath: String) -> String {
        let moleGUI = (resourcePath as NSString).deletingLastPathComponent
        let repositoryRoot = (moleGUI as NSString).deletingLastPathComponent
        return (repositoryRoot as NSString).appendingPathComponent("docs/cli-fixtures/1.77.0")
    }

    /// The localized task names: every task the packaged report carries maps
    /// to a table entry in both languages, the ru row speaks Russian and an
    /// unknown name keeps the CLI's own text (the interface never guesses).
    private static func checkDisplayNameMapping(resourcePath: String) throws {
        let taskKeys = ["finderCacheRefresh", "appStateCleanup", "brokenConfigRepair",
                        "networkCacheRefresh", "databaseOptimization", "preventDSStore",
                        "legacyOverrides", "networkStackRefresh", "permissionRepair",
                        "spotlightOptimization", "spotlightOrphanRules",
                        "periodicMaintenance", "sharedFileLists", "diskHealth",
                        "loginItems", "quarantineDatabaseCleanup",
                        "launchAgentsCleanup", "notifications", "usageData"]
        let englishTable = L10n.table(language: "en", resourcePath: resourcePath)
        let russianTable = L10n.table(language: "ru", resourcePath: resourcePath)
        for key in taskKeys {
            let full = "optimize.task.\(key)"
            try require(englishTable[full] != nil, "en table lacks \(full)")
            try require(russianTable[full] != nil, "ru table lacks \(full)")
        }
        let russian = L10n(languageIdentifier: "ru", table: russianTable)
        let english = L10n(languageIdentifier: "en", table: englishTable)
        try require(
            OptimizeModel.displayName("Finder Cache Refresh", l10n: russian)
                == russian.string("optimize.task.finderCacheRefresh"),
            "the ru row must carry the table's name")
        try require(
            OptimizeModel.displayName("Finder Cache Refresh", l10n: english)
                == "Finder Cache Refresh",
            "the en row carries the CLI's own name")
        try require(
            OptimizeModel.displayName("Mystery Task", l10n: russian) == "Mystery Task",
            "an unknown name keeps the CLI's text")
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
        throw CheckFailure(description: "Timed out waiting for the optimize check")
    }
}

/// A scratch directory with `mo` stand-in scripts and isolated homes,
/// following the AppsCheck fixture pattern.
private struct Fixture {
    let directory: URL

    init(name: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-optimize-\(name)-\(UUID())")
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