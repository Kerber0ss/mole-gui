import AppKit
import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

/// Verifies the status monitor model against a fixture NDJSON stream instead of
/// the real Mole CLI: the null-tolerant first frame, a stream break with
/// automatic reconnect, a simulated wake restart, stop and kill_now reaping the
/// child, the bounded chart history, the publish guards that keep 5 Hz polling
/// from re-rendering unchanged values, settings persistence and the
/// localization tables. Pass `--live` to additionally probe the real CLI.
///
/// The login item is never touched: this binary must not register anything.
@main
struct StatusCheck {
    static func main() async throws {
        // Unbuffered stdout: the checks report progress as they run, and a
        // timeout must not swallow the report through a lost buffer.
        setvbuf(stdout, nil, _IONBF, 0)
        let live = CommandLine.arguments.contains("--live")
        try await runAllChecks(live: live)
        print("Status check passed: fixture stream, break reconnect, wake restart, "
            + "stop and kill_now, bounded history, publish guards, persistence, "
            + "localization\(live ? ", live CLI" : "").")
    }

    @MainActor
    private static func runAllChecks(live: Bool) async throws {
        try await labeled("stream break reconnects") { try await checkStreamBreakReconnects() }
        try await labeled("stop kills child") { try await checkStopKillsChild() }
        try await labeled("kill_now reaps child") { try await checkKillNowReapsChild() }
        try await labeled("wake restarts stream") { try await checkWakeRestartsStream() }
        try await labeled("bounded history") { try checkBoundedHistory() }
        try await labeled("publish guards") { try checkUnchangedPollDoesNotPublish() }
        try await labeled("settings persistence") { try checkSettingsPersistence() }
        try await labeled("localization") { try checkLocalizationTables() }
        if live {
            try await labeled("live CLI") { try await checkLiveStream() }
        }
    }

    /// Runs one check, reporting which one fails instead of a bare timeout.
    private static func labeled(_ name: String,
                                _ work: @MainActor () async throws -> Void) async throws {
        do {
            try await work()
            print("status-check: \(name) ok")
        } catch {
            print("status-check: \(name) FAILED: \(error)")
            throw error
        }
    }

    // MARK: Fixture stream

    /// A stream that ends after its first run must reconnect automatically and
    /// pick up the second run's data.
    @MainActor
    private static func checkStreamBreakReconnects() async throws {
        let fixture = try Fixture(mode: "twice")
        defer { fixture.cleanup() }
        let model = StatusMonitorModel()
        model.begin(intervalSeconds: 1, executableOverride: fixture.scriptPath)
        defer { model.stop() }

        // First run: the sparse frame and the usage-11 frame must both parse.
        do {
            _ = try await wait(upTo: deadline(10)) {
                if case .streaming = model.connection,
                   let usage = model.latest?.cpu.usagePercent, usage == 11.0 {
                    return true
                }
                return nil
            }
        } catch {
            print("  debug: connection=\(model.connection) exec=\(model.executablePath ?? "nil") "
                + "latest=\(model.latest.map { "usage \($0.cpu.usagePercent)" } ?? "nil") "
                + "samples=\(model.sampleCount) history=\(model.history.count) "
                + "lastError=\(model.lastError ?? "nil") "
                + "fixturePid=\(fixture.currentPID().map(String.init) ?? "nil")")
            throw error
        }
        try require(model.history.count >= 1, "The first run must produce samples")

        // The child exits after its first run; Rust reconnects and relaunches
        // it. The second run reports usage 55 while streaming, proving the
        // break recovered end to end.
        _ = try await wait(upTo: deadline(15)) {
            if case .streaming = model.connection,
               model.latest?.cpu.usagePercent == 55.0 {
                return true
            }
            return nil
        }
        try require(model.sampleCount >= 2, "Reconnect must keep ingesting samples")

        model.stop()
        _ = try await wait(upTo: deadline(8)) {
            if case .stopped = model.connection { return true }
            return nil
        }
    }

    /// `stop()` must end the stream and reap the child process.
    @MainActor
    private static func checkStopKillsChild() async throws {
        let fixture = try Fixture(mode: "sleep")
        defer { fixture.cleanup() }
        let model = StatusMonitorModel()
        model.begin(intervalSeconds: 1, executableOverride: fixture.scriptPath)

        _ = try await wait(upTo: deadline(10)) {
            if case .streaming = model.connection { return true }
            return nil
        }
        let pid = try require(fixture.currentPID(), "The fixture must report its PID")
        try require(processAlive(pid), "The fixture child must be running before stop")

        model.stop()
        _ = try await wait(upTo: deadline(8)) {
            if case .stopped = model.connection { return true }
            return nil
        }
        _ = try await wait(upTo: deadline(5)) {
            if !processAlive(pid) { return true }
            return nil
        }
    }

