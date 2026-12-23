import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the menu quick scan without the real Mole CLI: the scan model
/// publishes the captured `mo clean --dry-run` text (the stub records its
/// argv), cancellation kills the child — its PID is gone long before the
/// sleep or the 90-second preview timeout could end it on their own — a
/// zero-exit garbage frame is published verbatim (the model validates no
/// content), a failing run carries the CLI's stderr as the failure detail,
/// and the launch outcomes map to `unavailable` (a missing executable) and
/// `launch` (an existing file that cannot be spawned).
///
/// The menu-bar view is not compiled here — the model only. Nothing runs the
/// real `mo`: the stub scripts live in a temporary home and carry the
/// invocation markers.
@main
struct QuickScanCheck {
    static func main() async throws {
        // Unbuffered stdout: the checks report progress as they run, and a
        // timeout must not swallow the report through a lost buffer.
        setvbuf(stdout, nil, _IONBF, 0)
        try await runAllChecks()
        print("Quick scan check passed: preview publication with the argv marker, "
            + "cancel reaps the child, garbage frame verbatim, failing run localized, "
            + "missing and unspawnable executables")
    }

    @MainActor
    private static func runAllChecks() async throws {
        try await labeled("scan publishes the preview") { try await checkScanPublishes() }
        try await labeled("cancel reaps the child") { try await checkCancelReapsChild() }
        try await labeled("garbage and failing runs") { try await checkGarbageAndFailures() }
        try await labeled("launch outcomes") { try await checkLaunchOutcomes() }
    }

    /// Runs one check, reporting which one fails instead of a bare timeout.
    private static func labeled(_ name: String,
                                _ work: @MainActor () async throws -> Void) async throws {
        do {
            try await work()
            print("quickscan-check: \(name) ok")
        } catch {
            print("quickscan-check: \(name) FAILED: \(error)")
            throw error
        }
    }

    // MARK: Checks

