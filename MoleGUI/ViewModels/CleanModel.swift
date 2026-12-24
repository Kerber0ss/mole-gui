import AppKit
import Combine
import Foundation

/// Lifecycle of the Clean scan, apart from the confirm/apply workflow the
/// `OperationController` owns.
enum CleanScanState: Equatable {
    case idle
    case scanning
    case ready
    case cancelled
    case failed
}

/// The ordering of a Clean preview list (B2): by name, byte size or
/// modification date. The choice belongs to the screen and is kept by the
/// model, so a repaint never reorders the list under the pointer.
enum CleanItemSortMode: String, CaseIterable, Hashable {
    case name
    case size
    case date
}

/// The state of one preview row: whether this run removes the item, the
/// row's checkbox excluded it from this run only, or the whitelist protects
/// it. The totals recompute from these statuses alone — a selection or a
/// protection change never rescans.
enum CleanItemStatus: Equatable {
    /// Counted: the run removes the item.
    case included
    /// The checkbox excluded the item from this run only — an apply
    /// exclusion, not a permanent protection; the next preview forgets it.
    case excludedThisRun
    /// The whitelist protects the item: no run removes it.
    case inWhitelist
}

/// Why a clean preview could not be produced. The interface localizes these;
/// `detail` carries the CLI's own (ANSI-free) text when there is one.
enum CleanFailure: Equatable {
    case unavailable
    case timedOut
    case failed(detail: String)
    case launch(String)
    case generic
}

/// The object state captured at preview time: filesystem identity and type.
/// The Clean section no longer applies through it — the CLI removes
/// everything — but the Apps section shares the type for its own Trash moves.
struct CleanObjectSnapshot: Sendable {
    let identity: Data?
    let isDirectory: Bool
}

/// An error carrying an already-localized message. The controller's failure
/// phase renders `String(describing:)`, so the Clean loader throws this
/// instead of a raw `MoleError` and the panel shows the localized text.
private struct LocalizedMessage: Error, CustomStringConvertible {
    let description: String
    init(text: String) { description = text }
}

/// A scan result superseded by a newer one; the consumers stay silent.
private struct CleanScanStale: Error {}

/// Drives the Clean section at full parity with `mo clean` (PLAN.md 06.1):
/// the preview is `mo clean --dry-run` — optionally through the privileged
/// pty session so the system section is included — and the confirmed apply
/// is one `mo clean` call. The GUI removes nothing itself: the 2026-12-22
/// decision moved every deletion to the CLI (irreversible `rm -rf`, a
/// possible `~/.Trash` emptying, no undo), and the Mole whitelist is the
/// only protection of paths — the CLI applies it while scanning and removing.
///
/// The scan belongs to this model (cancel, generation guard, the preview
/// token); the confirm → apply → report workflow belongs to the shared
/// `OperationController`. The loader inside the controller runs the same
/// scan and returns the finished preview; the controller adopts it under its
/// own generation guard, so the panel's Preview / Reload / Try-again buttons
/// behave exactly like the model's own load and a superseded scan can never
/// publish over a newer one.
///
/// Applying is one long CLI call, so the apply handler cannot report per-item
/// progress: the progress bar shows the confirmed item total and completes
/// when the CLI returns. Cancelling a running apply kills the CLI child (the
/// phase sink reaches the scanner box); what the CLI already removed stays
/// removed, and the partial report comes back as the CLI's own data.
///
/// The run selection belongs to this model too: every preview row carries a
/// checkbox (an exclusion of this run only, applied through the per-run
/// whitelist block) and a shield (the permanent whitelist). The sizes and
/// the counters recompute from those decisions alone — a selection or a
/// protection change never rescans; only the explicit buttons do. The apply
/// carries the unticked paths as its exclusions, the shielded ones already
/// travel through the whitelist file.
@MainActor
final class CleanModel: ObservableObject {
    // MARK: Published state

    /// The typed preview of the last successful scan.
    @Published private(set) var preview: CleanPreviewData?
    @Published private(set) var scanState: CleanScanState = .idle
    @Published private(set) var failure: CleanFailure?
    /// The active whitelist patterns. The interface shows them all; the
    /// built-in special tokens (`FINDER_METADATA` and the like) are shown but
    /// not editable.
    @Published private(set) var whitelist: [String] = []
    /// The unticked preview items of the current run: the apply excludes
    /// them (through the per-run whitelist block) and the next preview
    /// forgets them. A protection change never adds to this set — the
    /// shield protects through the whitelist file itself.
    @Published private(set) var deselectedPaths: Set<String> = []
    /// The fresh preview token the last successful scan issued. The apply
    /// handler passes it to the scanner that issued it — the scanner verifies
    /// and spends it — and apply is forbidden without one: a stale or spent
    /// token means a fresh preview is required.
    @Published private(set) var previewToken: String?
    /// The scope of the last published preview: true when the privileged
    /// (pty sudo) session reported the system section included. The scope
    /// pop-up and the confirmation read this model value — the resolved
    /// scope, not view-local state — and only a successful preview changes
    /// it (a failed privileged attempt leaves the previous scope standing).
    @Published private(set) var systemScopeActive = false
    /// The ordering of the drilled category's item list (B2).
    @Published var itemSortMode: CleanItemSortMode = .size
    /// The modification times of the preview items, measured once off the
    /// main actor after a scan (the CLI prints no dates): the date ordering
    /// reads these, and a path without one sorts last.
    @Published private(set) var itemDates: [String: Date] = [:]
    /// The localized reason the last whitelist-editor change was refused (an
    /// invalid or duplicate pattern), or nil. The interface shows it under
    /// the editor's field.
    @Published private(set) var patternError: String?

