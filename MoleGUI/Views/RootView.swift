import Combine
import SwiftUI

/// Main window: system sidebar with the five Mole sections, Settings and History.
struct RootView: View {
    @StateObject private var settings = AppSettings()
    @StateObject private var probe = MoleProbeModel()
    @StateObject private var shell = ShellModel()

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .environment(\.l10n, localization)
        .environment(\.locale, Locale(identifier: settings.resolvedLanguageIdentifier))
        .preferredColorScheme(settings.appearance.colorScheme)
        .frame(minWidth: 720, minHeight: 480)
        .task(id: probe.checkCount) {
            await probe.refresh()
        }
    }

    private var localization: L10n {
        L10n.bundle(for: settings.resolvedLanguageIdentifier)
    }

    @ViewBuilder
    private var sidebar: some View {
        List(selection: $shell.selection) {
            ForEach(SidebarItem.moleSections) { item in
                sidebarRow(item)
            }
            Divider()
            ForEach(SidebarItem.utilitySections) { item in
                sidebarRow(item)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 180, ideal: 210)
    }

    private func sidebarRow(_ item: SidebarItem) -> some View {
        Label(item.title(localization), systemImage: item.symbolName)
            .tag(item)
    }

    @ViewBuilder
    private var detail: some View {
        switch shell.selection {
        case .settings:
            SettingsView(settings: settings, probe: probe)
        case .history:
            HistoryView()
        case .clean, .apps, .optimize, .analyze, .status:
            SectionPlaceholderView(item: shell.selection)
        }
    }
}

private final class ShellModel: ObservableObject {
    @Published var selection: SidebarItem = .clean
}
