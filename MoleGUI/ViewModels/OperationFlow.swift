import Combine
import Foundation

/// One object a previewed operation would act on.
struct OperationItem: Equatable, Identifiable {
    let id: String
    let label: String
    let detail: String?
    let size: String?
    /// The item's byte size and modification time when the producer measured
    /// them (Clean and Apps do, at preview time): the panel's size/date
    /// ordering reads these; a preview that carries neither keeps its order
    /// under those modes by falling back to the name.
    var sizeBytes: Int64? = nil
    var modified: Date? = nil
}

/// The ordering of a deletion preview's item list (B2).
enum PreviewSortMode: String, CaseIterable, Hashable {
    case name
    case size
    case date
}

/// The preview items in the chosen order: largest/newest first, unknown
/// values last, ties by name — deterministic for any input.
func sortedPreviewItems(_ items: [OperationItem],
                        by mode: PreviewSortMode) -> [OperationItem] {
    let byName: (OperationItem, OperationItem) -> Bool = {
        $0.label.localizedStandardCompare($1.label) == .orderedAscending
    }
    switch mode {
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
            switch (lhs.modified, rhs.modified) {
            case let (left?, right?):
                return left == right ? byName(lhs, rhs) : left > right
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return byName(lhs, rhs)
            }
        }
    }
}

/// What a dry-run preview reported before anything is applied.
struct OperationPreview: Equatable {
    let heading: String
    let summary: String?
    let items: [OperationItem]
}

/// Progress of a running apply, reported by the operation handler.
struct OperationProgress: Equatable {
    let done: Int
    let total: Int
    let current: String?
}

/// Final outcome of an operation. Cancellation does not roll changes back, so
/// the report always lists what already changed, what was skipped and what failed.
struct OperationReport: Equatable {
    let applied: [String]
    let skipped: [String]
    let failures: [String: String]
    let cancelled: Bool

    /// True when the run recorded at least one touched object.
    var hasChanges: Bool {
        !applied.isEmpty || !skipped.isEmpty || !failures.isEmpty
    }
}

/// Typed lifecycle of the shared preview → confirm → apply → report workflow.
enum OperationPhase: Equatable {
    case idle
    case previewLoading
    case previewReady(OperationPreview)
    case confirming(OperationPreview)
    case applying(OperationPreview)
    case cancelling(OperationPreview)
    case cancelled(OperationReport)
    case completed(OperationReport)
    case failed(String)
    /// The handler failed after recording changes; the report keeps the objects
    /// already touched and the message explains the failure.
    case failedAfterChanges(OperationReport, String)
}

/// Handed to an apply handler so it can report progress, record what it touched
/// and observe cancellation between items.
struct OperationApplyContext {
    /// The exact preview snapshot the user confirmed.
    let preview: OperationPreview

    private let collector: OperationReportCollector
    private let onProgress: @Sendable (OperationProgress) -> Void
    private let cancellationChecker: @Sendable () -> Bool

    var total: Int { preview.items.count }

    fileprivate init(preview: OperationPreview,
                     collector: OperationReportCollector,
                     onProgress: @escaping @Sendable (OperationProgress) -> Void,
                     cancellationChecker: @escaping @Sendable () -> Bool) {
        self.preview = preview
        self.collector = collector
        self.onProgress = onProgress
        self.cancellationChecker = cancellationChecker
    }

    func reportProgress(done: Int, current: String? = nil) {
        onProgress(OperationProgress(done: done, total: total, current: current))
    }

    /// A `Sendable` reporter for a producer that lives on another thread (the
    /// Clean CLI's live progress callback).
    var progressReporter: @Sendable (Int, String?) -> Void {
        let report = onProgress
        let total = total
        return { done, current in
            report(OperationProgress(done: done, total: total, current: current))
        }
    }

    func recordApplied(_ label: String) {
        collector.recordApplied(label)
    }

    func recordSkipped(_ label: String) {
        collector.recordSkipped(label)
    }

    func recordFailure(_ label: String, _ message: String) {
        collector.recordFailure(label, message)
    }

    /// Throws `CancellationError` once the user requested cancellation, so a
    /// handler can stop between items and still report what already changed.
    func checkCancelled() throws {
        if cancellationChecker() {
            throw CancellationError()
        }
    }

    var isCancelled: Bool { cancellationChecker() }
}

/// Drives the shared preview → confirm → apply → report workflow.
///
/// Dry-run preview is the only automatic behaviour. Applying requires a real
/// handler supplied by the caller and an explicit confirmation step; without a
/// handler the controller refuses to leave the confirmation step, so the
/// interface never offers a dangerous action it cannot carry out.
@MainActor
final class OperationController: ObservableObject {
    @Published private(set) var phase: OperationPhase = .idle
    @Published private(set) var progress: OperationProgress?

    private let loadPreview: @Sendable () async throws -> OperationPreview
    private let applyItems: (@Sendable (OperationApplyContext) async throws -> Void)?
    private let cancelFlag = CancellationFlag()
    private let collector = OperationReportCollector()
    private var applyTask: Task<Void, Never>?
    private var loadGeneration = 0

