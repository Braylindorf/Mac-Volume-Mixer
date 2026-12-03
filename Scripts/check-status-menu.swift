// AppKit regression check. Run on a logged-in desktop from the repository root.
// Opens the real status item's right-click menu for a second. The pointer is not moved:
// the click is the delegate call a real one makes, with a right-click as the current event.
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
                                              onClosePanel: {}, onTogglePanel: {})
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

        await makeCurrent(.rightMouseDown)
        controller.statusItem(controller.statusItem, didBegin: NSStatusItemExpandedInterfaceSession())
        try? await Task.sleep(for: .milliseconds(500))
        precondition(!opened.isEmpty, "The menu did not open")
        precondition(endedByCheck, "The menu closed by itself after \(closed.first.map { "\($0 - opened[0])" } ?? "?")")
        precondition(opened.count == 1 && panelOpens == 0, "One right-click must open one menu and no panel")
        precondition(controller.statusItem.menu == nil, "A left click would open the menu")

        await makeCurrent(.leftMouseDown)
        controller.statusItem(controller.statusItem, didBegin: NSStatusItemExpandedInterfaceSession())
        precondition(panelOpens == 1, "A left click after the menu must open the panel")
        print("Passed right-click menu stays open, opens no panel, and leaves left click working.")
    }

    private static func makeCurrent(_ type: NSEvent.EventType) async {
        NSApp.postEvent(NSEvent.mouseEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: true)
        while NSApp.currentEvent?.type != type { try? await Task.sleep(for: .milliseconds(2)) }
    }
}
