import Combine
import SwiftUI

/// Main window: system sidebar with the five Mole sections, Settings and History.
/// State is shared with the menu bar through the app-lifetime `AppModel`.
struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .environment(\.l10n, model.l10n)
        .environment(\.locale, Locale(identifier: model.settings.resolvedLanguageIdentifier))
        .preferredColorScheme(model.settings.appearance.colorScheme)
        .frame(minWidth: 720, minHeight: 480)
        .task { model.begin() }
        .task(id: model.probe.checkCount) { await model.probe.refresh() }
    }

    @ViewBuilder
    private var sidebar: some View {
        List(selection: Binding(get: { model.selection }, set: { model.selection = $0 })) {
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
        Label(item.title(model.l10n), systemImage: item.symbolName)
            .tag(item)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.selection {
        case .settings:
            SettingsView()
        case .history:
            HistoryView()
        case .status:
            StatusView()
        case .analyze:
            AnalyzeView()
        case .clean:
            CleanView()
        case .apps:
            AppsView()
        case .optimize:
            SectionPlaceholderView(item: model.selection)
        }
    }
}