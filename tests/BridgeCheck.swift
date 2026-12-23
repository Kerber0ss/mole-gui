import Darwin
import Foundation

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
}

@main
struct BridgeCheck {
    static func main() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mole-bridge-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let versionProbe = try fixture(
            "version",
            script: """
                [ "$1" = "--version" ] || exit 2
                printf '\\nMole version 1.2.3\\n'
                """,
            in: directory
        )
        let version = try await checkMoleVersion(executable: versionProbe.path)
        guard version == "1.2.3" else {
            throw CheckFailure(description: "Unexpected version: \(version)")
        }

        let errorProbe = try fixture(
            "failure",
            script: """
                printf 'fixture error\\n' >&2
                exit 7
                """,
            in: directory
        )
        do {
            _ = try await checkMoleVersion(executable: errorProbe.path)
            throw CheckFailure(description: "Expected a typed MoleError")
        } catch MoleError.Failed(let status, let detail) {
            guard status.contains("7"), detail == "fixture error" else {
                throw CheckFailure(description: "Lost status or stderr across the bridge")
            }
        }

        do {
            _ = try await checkMoleVersion(
                executable: directory.appendingPathComponent("missing-mo").path
            )
            throw CheckFailure(description: "Expected NotFound for a missing executable")
        } catch MoleError.NotFound {
            // The interface maps a missing executable to its "not installed" state.
        }

        let slowProbe = try fixture(
            "slow",
            script: """
                printf '%s\\n' "$$" > "$0.pid"
                exec /bin/sleep 30
                """,
            in: directory
        )
        let task = Task { try await checkMoleVersion(executable: slowProbe.path) }
        defer { task.cancel() }
        let clock = ContinuousClock()
        let pidFile = slowProbe.appendingPathExtension("pid")
        let pid: pid_t = try await wait(upTo: clock.now + .seconds(5)) {
            guard let data = try? Data(contentsOf: pidFile),
                  let content = String(data: data, encoding: .utf8) else { return nil }
            return pid_t(content.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        task.cancel()
        _ = try await wait(upTo: clock.now + .seconds(5)) {
            kill(pid, 0) == -1 && errno == ESRCH ? true : nil
        }
        do {
            _ = try await task.value
            throw CheckFailure(description: "Expected CancellationError")
        } catch is CancellationError {
            // The child was killed with the cancelled probe.
        }

        // Version-probe outcomes the interface distinguishes: an empty
        // `--version` output is `MissingVersion` (a line without the
        // `Mole version ` prefix is not a version), and any other string
        // travels verbatim — there is no minimum-version gate, so a
        // compatible CLI update never forces a GUI rebuild.
        let silentProbe = try fixture(
            "silent-version",
            script: """
                [ "$1" = "--version" ] || exit 2
                printf '\\n'
                """,
            in: directory
        )
        do {
            _ = try await checkMoleVersion(executable: silentProbe.path)
            throw CheckFailure(description: "Expected MissingVersion for empty version output")
        } catch MoleError.MissingVersion {
            // Expected.
        }

        let oddProbe = try fixture(
            "odd-version",
            script: """
                printf 'Mole version 9999.0.0-nightly+abc123\\n'
                """,
            in: directory
        )
        let oddVersion = try await checkMoleVersion(executable: oddProbe.path)
        guard oddVersion == "9999.0.0-nightly+abc123" else {
            throw CheckFailure(description: "The version must travel verbatim: \(oddVersion)")
        }

        // A hanging probe: the Rust bridge's 10-second timeout fires and the
        // child is killed with it (`kill_on_drop`).
        let hangingProbe = try fixture(
            "hanging",
            script: """
                exec /bin/sleep 120
                """,
            in: directory
        )
        do {
            _ = try await checkMoleVersion(executable: hangingProbe.path)
            throw CheckFailure(description: "Expected TimedOut for a hanging probe")
        } catch MoleError.TimedOut {
            // Expected.
        }

        // The probe model maps the same outcomes for the interface.
        try await checkProbeModel(missingExecutable: directory.appendingPathComponent("missing-mo").path,
                                  silentVersion: silentProbe.path,
                                  oddVersion: oddProbe.path)

        print("Swift–Rust bridge passed: version, typed error, missing executable, "
            + "cancellation and child exit, empty and garbage versions, probe timeout, "
            + "probe model mapping.")
    }

    /// The `MoleProbeModel` environment outcomes: a missing executable is
    /// `unavailable`, an empty version output is `missingVersion`, and a
    /// garbage version is installed verbatim (no minimum-version gate).
    @MainActor
    private static func checkProbeModel(missingExecutable: String,
                                        silentVersion: String,
                                        oddVersion: String) async throws {
        let missing = MoleProbeModel()
        await missing.refresh(executableOverride: missingExecutable)
        guard missing.state == .unavailable else {
            throw CheckFailure(description: "Expected .unavailable, got \(missing.state)")
        }

        let silent = MoleProbeModel()
        await silent.refresh(executableOverride: silentVersion)
        guard silent.state == .failed(.missingVersion) else {
            throw CheckFailure(description: "Expected .missingVersion, got \(silent.state)")
        }

        let odd = MoleProbeModel()
        await odd.refresh(executableOverride: oddVersion)
        guard odd.state == .installed(version: "9999.0.0-nightly+abc123") else {
            throw CheckFailure(description: "Expected the verbatim version, got \(odd.state)")
        }
    }

    private static func fixture(_ name: String, script: String, in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private static func wait<T>(upTo deadline: ContinuousClock.Instant,
                                for condition: () -> T?) async throws -> T {
        let clock = ContinuousClock()
        while clock.now < deadline {
            if let result = condition() { return result }
            try await Task.sleep(for: .milliseconds(25))
        }
        throw CheckFailure(description: "Timed out waiting for the fixture process")
    }
}
