import Combine
import SwiftUI

@main
struct MoleGUIApp: App {
    var body: some Scene {
        WindowGroup("Mole GUI") {
            MoleVersionView()
        }
        .defaultSize(width: 480, height: 300)
    }
}

private struct MoleVersionView: View {
    private final class Model: ObservableObject {
        @Published var check: Check = .checking
        @Published var refreshCount = 0
    }

    private enum Check {
        case checking
        case installed(String)
        case failed(String)
    }

    @StateObject private var model = Model()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("Mole CLI", systemImage: "terminal")
                .font(.title2)

            switch model.check {
            case .checking:
                ProgressView("Checking Mole…")
            case .installed(let version):
                Label("Mole \(version) detected", systemImage: "checkmark.circle")
            case .failed(let detail):
                Label("Mole check failed", systemImage: "exclamationmark.triangle")
                Text(detail)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }

            Button("Check Again") {
                model.refreshCount += 1
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(24)
        .task(id: model.refreshCount) {
            model.check = .checking
            do {
                let version = try await checkMoleVersion(executable: "/opt/homebrew/bin/mo")
                try Task.checkCancellation()
                model.check = .installed(version)
            } catch {
                guard !Task.isCancelled else { return }
                model.check = .failed(error.localizedDescription)
            }
        }
    }
}
