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

/// Local history arrives with the storage stage; until then the pane states it.
struct HistoryView: View {
    @Environment(\.l10n) private var l10n

    var body: some View {
        EmptyStatePane(text: l10n.string("history.empty"),
                       symbolName: "clock.arrow.circlepath")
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
