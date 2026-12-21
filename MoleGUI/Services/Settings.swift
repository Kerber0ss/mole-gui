import Combine
import Foundation

/// Polling interval offered for the status monitor. Persisted in UserDefaults.
enum MonitorInterval: String, CaseIterable, Identifiable, Hashable {
    case seconds1
    case seconds2
    case seconds5
    case seconds10

    var id: String { rawValue }

    var seconds: UInt64 {
        switch self {
        case .seconds1: return 1
        case .seconds2: return 2
        case .seconds5: return 5
        case .seconds10: return 10
        }
    }
}

/// A selectable status metric. The set of visible metrics is user-configurable
/// and persisted; the Status section and the menu bar both honour it.
enum StatusMetric: String, CaseIterable, Identifiable, Hashable {
    case cpu
    case memory
    case swap
    case disk
    case network
    case battery
    case processes
    case temperatures

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .swap: "arrow.left.arrow.right"
        case .disk: "internaldrive"
        case .network: "network"
        case .battery: "battery.75percent"
        case .processes: "list.bullet"
        case .temperatures: "thermometer.medium"
        }
    }
}

/// Interface settings persisted in UserDefaults so they survive relaunch.
@MainActor
final class AppSettings: ObservableObject {
    @Published private var storedLanguage: AppLanguage
    @Published private var storedAppearance: AppAppearance
    @Published private var storedPollInterval: MonitorInterval
    @Published private var storedVisibleMetrics: Set<StatusMetric>
    @Published private var storedShowInDock: Bool

    private let defaults: UserDefaults

    private static let languageKey = "interfaceLanguage"
    private static let appearanceKey = "interfaceAppearance"
    private static let pollIntervalKey = "monitorInterval"
    private static let visibleMetricsKey = "visibleMetrics"
    private static let showInDockKey = "showInDock"

    var language: AppLanguage {
        get { storedLanguage }
        set {
            storedLanguage = newValue
            defaults.set(newValue.rawValue, forKey: Self.languageKey)
        }
    }

    var appearance: AppAppearance {
        get { storedAppearance }
        set {
            storedAppearance = newValue
            defaults.set(newValue.rawValue, forKey: Self.appearanceKey)
        }
    }

    /// Monitoring poll interval. Persisted; defaults to two seconds.
    var pollInterval: MonitorInterval {
        get { storedPollInterval }
        set {
            storedPollInterval = newValue
            defaults.set(newValue.rawValue, forKey: Self.pollIntervalKey)
        }
    }

    /// Which metrics the Status section and menu bar show. Defaults to all.
    var visibleMetrics: Set<StatusMetric> {
        get { storedVisibleMetrics }
        set {
            storedVisibleMetrics = newValue
            defaults.set(newValue.map(\.rawValue), forKey: Self.visibleMetricsKey)
        }
    }

    /// Whether the app shows in the Dock. Off switches to accessory policy so
    /// the menu-bar item remains the only persistent presence.
    var showInDock: Bool {
        get { storedShowInDock }
        set {
            storedShowInDock = newValue
            defaults.set(newValue, forKey: Self.showInDockKey)
        }
    }

    var resolvedLanguageIdentifier: String { language.resolvedIdentifier }

    /// Change publishers for the settings the app coordinator reacts to. The
    /// stored values stay private; these expose only the change signal.
    var pollIntervalChanges: AnyPublisher<MonitorInterval, Never> {
        $storedPollInterval.eraseToAnyPublisher()
    }

    var showInDockChanges: AnyPublisher<Bool, Never> {
        $storedShowInDock.eraseToAnyPublisher()
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        storedLanguage = defaults.string(forKey: Self.languageKey)
            .flatMap(AppLanguage.init(rawValue:)) ?? .system
        storedAppearance = defaults.string(forKey: Self.appearanceKey)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
        storedPollInterval = defaults.string(forKey: Self.pollIntervalKey)
            .flatMap(MonitorInterval.init(rawValue:)) ?? .seconds2
        storedShowInDock = defaults.object(forKey: Self.showInDockKey) as? Bool ?? true
        if let stored = defaults.stringArray(forKey: Self.visibleMetricsKey) {
            storedVisibleMetrics = Set(stored.compactMap(StatusMetric.init(rawValue:)))
        } else {
            storedVisibleMetrics = Set(StatusMetric.allCases)
        }
    }
}
