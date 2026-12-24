import AppKit
import SwiftUI

// MARK: Shared design tokens

extension Color {
    /// Orange for small text (caption and below): #C55300 in light — the HIG
    /// 26 high-contrast orange (4.55:1 on white); system orange in dark
    /// (7.47:1 on the #1E1E1E window background). Source: hig42-design
    /// color-materials.md, macOS 27 measurements. The warning state is also
    /// duplicated by its text and by the SF Symbol shape (the banner line and
    /// `exclamationmark.triangle`), so colour is never the only carrier.
    /// Pure `.orange` stays for large text only, where 3:1 suffices.
    static let warningText = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark
            ? .systemOrange
            : NSColor(srgbRed: 0xC5 / 255.0, green: 0x53 / 255.0, blue: 0x00 / 255.0,
                      alpha: 1)
    })

    /// Green for status icons: #008932 in light — the HIG 26 high-contrast
    /// green (measured 4.54:1 on white, above the 4.5:1 text minimum);
    /// system green in dark. The state it marks is also duplicated by its
    /// text and by the `checkmark.circle.fill` shape, so colour is never the
    /// only carrier (hig42-design accessibility.md).
    static let statusSuccess = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return isDark
            ? .systemGreen
            : NSColor(srgbRed: 0x00 / 255.0, green: 0x89 / 255.0, blue: 0x32 / 255.0,
                      alpha: 1)
    })
}

// MARK: Shared motion

extension View {
    /// Cross-fades a content swap with `.smooth` — the utility-app default,
    /// never `.bouncy` — and swaps instantly when Reduce Motion is on instead
    /// (hig42-design macos-components.md §9.2). Apply it to the view whose
    /// branches swap on `value` (a phase or state switch).
    func smoothPhaseChange<V: Equatable>(for value: V) -> some View {
        modifier(SmoothPhaseChange(value: value))
    }
}

/// The Reduce-Motion-aware cross-fade behind `smoothPhaseChange(for:)`.
private struct SmoothPhaseChange<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V

    func body(content: Content) -> some View {
        content
            .transition(.opacity)
            .animation(reduceMotion ? nil : .smooth, value: value)
    }
}

// MARK: Shared drill-down navigation

/// One section's drill-down stack path (HIG: a pushed list lives in the same
/// window, not a new one). The build resolves no macro plugin for `@State`, so
/// the path lives in an observable holder owned by the app-lifetime model and
/// therefore survives model ticks and section switches.
final class DrillNavigation: ObservableObject {
    @Published var path = NavigationPath()
    /// The parallel id trail of the pushed rows — the highlight of the row
    /// whose pane is on top. Kept in step by the section's path binding.
    @Published var idTrail: [String] = []
}

/// The id of the row the pointer hovers in a drill list. One shared holder
/// keeps the highlight honest without per-row view state.
final class DrillHoverState: ObservableObject {
    @Published var id: String?
}

/// One System-Settings-style drill row: the name on the left, secondary meta,
/// an optional status badge and a trailing chevron on the right; the whole row
/// is the push target. The row highlights while the pointer is over it or
/// while its pane is on top of the stack, like system list rows (hig42-design
/// macos-components.md §1 split views, §6.3). The vertical padding keeps the
/// hit target at the 28pt minimum.
struct DrillRowView: View {
    @EnvironmentObject private var hover: DrillHoverState
    let id: String
    let name: String
    /// The row's leading monochrome symbol (hig42-design §10: outline
    /// variants suit lists). It covers everything the row holds.
    let symbolName: String
    var meta: String? = nil
    var badgeText: String? = nil
    var active: Bool = false
    let action: () -> Void

    var body: some View {
        let highlighted = hover.id == id || active
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbolName)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, alignment: .center)
                    .accessibilityHidden(true)
                Text(name)
                    .font(.body)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let meta {
                    Text(meta)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                if let badgeText {
                    Text(badgeText)
                        .font(.caption2)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: Capsule())
                }
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 13)
            // The System-Settings row height: comfortable, and far above the
            // 28pt hit minimum (macos-components.md §1, §6.3).
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
            .background(highlighted
                        ? Color.primary.opacity(0.08)
                        : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            hover.id = inside ? id : (hover.id == id ? nil : hover.id)
        }
    }
}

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
        EmptyStatePane(symbolName: item.symbolName,
                       title: item.title(l10n),
                       description: l10n.string("section.notConnected"))
    }
}