    /// The shared confirm/apply/report workflow.
    let controller: OperationController

    private let history: HistoryModel
    private let scannerBox = ScannerBox()
    /// Late-bound self reference: the controller and the observers are built
    /// before every stored property is initialized, so their closures reach
    /// the model through this box instead of capturing `self`.
    private let selfBox = SelfBox()
    private var cancellables: Set<AnyCancellable> = []
    private var generation = 0
    private var lastPhase: OperationPhase?
    private var reloadAfterApply = false
    /// Set before a programmatic `controller.load()` (the post-report
    /// reload): that reload mirrors an action the user already made, so it
    /// must not add another preview row. The next `.previewReady` consumes
    /// it; any failure phase drops it so it cannot eat the following
    /// explicit preview.
    private var suppressNextPreviewRecord = false
    /// The confirmed snapshot's counts, captured when an apply starts: the
    /// live preview may be replaced between the confirmation and the record,
    /// and a run without a report moved nothing.
    private var confirmedApplyCounts: (itemCount: UInt32, totalBytes: Int64)?
    /// The moment the running apply started, for the history record.
    private var applyStartedAt: Date?
    /// True while the apply's CLI really runs: an apply that dies mid-run
    /// (a timeout, a kill) records with the confirmed counts instead of as a
    /// run that did nothing.
    private var applyCliStarted = false
    /// The CLI's own apply data of the last run that reached it: the history
    /// record carries its status, scope, exit code, stderr and summary, and
    /// its numbers are the recorded itemCount and totalBytes.
    private var lastApplyData: CleanApplyData?
    /// Set while the next scan must run through the privileged (pty sudo)
    /// session («Включить системные кэши…»); the scan consumes it.
    private var nextScanWithSystem = false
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
            .sink { [selfBox, scannerBox] phase in
                // Cancelling a running apply must kill the CLI child. The
                // sink reaches the lock-guarded box without hopping through
                // the main actor, so the kill is immediate. One scanner
                // serves the scan and the apply (the preview token binds
                // them), so this single box covers both.
                if case .cancelling = phase {
                    scannerBox.current?.cancel()
                }
                Task { @MainActor [selfBox] in
                    selfBox.value?.recordPhase(phase)
                }
            }
            .store(in: &cancellables)

        // On quit: record a started apply, then cancel the running scan so
        // the Mole child is not orphaned. `queue: nil` delivers the block
        // synchronously during termination — on the main thread, which is
        // what `MainActor.assumeIsolated` below asserts (the app posts
        // `willTerminate` from it).
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [selfBox] _ in
            guard let model = selfBox.value else { return }
            // The asynchronous recordApply would never run before the process
            // exits: a started apply is recorded synchronously, with the
            // confirmed counts, before the cancellation kills the CLI.
            MainActor.assumeIsolated { model.recordTerminatedApply() }
            model.cancelRunningScan()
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

    /// Re-run the preview through the privileged (pty sudo) session so the
    /// system section is included: the CLI raises the system dialog inside
    /// the session (Touch ID / password) and the GUI types nothing into the
    /// pty. The preview repeats exactly like an ordinary one — and the fresh
    /// token of this scan is what a later apply may spend.
    func loadSystemPreview() async {
        nextScanWithSystem = true
        await controller.load()
    }

