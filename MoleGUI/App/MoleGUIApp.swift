import SwiftUI

@main
struct MoleGUIApp: App {
    /// One app-lifetime model serves the window and the menu bar, so a single
    /// monitor stream, settings store and quick scan are shared.
    @StateObject private var model = AppModel()

    var body: some Scene {
        // A single `Window` (not `WindowGroup`) so the menu bar can reopen the
        // same window on a chosen section instead of spawning duplicates.
        Window("Mole GUI", id: "main") {
            RootView()
                .environmentObject(model)
        }
        .defaultSize(width: 880, height: 580)

        // The menu bar scene outlives the window: closing the main window keeps
        // the app and its stream alive. The custom label shows a live CPU figure.
        MenuBarExtra {
            MenuBarView()
                .environmentObject(model)
                .environment(\.l10n, model.l10n)
        } label: {
            MenuBarLabel()
                .environmentObject(model)
        }
        .menuBarExtraStyle(.window)
    }
}