    init(loadPreview: @escaping @Sendable () async throws -> OperationPreview,
         apply: (@Sendable (OperationApplyContext) async throws -> Void)? = nil) {
        self.loadPreview = loadPreview
        self.applyItems = apply
    }

    /// True when the caller supplied a real apply handler.
    var canApply: Bool { applyItems != nil }

    /// Runs the dry-run preview. Safe to call again to refresh it. Ignored
    /// while an apply or cancellation is active, and a stale result is
    /// discarded so it can never override a newer preview, the confirmation
    /// or a running operation.
    func load() async {
        guard !isApplyActive else { return }
        loadGeneration += 1
        let generation = loadGeneration
        phase = .previewLoading
        do {
            let preview = try await loadPreview()
            try Task.checkCancellation()
            guard generation == loadGeneration, case .previewLoading = phase else { return }
            collector.reset()
            phase = .previewReady(preview)
        } catch {
            guard !Task.isCancelled, generation == loadGeneration,
                  case .previewLoading = phase else { return }
            phase = .failed(String(describing: error))
        }
    }

    /// Enters the confirmation step. Confirming alone applies nothing.
    func requestConfirmation() {
        guard case .previewReady(let preview) = phase else { return }
        phase = .confirming(preview)
    }

    /// Leaves the confirmation step without applying anything.
    func cancelConfirmation() {
        guard case .confirming(let preview) = phase else { return }
        phase = .previewReady(preview)
    }

    /// Applies the confirmed preview. Does nothing without a real handler or
    /// outside the confirmation step.
    func applyConfirmed() {
        guard case .confirming(let preview) = phase, let handler = applyItems else { return }
        cancelFlag.clear()
        collector.reset()
        progress = nil
        phase = .applying(preview)
        let context = OperationApplyContext(
            preview: preview,
            collector: collector,
            onProgress: { [weak self] update in
                Task { @MainActor [weak self] in
                    self?.progress = update
                }
            },
            cancellationChecker: { [cancelFlag] in
                cancelFlag.isSet
            }
        )
        applyTask = Task.detached {
            do {
                try await handler(context)
                await self.finish(cancelled: false)
            } catch is CancellationError {
                await self.finish(cancelled: true)
            } catch {
                await self.finish(cancelled: false,
                                  failureMessage: String(describing: error))
            }
        }
    }

    /// Cancels the confirmation step or a running apply. Cancelling an apply
    /// does not roll back changes already made; the final report lists them.
    func cancel() {
        switch phase {
        case .confirming:
            cancelConfirmation()
        case .applying(let preview):
            cancelFlag.set()
            applyTask?.cancel()
            phase = .cancelling(preview)
        case .cancelling, .idle, .previewLoading, .previewReady,
             .cancelled, .completed, .failed, .failedAfterChanges:
            break
        }
    }

    /// Returns to the idle state after a final report. Ignored while an apply
    /// or cancellation is active so it cannot discard running work.
    func reset() {
        guard !isApplyActive else { return }
        applyTask?.cancel()
        applyTask = nil
        cancelFlag.clear()
        collector.reset()
        progress = nil
        phase = .idle
    }

    private var isApplyActive: Bool {
        if case .applying = phase { return true }
        if case .cancelling = phase { return true }
        return false
    }

    private func finish(cancelled: Bool, failureMessage: String? = nil) {
        applyTask = nil
        progress = nil
        if cancelled || cancelFlag.isSet {
            phase = .cancelled(collector.snapshot(cancelled: true))
        } else if let failureMessage {
            let snapshot = collector.snapshot(cancelled: false)
            if snapshot.hasChanges {
                phase = .failedAfterChanges(snapshot, failureMessage)
            } else {
                phase = .failed(failureMessage)
            }
        } else {
            phase = .completed(collector.snapshot(cancelled: false))
        }
    }
}

/// Lock-protected cancellation flag shared between the controller and the
/// detached apply task.
private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock()
        value = true
        lock.unlock()
    }

    func clear() {
        lock.lock()
        value = false
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// Accumulates what an apply handler touched so a cancelled run can still
/// report the changes already made.
private final class OperationReportCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var applied: [String] = []
    private var skipped: [String] = []
    private var failures: [String: String] = [:]

    func reset() {
        lock.lock()
        applied = []
        skipped = []
        failures = [:]
        lock.unlock()
    }

    func recordApplied(_ label: String) {
        lock.lock()
        applied.append(label)
        lock.unlock()
    }

    func recordSkipped(_ label: String) {
        lock.lock()
        skipped.append(label)
        lock.unlock()
    }

    func recordFailure(_ label: String, _ message: String) {
        lock.lock()
        failures[label] = message
        lock.unlock()
    }

    func snapshot(cancelled: Bool) -> OperationReport {
        lock.lock()
        defer { lock.unlock() }
        return OperationReport(applied: applied,
                               skipped: skipped,
                               failures: failures,
                               cancelled: cancelled)
    }
}
