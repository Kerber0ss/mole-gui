import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the shared operation workflow against isolated fixture data: the
/// dry-run preview, the confirmation step, cancellation with partial changes,
/// final reports, settings persistence and the packaged localization tables.
/// No SwiftUI, no real CLI and no destructive actions; the fixture operation
/// only moves files inside its own private directory.
@main
struct WorkflowCheck {
    static func main() async throws {
        try await runAllChecks()
        print("Workflow check passed: preview, confirmation cancel, no-handler guard, "
            + "cancellation report, full report, stale preview, protected apply, "
            + "failure report, persistence, localization.")
    }

    @MainActor
    private static func runAllChecks() async throws {
        try await checkPreviewAndConfirmationCancel()
        try await checkApplyWithoutHandler()
        try await checkCancellationDuringApply()
        try await checkFullApply()
        try await checkStalePreviewIsDiscarded()
        try await checkApplyStateIsProtected()
        try await checkFailureAfterChangesKeepsReport()
        try checkSettingsPersistence()
        try checkLocalizationTables()
    }

    @MainActor
    private static func checkPreviewAndConfirmationCancel() async throws {
        let fixture = try Fixture.create(fileCount: 3)
        defer { fixture.cleanup() }
        let controller = OperationController(
            loadPreview: { try fixture.operation.preview() },
            apply: { context in try await fixture.operation.apply(context) }
        )
        await controller.load()
        guard case .previewReady(let preview) = controller.phase else {
            throw CheckFailure(description: "Expected a ready preview, got \(controller.phase)")
        }
        try require(preview.items.map(\.id) == fixture.names,
                    "Preview items differ from the fixture")
        try require(try fixture.remainingFileNames() == fixture.names,
                    "The dry-run preview changed the fixture data")

        controller.requestConfirmation()
        guard case .confirming = controller.phase else {
            throw CheckFailure(description: "Expected the confirmation step")
        }
        controller.cancelConfirmation()
        guard case .previewReady = controller.phase else {
            throw CheckFailure(description: "Cancelling the confirmation must return to the preview")
        }
        try require(try fixture.remainingFileNames() == fixture.names,
                    "Cancelling the confirmation changed the fixture data")
    }

    @MainActor
    private static func checkApplyWithoutHandler() async throws {
        let fixture = try Fixture.create(fileCount: 2)
        defer { fixture.cleanup() }
        let controller = OperationController(loadPreview: { try fixture.operation.preview() })
        try require(!controller.canApply,
                    "A controller without a handler must not offer applying")
        await controller.load()
        controller.requestConfirmation()
        controller.applyConfirmed()
        guard case .confirming = controller.phase else {
            throw CheckFailure(description: "Applying without a handler must not leave the confirmation step")
        }
        try require(try fixture.remainingFileNames() == fixture.names,
                    "Applying without a handler changed the fixture data")
    }

    @MainActor
    private static func checkCancellationDuringApply() async throws {
        let fixture = try Fixture.create(fileCount: 4)
        defer { fixture.cleanup() }
        let controller = OperationController(
            loadPreview: { try fixture.operation.preview() },
            apply: { context in try await fixture.operation.apply(context) }
        )
        await controller.load()
        controller.requestConfirmation()
        controller.applyConfirmed()
        guard case .applying = controller.phase else {
            throw CheckFailure(description: "Expected the applying state")
        }

        let clock = ContinuousClock()
        _ = try await wait(upTo: clock.now + .seconds(5)) {
            (controller.progress?.done ?? 0) >= 1 ? true : nil
        }
        controller.cancel()
        guard case .cancelling = controller.phase else {
            throw CheckFailure(description: "Cancellation must pass through the cancelling state")
        }

        let report = try await wait(upTo: clock.now + .seconds(5)) {
            if case .cancelled(let report) = controller.phase { return report }
            return nil
        }
        try require(report.cancelled, "The final report must mark the run cancelled")
        try require(report.applied.count == 1,
                    "Cancellation must report the partial changes already made")
        try require(report.skipped.isEmpty && report.failures.isEmpty,
                    "Unexpected entries in the cancellation report")

        // Cancellation is complete: no further items are touched.
        try await Task.sleep(for: .milliseconds(250))
        guard case .cancelled = controller.phase else {
            throw CheckFailure(description: "Cancellation did not settle into its final state")
        }
        let remaining = try fixture.remainingFileNames()
        try require(remaining == fixture.names.filter { !report.applied.contains($0) },
                    "The fixture data does not match the cancellation report")
        try require(Set(try fixture.movedFileNames()) == Set(report.applied),
                    "Moved files do not match the cancellation report")
    }