    /// Cancel a running scan. The child is killed, the model publishes the
    /// cancelled state, and the controller's failure window carries the
    /// localized notice.
    func cancel() {
        scannerBox.current?.cancel()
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

    /// Whether the real `mo clean` apply is unlocked right now: the Rust
    /// compile-time gate — the `destructive-clean` feature compiled in
    /// (`MOLE_GUI_CLEAN_APPLY=0` disables it). The interface keeps the Apply
    /// button unavailable while this is false, and the apply handler
    /// refuses as well: the model never calls the CLI behind a closed gate.
    var applyAvailable: Bool {
        cleanApplyAvailable()
    }

    /// The localized explanation the panel shows instead of an enabled Apply
    /// button, or nil when applying is possible right now: the release gate
    /// first, then a preview whose target list is stale (the apply would
    /// rescan a list nobody confirmed), then a missing (stale or spent)
    /// preview token.
    func applyGateNote(_ l10n: L10n) -> String? {
        if !applyAvailable {
            return l10n.string("clean.apply.gateNote")
        }
        if preview?.listFresh == false {
            return l10n.string("clean.apply.staleList")
        }
        if previewToken == nil {
            return l10n.string("clean.apply.stalePreview")
        }
        return nil
    }

    /// Runs outside the main actor on app termination.
    nonisolated func cancelRunningScan() {
        scannerBox.current?.cancel()
    }

    /// The termination record (see the observer above): a run whose CLI
    /// already started is recorded right here — synchronously, on the main
    /// thread during `NSApp.terminate` — so the partial removals reach the
    /// history instead of a silent hole: the asynchronous `recordApply`
    /// would never run before the process exits. The counts are the
    /// confirmed preview snapshot (an upper bound: the CLI's own summary
    /// never arrives); a run that never reached the CLI records nothing, and
    /// a run whose record already landed (`applyCliStarted` cleared by
    /// `recordApply`) is skipped.
    func recordTerminatedApply() {
        guard applyCliStarted else { return }
        let startedAt = applyStartedAt.map(Self.timestamp) ?? Self.timestamp(Date())
        let counts = confirmedApplyCounts ?? (0, 0)
        applyCliStarted = false
        applyStartedAt = nil
        confirmedApplyCounts = nil
        lastApplyData = nil
        history.record(section: "clean", status: "cancelled",
                       startedAt: startedAt, finishedAt: Self.timestamp(Date()),
                       itemCount: counts.itemCount,
                       totalBytes: counts.totalBytes,
                       appliedCount: 0, skippedCount: 0, failedCount: 0,
                       message: localization.string("clean.apply.interrupted"),
                       details: ["status: interrupted",
                                 "note: the app terminated mid-run; the counts are the confirmed preview snapshot"])
    }

    // MARK: The scan

    /// The shared scan orchestration. Cancels the previous child, starts a
    /// new scanner and adopts the result only while the generation is
    /// current. The scan runs as `mo clean --dry-run`, or — when
    /// «Включить системные кэши…» asked for it — through the privileged pty
    /// session whose child carries `sudo -v`. On success it publishes the
    /// typed preview, the fresh preview token and the whitelist. Failures and
    /// cancellations publish the model-level state and throw; a superseded
    /// scan throws `CleanScanStale` so every consumer stays silent.
    private func runScan() async throws -> OperationPreview {
        generation += 1
        let generation = self.generation
        scannerBox.current?.cancel()
        let scanner = CleanScanner()
        scannerBox.set(scanner)
        failure = nil
        scanState = .scanning
        // The privileged request belongs to this scan only.
        let withSystem = nextScanWithSystem
        nextScanWithSystem = false

        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            failure = .unavailable
            scanState = .failed
            throw LocalizedMessage(text: localization.string("clean.error.unavailable"))
        }
        let home = homePath

        let data: CleanPreviewData
        do {
            data = withSystem
                ? try await scanner.scanWithSystem(executable: executable, home: home)
                : try await scanner.scan(executable: executable, home: home)
            try Task.checkCancellation()
        } catch is CancellationError {
            guard generation == self.generation else { throw CleanScanStale() }
            scanState = .cancelled
            // The controller's failure window renders the error's description,
            // so a cancellation travels as its localized notice; a cancelled
            // task returns early there and never shows it.
            throw LocalizedMessage(text: localization.string("clean.cancelled"))
        } catch let error as MoleError {
            guard generation == self.generation else { throw CleanScanStale() }
            if case .Cancelled = error {
                scanState = .cancelled
                throw LocalizedMessage(text: localization.string("clean.cancelled"))
            } else if Task.isCancelled {
                // Cancellation in flight never surfaces as a failure.
                scanState = .cancelled
                throw LocalizedMessage(text: localization.string("clean.cancelled"))
            }
            let mapped = Self.failure(for: error)
            failure = mapped
            scanState = .failed
            throw LocalizedMessage(text: Self.failureText(mapped, l10n: localization))
        } catch {
            guard generation == self.generation else { throw CleanScanStale() }
            guard !Task.isCancelled else {
                scanState = .cancelled
                throw LocalizedMessage(text: localization.string("clean.cancelled"))
            }
            failure = .generic
            scanState = .failed
            throw LocalizedMessage(text: localization.string("clean.error.generic"))
        }

        guard generation == self.generation else { throw CleanScanStale() }
        preview = data
        // The scope the pop-up shows is the one this preview really runs at.
        systemScopeActive = data.systemPreviewIncluded
        // The token of this very scan: the apply handler spends it through
        // the same scanner, and a later scan replaces it. A stale list
        // carries no token (the scanner issues none for it), so the model
        // keeps nil and the gate note explains the stale list.
        previewToken = data.previewToken.isEmpty ? nil : data.previewToken
        whitelist = data.whitelist
        // A fresh preview is a fresh run: the previous selection does not
        // carry over — the new list may not even contain those paths.
        deselectedPaths = []
        let itemPaths = data.categories.flatMap { $0.items.map(\.path) }
        itemDates = await Task.detached { Self.modifiedDates(paths: itemPaths) }.value
        scanState = .ready
        return Self.flatOperationPreview(of: data, heading: localization.string("clean.heading"))
    }

    // MARK: Apply

