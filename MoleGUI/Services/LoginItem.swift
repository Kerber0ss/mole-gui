import Foundation
import ServiceManagement

/// Outcome of querying or changing the login-item registration.
enum LoginItemState: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case error(String)
}

/// Thin wrapper over `SMAppService` for "Launch at login", off by default.
///
/// Registering a login item can require the app to live in a stable location
/// such as `/Applications`; a build running from a temporary directory may fail
/// to register. The interface states this explicitly and reports the error
/// honestly instead of pretending the toggle succeeded.
enum LoginItem {
    /// Current registration. Reading it never changes anything.
    static var state: LoginItemState {
        map(SMAppService.mainApp.status)
    }

    /// Register or unregister. Returns the resulting state or an error.
    static func setEnabled(_ enabled: Bool) -> LoginItemState {
        let status = SMAppService.mainApp.status
        do {
            if enabled {
                if status != .enabled {
                    try SMAppService.mainApp.register()
                }
            } else if status == .enabled || status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
            return state
        } catch {
            return .error(error.localizedDescription)
        }
    }

    private static func map(_ status: SMAppService.Status) -> LoginItemState {
        switch status {
        case .notRegistered:
            return .notRegistered
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            // An empty detail: the model localizes the service-unavailable
            // case; a raw English string here would leak into the interface.
            return .error(String())
        @unknown default:
            return .notRegistered
        }
    }
}

extension LoginItemState {
    /// True when the login item is on (registered or pending approval).
    var isEnabled: Bool {
        self == .enabled || self == .requiresApproval
    }

    var errorMessage: String? {
        if case .error(let message) = self { return message }
        return nil
    }
}

/// The login-item state shared by the settings pane and the menu bar, so both
/// show the same registration and an error instead of pretending success.
@MainActor
final class LoginItemModel: ObservableObject {
    @Published private(set) var isEnabled = false
    /// The localized error of the last registration outcome, or `nil`.
    @Published private(set) var errorMessage: String?
    private var lastState: LoginItemState?
    /// Localization snapshot: the views refresh it when the language changes,
    /// and the current error is re-rendered with it — the same pattern as the
    /// section models.
    private var localization = L10n(languageIdentifier: "en", table: [:])

    /// Snapshot the localization table and re-render the current error.
    func setLocalization(_ l10n: L10n) {
        localization = l10n
        errorMessage = Self.errorText(lastState, l10n: l10n)
    }

    /// Re-read the registration. Never changes anything.
    func refresh() {
        let state = LoginItem.state
        lastState = state
        isEnabled = state.isEnabled
        errorMessage = Self.errorText(state, l10n: localization)
    }

    /// Register or unregister, then mirror the resulting state.
    func setEnabled(_ enabled: Bool) {
        let state = LoginItem.setEnabled(enabled)
        lastState = state
        isEnabled = state.isEnabled
        errorMessage = Self.errorText(state, l10n: localization)
    }

    /// The localized text of a registration error: an empty detail is the
    /// unavailable service, a carried detail is the system's own message.
    private static func errorText(_ state: LoginItemState?, l10n: L10n) -> String? {
        guard case .error(let detail)? = state else { return nil }
        return detail.isEmpty
            ? l10n.string("menu.launchAtLoginUnavailable")
            : l10n.string("menu.launchAtLoginError", [detail])
    }
}