    @MainActor
    private static func checkFullApply() async throws {
        let fixture = try Fixture.create(fileCount: 3)
        defer { fixture.cleanup() }
        let controller = OperationController(
            loadPreview: { try fixture.operation.preview() },
            apply: { context in try await fixture.operation.apply(context) }
        )
        await controller.load()
        controller.requestConfirmation()
        controller.applyConfirmed()
        let report = try await wait(upTo: ContinuousClock().now + .seconds(5)) {
            if case .completed(let report) = controller.phase { return report }
            return nil
        }
        try require(report == OperationReport(applied: fixture.names,
                                              skipped: [],
                                              failures: [:],
                                              cancelled: false),
                    "The completed report must list every fixture item")
        try require(try fixture.remainingFileNames().isEmpty,
                    "The fixture data should be fully moved")
        try require(Set(try fixture.movedFileNames()) == Set(fixture.names),
                    "Moved files differ from the fixture")
    }

    @MainActor
    private static func checkStalePreviewIsDiscarded() async throws {
        let fixture = try Fixture.create(fileCount: 2)
        defer { fixture.cleanup() }
        let calls = Counter()
        let controller = OperationController(loadPreview: {
            if calls.increment() == 1 {
                // The first load is slow; a newer load must replace its result.
                try await Task.sleep(for: .milliseconds(200))
                return OperationPreview(heading: "stale", summary: nil, items: [])
            }
            return OperationPreview(heading: "fresh", summary: nil, items: [])
        })
        let firstLoad = Task { await controller.load() }
        try await Task.sleep(for: .milliseconds(20))
        await controller.load()
        _ = await firstLoad.value
        guard case .previewReady(let preview) = controller.phase,
              preview.heading == "fresh" else {
            throw CheckFailure(description: "A stale preview result must not win: \(controller.phase)")
        }
    }

    @MainActor
    private static func checkApplyStateIsProtected() async throws {
        let fixture = try Fixture.create(fileCount: 3)
        defer { fixture.cleanup() }
        let controller = OperationController(
            loadPreview: { try fixture.operation.preview() },
            apply: { context in try await fixture.operation.apply(context) }
        )
        await controller.load()
        controller.requestConfirmation()
        controller.applyConfirmed()
        guard case .applying = controller.phase else {
            throw CheckFailure(description: "Expected the applying state")
        }
        let clock = ContinuousClock()
        _ = try await wait(upTo: clock.now + .seconds(5)) {
            (controller.progress?.done ?? 0) >= 1 ? true : nil
        }
        // load and reset must not disturb a running apply.
        await controller.load()
        controller.reset()
        guard case .applying = controller.phase else {
            throw CheckFailure(description: "load/reset must not change the phase while applying")
        }
        // The apply still finishes with its full report.
        let report = try await wait(upTo: clock.now + .seconds(5)) {
            if case .completed(let report) = controller.phase { return report }
            return nil
        }
        try require(report.applied == fixture.names,
                    "The protected apply must finish normally")
        try require(try fixture.remainingFileNames().isEmpty,
                    "The protected apply must move every item")
    }

    @MainActor
    private static func checkFailureAfterChangesKeepsReport() async throws {
        let fixture = try Fixture.create(fileCount: 3)
        defer { fixture.cleanup() }
        let controller = OperationController(
            loadPreview: { try fixture.operation.preview() },
            apply: { context in try await fixture.operation.apply(context, failAfterItems: 1) }
        )
        await controller.load()
        controller.requestConfirmation()
        controller.applyConfirmed()
        let (report, message) = try await wait(upTo: ContinuousClock().now + .seconds(5)) {
            if case .failedAfterChanges(let report, let message) = controller.phase {
                return (report, message)
            }
            return nil
        }
        try require(report.applied == [fixture.names[0]],
                    "The failure report must keep the objects already applied")
        try require(report.skipped.isEmpty && report.failures.isEmpty,
                    "Unexpected entries in the failure report")
        try require(!report.cancelled, "An unexpected failure is not a cancellation")
        try require(message == "fixture failure",
                    "The failure message must be preserved")
        try require(try fixture.remainingFileNames() == Array(fixture.names.dropFirst()),
                    "Items after the failure must stay untouched")
    }

