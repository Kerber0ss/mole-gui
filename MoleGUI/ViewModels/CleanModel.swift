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

/// Why a clean preview could not be produced. The interface localizes these;
/// `detail` carries the CLI's own (ANSI-free) text when there is one.
enum CleanFailure: Equatable {
    case unavailable
    case timedOut
    case failed(detail: String)
    case launch(String)
    case generic
}

/// Why an item cannot move to the Trash right now. The interface localizes
/// each reason and the apply report carries it per item.
enum CleanSkipReason: Equatable {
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
    /// Covered by an active whitelist pattern.
    case whitelisted
}

/// The object state captured at preview time: filesystem identity and type.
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

/// Lock-guarded preview-time snapshot: the object state and the whitelist the
/// confirmed preview was checked against. The apply handler reads it off the
/// main actor and re-validates every item before moving it.
final class CleanApplyStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var objects: [String: CleanObjectSnapshot] = [:]
    private var whitelist: [String] = []

    func set(objects: [String: CleanObjectSnapshot], whitelist: [String]) {
        lock.lock()
        self.objects = objects
        self.whitelist = whitelist
        lock.unlock()
    }

    func snapshot() -> (objects: [String: CleanObjectSnapshot], whitelist: [String]) {
        lock.lock()
        defer { lock.unlock() }
        return (objects, whitelist)
    }
}

/// Drives the Clean section: `mo clean --dry-run` with the fresh target-list
/// export, the whitelist exclusions, and the system Trash as the only removal
/// path.
///
/// The scan belongs to this model (cancel, generation guard, snapshot); the
/// confirm → apply → report workflow belongs to the shared
/// `OperationController`. The loader inside the controller runs the same
/// scan and returns the finished preview; the controller adopts it under its
/// own generation guard, so the panel's Preview / Reload / Try-again buttons
/// behave exactly like the model's own load and a superseded scan can never
/// publish over a newer one.
@MainActor
final class CleanModel: ObservableObject {
    /// The typed preview of the last successful scan.
    @Published private(set) var preview: CleanPreviewData?
    @Published private(set) var scanState: CleanScanState = .idle
    @Published private(set) var failure: CleanFailure?
    /// The active whitelist patterns. The interface shows them all; the
    /// built-in special tokens (`FINDER_METADATA` and the like) are shown but
    /// not editable.
    @Published private(set) var whitelist: [String] = []
    /// The listed paths that live inside the home Trash, measured once at
    /// preview time. The interface marks them; the GUI never applies them.
    @Published private(set) var trashPaths: Set<String> = []

    /// The shared confirm/apply/report workflow.
    let controller: OperationController

