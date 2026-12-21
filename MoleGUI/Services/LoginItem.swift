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
            return .error("The login item service is unavailable.")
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
    @Published private(set) var errorMessage: String?

    /// Re-read the registration. Never changes anything.
    func refresh() {
        let state = LoginItem.state
        isEnabled = state.isEnabled
        errorMessage = state.errorMessage
    }

    /// Register or unregister, then mirror the resulting state.
    func setEnabled(_ enabled: Bool) {
        let state = LoginItem.setEnabled(enabled)
        isEnabled = state.isEnabled
        errorMessage = state.errorMessage
    }
}