    /// `kill_now()` must synchronously reap the child (the quit path).
    @MainActor
    private static func checkKillNowReapsChild() async throws {
        let fixture = try Fixture(mode: "sleep")
        defer { fixture.cleanup() }
        let model = StatusMonitorModel()
        model.begin(intervalSeconds: 1, executableOverride: fixture.scriptPath)

        _ = try await wait(upTo: deadline(10)) {
            if case .streaming = model.connection { return true }
            return nil
        }
        let pid = try require(fixture.currentPID(), "The fixture must report its PID")

        model.killNow()
        // The child dies immediately; Rust may reconnect afterwards, so stop
        // right away to end the whole cycle.
        _ = try await wait(upTo: deadline(5)) {
            if !processAlive(pid) { return true }
            return nil
        }
        model.stop()
        _ = try await wait(upTo: deadline(8)) {
            if case .stopped = model.connection { return true }
            return nil
        }
    }

    /// A wake notification must restart the stream even though the old child is
    /// still alive and streaming.
    @MainActor
    private static func checkWakeRestartsStream() async throws {
        let fixture = try Fixture(mode: "sleep")
        defer { fixture.cleanup() }
        let model = StatusMonitorModel()
        model.begin(intervalSeconds: 1, executableOverride: fixture.scriptPath)

        _ = try await wait(upTo: deadline(10)) {
            if case .streaming = model.connection { return true }
            return nil
        }
        let oldPID = try require(fixture.currentPID(), "The fixture must report its PID")

        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.didWakeNotification, object: nil)

