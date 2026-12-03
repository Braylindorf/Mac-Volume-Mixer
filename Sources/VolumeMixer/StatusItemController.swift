import AppKit
import MixerKit
import Observation

/// Manages the menu bar `NSStatusItem`:
/// - Crisp template mixer glyph; master mute/level in its tooltip via Observation (no timers)
/// - Fixed square status item length so neighboring menu bar icons never shift horizontally
/// - Left-click toggles the mixer panel; right-click or control-click opens a native menu
/// - Scroll wheel / two-finger trackpad scroll over the icon smoothly adjusts master volume
/// - Stays highlighted while the panel is visible
///
/// On macOS 27 the menu bar draws the item outside this process. A real click starts an
/// expanded-interface session: the system calls the delegate and keeps the item highlighted
/// until the session ends. The button's action is not sent for real clicks any more, only
/// for an Accessibility press, and `NSButton.highlight` and the button's state draw nothing.
/// A session cannot be started in code, so a panel opened by the shortcut is not highlighted.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate, @preconcurrency NSStatusItemExpandedInterfaceDelegate {
    let statusItem: NSStatusItem

    private let mixer: any AudioMixer
    private let host: AppHost
    private let onOpenPanel: @MainActor () -> Void
    private let onClosePanel: @MainActor () -> Void
    private let onTogglePanel: @MainActor () -> Void

    private var isStopped = false
    private var isShowingContextMenu = false
    private var scrollMonitor: Any?
    private var contextClickMonitor: Any?

    private lazy var contextMenu: NSMenu = buildContextMenu()
    private var launchAtLoginMenuItem: NSMenuItem?

    /// Sensitivity for precise (trackpad) scrolling: ~250 pt swipe spans 0...1.
    private static let preciseScrollScale: Float = 0.004
    /// Step per discrete mouse wheel detent (~5% per notch).
    private static let discreteScrollScale: Float = 0.05
    /// Cap single-event step so fast mouse-wheel spins stay controllable.
    private static let maxDiscreteStep: Float = 0.08

    init(
        mixer: any AudioMixer,
        host: AppHost,
        onOpenPanel: @escaping @MainActor () -> Void,
        onClosePanel: @escaping @MainActor () -> Void,
        onTogglePanel: @escaping @MainActor () -> Void
    ) {
        self.mixer = mixer
        self.host = host
        self.onOpenPanel = onOpenPanel
        self.onClosePanel = onClosePanel
        self.onTogglePanel = onTogglePanel
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        statusItem.autosaveName = "io.github.braylindorf.VolumeMixer.statusItem"
        statusItem.expandedInterfaceDelegate = self
        configureButton()
        installScrollMonitor()
        installContextClickMonitor()
        observeMasterState()
    }

    /// The panel closed for a reason of its own (a second click on the item, a click
    /// elsewhere, Escape, the shortcut). End the session so the highlight goes with it.
    func panelDidClose() {
        statusItem.expandedInterfaceSession?.cancel()
    }

    // MARK: - Expanded Interface Session

    func statusItem(_ statusItem: NSStatusItem, didBegin expandedInterfaceSession: NSStatusItemExpandedInterfaceSession) {
        // Opening the menu starts a session of its own, which keeps the item highlighted.
        // Taking it for another click would cancel it, and the menu closes with its session.
        guard !isShowingContextMenu else { return }
        if isContextClick(NSApp.currentEvent) {
            expandedInterfaceSession.cancel()
            onClosePanel()
            showContextMenu()
            return
        }
        onOpenPanel()
    }

    func statusItemDidEndExpandedInterfaceSession(_ statusItem: NSStatusItem, animated: Bool) {
        onClosePanel()
    }

    private func isContextClick(_ event: NSEvent?) -> Bool {
        event?.type == .rightMouseDown || NSEvent.pressedMouseButtons & 2 != 0
            || NSEvent.modifierFlags.contains(.control)
    }

    func teardown() {
        isStopped = true
        if let scrollMonitor {
            NSEvent.removeMonitor(scrollMonitor)
            self.scrollMonitor = nil
        }
        if let contextClickMonitor {
            NSEvent.removeMonitor(contextClickMonitor)
            self.contextClickMonitor = nil
        }
        NSStatusBar.system.removeStatusItem(statusItem)
    }

    // MARK: - Button Configuration & Click Handling

    private func configureButton() {
        guard let button = statusItem.button else { return }
        button.image = makeSymbolImage()
        button.imagePosition = .imageOnly
        button.target = self
        button.action = #selector(handleStatusItemClick(_:))
        button.sendAction(on: .leftMouseDown)
        button.setAccessibilityLabel("Volume Mixer")
    }

    /// Sent for an Accessibility press (VoiceOver, automation). Real clicks start a session.
    @objc private func handleStatusItemClick(_ sender: NSStatusBarButton) {
        if isContextClick(NSApp.currentEvent) {
            onClosePanel()
            showContextMenu()
            return
        }
        onTogglePanel()
    }

    // MARK: - Context Menu

    /// A right-click is delivered to the item's window. Left to the button, it would track the
    /// press until a mouse-up that the menu has already taken, and the app would handle neither
    /// a quit request nor anything else meant for an idle app until the next click.
    private func installContextClickMonitor() {
        contextClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard let self, let buttonWindow = self.statusItem.button?.window, event.window === buttonWindow,
                  event.type == .rightMouseDown || event.modifierFlags.contains(.control) else { return event }
            self.onClosePanel()
            self.showContextMenu()
            return nil
        }
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        let versionTitle: String
        if let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           !shortVersion.isEmpty {
            versionTitle = "Volume Mixer \(shortVersion)"
        } else {
            versionTitle = "Volume Mixer"
        }
        let versionItem = NSMenuItem(title: versionTitle, action: nil, keyEquivalent: "")
        versionItem.isEnabled = false
        menu.addItem(versionItem)

        menu.addItem(.separator())

        let launchItem = NSMenuItem(
            title: "Open at Login",
            action: #selector(toggleLaunchAtLogin(_:)),
            keyEquivalent: ""
        )
        launchItem.target = self
        self.launchAtLoginMenuItem = launchItem
        menu.addItem(launchItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit Volume Mixer",
            action: #selector(quitApp(_:)),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private func showContextMenu() {
        guard !isShowingContextMenu, let button = statusItem.button else { return }
        host.refreshLaunchAtLoginStatus()
        launchAtLoginMenuItem?.state = host.launchAtLogin ? .on : .off

        isShowingContextMenu = true
        statusItem.menu = contextMenu
        button.performClick(nil) // returns once the menu has closed
        statusItem.menu = nil
        isShowingContextMenu = false
    }

    func menuWillOpen(_ menu: NSMenu) {
        host.refreshLaunchAtLoginStatus()
        launchAtLoginMenuItem?.state = host.launchAtLogin ? .on : .off
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSMenuItem) {
        host.launchAtLogin.toggle()
        sender.state = host.launchAtLogin ? .on : .off
    }

    @objc private func quitApp(_ sender: NSMenuItem) {
        host.quit()
    }

    // MARK: - Scroll Over Status Item

    private func installScrollMonitor() {
        // Local scrollWheel events are delivered directly to NSStatusBarWindow when the pointer
        // hovers over our status item, even while another app is frontmost — zero global hook,
        // zero Accessibility permission, zero idle CPU.
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self,
                  let buttonWindow = self.statusItem.button?.window,
                  event.window === buttonWindow else {
                return event
            }
            self.handleScroll(event)
            return nil
        }
    }

    private func handleScroll(_ event: NSEvent) {
        guard mixer.hasMasterVolumeControl else { return }

        // Ignore inertial trackpad momentum after fingers lift so accidental flicks never
        // blast audio volume unexpectedly.
        guard event.momentumPhase.isEmpty else { return }

        let rawY = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.deltaY
        guard rawY != 0 else { return }

        // Respect Natural Scrolling:
        // - Natural Scrolling ON  (isDirectionInvertedFromDevice == true): fingers pushing UP
        //   yield negative scrollingDeltaY -> invert so pushing UP raises volume.
        // - Natural Scrolling OFF (isDirectionInvertedFromDevice == false): wheel rolling UP
        //   yields positive deltaY -> positive raises volume.
        let direction: Float = event.isDirectionInvertedFromDevice ? -1 : 1
        let rawDelta: Float
        if event.hasPreciseScrollingDeltas {
            rawDelta = Float(rawY) * direction * Self.preciseScrollScale
        } else {
            let step = Float(rawY) * direction * Self.discreteScrollScale
            rawDelta = min(max(step, -Self.maxDiscreteStep), Self.maxDiscreteStep)
        }

        guard rawDelta != 0 else { return }

        let baseVolume: Float = mixer.isMasterMuted ? 0 : mixer.masterVolume
        let nextVolume = min(max(baseVolume + rawDelta, 0), 1)

        if nextVolume > 0, mixer.isMasterMuted {
            mixer.setMasterMuted(false)
        }
        mixer.setMasterVolume(nextVolume)
    }

    // MARK: - Observation-Driven Status Icon

    private func observeMasterState() {
        guard !isStopped else { return }

        let isMuted = withObservationTracking {
            // Read all master properties that affect icon & tooltip inside tracking.
            let muted = mixer.isMasterMuted
            let volume = mixer.masterVolume
            let hasControl = mixer.hasMasterVolumeControl
            return (muted, volume, hasControl)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeMasterState()
            }
        }

        updateAppearance(isMuted: isMuted.0, volume: isMuted.1, hasControl: isMuted.2)
    }

    private func updateAppearance(isMuted: Bool, volume: Float, hasControl: Bool) {
        guard let button = statusItem.button else { return }

        if isMuted {
            button.toolTip = "Volume Mixer — Muted"
            button.setAccessibilityValue("Muted")
        } else if !hasControl {
            button.toolTip = "Volume Mixer"
            button.setAccessibilityValue("Fixed output volume")
        } else {
            let percent = Int((min(max(volume, 0), 1) * 100).rounded())
            button.toolTip = "Volume Mixer — \(percent)%"
            button.setAccessibilityValue("\(percent)%")
        }
    }

    /// Always the mixer glyph. The system's own Sound item already shows a speaker with the
    /// level and mute state, usually right beside this one; a second speaker would be
    /// indistinguishable from it. Level and mute live in the tooltip and accessibility value.
    private func makeSymbolImage() -> NSImage? {
        let config = NSImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
        let image = NSImage(systemSymbolName: "slider.vertical.3", accessibilityDescription: "Volume Mixer")
        let configured = image?.withSymbolConfiguration(config) ?? image
        configured?.isTemplate = true
        return configured
    }
}