    @MainActor
    private static func checkSettingsPersistence() throws {
        let suiteName = "molegui.workflow-check.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure(description: "Could not create a test defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = AppSettings(defaults: defaults)
        try require(fresh.language == .system && fresh.appearance == .system,
                    "Fresh settings must default to System")
        fresh.language = .ru
        fresh.appearance = .dark

        // Simulate relaunch: a new store over the same persisted defaults.
        let relaunched = AppSettings(defaults: defaults)
        try require(relaunched.language == .ru, "The language must survive relaunch")
        try require(relaunched.appearance == .dark, "The appearance must survive relaunch")
        try require(["en", "ru"].contains(relaunched.resolvedLanguageIdentifier),
                    "The resolved language must be EN or RU")

        relaunched.language = .system
        relaunched.appearance = .system
        let reset = AppSettings(defaults: defaults)
        try require(reset.language == .system && reset.appearance == .system,
                    "Resetting the settings must persist")
    }

    private static func checkLocalizationTables() throws {
        guard CommandLine.arguments.count > 1 else {
            throw CheckFailure(description: "Usage: workflow-check <resources-directory>")
        }
        let resourcePath = URL(fileURLWithPath: CommandLine.arguments[1]).path
        let english = L10n.table(language: "en", resourcePath: resourcePath)
        let russian = L10n.table(language: "ru", resourcePath: resourcePath)
        try require(!english.isEmpty && !russian.isEmpty,
                    "Localization tables must not be empty")
        try require(Set(english.keys) == Set(russian.keys),
                    "EN and RU tables must share the same keys")
        try require(english.values.allSatisfy { !$0.isEmpty }, "EN table has empty values")
        try require(russian.values.allSatisfy { !$0.isEmpty }, "RU table has empty values")
        try require(russian.values.contains(where: { value in
            value.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
        }), "The RU table must contain translated text")
        for key in ["sidebar.settings", "settings.language", "probe.installed",
                    "section.notConnected", "history.empty", "operation.apply"] {
            try require(english[key] != nil && russian[key] != nil, "Missing key \(key)")
        }

        let ru = L10n(languageIdentifier: "ru", table: russian, fallbackTable: english)
        try require(ru.string("sidebar.history") == russian["sidebar.history"],
                    "RU strings must resolve")
        let fallback = L10n(languageIdentifier: "ru", table: [:], fallbackTable: english)
        try require(fallback.string("history.empty") == english["history.empty"],
                    "Missing RU strings must fall back to EN")
        try require(ru.string("operation.progress", [2, 5]).contains("2"),
                    "Format arguments must be applied")
        try require(ru.string("missing.key") == "missing.key",
                    "Unknown keys must render as themselves")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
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
        throw CheckFailure(description: "Timed out waiting for the workflow")
    }
}

/// Isolated fixture data: a private directory with plain files. The fixture
/// operation only moves these files into its own `applied` subdirectory.
private struct Fixture {
    let directory: URL
    let names: [String]

    static func create(fileCount: Int) throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-workflow-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let names = (0..<fileCount).map { "fixture-\($0).txt" }
        for name in names {
            try Data("fixture payload \(name)".utf8)
                .write(to: directory.appendingPathComponent(name))
        }
        return Fixture(directory: directory, names: names)
    }

    var operation: FixtureOperation {
        FixtureOperation(directory: directory, fileNames: names)
    }

    func remainingFileNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { names.contains($0) }
            .sorted()
    }

    func movedFileNames() throws -> [String] {
        let applied = directory.appendingPathComponent("applied").path
        guard FileManager.default.fileExists(atPath: applied) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: applied).sorted()
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Stand-in for a real section operation: preview lists the fixture files,
/// apply moves them one by one while reporting progress and honouring
/// cancellation between items.
private struct FixtureOperation {
    let directory: URL
    let fileNames: [String]

    func preview() throws -> OperationPreview {
        let items = try fileNames.map { name in
            let url = directory.appendingPathComponent(name)
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
            return OperationItem(id: name,
                                 label: name,
                                 detail: nil,
                                 size: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return OperationPreview(heading: "Fixture cleanup",
                                summary: "\(fileNames.count) files",
                                items: items)
    }

    func apply(_ context: OperationApplyContext, failAfterItems: Int? = nil) async throws {
        let appliedDirectory = directory.appendingPathComponent("applied")
        try FileManager.default.createDirectory(at: appliedDirectory,
                                                withIntermediateDirectories: false)
        for (index, name) in fileNames.enumerated() {
            try context.checkCancelled()
            try await Task.sleep(for: .milliseconds(60))
            try context.checkCancelled()
            try FileManager.default.moveItem(
                at: directory.appendingPathComponent(name),
                to: appliedDirectory.appendingPathComponent(name)
            )
            context.recordApplied(name)
            context.reportProgress(done: index + 1, current: name)
            if let failAfterItems, index + 1 == failAfterItems {
                throw FixtureFailure()
            }
        }
    }
}

private struct FixtureFailure: Error, CustomStringConvertible {
    let description = "fixture failure"
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}