    private let history: HistoryModel
    private let scannerBox = ScannerBox()
    private let applyState = CleanApplyStateBox()
    /// Late-bound self reference: the controller and the observers are built
    /// before every stored property is initialized, so their closures reach
    /// the model through this box instead of capturing `self`.
    private let selfBox = SelfBox()
    private var cancellables: Set<AnyCancellable> = []
    private var generation = 0
    private var lastPhase: OperationPhase?
    private var reloadAfterApply = false
    /// Set before a programmatic `controller.load()` (a protection change or
    /// the post-report reload): that reload mirrors an action the user
    /// already made, so it must not add another preview row. The next
    /// `.previewReady` consumes it; any failure phase drops it so it cannot
    /// eat the following explicit preview.
    private var suppressNextPreviewRecord = false
    /// The confirmed snapshot's counts, captured when an apply starts: the
    /// live preview may be replaced between the confirmation and the record,
    /// and a run without a report moved nothing.
    private var confirmedApplyCounts: (itemCount: UInt32, totalBytes: Int64)?
    /// The moment the running apply started, for the history record.
    private var applyStartedAt: Date?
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
            .sink { [selfBox] phase in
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
            selfBox.value?.cancelRunningScan()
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

    /// Runs outside the main actor on app termination.
    nonisolated func cancelRunningScan() {
        scannerBox.current?.cancel()
    }

    // MARK: The scan

    /// The shared scan orchestration. Cancels the previous child, starts a
    /// new scanner and adopts the result only while the generation is
    /// current. On success it measures the preview-time object state off the
    /// main actor, publishes the typed preview, the snapshot box and the
    /// Trash membership, and returns the flat `OperationPreview` for the
    /// controller to adopt. Failures and cancellations publish the
    /// model-level state and throw; a superseded scan throws `CleanScanStale`
    /// so every consumer stays silent.
    private func runScan() async throws -> OperationPreview {
        generation += 1
        let generation = self.generation
        scannerBox.current?.cancel()
        let scanner = CleanScanner()
        scannerBox.set(scanner)
        failure = nil
        scanState = .scanning

        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            failure = .unavailable
            scanState = .failed
            throw LocalizedMessage(text: localization.string("clean.error.unavailable"))
        }
        let home = homePath

        let data: CleanPreviewData
        do {
            data = try await scanner.scan(executable: executable, home: home)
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
        // Measure the preview-time object state off the main actor: a big
        // list means thousands of stat syscalls and the interface must stay
        // responsive. The generation guard is re-checked after the await so
        // a superseded scan publishes nothing.
        let paths = data.categories.flatMap { $0.items.map(\.path) }
        let measured = await Task.detached {
            Self.measure(paths: paths, home: home)
        }.value
        guard generation == self.generation else { throw CleanScanStale() }
        adopt(generation: generation, data: data,
              objects: measured.objects, inTrash: measured.trashPaths)
        return Self.flatOperationPreview(of: data, heading: localization.string("clean.heading"))
    }

    /// Publish a successful scan: the typed preview, the whitelist, the
    /// preview-time snapshot the apply handler re-checks against and the
    /// Trash membership the interface marks. The measurements arrive already
    /// computed off the main actor.
    private func adopt(generation: Int, data: CleanPreviewData,
                       objects: [String: CleanObjectSnapshot],
                       inTrash: Set<String>) {
        guard generation == self.generation else { return }
        preview = data
        whitelist = data.whitelist
        trashPaths = inTrash
        scanState = .ready
        applyState.set(objects: objects, whitelist: data.whitelist)
    }

    // MARK: Apply

    /// The apply handler: moves every confirmed item to the system Trash
    /// after re-validating it against the preview-time snapshot. It uses only
    /// `context.preview` (the confirmed snapshot) and the state box — never
    /// the live preview, which a reload could have replaced. Nothing is ever
    /// deleted irreversibly; a failed check skips the item, a filesystem
    /// error fails the item, and cancellation stops between items.
    ///
    /// The controller launches the handler detached, so this runs off the
    /// main actor: one hop to the main actor stamps the apply start and takes
    /// the localization snapshot, the object state and the home in use, and
    /// the whole move loop — re-checks included — stays off it, so progress
    /// reporting and the Cancel button keep working.
    nonisolated private func runApply(_ context: OperationApplyContext) async throws {
        // One hop to the main actor: stamp the apply start for the history
        // record, snapshot the localization table, the object state and the
        // home in use, and capture the counts of the confirmed snapshot —
        // the live preview may be replaced between the confirmation and the
        // record, and a reload during an apply is impossible (the controller
        // guards loads while an apply is active). Everything below is plain
        // filesystem work on local values and the pure static helpers.
        let (l10n, state, home) = await MainActor.run {
            self.applyStartedAt = Date()
            self.confirmedApplyCounts = (UInt32(clamping: context.preview.items.count),
                                         self.preview?.totalBytes ?? 0)
            return (self.localization, self.applyState.snapshot(), self.homePath)
        }
        // The probe for the checks: everything below runs off the main actor.
        // `pthread_main_np` (0 off the main thread) has no async-context
        // restriction, unlike `Thread.isMainThread`.
        Self.applyLoopRanOffMain = pthread_main_np() == 0

        for (index, item) in context.preview.items.enumerated() {
            try context.checkCancelled()
            let reason = Self.trashSkipReason(item: item,
                                              snapshot: state.objects[item.id],
                                              whitelist: state.whitelist,
                                              home: home)
            if let reason {
                context.recordSkipped("\(item.label): \(Self.skipReasonText(reason, l10n: l10n))")
            } else {
                let url = URL(fileURLWithPath: item.id)
                do {
                    // Known limitation (TOCTOU): between this final check and
                    // the move below another process could replace the object;
                    // the window is the few microseconds of the system call.
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    context.recordApplied(item.label)
                } catch {
                    context.recordFailure(item.id,
                                          l10n.string("clean.apply.failed",
                                                      [error.localizedDescription]))
                }
            }
            context.reportProgress(done: index + 1, current: item.detail ?? item.id)
        }
    }

    // MARK: Exclusions (whitelist)

    private var whitelistFile: String {
        URL(fileURLWithPath: homePath)
            .appendingPathComponent(".config/mole/whitelist")
            .path
    }

    /// Test probe: records, on the latest apply, whether the apply loop ran
    /// off the main actor. The checks read it after an apply; the interface
    /// ignores it. `nonisolated(unsafe)`: written once per apply from the
    /// detached handler and read by the check afterwards.
    nonisolated(unsafe) static var applyLoopRanOffMain: Bool?

    /// Protect one path: append it to the whitelist file, reload the patterns
    /// and re-run the preview so the interface reflects the new protection.
    /// The reload is programmatic — it mirrors the protection the user just
    /// made — so it does not record another preview.
    func protect(path: String) {
        mutateWhitelist { try addWhitelist(file: whitelistFile, pattern: path) }
        suppressNextPreviewRecord = true
        Task { await controller.load() }
    }

    /// Remove one user pattern from the whitelist file and reload as above.
    func unprotect(pattern: String) {
        mutateWhitelist { try removeWhitelist(file: whitelistFile, pattern: pattern) }
        suppressNextPreviewRecord = true
        Task { await controller.load() }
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
        } catch {
            // A failed write is soft: the file stays the source of truth.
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
            recordApply(status: scanState == .cancelled ? "cancelled" : "failed",
                        report: nil, message: message)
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
        // The counts describe the confirmed snapshot the run actually applied;
        // without a report (a scan failure or a cancel before any change) the
        // run moved nothing, so it records zeroes. The live preview may have
        // been replaced since the confirmation and is never consulted.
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

    // MARK: Apply-time safety (pure helpers, exercised by CleanCheck)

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

    /// The per-user temporary container: the parent of `NSTemporaryDirectory()`
    /// (`/var/folders/<xx>/<hash>`, canonically under `/private/var`). It lives
    /// under the protected `/var`, but everything inside it is scratch space
    /// this app and its tools create files in — the checks, the Trash fixtures
    /// and the clang ModuleCache under `C/` alike — so it stays trashable, the
    /// same reasoning Analyze uses.
    nonisolated private static let userTempContainer: String = {
        var path = NSTemporaryDirectory()
        while path.count > 1, path.hasSuffix("/") {
            path = String(path.dropLast())
        }
        // NSTemporaryDirectory() ends in the per-user "T" directory: the
        // container is its parent, canonically spelled so it compares equal
        // to the canonicalized item paths.
        let parent = (path as NSString).deletingLastPathComponent
        return canonicalPath(parent)
    }()

    /// Protected locations. The deep roots shield everything inside them; the
    /// exact list shields only the path itself, because its children are
    /// ordinary clean material (`~/Library/Caches/<app>` must stay
    /// applicable). `/` is exact as well: shielding all of `/` would make
    /// every item unapplicable. The home Trash and everything inside it are
    /// always protected.
    nonisolated static func isProtected(_ path: String, home: String) -> Bool {
        let canonical = canonicalPath(path)
        if canonical == userTempContainer || canonical.hasPrefix(userTempContainer + "/") {
            return false
        }
        let homeCanonical = canonicalPath(home)
        let exact: [String] = [
            "/", "/Users",
            homeCanonical,
            homeCanonical + "/Library",
            homeCanonical + "/Library/Caches",
            homeCanonical + "/Library/Logs",
            homeCanonical + "/Library/Application Support",
        ]
        let deep: [String] = [
            "/System", "/usr", "/bin", "/sbin", "/etc", "/private", "/Library",
            "/Applications", "/var", "/tmp", "/Volumes",
            homeCanonical + "/.Trash",
        ].map(canonicalPath)
        return exact.contains { canonical == $0 }
            || deep.contains { canonical == $0 || canonical.hasPrefix($0 + "/") }
    }

    /// True when the path is the home Trash or anything inside it.
    nonisolated static func isInTrash(_ path: String, home: String) -> Bool {
        let canonical = canonicalPath(path)
        let trash = canonicalPath(URL(fileURLWithPath: home)
            .appendingPathComponent(".Trash").path)
        return canonical == trash || canonical.hasPrefix(trash + "/")
    }

    /// True when the path is covered by an active whitelist pattern: exact
    /// match, directory-prefix match, or a `*` glob (which may span path
    /// separators — a false positive only over-protects, and protection is
    /// the point). `~/` patterns expand against `home`; special tokens like
    /// `FINDER_METADATA` match no path.
    nonisolated static func whitelistCovers(_ path: String, patterns: [String], home: String) -> Bool {
        patterns.contains { patternCovers($0, path: path, home: home) }
    }

    nonisolated static func patternCovers(_ rawPattern: String, path: String, home: String) -> Bool {
        var pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return false }
        if pattern == "~" {
            pattern = canonicalPath(home)
        } else if pattern.hasPrefix("~/") {
            pattern = canonicalPath(home) + String(pattern.dropFirst(1))
        }
        if spellingCovers(pattern, path: path) { return true }
        // The whitelist compares lexically while the protection compares
        // canonically: a pattern that matches either spelling covers the
        // path (a false positive only over-protects, and protection is the
        // point).
        let canonical = canonicalPath(path)
        if canonical != path, spellingCovers(pattern, path: canonical) { return true }
        // The pattern itself may be spelled through a symlinked prefix the
        // file lists lexically: a non-glob pattern is also compared in its
        // canonical form. For a glob, canonicalizing the prefix is not
        // needed and risks over-matching, so globs keep their spelling.
        if !pattern.contains("*") {
            let canonicalPattern = canonicalPath(pattern)
            if canonicalPattern != pattern {
                if spellingCovers(canonicalPattern, path: path) { return true }
                if canonical != path,
                   spellingCovers(canonicalPattern, path: canonical) { return true }
            }
        }
        return false
    }

    /// One path spelling against one pattern: an exact match, a directory
    /// prefix, or — for a glob — the path itself or any of its ancestor
    /// directories, so a glob also covers the contents of the directories it
    /// matches.
    nonisolated static func spellingCovers(_ pattern: String, path: String) -> Bool {
        if pattern == path { return true }
        if path.hasPrefix(pattern + "/") { return true }
        if pattern.contains("*") {
            if globMatches(pattern, path) { return true }
            var current = path
            while true {
                let parent = (current as NSString).deletingLastPathComponent
                if parent == current || parent.isEmpty { break }
                current = parent
                if globMatches(pattern, current) { return true }
            }
        }
        return false
    }

    nonisolated static func globMatches(_ pattern: String, _ path: String) -> Bool {
        var regex = "^"
        for character in pattern {
            if character == "*" {
                regex += ".*"
            } else {
                regex += NSRegularExpression.escapedPattern(for: String(character))
            }
        }
        regex += "$"
        guard let expression = try? NSRegularExpression(pattern: regex) else { return false }
        let range = NSRange(path.startIndex..., in: path)
        return expression.firstMatch(in: path, range: range) != nil
    }

    /// Why an item cannot move to the Trash right now, or `nil` when every
    /// check passes. The order follows the safety rules: the path shape, the
    /// object's existence and link kind, protected locations, the Trash, the
    /// preview-time identity and type, and finally the whitelist. It reads
    /// the filesystem only — it never moves anything, so the checks are
    /// testable on their own.
    nonisolated static func trashSkipReason(item: OperationItem,
                                snapshot: CleanObjectSnapshot?,
                                whitelist: [String],
                                home: String) -> CleanSkipReason? {
        guard let path = standardizedApplyPath(item.id) else { return .relativePath }
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey,
                                         .fileResourceIdentifierKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return .missing }
        if values.isSymbolicLink == true { return .symlink }
        // The Trash before the generic protected roots: the reason names the
        // Trash itself rather than "a protected location".
        if isInTrash(path, home: home) { return .trash }
        if isProtected(path, home: home) { return .protectedRoot }
        // The object must still be the very one the preview measured: a
        // replaced file has a different identity even at the same path, and
        // a missing snapshot identity means there is nothing to compare.
        guard let snapshot, let snapshotIdentity = snapshot.identity,
              let currentIdentity = values.fileResourceIdentifier as? Data,
              currentIdentity == snapshotIdentity,
              (values.isDirectory ?? false) == snapshot.isDirectory
        else { return .changed }
        if whitelistCovers(path, patterns: whitelist, home: home) { return .whitelisted }
        return nil
    }