    /// A successful dry run publishes the captured text; the stub records its
    /// argv so the check proves the child received `clean --dry-run`.
    @MainActor
    private static func checkScanPublishes() async throws {
        let fixture = try Fixture(name: "quickscan-publish")
        defer { fixture.cleanup() }
        let argvFile = fixture.directory.appendingPathComponent("argv")
        let script = try fixture.script(named: "mo-quick", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            printf '%s %s' "$1" "$2" > "\(argvFile.path)"
            printf 'Clean Your Mac\\nPotential space: 131KB\\n'
            """)

        let model = QuickScanModel()
        model.run(executableOverride: script)
        try require(model.isRunning, "the scan runs in flight")
        let result = try await wait(upTo: deadline(10)) {
            model.isRunning ? nil : model.result
        }
        try require(model.failure == nil, "no failure: \(String(describing: model.failure))")
        let preview = try require(result, "the result is published")
        try require(preview.text == "Clean Your Mac\nPotential space: 131KB\n",
                    "the captured text: \(preview.text)")
        try require(abs(preview.ranAt.timeIntervalSinceNow) < 30,
                    "ranAt is the run time: \(preview.ranAt)")
        try require(try String(contentsOf: argvFile, encoding: .utf8) == "clean --dry-run",
                    "the argv array reaches the child")
    }

    /// Cancelling kills the child: the PID the stub reported is gone within
    /// seconds — well before its 120-second sleep — and the cancelled scan
    /// publishes neither a result nor a failure.
    @MainActor
    private static func checkCancelReapsChild() async throws {
        let fixture = try Fixture(name: "quickscan-cancel")
        defer { fixture.cleanup() }
        let pidFile = fixture.directory.appendingPathComponent("child.pid")
        let script = try fixture.script(named: "mo-slow", body: """
            [ "$1" = "clean" ] && [ "$2" = "--dry-run" ] || exit 2
            printf '%s' "$$" > "\(pidFile.path)"
            exec /bin/sleep 120
            """)

        let model = QuickScanModel()
        model.run(executableOverride: script)
        let pid: Int32 = try await wait(upTo: deadline(10)) {
            guard let data = try? Data(contentsOf: pidFile),
                  let text = String(data: data, encoding: .utf8),
                  let value = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
                  value > 0 else { return nil }
            return value
        }
        try require(processAlive(pid), "the child runs before cancel")

        model.cancel()
        try require(!model.isRunning, "cancel ends the in-flight state")
        for _ in 0..<250 {
            if !processAlive(pid) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        try require(!processAlive(pid), "cancel kills the child")
        try require(model.result == nil && model.failure == nil,
                    "a cancelled scan publishes neither result nor failure: "
                    + "\(String(describing: model.result)) / "
                    + "\(String(describing: model.failure))")
    }

    /// A zero-exit garbage frame is published verbatim — the model validates
    /// no content, the menu shows exactly what the CLI printed. A failing run
    /// instead carries the CLI's stderr as the failure detail.
    @MainActor
    private static func checkGarbageAndFailures() async throws {
        let fixture = try Fixture(name: "quickscan-garbage")
        defer { fixture.cleanup() }

        let garbage = try fixture.script(named: "mo-garbage",
                                         body: "printf '???not a clean list???\\n'")
        let model = QuickScanModel()
        model.run(executableOverride: garbage)
        let result = try await wait(upTo: deadline(10)) {
            model.isRunning ? nil : model.result
        }
        try require(model.failure == nil, "a zero exit is no failure")
        let published = try require(result, "the garbage frame is still published")
        try require(published.text == "???not a clean list???\n",
                    "the frame travels verbatim: \(published.text)")

        let failing = try fixture.script(named: "mo-fail", body: """
            printf 'permission denied\\n' >&2
            exit 1
            """)
        let failedModel = QuickScanModel()
        failedModel.run(executableOverride: failing)
        let failure = try await wait(upTo: deadline(10)) {
            failedModel.isRunning ? nil : failedModel.failure
        }
        guard case .failed(let detail) = failure else {
            throw CheckFailure(
                description: "Expected .failed, got \(String(describing: failure))")
        }
        try require(detail == "permission denied",
                    "the CLI's stderr is the detail: \(detail)")
        try require(failedModel.result == nil, "a failed run publishes no result")
    }

    /// A missing executable is `unavailable`; an existing file that cannot be
    /// spawned (no execute bit) is a launch failure carrying the IO detail.
    @MainActor
    private static func checkLaunchOutcomes() async throws {
        let fixture = try Fixture(name: "quickscan-launch")
        defer { fixture.cleanup() }

        let missing = QuickScanModel()
        missing.run(executableOverride:
                        fixture.directory.appendingPathComponent("no-such-mo").path)
        let missingFailure = try await wait(upTo: deadline(10)) {
            missing.isRunning ? nil : missing.failure
        }
        try require(missingFailure == .unavailable,
                    "a missing executable is unavailable: \(String(describing: missingFailure))")
        try require(!missing.isRunning, "a missing executable never runs")

        let unspawnable = fixture.directory.appendingPathComponent("plain-file")
        try "not a program".write(to: unspawnable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644],
                                              ofItemAtPath: unspawnable.path)
        let model = QuickScanModel()
        model.run(executableOverride: unspawnable.path)
        let failure = try await wait(upTo: deadline(10)) {
            model.isRunning ? nil : model.failure
        }
        guard case .launch(let detail) = failure else {
            throw CheckFailure(
                description: "Expected .launch, got \(String(describing: failure))")
        }
        try require(!detail.isEmpty, "the launch detail explains: \(detail)")
        try require(model.result == nil, "an unspawnable executable publishes no result")
    }

    // MARK: Helpers

    private static func deadline(_ seconds: UInt64) -> ContinuousClock.Instant {
        ContinuousClock().now + .seconds(Int(seconds))
    }

    private static func processAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    @MainActor
    private static func wait<T>(upTo deadline: ContinuousClock.Instant,
                                for condition: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        while clock.now < deadline {
            if let result = condition() { return result }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CheckFailure(description: "Timed out waiting for the quick scan check")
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
}

/// A scratch directory with `mo` stand-in scripts, following the check-suite
/// fixture pattern.
private struct Fixture {
    let directory: URL

    init(name: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-quickscan-\(name)-\(UUID())")
        try FileManager.default.createDirectory(at: directory,
                                                withIntermediateDirectories: false)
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
