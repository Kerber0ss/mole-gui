import AppKit
import Combine
import Foundation

/// Lifecycle of the Optimize scan, apart from the confirm/apply workflow the
/// `OperationController` owns.
enum OptimizeScanState: Equatable {
    case idle
    case scanning
    case ready
    case cancelled
    case failed
}

/// Why an optimize run could not be produced. The interface localizes these;
/// `detail` carries the CLI's own (ANSI-free) text when there is one.
enum OptimizeFailure: Equatable {
    case unavailable
    case timedOut
    case failed(detail: String)
    case launch(String)
    case generic
}

/// The report classification of one task of a finished apply. The CLI does
/// not label which tasks actually changed anything, so the outcome is a
/// heuristic over the task's own lines (`OptimizeModel.classifyTask`); the
/// CLI's summary block is shown separately and is the authoritative count.
enum OptimizeTaskOutcome: Equatable {
    /// The task reported a change.
    case applied
    /// Every success line reported no change (or only information came).
    case unchanged
    /// An attention line: the task needs attention (a skip).
    case needsAttention(detail: String)
    /// An unavailable line (a skip).
    case unavailable(detail: String)
    /// A planned (dry-run marker) line (a skip).
    case planned(detail: String)
    /// An error line.
    case failed(detail: String)
}

/// An error carrying an already-localized message. The controller's failure
/// phase renders `String(describing:)`, so the Optimize loader throws this
/// instead of a raw `MoleError` and the panel shows the localized text.
private struct LocalizedMessage: Error, CustomStringConvertible {
    let description: String
    init(text: String) { description = text }
}

/// A scan result superseded by a newer one; the consumers stay silent.
private struct OptimizeScanStale: Error {}

/// Drives the Optimize section: `mo optimize --dry-run` for the preview and
/// plain `mo optimize` for the confirmed apply — one CLI call, the whole task
/// set (the CLI has no per-task selection and asks for administrator rights
/// itself; the GUI never runs sudo).
///
/// The scan belongs to this model (cancel, generation guard); the confirm →
/// apply → report workflow belongs to the shared `OperationController`. The
/// loader inside the controller runs the same dry-run scan and returns the
/// finished preview; the controller adopts it under its own generation guard,
/// so the panel's Preview / Reload / Try-again buttons behave exactly like the
/// model's own load and a superseded scan can never publish over a newer one.
///
/// Applying is one long CLI call, so the apply handler cannot report per-item
/// progress: the progress bar shows the task total and completes when the CLI
/// returns. Cancelling a running apply kills the CLI child (the phase sink
/// reaches the scanner box), and the run records as cancelled — tasks the CLI
/// already finished are not rolled back, only their report is lost with the
/// killed process.
@MainActor
final class OptimizeModel: ObservableObject {
    // MARK: Published state

    /// The typed preview of the last successful dry run.
    @Published private(set) var preview: OptimizePreviewData?
    @Published private(set) var scanState: OptimizeScanState = .idle
    @Published private(set) var failure: OptimizeFailure?
    /// The post-apply notice: the CLI's exit status and stderr when an apply
    /// with a parsed report ended non-zero or warned. A separate notice —
    /// not another failure — shown under the report panel and carried by the
    /// history record. Cleared when the next load or apply starts and when
    /// the report is dismissed.
    @Published private(set) var applyNotice: String?
    /// Mirrors whether an apply (or its cancellation) is running, for the
    /// view: the Rescan button is disabled while it runs — the controller
    /// would ignore the load anyway, which used to be a silent no-op.
    @Published private(set) var isApplyActive = false

    /// The shared confirm/apply/report workflow.
    let controller: OperationController