        // The restart relaunches the fixture; the new child reports a new PID.
        _ = try await wait(upTo: deadline(10)) {
            if let pid = fixture.currentPID(), pid != oldPID,
               case .streaming = model.connection {
                return true
            }
            return nil
        }
        model.stop()
        _ = try await wait(upTo: deadline(8)) {
            if case .stopped = model.connection { return true }
            return nil
        }
    }

    // MARK: Model guards

    /// The chart history is bounded and drops the oldest samples first.
    @MainActor
    private static func checkBoundedHistory() throws {
        let model = StatusMonitorModel()
        for sequence in 1...300 {
            model.ingest(MonitorUpdate(connection: .streaming,
                                       snapshot: snapshot(sequence: UInt64(sequence)),
                                       sequence: UInt64(sequence),
                                       lastError: nil))
        }
        try require(model.history.count == 240,
                    "The history must stay bounded at 240 samples, got \(model.history.count)")
        try require(model.sampleCount == 300,
                    "Every accepted snapshot must be counted, got \(model.sampleCount)")
        try require(model.history.first?.snapshot.processCount == 61,
                    "The oldest kept sample must be number 61")
        try require(model.history.last?.snapshot.processCount == 300,
                    "The newest sample must be kept")

        // A repeated sequence must not append twice.
        let duplicate = MonitorUpdate(connection: .streaming,
                                      snapshot: snapshot(sequence: 300),
                                      sequence: 300,
                                      lastError: nil)
        model.ingest(duplicate)
        try require(model.history.count == 240 && model.sampleCount == 300,
                    "A repeated sequence must not add a sample")
    }

    /// 5 Hz polling of an unchanged state must not fire `objectWillChange`.
    @MainActor
    private static func checkUnchangedPollDoesNotPublish() throws {
        let model = StatusMonitorModel()
        var fires = 0
        let cancellable = model.objectWillChange.sink { _ in fires += 1 }
        defer { cancellable.cancel() }

        let update = MonitorUpdate(connection: .streaming,
                                   snapshot: snapshot(sequence: 1),
                                   sequence: 1,
                                   lastError: nil)
        model.ingest(update)
        let afterFirst = fires
        try require(afterFirst > 0, "The first sample must publish")

        // Identical polls: no state changed, so nothing may publish.
        for _ in 0..<5 {
            model.ingest(update)
        }
        try require(fires == afterFirst,
                    "Unchanged polls must not publish (fired \(fires - afterFirst) extra times)")

        model.ingest(MonitorUpdate(connection: .streaming,
                                   snapshot: snapshot(sequence: 2),
                                   sequence: 2,
                                   lastError: nil))
        try require(fires > afterFirst, "A new sample must publish")
    }

    // MARK: Settings and localization

    @MainActor
    private static func checkSettingsPersistence() throws {
        let suiteName = "molegui.status-check.\(UUID())"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            throw CheckFailure(description: "Could not create a test defaults suite")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let fresh = AppSettings(defaults: defaults)
        try require(fresh.pollInterval == .seconds2, "The interval must default to 2 s")
        try require(fresh.visibleMetrics == Set(StatusMetric.allCases),
                    "All metrics must be visible by default")
        try require(fresh.showInDock, "Dock visibility must default to on")

        fresh.pollInterval = .seconds5
        fresh.visibleMetrics = [.cpu, .network]
        fresh.showInDock = false

        let relaunched = AppSettings(defaults: defaults)
        try require(relaunched.pollInterval == .seconds5, "The interval must persist")
        try require(relaunched.visibleMetrics == [.cpu, .network],
                    "The metric selection must persist")
        try require(!relaunched.showInDock, "The Dock choice must persist")
    }

    private static func checkLocalizationTables() throws {
        guard CommandLine.arguments.count > 1 else {
            throw CheckFailure(description: "Usage: status-check <resources-directory> [--live]")
        }
        let resourcePath = URL(fileURLWithPath: CommandLine.arguments[1]).path
        let english = L10n.table(language: "en", resourcePath: resourcePath)
        let russian = L10n.table(language: "ru", resourcePath: resourcePath)
        try require(!english.isEmpty && !russian.isEmpty,
                    "Localization tables must not be empty")
        try require(Set(english.keys) == Set(russian.keys),
                    "EN and RU tables must share the same keys")

        let required = [
            "status.idle", "status.connecting", "status.live", "status.reconnecting",
            "status.failed", "status.stopped", "status.waiting",
            "metric.cpu", "metric.cpu.load", "metric.memory", "metric.memory.used",
            "metric.swap", "metric.swap.used", "metric.swap.none",
            "metric.disk", "metric.disk.used", "metric.disk.external",
            "metric.network", "metric.network.subtitle",
            "metric.battery", "metric.battery.timeLeft",
            "battery.status.charging", "battery.status.discharging",
            "battery.status.acPower", "battery.health.good",
            "metric.processes", "metric.processes.subtitle",
            "metric.temperatures", "metric.temp.cpu", "metric.temp.gpu",
            "metric.temp.battery", "metric.temp.fan",
            "chart.cpu", "chart.memory", "chart.network", "processes.title",
            "menu.openGUI", "menu.diskMap", "menu.quit",
            "menu.launchAtLogin", "menu.launchAtLoginNote",
            "menu.quickScan", "menu.quickScanRunning", "menu.quickScanAgain",
            "menu.quickScanClose", "menu.quickScanHint", "menu.quickScanNote",
            "quickscan.unavailable", "quickscan.timedOut", "quickscan.failed",
            "quickscan.launch", "quickscan.generic",
            "settings.monitoring", "settings.interval", "settings.interval.every",
            "settings.metricsFooter", "settings.system", "settings.showInDock",
            "settings.quit",
        ]
        for key in required {
            try require(english[key] != nil && russian[key] != nil, "Missing key \(key)")
        }

        // Format specifiers must match how the views call them: the CPU load
        // line takes three Doubles via String(format:), everything listed here
        // takes strings via l10n.string(_:[]).
        let load = english["metric.cpu.load"] ?? ""
        try require(load.components(separatedBy: "%.2f").count - 1 == 3,
                    "metric.cpu.load must format three load values")
        for key in ["metric.memory.used", "metric.swap.used", "metric.disk.used",
                    "metric.battery.timeLeft", "metric.temp.cpu", "metric.temp.gpu",
                    "metric.temp.battery", "metric.temp.fan", "settings.interval.every",
                    "quickscan.failed", "quickscan.launch"] {
            try require((english[key] ?? "").contains("%@"),
                        "\(key) must take a string argument in EN")
            try require((russian[key] ?? "").contains("%@"),
                        "\(key) must take a string argument in RU")
        }
    }

    // MARK: Live CLI (opt-in)

    @MainActor
    private static func checkLiveStream() async throws {
        guard let executable = MoleCLI.detectExecutable() else {
            print("live: Mole CLI not found, skipped")
            return
        }
        print("live: streaming the real CLI status watch…")
        let model = StatusMonitorModel()
        model.begin(intervalSeconds: 2)
        defer { model.stop() }

        _ = try await wait(upTo: deadline(25)) {
            if case .streaming = model.connection, model.latest != nil { return true }
            return nil
        }
        guard let snapshot = model.latest else {
            throw CheckFailure(description: "The live stream produced no snapshot")
        }
        try require(snapshot.cpu.usagePercent >= 0 && snapshot.cpu.usagePercent <= 100,
                    "Live CPU usage out of range: \(snapshot.cpu.usagePercent)")
        try require(snapshot.processCount > 0, "The live process count must be positive")
        try require(!snapshot.collectedAt.isEmpty, "The live snapshot must carry a timestamp")

        // The configured interval is 2 s; a second sample proves periodicity.
        _ = try await wait(upTo: deadline(12)) {
            model.history.count >= 2 ? true : nil
        }
        model.stop()
        _ = try await wait(upTo: deadline(8)) {
            if case .stopped = model.connection { return true }
            return nil
        }
        print("live: streamed \(model.sampleCount) samples from \(executable)")
    }

    // MARK: Helpers

    private static func deadline(_ seconds: UInt64) -> ContinuousClock.Instant {
        ContinuousClock().now + .seconds(Int(seconds))
    }

    private static func processAlive(_ pid: Int32) -> Bool {
        kill(pid, 0) == 0
    }

    @MainActor
    private static func snapshot(sequence: UInt64) -> StatusSnapshot {
        StatusSnapshot(
            collectedAt: "fixture-\(sequence)",
            healthScore: nil,
            healthMessage: nil,
            processCount: Int64(sequence),
            cpu: CpuSample(usagePercent: Double(sequence), load1: 0, load5: 0,
                           load15: 0, coreCount: 8),
            memory: MemorySample(usedBytes: 0, totalBytes: 0, usedPercent: 0,
                                 pressure: "", swapUsedBytes: 0, swapTotalBytes: 0),
            disks: [],
            diskReadRate: 0,
            diskWriteRate: 0,
            network: [],
            battery: nil,
            temperatures: nil,
            topProcesses: []
        )
    }

    private static func require<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw CheckFailure(description: message) }
        return value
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
        throw CheckFailure(description: "Timed out waiting for the status monitor")
    }
}

