import AppKit
import Combine
import Foundation

/// One ingested sample together with the moment it was received. Charts use
/// this arrival time rather than assuming the stream is strictly periodic.
struct StatusSample: Identifiable {
    let id = UUID()
    let date: Date
    let snapshot: StatusSnapshot
}

/// App-lifetime monitor shared by the window and the menu bar.
///
/// It owns the Rust `StatusMonitor`, polls it on a short cadence, keeps a
/// bounded time-based history for the charts, and restarts the stream after the
/// Mac wakes or the polling interval changes. The Rust side owns the Mole child
/// process; this model only mirrors its state and accumulates history.
@MainActor
final class StatusMonitorModel: ObservableObject {
    @Published private(set) var connection: MonitorConnection = .idle
    @Published private(set) var latest: StatusSnapshot?
    @Published private(set) var history: [StatusSample] = []
    @Published private(set) var lastError: String?
    @Published private(set) var sampleCount = 0

    /// Path of the Mole executable the stream uses, or `nil` when none was found.
    private(set) var executablePath: String?

    private let monitor = StatusMonitor()
    private var pollTask: Task<Void, Never>?
    private var lastSequence: UInt64 = 0
    private var intervalSeconds: UInt64 = 2
    private var executableOverride: String?
    private let maxHistory = 240
    private let pollNanoseconds: UInt64 = 200_000_000

    /// Start polling, the stream and the system observers. Idempotent.
    /// `executableOverride` is a test seam; production leaves it `nil` and the
    /// executable is detected.
    func begin(intervalSeconds: UInt64, executableOverride: String? = nil) {
        self.intervalSeconds = intervalSeconds
        self.executableOverride = executableOverride
        startPolling()
        restartMonitor()
        observeSleepWake()
        observeTermination()
    }

    /// Restart the stream, optionally with a new interval. Used after wake and
    /// when the user changes the polling interval.
    func restart(intervalSeconds: UInt64? = nil) {
        if let intervalSeconds {
            self.intervalSeconds = intervalSeconds
        }
        restartMonitor()
    }

    /// Stop the stream and the polling loop. The last state stays visible.
    func stop() {
        monitor.stop()
        pollTask?.cancel()
        pollTask = nil
        // The polling loop is gone, so mirror the terminal connection state
        // synchronously; otherwise the interface would never learn that the
        // stream stopped. Rust still reaps the child asynchronously.
        if connection != .stopped {
            connection = .stopped
        }
    }

    /// Synchronously kill the Mole child process. Called on app termination so
    /// the child cannot outlive the app. `nonisolated` because the Rust object
    /// is thread-safe and the termination observer must run synchronously,
    /// without hopping through an async task that may never execute.
    nonisolated func killNow() {
        monitor.killNow()
    }

    private func restartMonitor() {
        guard let detected = executableOverride ?? MoleCLI.detectExecutable() else {
            // No CLI: the stream stays idle and the interface shows the honest
            // "not found" state from `executablePath`.
            executablePath = nil
            return
        }
        executablePath = detected
        monitor.start(executable: detected, intervalSeconds: intervalSeconds)
    }

    private func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, !Task.isCancelled else { break }
                self.ingest(self.monitor.poll())
            }
        }
    }

    /// Internal (not private) so `StatusCheck` can drive the model with
    /// synthetic updates and verify the publish guards and the history cap.
    func ingest(_ update: MonitorUpdate) {
        // Publish only on an actual change. Polling runs at 5 Hz, but a
        // @Published willSet would re-render the whole UI on every poll even
        // when the value is unchanged.
        if update.connection != connection {
            connection = update.connection
        }
        if update.lastError != lastError {
            lastError = update.lastError
        }
        guard update.sequence != lastSequence else { return }
        lastSequence = update.sequence
        guard let snapshot = update.snapshot else { return }
        latest = snapshot
        sampleCount += 1
        history.append(StatusSample(date: Date(), snapshot: snapshot))
        if history.count > maxHistory {
            history.removeFirst(history.count - maxHistory)
        }
    }

    private func observeSleepWake() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.restart()
            }
        }
    }

    private func observeTermination() {
        // `queue: nil` delivers the block synchronously on the thread that posts
        // `willTerminate` (main during `NSApp.terminate`), so the Mole child is
        // killed before the process exits. An async `Task` here could be skipped
        // when termination proceeds immediately and would orphan the child.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.killNow()
        }
    }
}