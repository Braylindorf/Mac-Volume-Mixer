// AppKit regression check. Run on a logged-in desktop from the repository root.
// Opens the real status item's right-click menu for a second, twice. The pointer is not moved.
// A real right-click reaches the app as a mouse-down on the item's window whose mouse-up the
// menu takes, so that is what is posted. Then the same through the session delegate.
//
// swift build --scratch-path .build-shell --product VolumeMixer
// swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos27 -I .build-shell/debug \
//   .build-shell/debug/MixerKit.o Sources/VolumeMixer/{AppHost,StatusItemController}.swift \
//   Scripts/check-status-menu.swift -o /tmp/check-status-menu
// /tmp/check-status-menu

import AppKit
import MixerKit

@main
@MainActor
enum StatusMenuCheck {
    private static var opened: [ContinuousClock.Instant] = []
    private static var closed: [ContinuousClock.Instant] = []
    private static var endedByCheck = false
    private static var panelOpens = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            await run()
            app.terminate(nil)
        }
        app.run()
    }

    private static func run() async {
        let controller = StatusItemController(mixer: PreviewMixer(scenario: .single), host: AppHost(), onOpenPanel: { panelOpens += 1 },
                                              onClosePanel: {}, onTogglePanel: { panelOpens += 1 })
        defer { controller.teardown() }
        try? await Task.sleep(for: .milliseconds(500))
        let center = NotificationCenter.default
        _ = center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: nil) { note in
            nonisolated(unsafe) let menu = note.object as? NSMenu
            MainActor.assumeIsolated {
                opened.append(.now)
                guard opened.count == 1 else { return }
                let end = Timer(timeInterval: 1, repeats: false) { _ in
                    MainActor.assumeIsolated { endedByCheck = closed.isEmpty; menu?.cancelTracking() }
                }
                RunLoop.main.add(end, forMode: .common)
            }
        }
        _ = center.addObserver(forName: NSMenu.didEndTrackingNotification, object: nil, queue: nil) { _ in
            MainActor.assumeIsolated { closed.append(.now) }
        }
        guard let button = controller.statusItem.button, let window = button.window else { preconditionFailure("No status item") }

        for (name, modifiers, type): (String, NSEvent.ModifierFlags, NSEvent.EventType) in [
            ("right-click", [], .rightMouseDown), ("Control-click", .control, .leftMouseDown)
        ] {
            await expectMenu(name, controller) {
                post(type, at: NSPoint(x: window.frame.width / 2, y: window.frame.height / 2), modifiers, window: window.windowNumber)
            }
        }
        post(.rightMouseDown, at: .zero, [], window: 0)
        while NSApp.currentEvent?.type != .rightMouseDown { try? await Task.sleep(for: .milliseconds(2)) }
        await expectMenu("right-click session", controller) {
            controller.statusItem(controller.statusItem, didBegin: NSStatusItemExpandedInterfaceSession())
        }

        post(.leftMouseDown, at: .zero, [], window: 0)
        while NSApp.currentEvent?.type != .leftMouseDown { try? await Task.sleep(for: .milliseconds(2)) }
        controller.statusItem(controller.statusItem, didBegin: NSStatusItemExpandedInterfaceSession())
        precondition(panelOpens == 1, "A left click after the menu must open the panel")
        print("Passed right-click, Control-click and session: one menu that stays open, no panel, and an app that can quit after.")
    }

    private static func expectMenu(_ name: String, _ controller: StatusItemController, click: () -> Void) async {
        opened = []; closed = []; endedByCheck = false
        click()
        try? await Task.sleep(for: .milliseconds(2000))
        precondition(!opened.isEmpty, "\(name): the menu did not open")
        precondition(endedByCheck, "\(name): the menu closed by itself after \(closed.first.map { "\($0 - opened[0])" } ?? "?")")
        precondition(opened.count == 1 && panelOpens == 0, "\(name): must open one menu and no panel")
        precondition(controller.statusItem.menu == nil, "\(name): a left click would open the menu")
        // Quit requests are only handled in the default mode. A button still waiting for the
        // mouse-up keeps the app out of it.
        var idle = false
        RunLoop.main.perform(inModes: [.default]) { MainActor.assumeIsolated { idle = true } }
        try? await Task.sleep(for: .milliseconds(500))
        precondition(idle, "\(name): the app is stuck waiting for the mouse-up")
    }

    private static func post(_ type: NSEvent.EventType, at location: NSPoint, _ modifiers: NSEvent.ModifierFlags, window: Int) {
        NSApp.postEvent(NSEvent.mouseEvent(with: type, location: location, modifierFlags: modifiers,
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window,
                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: true)
    }
}
