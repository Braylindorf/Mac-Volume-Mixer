import AppKit
import MixerKit
import MixerUI
import SwiftUI

/// Owns the menu bar `MixerPanel` lifecycle: presentation, dismissal, dynamic sizing,
/// positioning, focus, and metering synchronization. The panel appears and disappears at
/// once, like the system's own menu bar windows.
///
/// While the panel is closed, zero event monitors, zero timers, and zero workspace observers
/// are active.
@MainActor
final class PanelController: NSObject, NSWindowDelegate {
    private let mixer: any AudioMixer
    private let host: AppHost
    private weak var statusItem: NSStatusItem?
    private let onVisibilityChanged: @MainActor (Bool) -> Void

    private var panel: MixerPanel?
    private var hostingView: SizingHostingView<PanelRoot>?

    private(set) var isOpen = false
    /// A press began on our menu bar item while the panel was open. Its release closes it.
    private var pressedOnStatusItem = false
    private var isUpdatingFrame = false
    private var frameSyncScheduled = false
    private var transitionGeneration: UInt64 = 0
    private var pinnedTopY: CGFloat?

    // Active only while the panel is open.
    private var globalMouseMonitor: Any?
    private var localEventMonitor: Any?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenParametersObserver: NSObjectProtocol?

    /// Long enough for the UI's layout springs (about 0.45 s) to come to rest.
    private static let settleDuration: Duration = .milliseconds(650)

    // Alive only while the content settles after getting smaller.
    private var pendingShrink: Task<Void, Never>?

    init(
        mixer: any AudioMixer,
        host: AppHost,
        statusItem: NSStatusItem,
        onVisibilityChanged: @escaping @MainActor (Bool) -> Void
    ) {
        self.mixer = mixer
        self.host = host
        self.statusItem = statusItem
        self.onVisibilityChanged = onVisibilityChanged
        super.init()
    }

    func toggle() {
        if isOpen {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        if isOpen {
            panel?.makeKeyAndOrderFront(nil)
            return
        }

        let (panel, hostingView) = ensurePanel()
        transitionGeneration &+= 1

        // Refresh login item status on open (no polling needed while idle).
        host.refreshLaunchAtLoginStatus()

        // The UI leaves its rows stale while hidden and brings them up to date as this flips,
        // so it is set before the measurement below.
        host.isPanelVisible = true

        // Measure intrinsic SwiftUI size BEFORE ordering front to eliminate any one-frame wrong size.
        hostingView.layoutSubtreeIfNeeded()
        let contentSize = measureContentSize(of: hostingView)
        let targetFrame = computeInitialFrame(for: contentSize)
        pinnedTopY = targetFrame.maxY

        isOpen = true
        mixer.isMeteringActive = true
        onVisibilityChanged(true)

        installActiveMonitors()

        isUpdatingFrame = true
        panel.setFrame(targetFrame, display: true)
        isUpdatingFrame = false
        panel.makeKeyAndOrderFront(nil)
    }

    func dismiss() {
        guard isOpen else { return }

        transitionGeneration &+= 1
        isOpen = false
        pinnedTopY = nil
        cancelTransitions()
        mixer.isMeteringActive = false
        host.isPanelVisible = false
        removeActiveMonitors()
        panel?.orderOut(nil)
        // This callback cancels the menu bar session. Relinquish the panel's keyboard
        // focus first so the session ends with the underlying window ready for input.
        onVisibilityChanged(false)
    }

    func teardown() {
        dismiss()
        panel?.delegate = nil
        panel?.close()
        panel = nil
        hostingView = nil
    }

    // MARK: - Panel Creation & Sizing

    private func ensurePanel() -> (MixerPanel, SizingHostingView<PanelRoot>) {
        if let panel, let hostingView {
            return (panel, hostingView)
        }

        let rootView = PanelRoot(mixer: mixer, host: host)
        let hostingView = SizingHostingView(rootView: rootView)
        hostingView.onIntrinsicSizeInvalidated = { [weak self] in
            self?.scheduleFrameSync()
        }

        let panel = MixerPanel(contentRect: .zero)
        panel.delegate = self
        let container = TopPinnedContainerView(frame: .zero)
        container.host(hostingView)
        panel.contentView = container
        panel.onCancelOperation = { [weak self] in
            self?.dismiss()
        }

        self.panel = panel
        self.hostingView = hostingView
        return (panel, hostingView)
    }

    /// The SwiftUI content's ideal size. `MixerPanelView` has a fixed width and a height that
    /// follows its content, so this is the size the window must be.
    private func measureContentSize(of hostingView: SizingHostingView<PanelRoot>) -> CGSize {
        let intrinsic = hostingView.intrinsicContentSize
        if intrinsic.width > 1 && intrinsic.height > 1 {
            return CGSize(width: ceil(intrinsic.width), height: ceil(intrinsic.height))
        }
        let fitting = hostingView.fittingSize
        if fitting.width > 1 && fitting.height > 1 {
            return CGSize(width: ceil(fitting.width), height: ceil(fitting.height))
        }
        // Never show a window at a made-up size: keep whatever it has until SwiftUI reports.
        return panel?.frame.size ?? .zero
    }

    private func computeInitialFrame(for contentSize: CGSize) -> CGRect {
        guard let statusItem, let context = PanelPositioner.context(for: statusItem) else {
            return CGRect(origin: .zero, size: contentSize)
        }
        return PanelPositioner.frame(for: contentSize, in: context)
    }

    /// Runs `syncFrameToContent` on the next turn of the main queue, once however many times
    /// it is asked for.
    ///
    /// The hosting view reports a new size from inside its own layout pass. Giving a window a
    /// new frame lays its views out again (`-[NSWindow _layoutViewTree]`), which AppKit does
    /// not allow from there ("already being laid out"). One turn later costs nothing to see:
    /// the content's height is still at the start of its spring.
    private func scheduleFrameSync() {
        guard isOpen, !isUpdatingFrame, !frameSyncScheduled else { return }
        frameSyncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.frameSyncScheduled = false
            self.syncFrameToContent()
        }
    }

