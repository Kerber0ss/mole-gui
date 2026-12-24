import AppKit
import SwiftUI

/// Interface, monitoring and system settings. Shared with the menu bar through
/// the app-lifetime `AppModel`; the menu bar writes the same settings store.
struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n

    var body: some View {
        Form {
            Section {
                Picker(l10n.string("settings.language"), selection: languageBinding) {
                    Text(l10n.string("settings.language.system")).tag(AppLanguage.system)
                    Text("English").tag(AppLanguage.en)
                    Text("Русский").tag(AppLanguage.ru)
                }
                Picker(l10n.string("settings.appearance"), selection: appearanceBinding) {
                    Text(l10n.string("settings.appearance.system")).tag(AppAppearance.system)
                    Text(l10n.string("settings.appearance.light")).tag(AppAppearance.light)
                    Text(l10n.string("settings.appearance.dark")).tag(AppAppearance.dark)
                }
            } header: {
                Text(l10n.string("settings.interface"))
            }

            Section {
                Picker(l10n.string("settings.interval"), selection: intervalBinding) {
                    ForEach(MonitorInterval.allCases) { interval in
                        Text(l10n.string("settings.interval.every",
                                         [String(interval.seconds)]))
                            .tag(interval)
                    }
                }
                // Grouped forms use mini switches for their toggles
                // (hig42-design macos-components.md §5, HIG Toggles).
                ForEach(StatusMetric.allCases) { metric in
                    Toggle(metricTitle(metric), isOn: metricBinding(metric))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                }
            } header: {
                Text(l10n.string("settings.monitoring"))
            } footer: {
                Text(l10n.string("settings.metricsFooter"))
            }

            Section {
                Toggle(l10n.string("settings.showInDock"), isOn: dockBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                Toggle(l10n.string("menu.launchAtLogin"), isOn: loginBinding)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                if let loginError = model.loginItem.errorMessage {
                    Text(loginError)
                        .font(.caption)
                        .foregroundStyle(Color.warningText)
                }
                Text(l10n.string("menu.launchAtLoginNote"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(l10n.string("settings.quit")) {
                    NSApp.terminate(nil)
                }
            } header: {
                Text(l10n.string("settings.system"))
            }

            Section {
                MoleProbeStatusRow(state: model.probe.state)
                Button(l10n.string("settings.checkAgain")) {
                    model.probe.recheck()
                }
            } header: {
                Text(l10n.string("settings.moleCli"))
            }
        }
        .formStyle(.grouped)
        // HIG §1: one title above the whole split view — the pane owns it.
        .navigationTitle(l10n.string("sidebar.settings"))
        // The login-item error is localized by the model; keep its snapshot
        // in step with the language like the section models do.
        .task(id: l10n.languageIdentifier) { model.loginItem.setLocalization(l10n) }
        .onAppear { model.loginItem.refresh() }
    }

    // MARK: Bindings

    private var languageBinding: Binding<AppLanguage> {
        Binding(get: { model.settings.language },
                set: { model.settings.language = $0 })
    }

    private var appearanceBinding: Binding<AppAppearance> {
        Binding(get: { model.settings.appearance },
                set: { model.settings.appearance = $0 })
    }

    private var intervalBinding: Binding<MonitorInterval> {
        Binding(get: { model.settings.pollInterval },
                set: { model.settings.pollInterval = $0 })
    }

    private var dockBinding: Binding<Bool> {
        Binding(get: { model.settings.showInDock },
                set: { model.settings.showInDock = $0 })
    }

    private func metricBinding(_ metric: StatusMetric) -> Binding<Bool> {
        Binding(
            get: { model.settings.visibleMetrics.contains(metric) },
            set: { visible in
                var metrics = model.settings.visibleMetrics
                if visible {
                    metrics.insert(metric)
                } else {
                    metrics.remove(metric)
                }
                model.settings.visibleMetrics = metrics
            }
        )
    }

    private func metricTitle(_ metric: StatusMetric) -> String {
        l10n.string("metric.\(metric.rawValue)")
    }

    // MARK: Login item

    private var loginBinding: Binding<Bool> {
        Binding(get: { model.loginItem.isEnabled },
                set: { model.loginItem.setEnabled($0) })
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