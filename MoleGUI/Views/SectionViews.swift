import SwiftUI

/// Sidebar destinations. The five Mole sections keep their CLI names in every
/// language; Settings and History are localized.
enum SidebarItem: String, CaseIterable, Identifiable, Hashable {
    case clean
    case apps
    case optimize
    case analyze
    case status
    case settings
    case history

    var id: String { rawValue }

    static let moleSections: [SidebarItem] = [.clean, .apps, .optimize, .analyze, .status]
    static let utilitySections: [SidebarItem] = [.settings, .history]

    var symbolName: String {
        switch self {
        case .clean: "sparkles"
        case .apps: "square.grid.2x2"
        case .optimize: "gauge"
        case .analyze: "chart.pie"
        case .status: "waveform.path.ecg"
        case .settings: "gearshape"
        case .history: "clock.arrow.circlepath"
        }
    }

    func title(_ l10n: L10n) -> String {
        switch self {
        case .clean: "Clean"
        case .apps: "Apps"
        case .optimize: "Optimize"
        case .analyze: "Analyze"
        case .status: "Status"
        case .settings: l10n.string("sidebar.settings")
        case .history: l10n.string("sidebar.history")
        }
    }
}

/// Honest placeholder for the sections whose operations arrive in later stages.
struct SectionPlaceholderView: View {
    @Environment(\.l10n) private var l10n
    let item: SidebarItem

    var body: some View {
        EmptyStatePane(text: l10n.string("section.notConnected"),
                       symbolName: item.symbolName)
    }
}

/// The History section: the locally recorded reports (SQLite, written by the
/// sections themselves) and Mole's own history export. Each block has its own
/// refresh and an honest empty state; clearing the local history is confirmed
/// and never touches Mole's logs.
struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n
    /// The build resolves no macro plugin for `@State` (the codebase keeps
    /// view state in observable holders), so the confirmation flag lives here.
    @ObservedObject private var clearConfirmation = ClearConfirmationState()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                localSection
                Divider()
                moleSection
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            model.history.refresh()
            await model.history.refreshMoleHistory()
        }
        .confirmationDialog(l10n.string("history.clearConfirm"),
                            isPresented: $clearConfirmation.isPresented) {
            Button(l10n.string("history.clearLocal"), role: .destructive) {
                model.history.clear()
            }
            Button(l10n.string("operation.cancel"), role: .cancel) {}
        }
    }

    // MARK: Local reports

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(l10n.string("history.local"))
                    .font(.headline)
                Spacer()
                Button(l10n.string("history.refresh")) {
                    model.history.refresh()
                }
                .controlSize(.small)
                Button(l10n.string("history.clearLocal")) {
                    clearConfirmation.isPresented = true
                }
                .controlSize(.small)
                .disabled(model.history.records.isEmpty)
            }
            if let failure = model.history.storeFailure {
                Text(failureText(failure, mole: false))
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if model.history.records.isEmpty {
                EmptyStatePane(text: l10n.string("history.empty"),
                               symbolName: "clock.arrow.circlepath")
            } else {
                ForEach(model.history.records, id: \.self) { record in
                    HistoryRecordRow(record: record)
                }
            }
        }
    }

    // MARK: Mole history

    private var moleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(l10n.string("history.mole"))
                    .font(.headline)
                Spacer()
                Button(l10n.string("history.refresh")) {
                    Task { await model.history.refreshMoleHistory() }
                }
                .controlSize(.small)
                .disabled(model.history.isLoadingMoleHistory)
            }
            if model.history.isLoadingMoleHistory {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(l10n.string("history.moleLoading"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let failure = model.history.moleFailure {
                Text(failureText(failure, mole: true))
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if let report = model.history.moleReport {
                moleReportBody(report)
            } else {
                EmptyStatePane(text: l10n.string("history.mole.empty"),
                               symbolName: "clock.arrow.circlepath")
            }
        }
    }

    @ViewBuilder
    private func moleReportBody(_ report: MoleHistoryReport) -> some View {
        ForEach(report.logPaths.sorted(by: { $0.key < $1.key }), id: \.key) { key, path in
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("\(logName(key)): ")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        // `%d` takes integers; the counts cross as `Int`, never as String.
        Text(l10n.string("history.mole.counts",
                         [report.sessionCount, report.deletionCount]))
            .font(.caption)
            .foregroundStyle(.secondary)
        if report.sessionCount == 0 && report.deletionCount == 0 {
            Text(l10n.string("history.mole.empty"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        ForEach(report.sessionEntries) { entry in
            Text(entry.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
        ForEach(report.deletionEntries) { entry in
            Text(entry.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }

    private func logName(_ key: String) -> String {
        switch key {
        case "operations":
            return l10n.string("history.mole.logOperations")
        case "deletions":
            return l10n.string("history.mole.logDeletions")
        default:
            return key
        }
    }

    private func failureText(_ failure: HistoryFailure, mole: Bool) -> String {
        switch failure {
        case .unavailable:
            return l10n.string("probe.unavailable")
        case .storage(let detail):
            return mole
                ? l10n.string("history.moleError", [detail])
                : l10n.string("history.storeError", [detail])
        }
    }
}

/// View state for the History clear confirmation.
private final class ClearConfirmationState: ObservableObject {
    @Published var isPresented = false
}

/// One locally recorded report: when it ran, in which section, how it ended,
/// the counts, the volume and the per-item details.
private struct HistoryRecordRow: View {
    @Environment(\.l10n) private var l10n
    let record: HistoryRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(Self.displayDate(record.startedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(sectionName(record.section))
                    .font(.caption.weight(.semibold))
                Text(statusName(record.status))
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
                Spacer()
            }
            // `%d` takes integers; the counts cross as `Int`, never as String.
            Text(l10n.string("history.record.summary",
                             [Int(record.itemCount), Int(record.appliedCount),
                              Int(record.skippedCount), Int(record.failedCount)]))
                .font(.caption)
                .foregroundStyle(.secondary)
            if record.totalBytes > 0 {
                Text(l10n.string("history.record.size",
                                 [ByteCountFormatter.string(fromByteCount: record.totalBytes,
                                                            countStyle: .file)]))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = record.message, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !record.details.isEmpty {
                DisclosureGroup(l10n.string("history.details")) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(record.details, id: \.self) { detail in
                            Text(detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 4)
                }
            }
        }
        .padding(8)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    private func sectionName(_ section: String) -> String {
        switch section {
        case "clean":
            return l10n.string("history.section.clean")
        case "apps":
            return l10n.string("history.section.apps")
        case "optimize":
            return l10n.string("history.section.optimize")
        default:
            return section
        }
    }

    private func statusName(_ status: String) -> String {
        switch status {
        case "preview":
            return l10n.string("history.status.preview")
        case "applied":
            return l10n.string("history.status.applied")
        case "cancelled":
            return l10n.string("history.status.cancelled")
        case "failed":
            return l10n.string("history.status.failed")
        case "partial":
            return l10n.string("history.status.partial")
        default:
            // An unknown status is shown as Mole GUI wrote nothing about it.
            return status
        }
    }

    private static func displayDate(_ iso: String) -> String {
        if let date = ISO8601DateFormatter().date(from: iso) {
            return DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
        }
        return iso
    }
}

/// Shared empty-state layout: a symbol matching the pane plus one honest line.
struct EmptyStatePane: View {
    let text: String
    let symbolName: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbolName)
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}