    /// Follows the SwiftUI content's size with the top edge pinned.
    ///
    /// The UI animates its own height (a row appearing, the device list opening). The window
    /// is transparent, so it only has to contain that animation, never to match it frame by
    /// frame: it grows at once, before the content needs the room, and shrinks only after the
    /// content has finished settling. Shrinking early would cut the glass off mid-animation.
    private func syncFrameToContent() {
        guard isOpen, !isUpdatingFrame, let panel, let hostingView else { return }

        let newSize = measureContentSize(of: hostingView)
        guard newSize.width > 1, newSize.height > 1 else { return }
        let currentFrame = panel.frame

        pendingShrink?.cancel()
        pendingShrink = nil

        let grows = newSize.height > currentFrame.height + 0.5
        let shrinks = newSize.height < currentFrame.height - 0.5
        let widthChanged = abs(newSize.width - currentFrame.width) > 0.5
        guard grows || shrinks || widthChanged else { return }

        if shrinks, !widthChanged, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let generation = transitionGeneration
            pendingShrink = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.settleDuration)
                guard !Task.isCancelled, let self, self.isOpen, self.transitionGeneration == generation,
                      let hostingView = self.hostingView else { return }
                self.pendingShrink = nil
                self.applyContentSize(self.measureContentSize(of: hostingView))
            }
            return
        }

        applyContentSize(newSize)
    }

    private func applyContentSize(_ size: CGSize) {
        guard isOpen, let panel, size.width > 1, size.height > 1,
              let statusItem, let context = PanelPositioner.context(for: statusItem) else { return }
        let currentFrame = panel.frame
        let targetFrame = PanelPositioner.resizedFrame(
            for: size,
            pinnedTopY: pinnedTopY ?? currentFrame.maxY,
            currentCenterX: currentFrame.midX,
            in: context
        )
        guard targetFrame != currentFrame else { return }

        isUpdatingFrame = true
        panel.setFrame(targetFrame, display: true, animate: false)
        isUpdatingFrame = false
    }

    private func cancelTransitions() {
        pendingShrink?.cancel()
        pendingShrink = nil
    }

    private func repositionForScreenChange() {
        guard isOpen, !isUpdatingFrame, let panel, let hostingView else { return }
        let contentSize = measureContentSize(of: hostingView)
        let targetFrame = computeInitialFrame(for: contentSize)
        pinnedTopY = targetFrame.maxY

        isUpdatingFrame = true
        panel.setFrame(targetFrame, display: true, animate: false)
        isUpdatingFrame = false
    }

    // MARK: - NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        guard isOpen, let panel else { return }

        // Keep open if focus moved to a child window / popover / menu owned by the panel.
        if let keyWindow = NSApp.keyWindow, isOwnedByPanel(keyWindow, panel: panel) {
            return
        }

        dismiss()
    }

    /// True when a point in window coordinates falls on the UI's content rather than on the
    /// transparent margin around it.
    private func isOnGlass(_ point: NSPoint, in panel: MixerPanel) -> Bool {
        guard let hostingView else { return true }
        let insets = PanelPositioner.contentInsets
        let content = measureContentSize(of: hostingView)
        let fromTop = panel.frame.height - point.y
        return point.x >= insets.left && point.x <= panel.frame.width - insets.right
            && fromTop >= insets.top && fromTop <= content.height - insets.bottom
    }

    private func isOwnedByPanel(_ window: NSWindow, panel: MixerPanel) -> Bool {
        if window === panel { return true }
        if window.parent === panel { return true }
        if panel.childWindows?.contains(window) == true { return true }
        return false
    }

    // MARK: - Active Monitors (Installed Only While Open)

    private func installActiveMonitors() {
        removeActiveMonitors()

        // Clicks outside our app dismiss immediately.
        //
        // macOS 27 draws menu bar items in the window server's own menu bar window, so a
        // click on our item arrives here, not as an event of ours. While the item's session
        // is open the system ignores such a click: it neither ends the session nor calls the
        // app. Closing on a second click is therefore ours to do. It happens on release, by
        // which time the system has long finished with the press, so ending the session
        // cannot race it into starting a new one.
        pressedOnStatusItem = false
        globalMouseMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp]
        ) { [weak self] event in
            let type = event.type
            let location = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.isOpen else { return }
                let onItem = self.statusItem?.button?.window?.frame.contains(location) == true
                switch type {
                case .leftMouseUp:
                    if self.pressedOnStatusItem, onItem { self.dismiss() }
                    self.pressedOnStatusItem = false
                case .leftMouseDown where onItem:
                    self.pressedOnStatusItem = true
                default:
                    self.dismiss()
                }
            }
        }

        // Escape and clicks inside our own app outside the panel/status item.
        localEventMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        ) { [weak self] event in
            guard let self, self.isOpen, let panel = self.panel else { return event }

            switch event.type {
            case .keyDown:
                // Escape (keyCode 53) closes the panel if it is currently key and no menu is tracking.
                if event.keyCode == 53,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty,
                   panel.isKeyWindow {
                    self.dismiss()
                    return nil
                }
                return event

            case .leftMouseDown, .rightMouseDown, .otherMouseDown:
                if let eventWindow = event.window {
                    if eventWindow === panel, !self.isOnGlass(event.locationInWindow, in: panel) {
                        // The window is larger than the glass (shadow margin, and briefly
                        // taller while content settles). A click there is a click outside.
                        self.dismiss()
                        // This event is addressed to the panel we just hid.
                        return nil
                    }
                    if self.isOwnedByPanel(eventWindow, panel: panel) {
                        return event
                    }
                }
                self.dismiss()
                return event

            default:
                return event
            }
        }

        let wsCenter = NSWorkspace.shared.notificationCenter

        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let activatedApp = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                let activatedPID = activatedApp?.processIdentifier
                Task { @MainActor [weak self] in
                    guard let self, self.isOpen else { return }
                    if activatedPID != ProcessInfo.processInfo.processIdentifier {
                        self.dismiss()
                    }
                }
            }
        )

        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.dismiss()
                }
            }
        )

        workspaceObservers.append(
            wsCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.dismiss()
                }
            }
        )

        screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.repositionForScreenChange()
            }
        }
    }

    private func removeActiveMonitors() {
        if let globalMouseMonitor {
            NSEvent.removeMonitor(globalMouseMonitor)
            self.globalMouseMonitor = nil
        }
        if let localEventMonitor {
            NSEvent.removeMonitor(localEventMonitor)
            self.localEventMonitor = nil
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for observer in workspaceObservers {
            wsCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
            self.screenParametersObserver = nil
        }
    }
}
