import AppKit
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
                // The drill-list hover highlight observes its own holder, not
                // the whole model (round 3: a forwarded hover change rebuilt
                // every pane mid-scroll).
                .environmentObject(model.drillHover)
        }
        .defaultSize(width: 880, height: 580)
        // HIG: the window carries one unified toolbar; the title above the
        // whole split view is the selected section's name (set on the detail
        // pane in `RootView`), never the app name.
        .windowToolbarStyle(.unified)
        // HIG: every toolbar item is mirrored by a menu-bar command, and the
        // app menu offers Settings… (⌘,) even though Settings lives in the
        // sidebar here.
        .commands {
            MoleCommands(model: model)
        }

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

// MARK: Menu commands

/// The app's menu-bar commands. HIG: a toolbar can be hidden or customized, so
/// every toolbar action also lives in the menu bar; the app menu carries
/// Settings… (⌘,) because Settings is a sidebar section here rather than a
/// `Settings` scene.
///
/// The rescan/refresh command is the menu counterpart of the detail-pane
/// toolbar buttons: it acts on the selected sidebar section, and its label and
/// availability follow that section's own state (dimmed, never hidden).
struct MoleCommands: Commands {
    @ObservedObject var model: AppModel

    var body: some Commands {
        // Split view: the system sidebar commands (show/hide the sidebar and
        // friends) give a second way to bring the pane back.
        SidebarCommands()

        CommandGroup(replacing: .appSettings) {
            SettingsSectionCommand(model: model)
        }

        CommandMenu(model.l10n.string("menu.actions")) {
            SectionActionCommand(model: model)
        }
    }
}

/// The app-menu "Settings…" item: selects the Settings sidebar section and
/// raises (or reopens) the main window.
private struct SettingsSectionCommand: View {
    @Environment(\.openWindow) private var openWindow
    let model: AppModel

    var body: some View {
        Button(model.l10n.string("menu.settings")) {
            model.selection = .settings
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        .keyboardShortcut(",", modifiers: .command)
    }
}

/// The section actions: the toolbar buttons' menu counterparts plus cancel for
/// a running scan. Everything dispatches on the selected section.
private struct SectionActionCommand: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Button(refreshTitle) {
            refresh()
        }
        .keyboardShortcut("r", modifiers: .command)
        .disabled(!refreshEnabled)
        Divider()
        Button(model.l10n.string("operation.cancel")) {
            cancel()
        }
        .keyboardShortcut(.cancelAction)
        .disabled(!cancelEnabled)
    }

    // MARK: Dispatch

    /// The section's own action name — the same string the section's toolbar
    /// button carries.
    private var refreshTitle: String {
        switch model.selection {
        case .clean:
            model.l10n.string("clean.rescan")
        case .apps:
            model.l10n.string("apps.refresh")
        case .optimize:
            model.l10n.string("optimize.rescan")
        case .analyze:
            model.l10n.string("analyze.rescan")
        case .status:
            model.l10n.string("status.refresh")
        case .history:
            model.l10n.string("history.refresh")
        case .settings:
            model.l10n.string("settings.checkAgain")
        }
    }

    /// Mirrors the availability of the selected section's toolbar button.
    private var refreshEnabled: Bool {
        switch model.selection {
        case .clean:
            model.clean.scanState != .scanning && cleanPreviewReady
        case .apps:
            model.apps.scanState != .scanning && !model.apps.isApplyActive
        case .optimize:
            model.optimize.scanState != .scanning && !model.optimize.isApplyActive
        case .analyze:
            model.analyze.directory != nil && !model.analyze.isLoading
        case .status:
            model.monitor.executablePath != nil
        case .history:
            !model.history.isLoadingMoleHistory
        case .settings:
            model.probe.state != .checking
        }
    }

    private func refresh() {
        switch model.selection {
        case .clean:
            Task { await model.clean.load() }
        case .apps:
            Task { await model.apps.load() }
        case .optimize:
            Task { await model.optimize.load() }
        case .analyze:
            model.analyze.load(path: model.analyze.currentPath)
        case .status:
            model.monitor.restart()
        case .history:
            guard !model.history.isLoadingMoleHistory else { return }
            model.history.refresh()
            Task { await model.history.refreshMoleHistory() }
        case .settings:
            model.probe.recheck()
        }
    }

    private var cancelEnabled: Bool {
        switch model.selection {
        case .clean:
            model.clean.scanState == .scanning
        case .apps:
            model.apps.scanState == .scanning
        case .optimize:
            model.optimize.scanState == .scanning
        case .analyze:
            model.analyze.isLoading
        case .status, .history, .settings:
            false
        }
    }

    private func cancel() {
        switch model.selection {
        case .clean:
            model.clean.cancel()
        case .apps:
            model.apps.cancel()
        case .optimize:
            model.optimize.cancel()
        case .analyze:
            model.analyze.cancel()
        case .status, .history, .settings:
            break
        }
    }

    /// The Clean rescan belongs to a ready preview only — the same rule the
    /// section's toolbar button follows.
    private var cleanPreviewReady: Bool {
        if case .previewReady = model.clean.controller.phase { return true }
        return false
    }
}
