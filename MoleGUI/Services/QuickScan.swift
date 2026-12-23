import Foundation

/// Why a quick scan could not produce a preview. The interface localizes these.
enum QuickScanFailure: Equatable {
    case unavailable
    case timedOut
    case failed(detail: String)
    case launch(String)
    case generic
}

/// A finished quick-scan preview: the captured dry-run text and when it ran.
struct QuickScanResult: Equatable {
    let text: String
    let ranAt: Date
}

/// Runs the menu quick scan: a fixed `mo clean --dry-run` preview captured as
/// text. It never applies anything and never reads Mole's `clean-list.txt`; the
/// interface states the dry run may refresh that export as a side effect.
@MainActor
final class QuickScanModel: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var result: QuickScanResult?
    @Published private(set) var failure: QuickScanFailure?

    /// The runner of the scan in flight; `cancel()` kills its child.
    private var runner: QuickScanRunner?
    private var task: Task<Void, Never>?

    /// Start a scan. Ignored while one is running. A previous preview is
    /// cleared up front: the menu must never show a stale result while a new
    /// run is in flight or if the new run fails.
    ///
    /// `executableOverride` is a test seam; production leaves it `nil` and
    /// the menu scans the detected executable.
    func run(executableOverride: String? = nil) {
        guard !isRunning else { return }
        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            failure = .unavailable
            return
        }
        failure = nil
        result = nil
        isRunning = true
        let runner = QuickScanRunner()
        self.runner = runner
        task = Task { [weak self] in
            do {
                let text = try await runner.run(executable: executable)
                guard !Task.isCancelled else { return }
                self?.result = QuickScanResult(text: text, ranAt: Date())
            } catch {
                guard !Task.isCancelled else { return }
                self?.failure = Self.failure(for: error)
            }
            self?.runner = nil
            self?.isRunning = false
        }
    }

    /// Cancel a running scan: the runner kills the Mole child (`kill_on_drop`)
    /// and the task discards the outcome — neither a result nor a failure is
    /// published.
    func cancel() {
        runner?.cancel()
        runner = nil
        task?.cancel()
        task = nil
        isRunning = false
    }

    func reset() {
        result = nil
        failure = nil
    }

    private static func failure(for error: Error) -> QuickScanFailure {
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
        case .RelativePath, .Cancelled, .MissingVersion, .InvalidPath, .Parse, .Storage,
             .ApplyDisabled, .StalePreview, .ExclusionNotInPreview:
            return .generic
        }
    }
}