import AppKit
import Combine
import Foundation

/// App-lifetime state shared by the main window and the menu bar so a single
/// monitor, settings store, quick scan and selection serve both. Created once
/// and injected through the environment.
///
/// Sub-objects are their own `ObservableObject`s. To let any view observe just
/// `AppModel` and still refresh when a sub-object changes, their `objectWillChange`
/// signals are forwarded here.
@MainActor
final class AppModel: ObservableObject {
    let settings = AppSettings()
    let monitor = StatusMonitorModel()
    let probe = MoleProbeModel()
    let quickScan = QuickScanModel()
    let loginItem = LoginItemModel()
    let analyze = AnalyzeModel()
    /// The local report history; shared with Clean and Apps so their records
    /// show up.
    let history = HistoryModel()
    let clean: CleanModel
    let apps: AppsModel
    let optimize: OptimizeModel

    /// The selected sidebar section. The menu bar sets this before opening the
    /// main window on a section.
    @Published var selection: SidebarItem = .clean

    /// Localization resolved from the current language setting.
    var l10n: L10n { L10n.bundle(for: settings.resolvedLanguageIdentifier) }

    private var didBegin = false
    private var cancellables: Set<AnyCancellable> = []

    init() {
        clean = CleanModel(history: history)
        apps = AppsModel(history: history)
        optimize = OptimizeModel(history: history)
        forward(settings.objectWillChange)
        forward(monitor.objectWillChange)
        forward(quickScan.objectWillChange)
        forward(probe.objectWillChange)
        forward(loginItem.objectWillChange)
        forward(analyze.objectWillChange)
        forward(history.objectWillChange)
        forward(clean.objectWillChange)
        forward(apps.objectWillChange)
        forward(optimize.objectWillChange)
    }

    /// Called once when the first scene appears. Idempotent.
    func begin() {
        guard !didBegin else { return }
        didBegin = true

        monitor.begin(intervalSeconds: settings.pollInterval.seconds)
        applyActivationPolicy()

        settings.showInDockChanges
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.applyActivationPolicy()
                }
            }
            .store(in: &cancellables)

        settings.pollIntervalChanges
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] interval in
                Task { @MainActor [weak self] in
                    self?.monitor.restart(intervalSeconds: interval.seconds)
                }
            }
            .store(in: &cancellables)
    }

    /// Apply Dock visibility. Off switches to accessory policy so the menu-bar
    /// item stays the only persistent presence.
    private func applyActivationPolicy() {
        NSApp.setActivationPolicy(settings.showInDock ? .regular : .accessory)
    }

    private func forward(_ publisher: ObservableObjectPublisher) {
        publisher
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }
}