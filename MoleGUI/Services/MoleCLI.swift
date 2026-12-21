import Foundation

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
