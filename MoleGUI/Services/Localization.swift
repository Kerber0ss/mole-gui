import Foundation
import SwiftUI

/// Interface languages offered in Settings. `.system` follows the system language.
enum AppLanguage: String, CaseIterable, Identifiable, Hashable {
    case system
    case en
    case ru

    var id: String { rawValue }

    /// Identifier the interface actually renders in. Mole GUI ships English and
    /// Russian only, so other system languages fall back to English.
    var resolvedIdentifier: String {
        switch self {
        case .en:
            return "en"
        case .ru:
            return "ru"
        case .system:
            let preferred = Locale.preferredLanguages.first?.lowercased() ?? ""
            return preferred.hasPrefix("ru") ? "ru" : "en"
        }
    }
}

/// Window color scheme offered in Settings.
enum AppAppearance: String, CaseIterable, Identifiable, Hashable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }
}

/// Resolves localized strings from the bundled `en.lproj`/`ru.lproj` tables.
/// Tables are packed as plain `.strings` files so the Command Line Tools build
/// needs no Xcode resource pipeline.
struct L10n {
    let languageIdentifier: String

    private let table: [String: String]
    private let fallbackTable: [String: String]

    init(languageIdentifier: String,
         table: [String: String],
         fallbackTable: [String: String] = [:]) {
        self.languageIdentifier = languageIdentifier
        self.table = table
        self.fallbackTable = fallbackTable
    }

    /// Loads `Localizable.strings` for `language` from `resourcePath`.
    static func table(language: String, resourcePath: String?) -> [String: String] {
        guard let resourcePath else { return [:] }
        let path = (resourcePath as NSString)
            .appendingPathComponent("\(language).lproj/Localizable.strings")
        guard FileManager.default.fileExists(atPath: path),
              let parsed = NSDictionary(contentsOfFile: path) as? [String: String] else {
            return [:]
        }
        return parsed
    }

    static func bundle(for languageIdentifier: String) -> L10n {
        let resourcePath = Bundle.main.resourcePath
        let primary = table(language: languageIdentifier, resourcePath: resourcePath)
        let fallback = languageIdentifier == "en"
            ? [:]
            : table(language: "en", resourcePath: resourcePath)
        return L10n(languageIdentifier: languageIdentifier,
                    table: primary,
                    fallbackTable: fallback)
    }

    func string(_ key: String, _ arguments: [CVarArg] = []) -> String {
        let template = table[key] ?? fallbackTable[key] ?? key
        guard !arguments.isEmpty else { return template }
        return String(format: template, arguments: arguments)
    }
}

extension EnvironmentValues {
    private struct L10nKey: EnvironmentKey {
        static let defaultValue = L10n(languageIdentifier: "en", table: [:])
    }

    var l10n: L10n {
        get { self[L10nKey.self] }
        set { self[L10nKey.self] = newValue }
    }
}

// MARK: Shared byte rendering

/// One localized byte rendering for every row, card and preview: the CLI's
/// own `sizeLabel` carries English units («394.7MB»), while the ru locale
/// must read «394,7 МБ». ByteCountFormatter takes the current locale, so the
/// number follows the system language (hig42-design typography §1.3).
func localizedByteCount(_ value: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
}

/// The row's size text: the localized rendering of the parsed byte count,
/// with the CLI's raw `sizeLabel` as the fallback for items without one.
func localizedByteLabel(_ bytes: Int64?, fallback: String) -> String? {
    if let bytes {
        return localizedByteCount(bytes)
    }
    return fallback.isEmpty ? nil : fallback
}