/// The History section: the locally recorded reports (SQLite, written by the
/// sections themselves) and Mole's own history export. Each block has its own
/// refresh and an honest empty state; clearing the local history is confirmed
/// and never touches Mole's logs.
struct HistoryView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.l10n) private var l10n
    /// The confirmation flag of the history-clear dialog. `@StateObject`: once
    /// per view identity, so the open dialog survives the monitor ticks that
    /// re-initialize the pane (round-6 review M1).
    @StateObject private var clearConfirmation = ClearConfirmationState()

    var body: some View {
        // The detail pane pushes a record's details in the same window (HIG:
        // "don't open new windows by default"); the system back button and the
        // window title follow the stack.
        NavigationStack(path: drillBinding) {
            rootPane
                .navigationDestination(for: HistoryDrill.self) { target in
                    drilledPane(target)
                }
        }
    }

    private var rootPane: some View {
        // The empty pane is the centered block (§8): it fills the pane
        // instead of riding the scroll view, which pins its content to the
        // top edge.
        Group {
            if model.history.records.isEmpty {
                EmptyStatePane(symbolName: "clock.arrow.circlepath",
                               title: l10n.string("history.emptyTitle"),
                               description: l10n.string("history.empty"),
                               actionLabel: l10n.string("history.refresh")) {
                    model.history.refresh()
                    Task { await model.history.refreshMoleHistory() }
                }
            } else {
                scrollHost
            }
        }
        // HIG §1: one title above the whole split view — the pane owns it and
        // pushed panes override it with the nested list's name (§5).
        .navigationTitle(SidebarItem.history.title(model.l10n))
        .toolbar { sectionToolbar }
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

    private var scrollHost: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                localSection
                Divider()
                moleSection
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
    }

    /// The stack path binding: the app-lifetime holder owns the path so a push
    /// survives model ticks and section switches; the setter keeps the id
    /// trail in step for the row highlight.
    private var drillBinding: Binding<NavigationPath> {
        Binding(get: { model.historyDrill.path },
                set: { newValue in
                    model.historyDrill.path = newValue
                    model.historyDrill.idTrail = Array(model.historyDrill.idTrail
                        .prefix(newValue.count))
                })
    }

    private func push(_ id: String, _ target: HistoryDrill) {
        model.historyDrill.path.append(target)
        model.historyDrill.idTrail.append(id)
    }

    // MARK: Toolbar

    /// The section action as a toolbar SF Symbol, mirrored by a menu command
    /// (`MoleCommands`): refreshes both the local reports and Mole's own
    /// history. `.help` is the icon button's tooltip (§6.1). Round-2 decision
    /// (coordinator): the system glass chip — see the Clean toolbar comment.
    @ToolbarContentBuilder
    private var sectionToolbar: some ToolbarContent {
        ToolbarItem {
            let refreshLabel = l10n.string("history.refresh")
            Button(refreshLabel, systemImage: "arrow.clockwise") {
                // A second refresh while Mole's history loads would race the
                // store read; the button is dimmed for the same reason (the
                // menu command carries the same guard).
                guard !model.history.isLoadingMoleHistory else { return }
                model.history.refresh()
                Task { await model.history.refreshMoleHistory() }
            }
            .help(refreshLabel)
            .disabled(model.history.isLoadingMoleHistory)
        }
    }

    // MARK: Local reports

    private var localSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(l10n.string("history.local"))
                    .font(.headline)
                Spacer()
                // Clearing is a content action, not a section action: it stays
                // in the pane (the toolbar carries the refresh).
                Button(l10n.string("history.clearLocal")) {
                    clearConfirmation.isPresented = true
                }
                .controlSize(.small)
                .disabled(model.history.records.isEmpty)
            }
            if let failure = model.history.storeFailure {
                Text(failureText(failure, mole: false))
                    .font(.caption)
                    .foregroundStyle(Color.warningText)
            }
            if model.history.records.isEmpty {
                EmptyStatePane(symbolName: "clock.arrow.circlepath",
                               title: l10n.string("history.emptyTitle"),
                               description: l10n.string("history.empty"),
                               actionLabel: l10n.string("history.refresh")) {
                    model.history.refresh()
                    Task { await model.history.refreshMoleHistory() }
                }
            } else {
                // One System-Settings-style row per record; tapping pushes the
                // details in the same window (macos-components.md §6.3: at most
                // one disclosure per view — a pushed list has none).
                VStack(alignment: .leading, spacing: 2) {
                    // Lazy: the record list grows with every run; only the
                    // visible rows build.
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(model.history.records, id: \.self) { record in
                            let id = "record:\(record.startedAt)"
                            DrillRowView(id: id,
                                         name: sectionName(record.section),
                                         symbolName: sectionSymbol(record.section),
                                         meta: Self.displayDate(record.startedAt),
                                         badgeText: statusName(record.status),
                                         active: model.historyDrill.idTrail.last == id) {
                                push(id, .record(record.startedAt))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: Mole history

    private var moleSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(l10n.string("history.mole"))
                .font(.headline)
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
                    .foregroundStyle(Color.warningText)
            } else if let report = model.history.moleReport {
                moleReportBody(report)
            } else {
                EmptyStatePane(symbolName: "clock.arrow.circlepath",
                               title: l10n.string("history.emptyTitle"),
                               description: l10n.string("history.mole.empty"),
                               actionLabel: l10n.string("history.refresh")) {
                    model.history.refresh()
                    Task { await model.history.refreshMoleHistory() }
                }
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
            .monospacedDigit()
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

    // MARK: Pushed record pane

    /// One pushed pane: the whole locally recorded report. The window title
    /// follows the pane (HIG §5); the stack's system back button pops it.
    @ViewBuilder
    private func drilledPane(_ target: HistoryDrill) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                switch target {
                case .record(let startedAt):
                    if let record = model.history.records
                        .first(where: { $0.startedAt == startedAt }) {
                        recordBody(record)
                    }
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // macOS 27 scroll edge effect (one edge effect per view).
        .scrollEdgeEffectStyle(.automatic, for: .top)
        .navigationTitle(
            model.history.records
                .first(where: { $0.startedAt == target.startedAt })
                .map { sectionName($0.section) } ?? "")
    }

    private func recordBody(_ record: HistoryRecord) -> some View {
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
                .monospacedDigit()
            if record.totalBytes > 0 {
                Text(l10n.string("history.record.size",
                                 [ByteCountFormatter.string(fromByteCount: record.totalBytes,
                                                            countStyle: .file)]))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            if let message = record.message, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if !record.details.isEmpty {
                Text(l10n.string("history.details"))
                    .font(.headline)
            }
            ForEach(record.details, id: \.self) { detail in
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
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

    /// The row's leading monochrome symbol: the icon of the section the
    /// report belongs to (hig42-design §10).
    private func sectionSymbol(_ section: String) -> String {
        switch section {
        case "clean":
            return "sparkles"
        case "apps":
            return "square.grid.2x2"
        case "optimize":
            return "gauge"
        default:
            return "clock.arrow.circlepath"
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

/// View state for the History clear confirmation.
private final class ClearConfirmationState: ObservableObject {
    @Published var isPresented = false
}

/// The empty-state pane in the standard form (hig42-design macos-components.md
/// §8): ContentUnavailableView with the section's symbol and title, one
/// secondary line, and — when the pane has a next step — a single prominent
/// capsule button inside the component (macOS 26: large buttons are
/// capsules, §6.1). The system component keeps the centring; a pane never
/// floats a text and a button on its own.
struct EmptyStatePane: View {
    let symbolName: String
    let title: String
    let description: String
    var actionLabel: String? = nil
    var action: (() -> Void)? = nil

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: symbolName)
        } description: {
            Text(description)
        } actions: {
            if let actionLabel, let action {
                Button(actionLabel, action: action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
        }
        // The empty state fills its pane and centres itself: a host scroll
        // view must not pin the column to the top edge.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A pushed pane in the History detail stack (HIG: drill-down in the same
/// window). The value is the record's own start timestamp, so a refreshed
/// history shows an empty pane instead of crashing.
enum HistoryDrill: Hashable {
    case record(String)

    var startedAt: String {
        if case .record(let iso) = self { return iso }
        return ""
    }
}
