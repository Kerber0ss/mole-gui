import Combine
import Foundation

/// Locates and probes the Homebrew-installed Mole executable.
enum MoleCLI {
    /// Finder launches receive a minimal PATH, so the known Homebrew locations
    /// are checked directly instead of relying on process lookup.
    static let candidateExecutables = [
        "/opt/homebrew/bin/mo",
        "/usr/local/bin/mo",
    ]

    static func detectExecutable(fileManager: FileManager = .default) -> String? {
        candidateExecutables.first { fileManager.isExecutableFile(atPath: $0) }
    }
}

func checkMoleVersion(executable: String) async throws -> String {
    let check = MoleVersionCheck()
    return try await withTaskCancellationHandler {
        do {
            let version = try await check.run(executable: executable)
            try Task.checkCancellation()
            return version
        } catch {
            try Task.checkCancellation()
            throw error
        }
    } onCancel: {
        check.cancel()
    }
}

/// Outcome of the read-only `mo --version` probe. The interface distinguishes
/// loading, an installed CLI, a failure and a missing CLI with these cases.
enum MoleProbeState: Equatable {
    case checking
    case installed(version: String)
    case unavailable
    case failed(MoleProbeFailure)
}

enum MoleProbeFailure: Equatable {
    case timedOut
    case missingVersion
    case launch(String)
    case commandFailed(detail: String)
    case generic
}

@MainActor
final class MoleProbeModel: ObservableObject {
    @Published private(set) var state: MoleProbeState = .checking
    @Published private(set) var checkCount = 0

    func recheck() {
        checkCount += 1
    }

    /// Run the probe. `executableOverride` is a test seam; production leaves
    /// it `nil` and the interface probes the detected executable.
    func refresh(executableOverride: String? = nil) async {
        state = .checking
        guard let executable = executableOverride ?? MoleCLI.detectExecutable() else {
            state = .unavailable
            return
        }
        do {
            let version = try await checkMoleVersion(executable: executable)
            try Task.checkCancellation()
            state = .installed(version: version)
        } catch {
            guard !Task.isCancelled else { return }
            state = Self.probeState(for: error)
        }
    }

    private static func probeState(for error: Error) -> MoleProbeState {
        if let error = error as? MoleError {
            switch error {
            case .NotFound:
                return .unavailable
            case .TimedOut:
                return .failed(.timedOut)
            case .MissingVersion:
                return .failed(.missingVersion)
            case .Launch(let detail):
                return .failed(.launch(detail))
            case .Failed(_, let detail):
                return .failed(.commandFailed(detail: detail))
            case .RelativePath, .Cancelled, .InvalidPath, .Parse, .Storage,
                 .ApplyDisabled, .StalePreview, .ExclusionNotInPreview:
                return .failed(.generic)
            }
        }
        return .failed(.generic)
    }
}
