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
            print("Swift–Rust bridge passed: version, typed error, missing executable, cancellation and child exit.")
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