    /// The apply handler: one `mo clean` call through the scanner that issued
    /// the fresh preview token (the scanner verifies and spends it), at the
    /// scope the preview ran at — the privileged session when the system
    /// section was included. The GUI removes nothing itself: the report is
    /// built from the CLI's own summary data.
    ///
    /// The controller launches the handler detached, so this runs off the
    /// main actor: one hop to the main actor stamps the apply start and takes
    /// the localization snapshot, the executable, the home, the token and the
    /// scope, and the CLI call — with its cancellation wiring — stays off it,
    /// so the Cancel button keeps working.
    nonisolated private func runApply(_ context: OperationApplyContext) async throws {
        let (l10n, executable, home, token, scanner, listFresh, withAdmin, exclusions)
            = await MainActor.run {
                self.applyStartedAt = Date()
                self.confirmedApplyCounts = (UInt32(clamping: context.preview.items.count),
                                             self.preview?.totalBytes ?? 0)
                self.lastApplyData = nil
                return (self.localization,
                        self.executableOverride ?? MoleCLI.detectExecutable(),
                        self.homePath,
                        self.previewToken,
                        self.scannerBox.current,
                        self.preview?.listFresh,
                        Self.applyRunsAdmin(for: self.preview),
                        // The unticked items this run must leave alone. The
                        // shielded ones are already in the whitelist file —
                        // the CLI protects them there — so they never
                        // duplicate into the exclusions.
                        self.applyExclusions)
            }
        guard let executable else {
            throw LocalizedMessage(text: l10n.string("clean.error.unavailable"))
        }
        // The compile-time gate: while it is closed the model never calls
        // the CLI — no process, no sudo dialog (PLAN.md 06.1).
        guard cleanApplyAvailable() else {
            throw LocalizedMessage(text: l10n.string("clean.apply.disabled"))
        }
        // A stale target list confirms nothing the apply would run: the CLI
        // rescans from scratch, so the preview must be one this run produced
        // (the scanner issues no token for a stale list either).
        guard listFresh != false else {
            throw LocalizedMessage(text: l10n.string("clean.apply.staleList"))
        }
        // Apply is forbidden without the fresh preview token this model's
        // scanner issued: the scanner verifies and spends it, so a stale or
        // spent token is refused before anything spawns.
        guard let token, let scanner else {
            throw LocalizedMessage(text: l10n.string("clean.apply.stalePreview"))
        }

        // A cancellation that raced the confirmation is caught here before
        // the CLI starts.
        try context.checkCancelled()
        // The CLI is one process: the progress bar shows the confirmed item
        // total and completes when it returns.
        context.reportProgress(done: 0)
        // Mark that the CLI really runs before it launches: an apply that
        // dies mid-run records with the confirmed counts instead of as a run
        // that did nothing.
        await MainActor.run { self.applyCliStarted = true }

        // Live progress independent of the CLI's tty behavior: the plan's
        // paths are polled while the run goes, and the bar counts the objects
        // that left the filesystem. A non-TTY `mo clean` prints no per-item
        // spinner, so the CLI feed alone left the bar at zero.
        let plannedIDs = context.preview.items.map(\.id)
        let baselineMissing = Self.vanishedCount(paths: plannedIDs)
        let reportProgress = context.progressReporter
        let plannedTotal = context.total
        let poller = Task.detached {
            while !Task.isCancelled {
                let missing = max(0, CleanModel.vanishedCount(paths: plannedIDs)
                    - baselineMissing)
                reportProgress(min(missing, plannedTotal), nil)
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
        }
        defer { poller.cancel() }
        let data: CleanApplyData
        do {
            data = try await scanner.apply(executable: executable, home: home,
                                           withAdmin: withAdmin, previewToken: token,
                                           exclusions: exclusions)
        } catch is CancellationError {
            // The run consumed the preview: the selection (like the token)
            // belongs to it and resets with it.
            await MainActor.run {
                self.previewToken = nil
                self.deselectedPaths = []
            }
            throw CancellationError()
        } catch let error as MoleError {
            await MainActor.run {
                self.previewToken = nil
                self.deselectedPaths = []
            }
            if case .Cancelled = error { throw CancellationError() }
            if Task.isCancelled || context.isCancelled { throw CancellationError() }
            // The scanner's own gate answers are localized refusals, not
            // failures of the run: they explain why nothing was removed.
            if case .ApplyDisabled = error {
                throw LocalizedMessage(text: l10n.string("clean.apply.disabled"))
            }
            if case .StalePreview = error {
                throw LocalizedMessage(text: l10n.string("clean.apply.stalePreview"))
            }
            let mapped = Self.failure(for: error)
            throw LocalizedMessage(text: Self.failureText(mapped, l10n: l10n))
        } catch {
            await MainActor.run {
                self.previewToken = nil
                self.deselectedPaths = []
            }
            guard !context.isCancelled else { throw CancellationError() }
            throw LocalizedMessage(text: l10n.string("clean.error.generic"))
        }
        // The CLI ran against this preview whatever it reported: the token is
        // spent — a second apply needs a fresh preview — the selection of
        // this run is over, and the CLI's own facts travel with the history
        // record.
        await MainActor.run {
            self.previewToken = nil
            self.deselectedPaths = []
            self.lastApplyData = data
        }

        // The report is real: record what the CLI's own summary says before
        // honouring a cancellation that raced its completion — a cancelled
        // run still shows what already happened.
        context.reportProgress(done: context.total)
        let entries = Self.applyReportEntries(data, l10n: l10n)
        entries.applied.forEach { context.recordApplied($0) }
        entries.skipped.forEach { context.recordSkipped($0) }
        for (key, value) in entries.failures {
            context.recordFailure(key, value)
        }
        try context.checkCancelled()

        switch data.status {
        case .complete:
            // The handler returns; the controller completes the run.
            break
        case .cancelled:
            throw CancellationError()
        case .interrupted:
            // A signal or the timeout ended the run: partial semantics —
            // part of the cleanup may have been applied.
            throw LocalizedMessage(text: l10n.string("clean.apply.interrupted"))
        case .incomplete:
            throw LocalizedMessage(text: l10n.string("clean.apply.incomplete"))
        case .failed:
            throw LocalizedMessage(text: Self.applyFailureDetail(data, l10n: l10n))
        }
    }

    // MARK: The run selection (checkboxes and shield)

    /// The state of one preview row: the whitelist protects it first (a
    /// shielded path survives every run, whatever the checkbox says), then
    /// the row's checkbox.
    func itemStatus(of path: String) -> CleanItemStatus {
        if isWhitelisted(path: path) { return .inWhitelist }
        if deselectedPaths.contains(path) { return .excludedThisRun }
        return .included
    }

    /// Whether the row's checkbox is off — the item is excluded from this
    /// run only.
    func isDeselected(path: String) -> Bool {
        deselectedPaths.contains(path)
    }

    /// True when the path counts: this run removes it.
    func isCounted(path: String) -> Bool {
        itemStatus(of: path) == .included
    }

    /// Flip the row's checkbox. A local decision only: the totals and the
    /// apply's exclusions recompute from the set, nothing rescans.
    func toggle(path: String) {
        if deselectedPaths.contains(path) {
            deselectedPaths.remove(path)
        } else {
            deselectedPaths.insert(path)
        }
    }

    /// Whether a whitelist pattern protects a path right now. The patterns
    /// are expanded through the current home first (`~` and `$HOME` — the
    /// expansion Mole's own loader performs, which the Rust matcher leaves
    /// to the caller), then the Mole-parity matcher decides.
    func isWhitelisted(path: String) -> Bool {
        cleanWhitelistMatches(path: path,
                              patterns: whitelist.map {
                                  Self.expandWhitelistPattern($0, home: homePath)
                              })
    }

    /// The paths the next apply excludes: the unticked items the whitelist
    /// does not already protect. A shielded path is protected by the file
    /// itself, so it never duplicates into the exclusions.
    var applyExclusions: [String] {
        deselectedPaths.filter { !isWhitelisted(path: $0) }.sorted()
    }

    /// The bytes the items this run removes add up to; unknown sizes add
    /// nothing, exactly like the CLI's own summary.
    var includedBytes: Int64 {
        allPreviewItems.filter { isCounted(path: $0.path) }
            .reduce(0) { $0 + ($1.sizeBytes ?? 0) }
    }

    /// The number of items this run removes.
    var includedCount: Int {
        allPreviewItems.filter { isCounted(path: $0.path) }.count
    }

    /// The bytes the excluded items (unticked or protected) add up to.
    var excludedBytes: Int64 {
        allPreviewItems.filter { !isCounted(path: $0.path) }
            .reduce(0) { $0 + ($1.sizeBytes ?? 0) }
    }

    /// The number of excluded items — for the «excluded: …» line.
    var excludedCount: Int {
        allPreviewItems.filter { !isCounted(path: $0.path) }.count
    }

    /// The items of one category in the chosen order (B2): largest/newest
    /// first, unknown sizes and dates last, ties by name — deterministic.
    func sortedItems(_ items: [CleanItem]) -> [CleanItem] {
        let byName: (CleanItem, CleanItem) -> Bool = {
            CleanModel.displayName(of: $0.path)
                .localizedStandardCompare(CleanModel.displayName(of: $1.path))
                == .orderedAscending
        }
        switch itemSortMode {
        case .name:
            return items.sorted(by: byName)
        case .size:
            return items.sorted { lhs, rhs in
                switch (lhs.sizeBytes, rhs.sizeBytes) {
                case let (left?, right?):
                    return left == right ? byName(lhs, rhs) : left > right
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return byName(lhs, rhs)
                }
            }
        case .date:
            return items.sorted { lhs, rhs in
                switch (itemDates[lhs.path], itemDates[rhs.path]) {
                case let (left?, right?):
                    return left == right ? byName(lhs, rhs) : left > right
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return byName(lhs, rhs)
                }
            }
        }
    }

    /// The modification times of the given paths, read off the main actor.
    nonisolated static func modifiedDates(paths: [String]) -> [String: Date] {
        var dates: [String: Date] = [:]
        for path in paths where dates[path] == nil {
            if let date = try? URL(fileURLWithPath: path)
                .resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate {
                dates[path] = date
            }
        }
        return dates
    }

    private var allPreviewItems: [CleanItem] {
        (preview?.categories ?? []).flatMap(\.items)
    }

    /// Expands a whitelist pattern the way Mole's own loader does before
    /// matching — the expansion the Rust matcher deliberately leaves to the
    /// caller: a leading `~` (any `~*` row) folds into the current home, and
    /// every `$HOME` / `${HOME}` occurrence folds too (the loader replaces
    /// all of them, mid-pattern included). Every other shape stays verbatim.
    nonisolated static func expandWhitelistPattern(_ pattern: String, home: String) -> String {
        var expanded = pattern
        if expanded.hasPrefix("~") {
            expanded = home + String(expanded.dropFirst())
        }
        expanded = expanded.replacingOccurrences(of: "$HOME", with: home)
        expanded = expanded.replacingOccurrences(of: "${HOME}", with: home)
        return expanded
    }

    // MARK: Exclusions (whitelist)

    private var whitelistFile: String {
        URL(fileURLWithPath: homePath)
            .appendingPathComponent(".config/mole/whitelist")
            .path
    }

    /// Protect one path: append it to the whitelist file and mirror it. The
    /// row turns protected and the totals recompute right away — a
    /// protection change never rescans.
    func protect(path: String) {
        mutateWhitelist { try addWhitelist(file: whitelistFile, pattern: path) }
    }

    /// Remove one user pattern from the whitelist file and mirror it, as
    /// above: the rows it protected recompute their status locally.
    func unprotect(pattern: String) {
        mutateWhitelist { try removeWhitelist(file: whitelistFile, pattern: pattern) }
    }

    /// The editor's add flow — the typed field or the «Обзор…» panel: the
    /// strict validator checks the pattern (an absolute path inside the home
    /// becomes `~/…`; `/`, the home itself, `..`, relative and empty values
    /// are refused), a duplicate is refused, and the file is written through
    /// the shared whitelist writer. The rows recompute locally — the editor
    /// never rescans. Returns the stored pattern, or nil when the change was
    /// refused — `patternError` carries the localized reason.
    @discardableResult
    func addPattern(_ raw: String) -> String? {
        patternError = nil
        let normalized: String
        do {
            normalized = try validateWhitelistPattern(pattern: raw, home: homePath)
        } catch {
            patternError = localization.string("clean.exclusionsInvalid",
                                               [Self.patternErrorDetail(error)])
            return nil
        }
        guard !whitelist.contains(where: { Self.patternsEqual($0, normalized) }) else {
            patternError = localization.string("clean.exclusionsDuplicate")
            return nil
        }
        do {
            whitelist = try addWhitelist(file: whitelistFile, pattern: normalized)
        } catch {
            // A failed write is soft: the file stays the source of truth.
            reloadWhitelist()
            patternError = localization.string("clean.exclusionsInvalid",
                                               [Self.patternErrorDetail(error)])
            return nil
        }
        // The protection changed: the rows recompute locally — the editor
        // never rescans.
        return normalized
    }

    /// Two whitelist patterns denote the same protection when they are equal
    /// paths — whatever the case, because macOS paths are case-insensitive —
    /// or equal glob shapes (a glob's case is the matcher's business, so a
    /// glob compares exactly). The editor's duplicate gate; the file itself
    /// keeps the spellings distinct.
    nonisolated static func patternsEqual(_ lhs: String, _ rhs: String) -> Bool {
        let globbing = lhs.contains("*") || lhs.contains("?") || lhs.contains("[")
            || rhs.contains("*") || rhs.contains("?") || rhs.contains("[")
        return globbing ? lhs == rhs : lhs.lowercased() == rhs.lowercased()
    }

    /// The bridge/CLI detail behind a refused pattern, for the localized
    /// editor message.
    nonisolated static func patternErrorDetail(_ error: Error) -> String {
        if let error = error as? MoleError, case .InvalidPath(let detail) = error {
            return detail
        }
        return error.localizedDescription
    }

    /// Reload the active patterns from the file (the file is the truth).
    func reloadWhitelist() {
        if let patterns = try? readWhitelist(file: whitelistFile) {
            whitelist = patterns
        }
    }

    private func mutateWhitelist(_ mutate: () throws -> [String]) {
        do {
            whitelist = try mutate()
            patternError = nil
        } catch {
            // A failed write is soft: the file stays the source of truth, and
            // the row under the card explains why the change did not stick —
            // a silent catch left the editor looking broken.
            patternError = localization.string("clean.exclusionsInvalid",
                                               [Self.patternErrorDetail(error)])
            reloadWhitelist()
        }
    }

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
            // A programmatic reload (protection change, post-report refresh)
            // mirrors an action the user already made: no extra history row.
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
            // model already published the cancelled state.
            recordApply(status: runFailureStatus(), report: nil, message: message)
        case .failedAfterChanges(let report, let message):
            suppressNextPreviewRecord = false
            reloadAfterApply = true
            recordApply(status: runFailureStatus(), report: report, message: message)
        case .applying(let preview):
            // Fallback only: `runApply` captures the confirmed counts where
            // the apply actually starts; this covers a run cancelled before
            // the handler begins. The values match the handler's, so a late
            // event never overwrites them with something different.
            if confirmedApplyCounts == nil {
                confirmedApplyCounts = (UInt32(clamping: preview.items.count),
                                        self.preview?.totalBytes ?? 0)
            }
        case .idle:
            // The report was dismissed: reload the preview so the interface
            // reflects what the run actually did. The reload is programmatic.
            if reloadAfterApply {
                reloadAfterApply = false
                suppressNextPreviewRecord = true
                Task { [weak self] in await self?.controller.load() }
            }
        case .confirming, .cancelling:
            break
        }
    }

    /// The history status of a run that ended without a completed report. A
    /// scan cancellation is a cancellation; the CLI's own summary data then
    /// decides: a failed run that removed nothing (a refusal) is a failure,
    /// a failed run that removed something or a run stopped with work
    /// possibly done (an interruption, an incomplete pass) is partial. A run
    /// that never produced CLI data (a gate refusal, a stale preview, a
    /// launch failure) removed nothing and is a failure.
    private func runFailureStatus() -> String {
        if scanState == .cancelled { return "cancelled" }
        if let data = lastApplyData {
            switch data.status {
            case .failed:
                return data.removedLabel == nil && data.itemCount == 0
                    ? "failed" : "partial"
            case .interrupted, .incomplete:
                return "partial"
            case .complete, .cancelled:
                // Unreachable through the phases above; a cancellation that
                // raced the record stays a failure rather than a lie.
                return "failed"
            }
        }
        return "failed"
    }

    private func recordPreview() {
        let now = Self.timestamp(Date())
        history.record(section: "clean", status: "preview",
                       startedAt: now, finishedAt: now,
                       itemCount: UInt32(clamping: preview?.itemCount ?? 0),
                       totalBytes: preview?.totalBytes ?? 0,
                       appliedCount: 0, skippedCount: 0, failedCount: 0,
                       message: preview?.summary,
                       // A compact per-category summary: the full path list
                       // would grow the database by thousands of rows per
                       // preview, and every rescan adds another record.
                       details: (preview?.categories ?? [])
                           .map { "\($0.name): \($0.items.count) items" })
    }

    private func recordApply(status: String, report: OperationReport?, message: String?) {
        let startedAt = applyStartedAt.map(Self.timestamp) ?? Self.timestamp(Date())
        applyStartedAt = nil
        // The counts: the CLI's own numbers whenever its summary data exists
        // (the removed item count and bytes), the confirmed snapshot's counts
        // for a run whose CLI started but reported nothing (partial — never
        // zeroes), and zeroes for a run that never reached the CLI. The live
        // preview may have been replaced since the confirmation and is never
        // consulted.
        let counts: (itemCount: UInt32, totalBytes: Int64)
        if let data = lastApplyData {
            counts = (data.itemCount, data.removedBytes ?? 0)
        } else if report == nil {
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
            details = report.applied.map { "applied: \($0)" }
                + report.skipped.map { "skipped: \($0)" }
                + report.failures.sorted { $0.key < $1.key }
                    .map { "failed: \($0.key): \($0.value)" }
        }
        // The CLI's own facts travel with the record: the summary status, the
        // scope (admin session or not), the exit code, the stderr and the
        // free-space summary.
        if let data = lastApplyData {
            var facts = ["status: \(data.status)",
                         "admin: \(data.admin)",
                         "exit: \(data.exitCode)"]
            let stderr = data.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !stderr.isEmpty {
                facts.append("stderr: \(stderr)")
            } else if data.status == .failed, let merged = Self.lastStdoutLine(data) {
                // A pty session merges stdout and stderr: a failed admin
                // run's own last words travel with the record instead of a
                // bare exit code.
                facts.append("stderr (merged into stdout): \(merged)")
            }
            if let summary = data.summary { facts.append("summary: \(summary)") }
            details.insert(contentsOf: facts, at: 0)
        }
        lastApplyData = nil
        applyCliStarted = false
        history.record(section: "clean", status: status,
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

    /// How many of the given paths are gone right now — the apply's live
    /// progress reads this over the confirmed plan.
    nonisolated static func vanishedCount(paths: [String]) -> Int {
        paths.reduce(0) { count, path in
            FileManager.default.fileExists(atPath: path) ? count : count + 1
        }
    }

    // MARK: Apply report (pure helpers, exercised by CleanCheck)

    /// The scope an apply runs at: the privileged (pty sudo) session exactly
    /// when the preview included the system section — the apply sees the
    /// same paths the user confirmed. A pure decision, so the wiring is
    /// testable without a preview or a CLI.
    nonisolated static func applyRunsAdmin(for preview: CleanPreviewData?) -> Bool {
        preview?.systemPreviewIncluded ?? false
    }

    /// The entries of the apply report, built from the CLI's own summary
    /// data: the «Removed: …» line is the applied entry, the CLI's
    /// scope/system-section lines are skips, and a failed run carries its
    /// stderr (or the merged stdout tail) as the failure. Every entry quotes
    /// the CLI verbatim — the GUI's own voice appears only in the failure's
    /// last resort (the exit code), so a report never mixes languages.
    nonisolated static func applyReportEntries(_ data: CleanApplyData, l10n: L10n)
        -> (applied: [String], skipped: [String], failures: [String: String]) {
        var applied: [String] = []
        if let summary = removedSummary(data) {
            applied.append(summary)
        } else if data.status == .cancelled || data.status == .interrupted {
            // Cancelled or interrupted before the summary block: the CLI's
            // own per-section result rows («✓ Category · 12 items, 2MB») are
            // what it actually removed so far, quoted verbatim.
            applied.append(contentsOf: sectionResultRows(data))
        } else if data.status == .complete {
            // The CLI finished but printed no «Removed:» line: the report
            // still carries the completion — the CLI's own heading, quoted
            // verbatim like every other entry.
            applied.append(cleanupCompleteHeading)
        }
        let failures: [String: String] = data.status == .failed
            ? ["mo clean": applyFailureDetail(data, l10n: l10n)]
            : [:]
        return (applied, applyScopeLines(data), failures)
    }

    /// The CLI's own completion heading: the quoted fallback of a complete
    /// run that carried no «Removed:» line. The report entries are CLI
    /// quotes, so this fallback is the CLI's wording too.
    nonisolated static let cleanupCompleteHeading = "Cleanup complete"

    /// The CLI's per-section result rows of a cancelled or interrupted run:
    /// success-marked lines that carry the object counts («✓ Category · 12
    /// items, 2MB»), quoted verbatim. Empty when the run printed none.
    nonisolated static func sectionResultRows(_ data: CleanApplyData) -> [String] {
        data.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { line in
                (line.hasPrefix("\u{2713}") || line.hasPrefix("\u{2714}"))
                    && line.contains(" · ")
            }
    }

    /// The «Removed: … · N items» summary of the CLI, reconstructed from the
    /// parsed fields; nil when the CLI printed no such line. A singular
    /// count keeps its own word.
    nonisolated static func removedSummary(_ data: CleanApplyData) -> String? {
        guard let label = data.removedLabel else { return nil }
        var line = "Removed: \(label)"
        if data.itemCount > 0 {
            line += data.itemCount == 1 ? " · 1 item" : " · \(data.itemCount) items"
        }
        return line
    }

    /// The CLI's own scope/system-section lines of an apply run: the system
    /// section was skipped (or needs sudo). They are recorded as skips so
    /// the report shows what the run did not touch; the «enabled» line is
    /// the admin confirmation, not a skip.
    nonisolated static func applyScopeLines(_ data: CleanApplyData) -> [String] {
        data.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter {
                $0.contains("System-level cleanup skipped")
                    || $0.contains("System caches need sudo")
            }
    }

    /// The failure text of a failed apply: the CLI's own stderr, the last
    /// meaningful line of its stdout when stderr carries nothing (a pty
    /// session merges the two streams, so an admin apply's refusal arrives
    /// in `stdoutText`), or its exit code when both are empty.
    nonisolated static func applyFailureDetail(_ data: CleanApplyData, l10n: L10n) -> String {
        let stderr = data.stderrText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !stderr.isEmpty {
            return stderr
        }
        if let merged = lastStdoutLine(data) {
            return merged
        }
        return l10n.string("clean.apply.exitOnly", [data.exitCode])
    }

    /// The last meaningful line of the CLI's stdout after its final `=====`
    /// divider: what a pty session's merged output ends with when a run
    /// failed without writing stderr. Divider lines and blanks are skipped;
    /// nil when the tail carries nothing.
    nonisolated static func lastStdoutLine(_ data: CleanApplyData) -> String? {
        let lines = data.stdoutText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var start = 0
        if let lastDivider = lines.lastIndex(where: { $0.hasPrefix("=====") }) {
            start = lines.index(after: lastDivider)
        }
        guard start < lines.count else { return nil }
        return lines[start...].reversed().first { !$0.isEmpty && !$0.hasPrefix("=====") }
    }

    // MARK: Shared path rules (the Apps section borrows them)

    /// The absolute standardized path an item may be applied at, or `nil`
    /// when the path is relative, empty, or still holds `..` after
    /// standardization.
    nonisolated static func standardizedApplyPath(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return nil }
        let standardized = (trimmed as NSString).standardizingPath
        guard standardized.hasPrefix("/") else { return nil }
        guard !standardized.split(separator: "/").contains("..") else { return nil }
        return standardized
    }

    /// The canonical form of a path: symlinks and firmlinks resolved, so
    /// spellings of the same location compare equal. `realpath` refuses a
    /// path with a missing tail and `resolvingSymlinksInPath` leaves such
    /// paths (and even `/tmp`) untouched, so the longest existing prefix is
    /// resolved and the remaining components appended verbatim.
    nonisolated static func canonicalPath(_ path: String) -> String {
        guard path.hasPrefix("/") else {
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        }
        var prefix = path
        var missing: [Substring] = []
        while !FileManager.default.fileExists(atPath: prefix) {
            let parent = (prefix as NSString).deletingLastPathComponent
            if parent == prefix || parent.isEmpty { break }
            missing.insert(prefix.dropFirst(parent.count + 1), at: 0)
            prefix = parent
        }
        var resolved = prefix
        if let real = realpath(prefix, nil) {
            defer { free(real) }
            resolved = String(cString: real)
        }
        for component in missing {
            resolved += resolved.hasSuffix("/") ? String(component)
                                                : "/" + String(component)
        }
        return resolved
    }

    /// True when the path is the home Trash or anything inside it.
    nonisolated static func isInTrash(_ path: String, home: String) -> Bool {
        let canonical = canonicalPath(path)
        let trash = canonicalPath(URL(fileURLWithPath: home)
            .appendingPathComponent(".Trash").path)
        return canonical == trash || canonical.hasPrefix(trash + "/")
    }

    /// True when a whitelist pattern is a user-editable path pattern, as
    /// opposed to a built-in special token (`FINDER_METADATA`) which the
    /// interface shows but does not edit.
    static func isUserPattern(_ pattern: String) -> Bool {
        pattern == "~" || pattern.hasPrefix("~/") || pattern.hasPrefix("/")
    }

    /// The object's filesystem identity and type right now, or `nil` when it
    /// does not exist or cannot be read.
    nonisolated static func objectSnapshot(of path: String) -> CleanObjectSnapshot? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .fileResourceIdentifierKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        return CleanObjectSnapshot(identity: values.fileResourceIdentifier as? Data,
                                   isDirectory: values.isDirectory ?? false)
    }

    /// The display name of a path: its last component, falling back to the
    /// whole path for the root.
    static func displayName(of path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    /// The flat `OperationPreview` the shared workflow confirms and applies:
    /// one item per standardized path, labelled by its name, with the full
    /// path as the detail and the CLI's size label as the size.
    static func flatOperationPreview(of data: CleanPreviewData, heading: String) -> OperationPreview {
        let items = data.categories.flatMap { category in
            category.items.map { item in
                OperationItem(id: item.path,
                              label: displayName(of: item.path),
                              detail: item.path,
                              size: localizedByteLabel(item.sizeBytes,
                                                       fallback: item.sizeLabel),
                              sizeBytes: item.sizeBytes)
            }
        }
        return OperationPreview(heading: heading, summary: data.summary, items: items)
    }

    /// `nonisolated`: the detached apply handler maps its failures off the
    /// main actor.
    nonisolated private static func failure(for error: Error) -> CleanFailure {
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
    /// phase and the history record. `nonisolated`: the detached apply
    /// handler localizes its failures off the main actor.
    nonisolated static func failureText(_ failure: CleanFailure, l10n: L10n) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("clean.error.unavailable")
        case .timedOut:
            return l10n.string("clean.error.timedOut")
        case .failed(let detail):
            return l10n.string("clean.error.failed", [detail])
        case .launch(let detail):
            return l10n.string("clean.error.launch", [detail])
        case .generic:
            return l10n.string("clean.error.generic")
        }
    }
}

/// Lock-guarded holder for the live scanner so the cancellation paths (the
/// controller's phase sink, the termination observer) can reach it without
/// hopping through the main actor.
private final class ScannerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CleanScanner?

    func set(_ scanner: CleanScanner?) {
        lock.lock()
        value = scanner
        lock.unlock()
    }

    var current: CleanScanner? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// A weak late-bound self reference for the init-time closures: they are
/// created before every stored property is initialized, so they cannot
/// capture `self` directly.
private final class SelfBox: @unchecked Sendable {
    weak var value: CleanModel?
}
