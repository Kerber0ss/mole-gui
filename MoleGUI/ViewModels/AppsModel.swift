import AppKit
import Combine
import Darwin
import Foundation

/// Lifecycle of the Apps catalog scan, apart from the confirm/apply workflow
/// the `OperationController` owns.
enum AppsScanState: Equatable {
    case idle
    case scanning
    case ready
    case cancelled
    case failed
}

/// Why an app catalog could not be listed. The interface localizes these;
/// `detail` carries the CLI's own (ANSI-free) text when there is one.
enum AppsFailure: Equatable {
    case unavailable
    case timedOut
    case failed(detail: String)
    case launch(String)
    case generic
}

/// How the catalog list is ordered.
enum AppsSortMode: CaseIterable, Hashable {
    case name
    case size
}

/// Why an item cannot move to the Trash right now. The interface localizes
/// each reason and the apply report carries it per item.
enum AppsSkipReason: Equatable {
    /// Not an absolute, standardizable path (or it still holds `..`).
    case relativePath
    /// The object is gone; a missing object is skipped, never an error.
    case missing
    /// A symbolic link; the Trash move applies to regular objects only.
    case symlink
    /// A protected system root or one of its descendants.
    case protectedRoot
    /// Inside the Trash — the GUI never applies Trash contents.
    case trash
    /// The object changed since the preview (identity or type mismatch, or
    /// no snapshot identity): a fresh preview is required.
    case changed
    /// A Homebrew Cask: Mole GUI is preview-only for Casks and moves nothing.
    case cask
    /// The application itself is still running.
    case running
    /// The object needs admin rights the session did not get (a refused sudo
    /// dialog, or a rename the session still could not perform): it stays
    /// where it is and the report says so.
    case adminRequired
}

/// The identifiers of the running applications: bundle identifiers and the
/// canonical paths of their bundles. Feeds the Running badge and the
/// apply-time gate.
struct RunningAppsSnapshot: Equatable {
    let bundleIDs: Set<String>
    let canonicalPaths: Set<String>
}

/// The catalog identity of an application is its bundle path: unique per
/// application and stable across refreshes.
extension AppEntry: Identifiable {
    public var id: String { path }
}

/// An error carrying an already-localized message. The controller's failure
/// phase renders `String(describing:)`, so the Apps loader throws this
/// instead of a raw `MoleError` and the panel shows the localized text.
private struct LocalizedMessage: Error, CustomStringConvertible {
    let description: String
    init(text: String) { description = text }
}

/// A preview superseded by a newer one (another selection or another load);
/// the consumers stay silent.
private struct AppsPreviewStale: Error {}

/// Lock-guarded preview-time snapshot: the object state the confirmed
/// preview was checked against. The apply handler reads it off the main
/// actor and re-validates every item before moving it.
final class AppsApplyStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: CleanObjectSnapshot] = [:]
    private var adminRequired: Set<String> = []

    func set(objects: [String: CleanObjectSnapshot], adminRequired: Set<String>) {
        lock.lock()
        self.objects = objects
        self.adminRequired = adminRequired
        lock.unlock()
    }

    func snapshot() -> [String: CleanObjectSnapshot] {
        lock.lock()
        defer { lock.unlock() }
        return objects
    }

    /// The preview-time measurement of objects the user cannot move to the
    /// Trash alone (a root-owned object, an immutable flag, an unwritable
    /// parent): they go through the privileged pty session.
    func adminPaths() -> Set<String> {
        lock.lock()
        defer { lock.unlock() }
        return adminRequired
    }
}

/// Drives the Apps section: `mo uninstall --list` for the catalog and
/// `mo uninstall --dry-run NAME` for the per-app removal preview, with the
/// system Trash as the only removal path.
///
/// The catalog scan belongs to this model (cancel, generation guard); the
/// per-app confirm → apply → report workflow belongs to a shared
/// `OperationController` created per selection — a Homebrew Cask gets one
/// **without** an apply handler, so the panel never offers applying it
/// (Mole GUI is preview-only for Casks: the CLI would route their removal
/// through `brew uninstall`, outside the Trash-only rule).
@MainActor
final class AppsModel: ObservableObject {
    // MARK: Published state

    /// The catalog of the last successful list.
    @Published private(set) var apps: [AppEntry] = []
    @Published private(set) var scanState: AppsScanState = .idle
    @Published private(set) var failure: AppsFailure?

    /// The search filter over the catalog: matches the app name and the
    /// bundle identifier, case-insensitively. Owned by the model, not the
    /// view — `visibleApps` is what the interface renders.
    @Published var searchText = ""
    /// The ordering of the catalog list.
    @Published var sortMode: AppsSortMode = .name

