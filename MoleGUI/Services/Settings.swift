import Combine
import Foundation

/// Interface settings persisted in UserDefaults so they survive relaunch.
@MainActor
final class AppSettings: ObservableObject {
    @Published private var storedLanguage: AppLanguage
    @Published private var storedAppearance: AppAppearance

    private let defaults: UserDefaults

    private static let languageKey = "interfaceLanguage"
    private static let appearanceKey = "interfaceAppearance"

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

    var resolvedLanguageIdentifier: String { language.resolvedIdentifier }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        storedLanguage = defaults.string(forKey: Self.languageKey)
            .flatMap(AppLanguage.init(rawValue:)) ?? .system
        storedAppearance = defaults.string(forKey: Self.appearanceKey)
            .flatMap(AppAppearance.init(rawValue:)) ?? .system
    }
}