    /// The localized skip reason carried in the apply report.
    nonisolated static func skipReasonText(_ reason: CleanSkipReason, l10n: L10n) -> String {
        switch reason {
        case .relativePath:
            return l10n.string("clean.skip.relativePath")
        case .missing:
            return l10n.string("clean.skip.missing")
        case .symlink:
            return l10n.string("clean.skip.symlink")
        case .protectedRoot:
            return l10n.string("clean.skip.protected")
        case .trash:
            return l10n.string("clean.skip.trash")
        case .changed:
            return l10n.string("clean.skip.changed")
        case .whitelisted:
            return l10n.string("clean.skip.whitelisted")
        }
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

    /// The preview-time measurements, taken off the main actor: the object
    /// identity snapshot and the Trash membership of every listed path. Pure
    /// filesystem work — it touches no actor state, and the first snapshot
    /// of a repeated path wins, exactly as the preview listed it.
    nonisolated static func measure(paths: [String], home: String)
        -> (objects: [String: CleanObjectSnapshot], trashPaths: Set<String>) {
        var objects: [String: CleanObjectSnapshot] = [:]
        var trashPaths: Set<String> = []
        for path in paths {
            if objects[path] == nil, let snapshot = objectSnapshot(of: path) {
                objects[path] = snapshot
            }
            if isInTrash(path, home: home) {
                trashPaths.insert(path)
            }
        }
        return (objects, trashPaths)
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
                              size: item.sizeLabel.isEmpty ? nil : item.sizeLabel)
            }
        }
        return OperationPreview(heading: heading, summary: data.summary, items: items)
    }

    private static func failure(for error: Error) -> CleanFailure {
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
        case .RelativePath, .Cancelled, .MissingVersion, .Parse, .Storage:
            return .generic
        }
    }

    /// The localized text of a scan failure, for the controller's failure
    /// phase and the history record.
    static func failureText(_ failure: CleanFailure, l10n: L10n) -> String {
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

/// Lock-guarded holder for the live scanner so the termination observer can
/// cancel it without hopping through the main actor.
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