    /// The selected catalog entry, if any.
    @Published private(set) var selectedApp: AppEntry?
    /// The per-app confirm/apply workflow of the selected app; `nil` without
    /// a selection. Rebuilt on every selection.
    @Published private(set) var controller: OperationController?
    /// The typed removal preview of the selected app's last successful
    /// preview; its `stdoutText` feeds the CLI-output disclosure. Cleared on
    /// a new selection.
    @Published private(set) var removalPreview: AppRemovalPreview?
    /// The preview items the user cannot move to the Trash alone (B1): the
    /// confirmation names them before applying, and the apply routes exactly
    /// these through the privileged (pty sudo) session instead of the plain
    /// Trash move, so an object that needs admin rights is never a surprise
    /// failure after the fact.
    @Published private(set) var adminRequiredPaths: [String] = []
    /// Mirrors whether the selected app's apply (or its cancellation) is
    /// running, for the view: the catalog rows and the Refresh button are
    /// disabled while it runs.
    @Published private(set) var isApplyActive = false

    private let history: HistoryModel
    private let catalogScannerBox = AppsScannerBox()
    private let previewScannerBox = AppsScannerBox()
    private let applyState = AppsApplyStateBox()
    /// Late-bound self reference: the controller closures are built before
    /// every stored property is initialized, so they reach the model through
    /// this box instead of capturing `self`.
    private let selfBox = SelfBox()
    private var controllerSubscription: AnyCancellable?
    private var generation = 0
    private var previewGeneration = 0
    private var lastPhase: OperationPhase?
    private var reloadAfterApply = false
    /// The confirmed snapshot's counts, captured when an apply starts: the
    /// live preview may be replaced between the confirmation and the record,
    /// and a run without a report moved nothing.
    private var confirmedApplyCounts: (itemCount: UInt32, totalBytes: Int64)?
    /// The moment the running apply started, for the history record.
    private var applyStartedAt: Date?
    /// Localization snapshot for the off-main apply handler and the localized
    /// failure messages. The view refreshes it when the language changes.
    private var localization = L10n(languageIdentifier: "en", table: [:])
    /// The running identifiers as of the last catalog publish, selection or
    /// apply start.
    private var running = RunningAppsSnapshot(bundleIDs: [], canonicalPaths: [])
    /// Test seams; production leaves them `nil` and detection runs.
    private var executableOverride: String?
    private var homeOverride: String?
    private var runningOverride: RunningAppsSnapshot?