    private let history: HistoryModel
    private let scanScannerBox = OptimizeScannerBox()
    private let applyScannerBox = OptimizeScannerBox()
    /// Late-bound self reference: the controller and the observers are built
    /// before every stored property is initialized, so their closures reach
    /// the model through this box instead of capturing `self`.
    private let selfBox = SelfBox()
    private var cancellables: Set<AnyCancellable> = []
    private var generation = 0
    private var lastPhase: OperationPhase?
    private var reloadAfterApply = false
    /// Set before a programmatic `controller.load()` (the post-report reload):
    /// that reload mirrors an action the user already made, so it must not add
    /// another preview row. The next `.previewReady` consumes it; any failure
    /// phase drops it so it cannot eat the following explicit preview.
    private var suppressNextPreviewRecord = false
    /// The confirmed snapshot's task count, captured when an apply starts: the
    /// live preview may be replaced between the confirmation and the record,
    /// and a run without a report did nothing.
    private var confirmedApplyCounts: (itemCount: UInt32, totalBytes: Int64)?
    /// The confirmed preview's task lines, captured when an apply starts: the
    /// history details carry what the run was going to do next to what it made
    /// of it.
    private var confirmedApplyTasks: [(name: String, stepTexts: [String])] = []
    /// The moment the running apply started, for the history record.
    private var applyStartedAt: Date?
    /// True while the apply's CLI really runs: an apply that dies mid-run
    /// (a timeout, a kill) records as partial — the confirmed tasks may have
    /// been applied — instead of as a run that did nothing.
    private var applyCliStarted = false
    /// Localization snapshot for the off-main apply handler and the localized
    /// failure messages. The view refreshes it when the language changes.
    private var localization = L10n(languageIdentifier: "en", table: [:])
    /// Test seams; production leaves them `nil` and detection runs.
    private var executableOverride: String?
    private var homeOverride: String?