/// A bash stand-in for `mo status --watch`. It emits NDJSON frames on stdout
/// and reports its PID so the check can verify reaping. `twice` exits after one
/// run (simulating a stream break; Rust reconnects and relaunches it), `sleep`
/// keeps a child alive so stop and kill_now can be observed.
private struct Fixture {
    let directory: URL
    let scriptPath: String
    let counterPath: String
    let pidPath: String

    init(mode: String) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-status-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        scriptPath = directory.appendingPathComponent("fake-mo.sh").path
        counterPath = directory.appendingPathComponent("run-count").path
        pidPath = directory.appendingPathComponent("child.pid").path

        let script = """
        #!/bin/bash
        counter_file="${FIXTURE_COUNTER:?FIXTURE_COUNTER is required}"
        pid_file="${FIXTURE_PIDFILE:?FIXTURE_PIDFILE is required}"
        mode="${FIXTURE_MODE:?FIXTURE_MODE is required}"

        run=0
        if [ -f "$counter_file" ]; then
            run=$(cat "$counter_file")
        fi
        run=$((run + 1))
        echo "$run" > "$counter_file"
        echo "$$" > "$pid_file"

        frame() {
            echo "{\\"collected_at\\":\\"fixture\\",\\"procs\\":10,\\"cpu\\":{\\"usage\\":$1,\\"load1\\":1.0,\\"load5\\":1.0,\\"load15\\":1.0,\\"core_count\\":8},\\"memory\\":{\\"used\\":100,\\"total\\":200,\\"used_percent\\":50.0,\\"pressure\\":\\"\\",\\"swap_used\\":0,\\"swap_total\\":0},\\"disks\\":[],\\"network\\":[],\\"batteries\\":null,\\"thermal\\":null,\\"top_processes\\":null}"
        }

        case "$mode" in
        twice)
            if [ "$run" -eq 1 ]; then
                # The real first frame carries nulls; a sparse frame must parse.
                # Stay alive long enough for the 200 ms Swift poll to observe
                # the streaming state before the simulated break.
                echo '{"collected_at":"fixture"}'
                frame 11.0
                sleep 1.5
            else
                frame 55.0
                sleep 2
            fi
            exit 0
            ;;
        sleep)
            frame 22.0
            # exec replaces the shell: the PID that reports itself is also the
            # process holding the stdout pipe, so killing it closes the pipe
            # at once instead of leaving an orphan that keeps it open.
            exec sleep 30
            ;;
        *)
            exit 1
            ;;
        esac
        """
        try script.write(to: URL(fileURLWithPath: scriptPath),
                         atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755],
                                              ofItemAtPath: scriptPath)
        setenv("FIXTURE_MODE", mode, 1)
        setenv("FIXTURE_COUNTER", counterPath, 1)
        setenv("FIXTURE_PIDFILE", pidPath, 1)
    }

    func currentPID() -> Int32? {
        guard let text = try? String(contentsOfFile: pidPath, encoding: .utf8) else {
            return nil
        }
        return Int32(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: directory)
    }
}