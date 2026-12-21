import Combine
import SwiftUI

/// Language, appearance and the read-only Mole CLI check.
struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var probe: MoleProbeModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        Form {
            Section {
                Picker(l10n.string("settings.language"), selection: $settings.language) {
                    Text(l10n.string("settings.language.system")).tag(AppLanguage.system)
                    Text("English").tag(AppLanguage.en)
                    Text("Русский").tag(AppLanguage.ru)
                }
                Picker(l10n.string("settings.appearance"), selection: $settings.appearance) {
                    Text(l10n.string("settings.appearance.system")).tag(AppAppearance.system)
                    Text(l10n.string("settings.appearance.light")).tag(AppAppearance.light)
                    Text(l10n.string("settings.appearance.dark")).tag(AppAppearance.dark)
                }
            }
            Section {
                MoleProbeStatusRow(state: probe.state)
                Button(l10n.string("settings.checkAgain")) {
                    probe.recheck()
                }
            } header: {
                Text(l10n.string("settings.moleCli"))
            }
        }
        .formStyle(.grouped)
    }
}

private struct MoleProbeStatusRow: View {
    @Environment(\.l10n) private var l10n
    let state: MoleProbeState

    var body: some View {
        switch state {
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(l10n.string("probe.checking"))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel(l10n.string("probe.checking"))
        case .installed(let version):
            Label(l10n.string("probe.installed", [version]), systemImage: "checkmark.circle")
        case .unavailable:
            Label(l10n.string("probe.unavailable"), systemImage: "exclamationmark.triangle")
        case .failed(let failure):
            VStack(alignment: .leading, spacing: 4) {
                Label(l10n.string("probe.failed"), systemImage: "exclamationmark.triangle")
                if let detail = failureDetail(failure) {
                    Text(detail)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func failureDetail(_ failure: MoleProbeFailure) -> String? {
        switch failure {
        case .commandFailed(let detail):
            return detail.isEmpty ? nil : detail
        case .launch(let message):
            return l10n.string("probe.error.launch", [message])
        case .timedOut:
            return l10n.string("probe.error.timedOut")
        case .missingVersion:
            return l10n.string("probe.error.missingVersion")
        case .generic:
            return l10n.string("probe.error.generic")
        }
    }
}