    init(history: HistoryModel) {
        self.history = history
        controller = OperationController(
            loadPreview: { [selfBox] in
                // The panel's Preview / Reload / Try-again buttons route
                // here. The shared scan runs and the finished preview is
                // returned; `controller.load` adopts it under its own
                // generation guard, so an overlapping load can never be
                // overridden by this one's stale result.
                guard let self = selfBox.value else { throw CancellationError() }
                return try await self.runScan()
            },
            apply: { [selfBox] context in
                guard let self = selfBox.value else { throw CancellationError() }
                try await self.runApply(context)
            }
        )
        controller.$phase
            .removeDuplicates()
            .sink { [selfBox, applyScannerBox] phase in
                // Cancelling a running apply must kill the CLI child. The
                // sink reaches the lock-guarded box without hopping through
                // the main actor, so the kill is immediate.
                if case .cancelling = phase {
                    applyScannerBox.current?.cancel()
                }
                Task { @MainActor [selfBox] in
                    selfBox.value?.recordPhase(phase)
                }
            }
            .store(in: &cancellables)

        // Cancel the running scan on quit so the Mole child is not orphaned.
        // `queue: nil` delivers the block synchronously during termination.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [selfBox] _ in
            selfBox.value?.cancelRunningScans()
        }
        selfBox.value = self
    }

    // MARK: Loading

    /// Run the dry-run preview through the shared workflow: the controller's
    /// loading window opens, the scan runs (cancelling the previous child,
    /// guarding stale results by generation) and the finished preview is
    /// published.
    func load() async {
        await controller.load()
    }

    /// Test seam variant: pin the executable and the home for this and later
    /// loads.
    func load(executableOverride: String?, homeOverride: String?) async {
        if let executableOverride { self.executableOverride = executableOverride }
        if let homeOverride { self.homeOverride = homeOverride }
        await controller.load()
    }

    /// Cancel a running scan. The child is killed, the model publishes the
    /// cancelled state, and the controller's failure window carries the
    /// localized notice.
    func cancel() {
        scanScannerBox.current?.cancel()
    }

    /// Snapshot the localization table for the off-main apply handler. The
    /// view refreshes it when the language changes.
    func setLocalization(_ l10n: L10n) {
        localization = l10n
    }

    /// The home directory in use (the test seam may override it).
    var homePath: String {
        homeOverride ?? FileManager.default.homeDirectoryForCurrentUser.path
    }

    /// Runs outside the main actor on app termination.
    nonisolated func cancelRunningScans() {
        scanScannerBox.current?.cancel()
        applyScannerBox.current?.cancel()
    }

    // MARK: The scan

    /// The shared scan orchestration. Cancels the previous child, starts a
    /// new scanner and adopts the result only while the generation is
    /// current. Failures and cancellations publish the model-level state and
    /// throw; a superseded scan throws `OptimizeScanStale` so every consumer
    /// stays silent.
    private func runScan() async throws -> OperationPreview {
        generation += 1
        let generation = self.generation
        scanScannerBox.current?.cancel()
        let scanner = OptimizeScanner()
        scanScannerBox.set(scanner)
        failure = nil
        scanState = .scanning
        // A fresh preview supersedes the last apply's notice.
        applyNotice = nil

        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            failure = .unavailable
            scanState = .failed
            throw LocalizedMessage(text: localization.string("optimize.error.unavailable"))
        }
        let home = homePath

        let data: OptimizePreviewData
        do {
            data = try await scanner.run(executable: executable, home: home, dryRun: true)
            try Task.checkCancellation()
        } catch is CancellationError {
            guard generation == self.generation else { throw OptimizeScanStale() }
            scanState = .cancelled
            // The controller's failure window renders the error's description,
            // so a cancellation travels as its localized notice; a cancelled
            // task returns early there and never shows it.
            throw LocalizedMessage(text: localization.string("optimize.cancelled"))
        } catch let error as MoleError {
            guard generation == self.generation else { throw OptimizeScanStale() }
            if case .Cancelled = error {
                scanState = .cancelled
                throw LocalizedMessage(text: localization.string("optimize.cancelled"))
            } else if Task.isCancelled {
                // Cancellation in flight never surfaces as a failure.
                scanState = .cancelled
                throw LocalizedMessage(text: localization.string("optimize.cancelled"))
            }
            let mapped = Self.failure(for: error)
            failure = mapped
            scanState = .failed
            throw LocalizedMessage(text: Self.failureText(mapped, l10n: localization))
        } catch {
            guard generation == self.generation else { throw OptimizeScanStale() }
            guard !Task.isCancelled else {
                scanState = .cancelled
                throw LocalizedMessage(text: localization.string("optimize.cancelled"))
            }
            failure = .generic
            scanState = .failed
            throw LocalizedMessage(text: localization.string("optimize.error.generic"))
        }

        guard generation == self.generation else { throw OptimizeScanStale() }
        preview = data
        scanState = .ready
        return Self.flatOperationPreview(of: data,
                                         heading: localization.string("optimize.heading"))
    }

    // MARK: Apply

    /// The apply handler: runs the whole task set through one `mo optimize`
    /// call (the CLI has no per-task selection) and classifies its report.
    /// The CLI asks for administrator rights itself through its own dialog
    /// and skips the sudo-requiring tasks when they are refused; the GUI never
    /// runs sudo.
    ///
    /// The controller launches the handler detached, so this runs off the
    /// main actor: one hop to the main actor stamps the apply start and takes
    /// the localization snapshot, the executable and the home in use plus the
    /// confirmed task lines, and the CLI call — with its cancellation wiring —
    /// stays off it, so the Cancel button keeps working.
    nonisolated private func runApply(_ context: OperationApplyContext) async throws {
        let (l10n, executable, home) = await MainActor.run {
            self.applyStartedAt = Date()
            self.applyNotice = nil
            self.confirmedApplyCounts = (UInt32(clamping: context.preview.items.count), 0)
            self.confirmedApplyTasks = (self.preview?.tasks ?? [])
                .map { (name: $0.name, stepTexts: $0.lines.map(\.text)) }
            return (self.localization, self.executableOverride ?? MoleCLI.detectExecutable(),
                    self.homePath)
        }
        guard let executable else {
            throw LocalizedMessage(text: l10n.string("optimize.error.unavailable"))
        }

        let scanner = OptimizeScanner()
        applyScannerBox.set(scanner)
        // The phase sink kills the child for cancellations from this point
        // on; a cancellation that raced the confirmation (the sink read the
        // box before this set it) is caught here before the CLI starts.
        try context.checkCancelled()
        // The CLI is one process: the progress bar shows the task total and
        // completes when it returns.
        context.reportProgress(done: 0)
        // Mark that the CLI really runs before it launches: an apply that
        // dies mid-run (a timeout, a kill) records as partial — the
        // confirmed tasks may have been applied — not as a run that did
        // nothing. The flag is set here, after the executable check: a run
        // that never reached the CLI records zeroes and failed as before.
        await MainActor.run { self.applyCliStarted = true }

        let data: OptimizePreviewData
        do {
            data = try await scanner.run(executable: executable, home: home, dryRun: false)
            applyScannerBox.set(nil)
        } catch is CancellationError {
            applyScannerBox.set(nil)
            throw CancellationError()
        } catch let error as MoleError {
            applyScannerBox.set(nil)
            if case .Cancelled = error { throw CancellationError() }
            if Task.isCancelled { throw CancellationError() }
            let mapped = Self.failure(for: error)
            throw LocalizedMessage(text: Self.failureText(mapped, l10n: l10n))
        } catch {
            applyScannerBox.set(nil)
            guard !context.isCancelled else { throw CancellationError() }
            throw LocalizedMessage(text: l10n.string("optimize.error.generic"))
        }

        // The report is real: record what the run made of every task before
        // honouring a cancellation that raced the CLI's completion — a
        // cancelled run still shows what already happened. Repeated task
        // names carry their unique labels so the report entries stay
        // distinct.
        context.reportProgress(done: context.total)
        let labels = Self.taskLabels(data.tasks.map(\.name))
        for (index, task) in data.tasks.enumerated() {
            let label = labels[index]
            switch Self.classifyTask(task) {
            case .applied:
                context.recordApplied(label)
            case .unchanged:
                context.recordSkipped("\(label): \(l10n.string("optimize.skip.unchanged"))")
            case .needsAttention(let detail):
                context.recordSkipped("\(label): \(l10n.string("optimize.skip.needsAttention", [detail]))")
            case .unavailable(let detail):
                context.recordSkipped("\(label): \(l10n.string("optimize.skip.unavailable", [detail]))")
            case .planned(let detail):
                context.recordSkipped("\(label): \(l10n.string("optimize.skip.planned", [detail]))")
            case .failed(let detail):
                context.recordFailure(label, detail)
            }
        }
        // A parsed report that ends non-zero keeps its exit status and stderr
        // as a separate notice — not another failure — for the interface and
        // the history record.
        let notice = Self.applyNotice(data, l10n: l10n)
        await MainActor.run { self.applyNotice = notice }
        try context.checkCancelled()
    }

    // MARK: History recording

    /// Record the workflow phases. A phase published twice with the same
    /// value is not a new event, and returning from the confirmation step
    /// re-publishes the preview without recording it again.
    private func recordPhase(_ phase: OperationPhase) {
        let previous = lastPhase
        lastPhase = phase
        // The view's Rescan button follows the live apply state.
        isApplyActive = Self.phaseIsActive(phase)
        switch phase {
        case .previewLoading:
            // A fresh load supersedes any pending post-report reload.
            reloadAfterApply = false
        case .previewReady:
            guard case .previewLoading = previous else { return }
            // A programmatic reload (the post-report refresh) mirrors an
            // action the user already made: no extra history row.
            if suppressNextPreviewRecord {
                suppressNextPreviewRecord = false
                return
            }
            recordPreview()
        case .completed(let report):
            reloadAfterApply = true
            recordApply(status: "applied", report: report, message: nil)
        case .cancelled(let report):
            suppressNextPreviewRecord = false
            reloadAfterApply = true
            recordApply(status: "cancelled", report: report, message: nil)
        case .failed(let message):
            suppressNextPreviewRecord = false
            reloadAfterApply = true
            // A scan cancelled through its own button lands here too; the
            // model already published the cancelled state. An apply whose
            // CLI ran but produced no report (a timeout, a killed run)
            // records as partial: the confirmed tasks may have been
            // applied. An error before the CLI launched stays failed with
            // zeroes.
            let status: String
            if scanState == .cancelled {
                status = "cancelled"
            } else if applyCliStarted {
                status = "partial"
            } else {
                status = "failed"
            }
            recordApply(status: status, report: nil, message: message)
        case .failedAfterChanges(let report, let message):
            suppressNextPreviewRecord = false
            reloadAfterApply = true
            recordApply(status: "partial", report: report, message: message)
        case .applying(let preview):
            // Fallback only: `runApply` captures the confirmed counts where
            // the apply actually starts; this covers a run cancelled before
            // the handler begins. The values match the handler's, so a late
            // event never overwrites them with something different.
            if confirmedApplyCounts == nil {
                confirmedApplyCounts = (UInt32(clamping: preview.items.count), 0)
            }
        case .idle:
            // The report was dismissed: the notice goes with it, and the
            // preview reloads so the interface reflects what the run
            // actually did. The reload is programmatic.
            applyNotice = nil
            if reloadAfterApply {
                reloadAfterApply = false
                suppressNextPreviewRecord = true
                Task { [weak self] in await self?.controller.load() }
            }
        case .confirming, .cancelling:
            break
        }
    }

    /// Whether a phase carries a running apply or cancellation.
    private static func phaseIsActive(_ phase: OperationPhase) -> Bool {
        switch phase {
        case .applying, .cancelling:
            return true
        case .idle, .previewLoading, .previewReady, .confirming,
             .cancelled, .completed, .failed, .failedAfterChanges:
            return false
        }
    }

    private func recordPreview() {
        let now = Self.timestamp(Date())
        history.record(section: "optimize", status: "preview",
                       startedAt: now, finishedAt: now,
                       itemCount: UInt32(clamping: preview?.tasks.count ?? 0),
                       totalBytes: 0,
                       appliedCount: 0, skippedCount: 0, failedCount: 0,
                       message: preview?.summaryLines.first,
                       // The task lines themselves: what the preview would do.
                       details: (preview?.tasks ?? []).map {
                           Self.taskDetail(name: $0.name, stepTexts: $0.lines.map(\.text))
                       })
    }

    private func recordApply(status: String, report: OperationReport?, message: String?) {
        let startedAt = applyStartedAt.map(Self.timestamp) ?? Self.timestamp(Date())
        applyStartedAt = nil
        // The counts describe the confirmed snapshot the run actually
        // applied. Without a report the CLI never ran (a preview failure or
        // a cancel before it launched): the run did nothing, so it records
        // zeroes. The CLI ran but produced no report (a timeout, a killed
        // run): the confirmed tasks may have been applied, so they are
        // recorded as the run's items — partial, never zeroes. The live
        // preview may have been replaced since the confirmation and is
        // never consulted.
        let counts: (itemCount: UInt32, totalBytes: Int64)
        if report == nil {
            counts = applyCliStarted ? (confirmedApplyCounts ?? (0, 0)) : (0, 0)
        } else {
            counts = confirmedApplyCounts ?? (0, 0)
        }
        confirmedApplyCounts = nil
        var details: [String] = []
        var applied = 0
        var skipped = 0
        var failed = 0
        if let report {
            applied = report.applied.count
            skipped = report.skipped.count
            failed = report.failures.count
            // The confirmed preview's task lines first, then what the run
            // made of them.
            details = confirmedApplyTasks.map {
                Self.taskDetail(name: $0.name, stepTexts: $0.stepTexts)
            } + report.applied.map { "applied: \($0)" }
                + report.skipped.map { "skipped: \($0)" }
                + report.failures.sorted { $0.key < $1.key }
                    .map { "failed: \($0.key): \($0.value)" }
        } else if applyCliStarted {
            // No report: the confirmed task lines are what the history
            // carries of a run whose CLI died mid-way.
            details = confirmedApplyTasks.map {
                Self.taskDetail(name: $0.name, stepTexts: $0.stepTexts)
            }
        }
        // The exit-status/stderr notice travels with the record. The failure
        // message wins when both exist; a run that fails before the CLI
        // parsed anything never carries a notice.
        if let applyNotice {
            details.insert("notice: \(applyNotice)", at: 0)
        }
        let recordMessage = message ?? applyNotice
        confirmedApplyTasks = []
        applyCliStarted = false
        history.record(section: "optimize", status: status,
                       startedAt: startedAt, finishedAt: Self.timestamp(Date()),
                       itemCount: counts.itemCount,
                       totalBytes: counts.totalBytes,
                       appliedCount: UInt32(clamping: applied),
                       skippedCount: UInt32(clamping: skipped),
                       failedCount: UInt32(clamping: failed),
                       message: recordMessage,
                       details: details)
    }

    private static let timestampFormatter = ISO8601DateFormatter()

    private static func timestamp(_ date: Date) -> String {
        timestampFormatter.string(from: date)
    }

    // MARK: Report classification (pure helpers, exercised by OptimizeCheck)

    /// The words and phrases the CLI's own success lines use when a task
    /// found its target already in good shape. The CLI does not label
    /// applied vs unchanged per task, so the split in the report is a
    /// heuristic over its text; the CLI summary is shown separately and is
    /// the authoritative count. Matching is whole-word (see
    /// `isUnchangedMessage`): "clean" matches "already clean" but not
    /// "1.2 GB cleaned", which is a change.
    nonisolated static let unchangedMarkers: [String] = [
        "already", "healthy", "optimal", "clean", "not found", "skipped",
        "valid", "verified", "up to date", "none", "unchanged", "current",
        "nothing",
    ]

    /// Whether a success line reports no change (the heuristic's
    /// vocabulary). Matching is whole-word after punctuation is normalized
    /// away, so "clean" matches "already clean" but not "1.2 GB cleaned"; a
    /// line starting with "no " ("No legacy overrides found") reports the
    /// absence of work.
    nonisolated static func isUnchangedMessage(_ text: String) -> Bool {
        let normalized = Self.normalizingWords(text)
        if normalized.hasPrefix("no ") { return true }
        let padded = " " + normalized + " "
        return unchangedMarkers.contains { padded.contains(" \($0) ") }
    }

    /// The text lowercased with every non-letter/digit character replaced by
    /// a single space, so whole-word matching survives punctuation and
    /// decimal points ("1.2 GB cleaned" normalizes to "1 2 gb cleaned").
    nonisolated static func normalizingWords(_ text: String) -> String {
        var out = String()
        out.reserveCapacity(text.count)
        var previousWasSpace = false
        for character in text.lowercased() {
            if character.isLetter || character.isNumber {
                out.append(character)
                previousWasSpace = false
            } else if !previousWasSpace {
                out.append(" ")
                previousWasSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }

    /// The report classification of one task of a finished apply.
    ///
    /// The priority follows the report's own signals, strongest first: an
    /// error line is a failure; a success line that reports a change is
    /// applied (a task that did work while also warning counts as applied);
    /// an attention line is a skip that needs attention; unavailable and
    /// planned lines are skips; a task whose success lines all report no
    /// change — or that carried only informational lines — is unchanged. The
    /// CLI does not mark which tasks actually changed anything, so this is an
    /// inference from its text; the CLI summary is shown separately.
    nonisolated static func classifyTask(_ task: OptimizeTask) -> OptimizeTaskOutcome {
        let failed = task.lines.filter { $0.kind == .failed }.map(\.text)
        if !failed.isEmpty {
            return .failed(detail: failed.joined(separator: " · "))
        }
        // A change wins over the softer signals: ✓ with a ◎ beside it is
        // still applied.
        let success = task.lines.filter { $0.kind == .success }.map(\.text)
        if success.contains(where: { !isUnchangedMessage($0) }) {
            return .applied
        }
        let attention = task.lines.filter { $0.kind == .attention }.map(\.text)
        if !attention.isEmpty {
            return .needsAttention(detail: attention.joined(separator: " · "))
        }
        let unavailable = task.lines.filter { $0.kind == .unavailable }.map(\.text)
        if !unavailable.isEmpty {
            return .unavailable(detail: unavailable.joined(separator: " · "))
        }
        let planned = task.lines.filter { $0.kind == .planned }.map(\.text)
        if !planned.isEmpty {
            return .planned(detail: planned.joined(separator: " · "))
        }
        return .unchanged
    }

    /// The display name of a task: the CLI reports its tasks in English, and
    /// the interface speaks the user's language for the ones the packaged
    /// report carries (hig42-design typography §1.3 — the interface's own
    /// strings are localized). A task the map does not know keeps the CLI's
    /// own name: an honest string beats a guessed translation.
    nonisolated static func displayName(_ name: String, l10n: L10n) -> String {
        switch name {
        case "Finder Cache Refresh":
            return l10n.string("optimize.task.finderCacheRefresh")
        case "App State Cleanup":
            return l10n.string("optimize.task.appStateCleanup")
        case "Broken Config Repair":
            return l10n.string("optimize.task.brokenConfigRepair")
        case "Network Cache Refresh":
            return l10n.string("optimize.task.networkCacheRefresh")
        case "Database Optimization":
            return l10n.string("optimize.task.databaseOptimization")
        case "Prevent Finder .DS_Store":
            return l10n.string("optimize.task.preventDSStore")
        case "Legacy Overrides":
            return l10n.string("optimize.task.legacyOverrides")
        case "Network Stack Refresh":
            return l10n.string("optimize.task.networkStackRefresh")
        case "Permission Repair":
            return l10n.string("optimize.task.permissionRepair")
        case "Spotlight Optimization":
            return l10n.string("optimize.task.spotlightOptimization")
        case "Spotlight Orphan Rules":
            return l10n.string("optimize.task.spotlightOrphanRules")
        case "Periodic Maintenance":
            return l10n.string("optimize.task.periodicMaintenance")
        case "Shared File Lists":
            return l10n.string("optimize.task.sharedFileLists")
        case "Disk Health":
            return l10n.string("optimize.task.diskHealth")
        case "Login Items":
            return l10n.string("optimize.task.loginItems")
        case "Quarantine Database Cleanup":
            return l10n.string("optimize.task.quarantineDatabaseCleanup")
        case "Launch Agents Cleanup":
            return l10n.string("optimize.task.launchAgentsCleanup")
        case "Notifications":
            return l10n.string("optimize.task.notifications")
        case "Usage Data":
            return l10n.string("optimize.task.usageData")
        default:
            return name
        }
    }

    /// The display labels of a task list, unique among its siblings: a
    /// repeated name carries a ` · #2` (then ` · #3`) suffix so item
    /// identities, report entries and failure keys stay distinct.
    nonisolated static func taskLabels(_ names: [String]) -> [String] {
        var counts: [String: Int] = [:]
        return names.map { name in
            let occurrence = counts[name, default: 0] + 1
            counts[name] = occurrence
            return occurrence == 1 ? name : "\(name) · #\(occurrence)"
        }
    }

    /// One history detail line: a task and the CLI's own step texts for it.
    nonisolated static func taskDetail(name: String, stepTexts: [String]) -> String {
        stepTexts.isEmpty ? name : "\(name): \(stepTexts.joined(separator: " · "))"
    }

    /// The post-apply notice: the CLI's exit status and stderr when an apply
    /// with a parsed report ended non-zero or warned; `nil` when the apply
    /// was clean. A separate notice — the failed-task counter is not
    /// touched.
    nonisolated static func applyNotice(_ data: OptimizePreviewData, l10n: L10n) -> String? {
        var parts: [String] = []
        if let exitStatus = data.exitStatus {
            parts.append(l10n.string("optimize.apply.exitNotice",
                                     [exitStatusText(exitStatus)]))
        }
        let stderr = data.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty {
            parts.append(l10n.string("optimize.apply.stderrNotice", [stderr]))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// The human-readable exit status behind the child's own string: Rust's
    /// `ExitStatus` renders as "exit status: 1", and the notice shows the
    /// bare number when the string carries one.
    nonisolated static func exitStatusText(_ raw: String) -> String {
        let status = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let number = status.split(separator: " ").last, !number.isEmpty else {
            return status
        }
        return String(number)
    }

    /// The flat `OperationPreview` the shared workflow confirms and applies:
    /// one item per task, labelled by its name — repeated names carry a
    /// unique ` · #2`-style suffix so the item identities stay distinct —
    /// with the task's own line texts as the detail. The heading is the
    /// section's localized name.
    static func flatOperationPreview(of data: OptimizePreviewData,
                                     heading: String) -> OperationPreview {
        let labels = Self.taskLabels(data.tasks.map(\.name))
        let items = data.tasks.enumerated().map { index, task in
            let detail = task.lines.map(\.text).joined(separator: " · ")
            return OperationItem(id: labels[index],
                                 label: labels[index],
                                 detail: detail.isEmpty ? nil : detail,
                                 size: nil)
        }
        return OperationPreview(heading: heading,
                                summary: data.summaryLines.isEmpty
                                    ? nil : data.summaryLines.joined(separator: " · "),
                                items: items)
    }

    /// `nonisolated`: the detached apply handler maps its failures off the
    /// main actor.
    nonisolated private static func failure(for error: Error) -> OptimizeFailure {
        guard let error = error as? MoleError else { return .generic }
        switch error {
        case .NotFound:
            return .unavailable
        case .TimedOut:
            return .timedOut
        case .Failed(_, let detail):
            return .failed(detail: detail)
        case .Launch(let detail):
            return .launch(detail)
        case .InvalidPath(let detail):
            return .failed(detail: detail)
        case .RelativePath, .Cancelled, .MissingVersion, .Parse, .Storage,
             .ApplyDisabled, .StalePreview, .ExclusionNotInPreview:
            return .generic
        }
    }

    /// The localized text of a run failure, for the controller's failure
    /// phase and the history record. `nonisolated`: the detached apply
    /// handler localizes its failures off the main actor.
    nonisolated static func failureText(_ failure: OptimizeFailure, l10n: L10n) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("optimize.error.unavailable")
        case .timedOut:
            return l10n.string("optimize.error.timedOut")
        case .failed(let detail):
            return l10n.string("optimize.error.failed", [detail])
        case .launch(let detail):
            return l10n.string("optimize.error.launch", [detail])
        case .generic:
            return l10n.string("optimize.error.generic")
        }
    }
}

/// Lock-guarded holder for a live scanner so the cancellation paths (the
/// controller's phase sink, the termination observer) can reach it without
/// hopping through the main actor.
private final class OptimizeScannerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: OptimizeScanner?

    func set(_ scanner: OptimizeScanner?) {
        lock.lock()
        value = scanner
        lock.unlock()
    }

    var current: OptimizeScanner? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// A weak late-bound self reference for the init-time closures: they are
/// created before every stored property is initialized, so they cannot
/// capture `self` directly.
private final class SelfBox: @unchecked Sendable {
    weak var value: OptimizeModel?
}