import Observation

/// What the panel UI can ask of the app around it.
///
/// The app shell (`VolumeMixer`) implements this. The UI never reaches for AppKit windows,
/// login items or `NSApp` itself; it goes through here, which keeps it previewable.
@MainActor
public protocol MixerHost: AnyObject, Observable {

    /// Start Volume Mixer when the user logs in.
    var launchAtLogin: Bool { get set }

    /// The global shortcut that toggles the panel, ready to display (for example "⌥⌘M").
    /// `nil` when no shortcut is registered.
    var toggleShortcut: String? { get }

    /// True while the panel is on screen. The UI may pause its own animation when false.
    var isPanelVisible: Bool { get }

    /// Close the panel (the app keeps running in the menu bar).
    func dismissPanel()

    /// Quit the app. Every app's audio returns to normal.
    func quit()
}

/// A do-nothing host for previews and the UI gallery.
@MainActor
@Observable
public final class PreviewHost: MixerHost {
    public var launchAtLogin: Bool
    public var toggleShortcut: String?
    public var isPanelVisible: Bool

    public init(launchAtLogin: Bool = false, toggleShortcut: String? = "⌥⌘M", isPanelVisible: Bool = true) {
        self.launchAtLogin = launchAtLogin
        self.toggleShortcut = toggleShortcut
        self.isPanelVisible = isPanelVisible
    }

    public func dismissPanel() {}
    public func quit() {}
}
