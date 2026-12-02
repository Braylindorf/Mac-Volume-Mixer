import Foundation
import MixerKit
import Observation
import ServiceManagement

/// Shell implementation of `MixerHost`.
///
/// Bridges UI requests (launch at login, panel dismissal, quit) to AppKit and ServiceManagement
/// without leaking AppKit types into `MixerUI`.
@MainActor
@Observable
final class AppHost: MixerHost {
    private var _launchAtLogin: Bool
    private(set) var toggleShortcut: String?
    var isPanelVisible: Bool = false

    @ObservationIgnored var onDismissPanel: (@MainActor () -> Void)?
    @ObservationIgnored var onQuit: (@MainActor () -> Void)?

    init(toggleShortcut: String? = nil) {
        self._launchAtLogin = Self.readSystemLaunchAtLoginState()
        self.toggleShortcut = toggleShortcut
    }

    var launchAtLogin: Bool {
        get { _launchAtLogin }
        set {
            let service = SMAppService.mainApp
            do {
                if newValue {
                    try service.register()
                } else {
                    try service.unregister()
                }
            } catch {
                // Intentionally ignore thrown error here and re-read true system status below
                // so the property never lies if registration/unregistration fails.
            }
            _launchAtLogin = Self.readSystemLaunchAtLoginState()
        }
    }

    func updateToggleShortcut(_ shortcut: String?) {
        toggleShortcut = shortcut
    }

    /// Re-reads the real login item status from macOS without polling (called on panel/menu open).
    func refreshLaunchAtLoginStatus() {
        let current = Self.readSystemLaunchAtLoginState()
        if _launchAtLogin != current {
            _launchAtLogin = current
        }
    }

    func dismissPanel() {
        onDismissPanel?()
    }

    func quit() {
        onQuit?()
    }

    private static func readSystemLaunchAtLoginState() -> Bool {
        SMAppService.mainApp.status == .enabled
    }
}