    init(history: HistoryModel) {
        self.history = history

        // Cancel the running scans on quit so the Mole children are not
        // orphaned. `queue: nil` delivers the block synchronously during
        // termination. The observer is built before every stored property is
        // initialized, so it reaches the model through the box.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [selfBox] _ in
            selfBox.value?.cancelRunningScans()
        }
        selfBox.value = self
    }

    /// Whether an apply (or its cancellation) is running **right now**, read
    /// from the live controller phase: no published mirror can lag the
    /// synchronous transitions inside `select` and `runList`. While it runs
    /// the selection and the catalog loads are ignored, so the running
    /// controller keeps its report, progress and history record.
    private var applyInFlight: Bool {
        Self.applyActive(controller?.phase ?? .idle)
    }

    // MARK: Catalog loading

    /// Run `mo uninstall --list`: the previous child is cancelled, stale
    /// results are discarded by generation and the running identifiers are
    /// refreshed with the new catalog. Ignored while an apply (or its
    /// cancellation) is running: the catalog is republished after the run
    /// reports (the post-report refresh) — refreshing over a running apply
    /// would lose its selection, report and history record.
    func load() async {
        guard !applyInFlight else { return }
        await runList()
    }

    /// Test seam variant: pin the executable and the home for this and later
    /// loads. Ignored while an apply (or its cancellation) is running, like
    /// `load()`.
    func load(executableOverride: String?, homeOverride: String?) async {
        guard !applyInFlight else { return }
        if let executableOverride { self.executableOverride = executableOverride }
        if let homeOverride { self.homeOverride = homeOverride }
        await runList()
    }

    /// Cancel a running catalog scan. The child is killed and the model
    /// publishes the cancelled state.
    func cancel() {
        catalogScannerBox.current?.cancel()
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
        catalogScannerBox.current?.cancel()
        previewScannerBox.current?.cancel()
    }

    private func runList() async {
        generation += 1
        let generation = self.generation
        catalogScannerBox.current?.cancel()
        let scanner = AppsScanner()
        catalogScannerBox.set(scanner)
        failure = nil
        scanState = .scanning

        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            failure = .unavailable
            scanState = .failed
            return
        }

        let data: [AppEntry]
        do {
            data = try await scanner.list(executable: executable)
            try Task.checkCancellation()
        } catch is CancellationError {
            guard generation == self.generation else { return }
            scanState = .cancelled
            return
        } catch let error as MoleError {
            guard generation == self.generation else { return }
            if case .Cancelled = error {
                scanState = .cancelled
                return
            } else if Task.isCancelled {
                // Cancellation in flight never surfaces as a failure.
                scanState = .cancelled
                return
            }
            failure = Self.failure(for: error)
            scanState = .failed
            return
        } catch {
            guard generation == self.generation else { return }
            guard !Task.isCancelled else {
                scanState = .cancelled
                return
            }
            failure = .generic
            scanState = .failed
            return
        }

        guard generation == self.generation else { return }
        adoptCatalog(data)
    }

    /// Publish a successful catalog: the entries, the ready state and the
    /// refreshed running identifiers. A selected app the fresh catalog no
    /// longer lists is deselected; one it still lists is refreshed in place
    /// (its controller keeps the preview the user built).
    private func adoptCatalog(_ data: [AppEntry]) {
        apps = data
        scanState = .ready
        refreshRunningSnapshot()
        if let selected = selectedApp {
            if let fresh = data.first(where: { $0.path == selected.path }) {
                selectedApp = fresh
            } else {
                select(nil)
            }
        }
    }

    // MARK: Search and sorting (the model, not the view)

    /// The catalog entries that pass the search filter, in the selected
    /// order. The search matches the app name and the bundle identifier;
    /// the size order puts the largest first and an unknown size last.
    var visibleApps: [AppEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let filtered = query.isEmpty ? apps : apps.filter { entry in
            entry.name.localizedCaseInsensitiveContains(query)
                || (entry.bundleId?.localizedCaseInsensitiveContains(query) ?? false)
        }
        switch sortMode {
        case .name:
            return filtered.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        case .size:
            return filtered.sorted { lhs, rhs in
                switch (lhs.sizeBytes, rhs.sizeBytes) {
                case let (left?, right?):
                    if left != right { return left > right }
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                case (_?, nil):
                    return true
                case (nil, _?):
                    return false
                case (nil, nil):
                    return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
                }
            }
        }
    }

    // MARK: Selection

    /// Select a catalog entry and build its workflow. The controller is
    /// created per selection: a Homebrew Cask gets one **without** an apply
    /// handler, so the panel never offers applying it. Any in-flight preview
    /// of another app is invalidated by the generation bump. Ignored while an
    /// apply (or its cancellation) is running: the selection would drop the
    /// running controller — its report, progress and history record — while
    /// its moves keep going.
    func select(_ entry: AppEntry?) {
        guard !applyInFlight else { return }
        selectedApp = entry
        removalPreview = nil
        adminRequiredPaths = []
        lastPhase = nil
        previewGeneration += 1
        controllerSubscription?.cancel()
        controllerSubscription = nil
        refreshRunningSnapshot()

        guard let entry else {
            controller = nil
            return
        }

        // A Homebrew Cask gets the controller **without** an apply handler:
        // the panel never offers applying it. The explicit type annotation
        // keeps the type-checker off its ternary-closure cliff.
        let applyHandler: (@Sendable (OperationApplyContext) async throws -> Void)?
        if entry.source == "Homebrew" {
            applyHandler = nil
        } else {
            applyHandler = { [selfBox] context in
                guard let self = selfBox.value else { throw CancellationError() }
                try await self.runApply(context, entry: entry)
            }
        }
        let controller = OperationController(
            loadPreview: { [selfBox] in
                // The panel's Preview / Reload / Try-again buttons route
                // here; the finished preview is returned and the controller
                // adopts it under its own generation guard.
                guard let self = selfBox.value else { throw CancellationError() }
                return try await self.runPreview(for: entry)
            },
            apply: applyHandler
        )
        // The subscription follows the controller: a superseded controller
        // stops reporting, so its stale preview failure never lands in the
        // history of the app the user moved on to. `dropFirst` removes the
        // synthetic initial `.idle` the publisher emits on subscription: it
        // is not a real workflow event, and letting it consume a pending
        // post-report reload would fire a catalog refresh (and its stale
        // deselection) over the new controller's first preview. A later
        // `.idle` (the report dismissal) is real and reaches `recordPhase`.
        controllerSubscription = controller.$phase
            .removeDuplicates()
            .dropFirst()
            .sink { [selfBox] phase in
                Task { @MainActor [selfBox] in
                    let model = selfBox.value
                    // The view's disabled state mirrors the live phase; the
                    // guards themselves read the phase directly, so a lag
                    // here can never let a selection through mid-apply.
                    model?.isApplyActive = Self.applyActive(phase)
                    model?.recordPhase(phase)
                }
            }
        self.controller = controller
    }

    /// Whether a phase carries a running apply or cancellation.
    private static func applyActive(_ phase: OperationPhase) -> Bool {
        if case .applying = phase { return true }
        if case .cancelling = phase { return true }
        return false
    }

    /// Whether an entry is a running application (badge and apply-time
    /// gate): by bundle identifier or by the canonical path of its bundle.
    func isRunning(_ entry: AppEntry) -> Bool {
        Self.isEntryRunning(entry, snapshot: running)
    }

    /// Whether the entry lives under `/System` (badge).
    func isSystem(_ entry: AppEntry) -> Bool {
        entry.path == "/System" || entry.path.hasPrefix("/System/")
    }

    /// Whether the entry came from Homebrew (badge; Casks are preview-only).
    func isHomebrew(_ entry: AppEntry) -> Bool {
        entry.source == "Homebrew"
    }

    // MARK: Test seams for the running applications

    /// Replace the live NSWorkspace detection with fixed identifier sets;
    /// `nil` restores detection. The refresh also updates the badge state.
    func setRunningApps(_ snapshot: RunningAppsSnapshot?) {
        runningOverride = snapshot
        refreshRunningSnapshot()
    }

    private func refreshRunningSnapshot() {
        running = runningOverride ?? Self.detectRunningApps()
    }

    private static func detectRunningApps() -> RunningAppsSnapshot {
        var bundleIDs: Set<String> = []
        var canonicalPaths: Set<String> = []
        for application in NSWorkspace.shared.runningApplications {
            if let bundleId = application.bundleIdentifier {
                bundleIDs.insert(bundleId)
            }
            if let url = application.bundleURL {
                canonicalPaths.insert(CleanModel.canonicalPath(url.path))
            }
        }
        return RunningAppsSnapshot(bundleIDs: bundleIDs, canonicalPaths: canonicalPaths)
    }

    // MARK: The per-app preview

    /// The preview handler of one controller: runs `mo uninstall --dry-run
    /// NAME`, measures the preview-time object state off the main actor and
    /// returns the flat `OperationPreview` for the controller to adopt.
    /// Failures and cancellations throw the localized text; a superseded
    /// preview throws `AppsPreviewStale` so every consumer stays silent.
    private func runPreview(for entry: AppEntry) async throws -> OperationPreview {
        previewGeneration += 1
        let generation = self.previewGeneration
        previewScannerBox.current?.cancel()
        let scanner = AppsScanner()
        previewScannerBox.set(scanner)

        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            throw LocalizedMessage(text: localization.string("apps.error.unavailable"))
        }
        let home = homePath

        let data: AppRemovalPreview
        do {
            data = try await scanner.preview(executable: executable,
                                             uninstallName: entry.uninstallName)
            try Task.checkCancellation()
        } catch is CancellationError {
            guard generation == self.previewGeneration else { throw AppsPreviewStale() }
            throw LocalizedMessage(text: localization.string("apps.cancelled"))
        } catch let error as MoleError {
            guard generation == self.previewGeneration else { throw AppsPreviewStale() }
            if case .Cancelled = error {
                throw LocalizedMessage(text: localization.string("apps.cancelled"))
            } else if Task.isCancelled {
                throw LocalizedMessage(text: localization.string("apps.cancelled"))
            }
            let mapped = Self.failure(for: error)
            throw LocalizedMessage(text: Self.failureText(mapped, l10n: localization))
        } catch {
            guard generation == self.previewGeneration else { throw AppsPreviewStale() }
            guard !Task.isCancelled else {
                throw LocalizedMessage(text: localization.string("apps.cancelled"))
            }
            throw LocalizedMessage(text: localization.string("apps.error.generic"))
        }

        guard generation == self.previewGeneration else { throw AppsPreviewStale() }
        // A name that matched several applications is ambiguous: the plan
        // carries other apps' bundles — possibly running ones or Casks — and
        // the entry-level gates only know the selected app. Publish nothing
        // (the typed preview and the object snapshot stay as they were); the
        // controller's failure phase shows the localized notice, so the run
        // can never be confirmed.
        guard data.matchedCount <= 1 else {
            throw LocalizedMessage(text: localization.string(
                "apps.error.ambiguous", [Int(data.matchedCount)]))
        }
        // Measure the preview-time object state off the main actor: the
        // interface must stay responsive. The generation guard is
        // re-checked after the await so a superseded preview publishes
        // nothing.
        let paths = data.items.map { Self.expandingHome($0.path, home: home) }
        let measured = await Task.detached {
            Self.measure(paths: paths)
        }.value
        guard generation == self.previewGeneration else { throw AppsPreviewStale() }
        removalPreview = data
        adminRequiredPaths = measured.adminRequired.sorted()
        applyState.set(objects: measured.objects,
                       adminRequired: measured.adminRequired)
        return Self.flatPreview(of: data, entry: entry, home: home,
                                modified: measured.modified)
    }

    // MARK: Apply

    /// The apply handler: moves every confirmed item to the system Trash
    /// after re-validating it against the preview-time snapshot. It uses
    /// only `context.preview` (the confirmed snapshot) and the state box —
    /// never the live preview or the live catalog. The app-level gates run
    /// first: a Homebrew Cask is never moved (the controller normally
    /// carries no handler for it — this is the belt-and-braces gate) and a
    /// running app is not moved while it runs. The running gate runs again
    /// per item inside the loop: a multi-app match can carry another
    /// application's bundle, and that bundle is never moved while it runs
    /// either. Nothing is ever deleted
    /// irreversibly; a failed check skips the item, a filesystem error fails
    /// the item, and cancellation stops between items without rolling back
    /// what already moved.
    ///
    /// The controller launches the handler detached, so this runs off the
    /// main actor: one hop to the main actor stamps the apply start and
    /// takes the localization snapshot, the object state, the home in use
    /// and the running identifiers, and the whole move loop — re-checks
    /// included — stays off it, so progress reporting and the Cancel button
    /// keep working.
    nonisolated private func runApply(_ context: OperationApplyContext, entry: AppEntry) async throws {
        let (l10n, state, adminPaths, home, runningSnapshot) = await MainActor.run {
            self.applyStartedAt = Date()
            self.confirmedApplyCounts = (UInt32(clamping: context.preview.items.count),
                                         self.removalPreview?.totalBytes ?? 0)
            self.refreshRunningSnapshot()
            return (self.localization, self.applyState.snapshot(),
                    self.applyState.adminPaths(),
                    self.homePath, self.running)
        }
        // The probe for the checks: everything below runs off the main
        // actor. `pthread_main_np` (0 off the main thread) has no
        // async-context restriction, unlike `Thread.isMainThread`.
        Self.applyLoopRanOffMain = pthread_main_np() == 0

        let appSkip = Self.appSkipReason(source: entry.source,
                                         running: Self.isEntryRunning(entry,
                                                                      snapshot: runningSnapshot))
        if let appSkip {
            // The whole app is skipped: every confirmed item records the
            // reason and nothing moves.
            for (index, item) in context.preview.items.enumerated() {
                try context.checkCancelled()
                context.recordSkipped("\(item.label): \(Self.skipReasonText(appSkip, l10n: l10n))")
                context.reportProgress(done: index + 1, current: item.detail ?? item.id)
            }
            return
        }

        // The objects the preview measured as needing admin rights (B1): they
        // cannot move through `FileManager.trashItem`, so they collect here
        // and one privileged pty session moves them all after the ordinary
        // loop — the confirmation named them before the apply.
        // Several leftovers can share the last path component (three
        // `com.leonspok.osx.Irvue` containers): a repeated label would make
        // the report ambiguous, so those entries carry their own path.
        let labelCounts = Dictionary(grouping: context.preview.items, by: \.label)
            .mapValues(\.count)
        func entryLabel(_ item: OperationItem) -> String {
            Self.reportLabel(for: item, duplicating: (labelCounts[item.label] ?? 0) > 1,
                             home: home)
        }
        var adminItems: [(index: Int, item: OperationItem)] = []
        for (index, item) in context.preview.items.enumerated() {
            try context.checkCancelled()
            // The per-item belt-and-braces gate: a multi-app match can put
            // another application's bundle in the plan, and the entry-level
            // gate above only knows the selected app. A running bundle is
            // never moved, even when the selected entry itself is not.
            let reason: AppsSkipReason?
            if Self.itemIsRunning(path: item.id, snapshot: runningSnapshot) {
                reason = .running
            } else {
                reason = Self.trashSkipReason(item: item,
                                              snapshot: state[item.id],
                                              home: home)
            }
            if let reason {
                context.recordSkipped("\(entryLabel(item)): \(Self.skipReasonText(reason, l10n: l10n))")
            } else if adminPaths.contains(item.id) {
                adminItems.append((index, item))
                continue
            } else {
                let url = URL(fileURLWithPath: item.id)
                do {
                    // Known limitation (TOCTOU): between this final check and
                    // the move below another process could replace the object;
                    // the window is the few microseconds of the system call.
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    context.recordApplied(entryLabel(item))
                } catch {
                    context.recordFailure(item.id,
                                          l10n.string("apps.apply.failed",
                                                      [error.localizedDescription]))
                }
            }
            context.reportProgress(done: index + 1, current: item.detail ?? item.id)
        }

        guard !adminItems.isEmpty else { return }
        // One sudo session for the whole admin batch — the same pty path
        // Clean uses, so the user sees one system dialog, not one per object.
        // A refused dialog (or a rename the session still cannot perform)
        // leaves the object where it is: the report marks it skipped with the
        // admin reason, never a silent failure.
        var moved: Set<String> = []
        do {
            let result = try await adminTrash(paths: adminItems.map(\.item.id),
                                              home: home)
            moved = Set(result.moved)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as MoleError {
            if case .Cancelled = error { throw CancellationError() }
            moved = []
        } catch {
            moved = []
        }
        for (index, item) in adminItems {
            try context.checkCancelled()
            if moved.contains(item.id) {
                context.recordApplied(entryLabel(item))
            } else {
                context.recordSkipped("\(entryLabel(item)): \(Self.skipReasonText(.adminRequired, l10n: l10n))")
            }
            context.reportProgress(done: index + 1, current: item.detail ?? item.id)
        }
    }

    /// Test probe: records, on the latest apply, whether the apply loop ran
    /// off the main actor. The checks read it after an apply; the interface
    /// ignores it. `nonisolated(unsafe)`: written once per apply from the
    /// detached handler and read by the check afterwards.
    nonisolated(unsafe) static var applyLoopRanOffMain: Bool?

    // MARK: History recording

    /// Record the workflow phases. A phase published twice with the same
    /// value is not a new event, and returning from the confirmation step
    /// re-publishes the preview without recording it again.
    private func recordPhase(_ phase: OperationPhase) {
        let previous = lastPhase
        lastPhase = phase
        switch phase {
        case .previewLoading:
            // A fresh load supersedes any pending post-report reload.
            reloadAfterApply = false
        case .previewReady:
            guard case .previewLoading = previous else { return }
            recordPreview()
        case .completed(let report):
            reloadAfterApply = true
            recordApply(status: "applied", report: report, message: nil)
        case .cancelled(let report):
            reloadAfterApply = true
            recordApply(status: "cancelled", report: report, message: nil)
        case .failed(let message):
            reloadAfterApply = true
            recordApply(status: "failed", report: nil, message: message)
        case .failedAfterChanges(let report, let message):
            reloadAfterApply = true
            recordApply(status: "partial", report: report, message: message)
        case .applying(let preview):
            // The apply's first event on the subscription. Fallback only:
            // `runApply` captures the confirmed counts where the apply
            // actually starts; this covers a run cancelled before the handler
            // begins. The values match the handler's, so a late event never
            // overwrites them with something different.
            if confirmedApplyCounts == nil {
                confirmedApplyCounts = (UInt32(clamping: preview.items.count),
                                        removalPreview?.totalBytes ?? 0)
            }
        case .idle:
            // The report was dismissed: refresh the catalog so the interface
            // reflects what the run actually did (the removed app is gone
            // from the fresh list). The refresh is programmatic.
            if reloadAfterApply {
                reloadAfterApply = false
                Task { [weak self] in await self?.runList() }
            }
        case .confirming, .cancelling:
            break
        }
    }

    private func recordPreview() {
        let now = Self.timestamp(Date())
        let home = homePath
        history.record(section: "apps", status: "preview",
                       startedAt: now, finishedAt: now,
                       itemCount: UInt32(clamping: removalPreview?.items.count ?? 0),
                       totalBytes: removalPreview?.totalBytes ?? 0,
                       appliedCount: 0, skippedCount: 0, failedCount: 0,
                       message: selectedApp?.name,
                       // The plan itself, with the home expanded so the
                       // recorded paths match the confirmed preview: a
                       // preview lists a handful of files.
                       details: (removalPreview?.items ?? [])
                           .map { Self.expandingHome($0.path, home: home) })
    }

    private func recordApply(status: String, report: OperationReport?, message: String?) {
        let startedAt = applyStartedAt.map(Self.timestamp) ?? Self.timestamp(Date())
        applyStartedAt = nil
        // The counts describe the confirmed snapshot the run actually applied;
        // without a report (a preview failure or a cancel before any change)
        // the run moved nothing, so it records zeroes. The live preview may
        // have been replaced since the confirmation and is never consulted.
        let counts: (itemCount: UInt32, totalBytes: Int64)
        if report == nil {
            counts = (0, 0)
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
            details = report.applied.map { "applied: \($0)" }
                + report.skipped.map { "skipped: \($0)" }
                + report.failures.sorted { $0.key < $1.key }
                    .map { "failed: \($0.key): \($0.value)" }
        }
        history.record(section: "apps", status: status,
                       startedAt: startedAt, finishedAt: Self.timestamp(Date()),
                       itemCount: counts.itemCount,
                       totalBytes: counts.totalBytes,
                       appliedCount: UInt32(clamping: applied),
                       skippedCount: UInt32(clamping: skipped),
                       failedCount: UInt32(clamping: failed),
                       message: message,
                       details: details)
    }

    private static let timestampFormatter = ISO8601DateFormatter()

    private static func timestamp(_ date: Date) -> String {
        timestampFormatter.string(from: date)
    }

    // MARK: Apply-time safety (pure helpers, exercised by AppsCheck)

    /// Why an item cannot move to the Trash right now, or `nil` when every
    /// check passes. The order follows the safety rules: the path shape, the
    /// object's existence and link kind, the Trash, protected locations, the
    /// preview-time identity and type. It reads the filesystem only — it
    /// never moves anything, so the checks are testable on their own.
    nonisolated static func trashSkipReason(item: OperationItem,
                                            snapshot: CleanObjectSnapshot?,
                                            home: String) -> AppsSkipReason? {
        guard let path = CleanModel.standardizedApplyPath(item.id) else { return .relativePath }
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey,
                                         .fileResourceIdentifierKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .missing }
        if values.isSymbolicLink == true { return .symlink }
        // The Trash before the generic protected roots: the reason names the
        // Trash itself rather than "a protected location".
        if CleanModel.isInTrash(path, home: home) { return .trash }
        if isProtected(path, home: home) { return .protectedRoot }
        // The object must still be the very one the preview measured: a
        // replaced object has a different identity even at the same path,
        // and a missing snapshot identity means there is nothing to compare.
        guard let snapshot, let snapshotIdentity = snapshot.identity,
              let currentIdentity = values.fileResourceIdentifier as? Data,
              currentIdentity == snapshotIdentity,
              (values.isDirectory ?? false) == snapshot.isDirectory
        else { return .changed }
        return nil
    }

    /// The app-level skip: a Homebrew Cask is never moved (Mole GUI is
    /// preview-only for Casks) and a running app is not moved while it runs.
    nonisolated static func appSkipReason(source: String, running: Bool) -> AppsSkipReason? {
        if source == "Homebrew" { return .cask }
        if running { return .running }
        return nil
    }

    /// Whether an entry is running according to a snapshot: by bundle
    /// identifier or by the canonical path of its bundle.
    nonisolated static func isEntryRunning(_ entry: AppEntry,
                                           snapshot: RunningAppsSnapshot) -> Bool {
        if let bundleId = entry.bundleId, snapshot.bundleIDs.contains(bundleId) {
            return true
        }
        return snapshot.canonicalPaths.contains(CleanModel.canonicalPath(entry.path))
    }

    /// The per-item belt-and-braces gate: whether the item's path belongs to
    /// a **running** application's bundle. A multi-app match can put another
    /// application's bundle in the plan, and the entry-level gate only knows
    /// the selected app — a running bundle is never moved even then. The
    /// comparison is on canonical paths, the same spelling the running
    /// snapshot carries.
    nonisolated static func itemIsRunning(path: String,
                                          snapshot: RunningAppsSnapshot) -> Bool {
        snapshot.canonicalPaths.contains(CleanModel.canonicalPath(path))
    }

    /// Protected locations for the Apps section. The deep roots shield
    /// everything inside them; the exact list shields only the path itself,
    /// because the app bundles and the per-user folders under them are the
    /// ordinary app material of this section (`/Applications/X.app` must
    /// stay applicable — that is the point). Unlike Clean, `/Library` and
    /// `/Applications` are **not** deep roots here. The home Trash and
    /// everything inside it are always protected, and the per-user
    /// temporary container stays trashable like in Clean, so the checks'
    /// fixtures under it are reachable.
    nonisolated static func isProtected(_ path: String, home: String) -> Bool {
        let canonical = CleanModel.canonicalPath(path)
        if canonical == userTempContainer || canonical.hasPrefix(userTempContainer + "/") {
            return false
        }
        let homeCanonical = CleanModel.canonicalPath(home)
        let exact: [String] = [
            "/", "/Applications", "/Users",
            homeCanonical,
        ]
        let deep: [String] = [
            "/System", "/usr", "/bin", "/sbin", "/etc", "/private", "/var",
            "/tmp", "/Volumes",
            homeCanonical + "/.Trash",
        ].map(CleanModel.canonicalPath)
        return exact.contains { canonical == $0 }
            || deep.contains { canonical == $0 || canonical.hasPrefix($0 + "/") }
    }

    /// The per-user temporary container: the parent of `NSTemporaryDirectory()`
    /// (`/var/folders/<xx>/<hash>`, canonically under `/private/var`). It lives
    /// under the protected `/var` and `/private`, but everything inside it is
    /// scratch space this app and its tools create files in — the checks and
    /// the Trash fixtures alike — so it stays trashable, the same reasoning
    /// Clean uses.
    nonisolated private static let userTempContainer: String = {
        var path = NSTemporaryDirectory()
        while path.count > 1, path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        // NSTemporaryDirectory() ends in the per-user "T" directory: the
        // container is its parent, canonically spelled so it compares equal
        // to the canonicalized item paths.
        let parent = (path as NSString).deletingLastPathComponent
        return CleanModel.canonicalPath(parent)
    }()

    /// The report entry of one applied or skipped item: its label, or — when
    /// several items of the run share that label — the label plus the path
    /// (the home shortened to `~`), so the report never repeats one name for
    /// different objects.
    nonisolated static func reportLabel(for item: OperationItem,
                                        duplicating: Bool,
                                        home: String) -> String {
        guard duplicating else { return item.label }
        let path = item.detail ?? item.id
        let shortened: String
        if path == home {
            shortened = "~"
        } else if path.hasPrefix(home + "/") {
            shortened = "~" + path.dropFirst(home.count)
        } else {
            shortened = path
        }
        return "\(item.label) — \(shortened)"
    }

    /// The localized skip reason carried in the apply report.
    nonisolated static func skipReasonText(_ reason: AppsSkipReason, l10n: L10n) -> String {
        switch reason {
        case .relativePath:
            return l10n.string("apps.skip.relativePath")
        case .missing:
            return l10n.string("apps.skip.missing")
        case .symlink:
            return l10n.string("apps.skip.symlink")
        case .protectedRoot:
            return l10n.string("apps.skip.protected")
        case .trash:
            return l10n.string("apps.skip.trash")
        case .changed:
            return l10n.string("apps.skip.changed")
        case .cask:
            return l10n.string("apps.skip.cask")
        case .running:
            return l10n.string("apps.skip.running")
        case .adminRequired:
            return l10n.string("apps.skip.adminRequired")
        }
    }

    /// Expand a `~/` path against the home; any other spelling is returned as
    /// is (the apply-time re-checks standardize it and refuse a relative one).
    nonisolated static func expandingHome(_ raw: String, home: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" { return home }
        guard trimmed.hasPrefix("~/") else { return raw }
        return home + String(trimmed.dropFirst(1))
    }

    /// The preview-time measurements, taken off the main actor: the object
    /// identity snapshot of every listed path plus the paths the user cannot
    /// move to the Trash alone. Pure filesystem work — it touches no actor
    /// state, and the first snapshot of a repeated path wins, exactly as the
    /// preview listed it.
    nonisolated static func measure(paths: [String]) -> (
        objects: [String: CleanObjectSnapshot], adminRequired: Set<String>,
        modified: [String: Date]
    ) {
        var objects: [String: CleanObjectSnapshot] = [:]
        var adminRequired: Set<String> = []
        var modified: [String: Date] = [:]
        for path in paths {
            if objects[path] == nil, let snapshot = CleanModel.objectSnapshot(of: path) {
                objects[path] = snapshot
            }
            if requiresAdminToTrash(path: path) {
                adminRequired.insert(path)
            }
            if modified[path] == nil,
               let date = try? URL(fileURLWithPath: path)
                   .resourceValues(forKeys: [.contentModificationDateKey])
                   .contentModificationDate {
                modified[path] = date
            }
        }
        return (objects, adminRequired, modified)
    }

    /// Whether moving the object to the Trash needs privileges the user does
    /// not have on the object itself (B1): a root-owned object, an immutable
    /// flag, or a parent directory (and the directory itself, for its
    /// contents) the user cannot write. The check runs at preview time, so
    /// the confirmation can name the objects before anything moves.
    nonisolated static func requiresAdminToTrash(path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var info = stat()
        guard lstat(path, &info) == 0 else { return false }
        // A root-owned object, an immutable flag, or an object/parent the user
        // cannot write: `FileManager.trashItem` would fail with "no access",
        // so the object goes through the privileged session instead.
        if info.st_uid != geteuid() { return true }
        let immutable = UInt32(UF_IMMUTABLE) | UInt32(SF_IMMUTABLE)
        if info.st_flags & immutable != 0 { return true }
        let parent = (path as NSString).deletingLastPathComponent
        if access(path, W_OK) != 0 || access(parent, W_OK) != 0 { return true }
        return false
    }

    /// The flat `OperationPreview` the shared workflow confirms and applies:
    /// one item per removal path (the home expanded), labelled by its name,
    /// with the full path as the detail and the CLI's size label. The heading
    /// names the application the CLI actually matched — its own `◎` header
    /// when it carries one, the catalog entry otherwise.
    static func flatPreview(of data: AppRemovalPreview, entry: AppEntry,
                            home: String,
                            modified: [String: Date] = [:]) -> OperationPreview {
        let items = data.items.map { item in
            let path = expandingHome(item.path, home: home)
            return OperationItem(id: path,
                                 label: CleanModel.displayName(of: path),
                                 detail: path,
                                 size: localizedByteLabel(item.sizeBytes,
                                                          fallback: item.sizeLabel),
                                 sizeBytes: item.sizeBytes,
                                 modified: modified[path])
        }
        let heading = data.appName.isEmpty ? entry.name : data.appName
        return OperationPreview(heading: heading, summary: nil, items: items)
    }

    private static func failure(for error: Error) -> AppsFailure {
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

    /// The localized text of a scan failure, for the controller's failure
    /// phase and the history record.
    static func failureText(_ failure: AppsFailure, l10n: L10n) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("apps.error.unavailable")
        case .timedOut:
            return l10n.string("apps.error.timedOut")
        case .failed(let detail):
            return l10n.string("apps.error.failed", [detail])
        case .launch(let detail):
            return l10n.string("apps.error.launch", [detail])
        case .generic:
            return l10n.string("apps.error.generic")
        }
    }
}

/// Lock-guarded holder for a live scanner so the termination observer can
/// cancel it without hopping through the main actor.
private final class AppsScannerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: AppsScanner?

    func set(_ scanner: AppsScanner?) {
        lock.lock()
        value = scanner
        lock.unlock()
    }

    var current: AppsScanner? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// A weak late-bound self reference for the init-time and per-selection
/// closures: they are created before every stored property is initialized,
/// so they cannot capture `self` directly.
private final class SelfBox: @unchecked Sendable {
    weak var value: AppsModel?
}