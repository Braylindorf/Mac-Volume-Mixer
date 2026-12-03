// AppKit regression check. Run on a logged-in desktop from the repository root.
// Uses the real panel and a PreviewMixer. Events stay inside this process.
//
// swift build --scratch-path .build-shell --product VolumeMixer
// swiftc -parse-as-library -swift-version 6 -target arm64-apple-macos27 -I .build-shell/debug \
//   .build-shell/debug/{MixerUI,MixerKit}.o \
//   Sources/VolumeMixer/{AppHost,MixerPanel,PanelController,PanelPositioner}.swift \
//   Scripts/check-panel-focus.swift -o /tmp/check-panel-focus
// MIXERUI_PROBE=1 /tmp/check-panel-focus

import AppKit
import MixerKit
import MixerUI

@main
@MainActor
enum PanelFocusCheck {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        Task { @MainActor in
            // The menu item normally opens after application launch has settled.
            await settle()
            await run()
            app.terminate(nil)
        }
        app.run()
    }

    private static func run() async {
        let mixer = PreviewMixer(scenario: .single)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let host = AppHost()
        let controller = PanelController(mixer: mixer, host: host, statusItem: item) { visible in
            if !visible, let panel = NSApp.windows.first(where: { $0 is MixerPanel }) {
                precondition(!panel.isKeyWindow && !panel.isVisible, "Menu session ended before panel released focus")
            }
        }
        defer {
            controller.teardown()
            NSStatusBar.system.removeStatusItem(item)
        }

        controller.show()
        await settle()
        guard let panel = NSApp.windows.compactMap({ $0 as? MixerPanel }).first,
              let slider = Probe.frames["slider:com.apple.Music"] else {
            preconditionFailure("Run with MIXERUI_PROBE=1 on a logged-in desktop")
        }
        precondition(panel.isKeyWindow, "Opening the panel must focus it before the first click")
        let before = mixer.sources[0].volume
        let y = panel.frame.height - slider.midY
        for (type, x): (NSEvent.EventType, CGFloat) in [
            (.leftMouseDown, slider.midX), (.leftMouseDragged, slider.midX + 32), (.leftMouseUp, slider.midX + 32)
        ] {
            let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y), modifierFlags: [],
                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                          context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
            await settle()
            precondition(controller.isOpen && panel.isKeyWindow, "Panel lost focus during the first drag")
        }
        precondition(before != mixer.sources[0].volume, "Drag did not adjust the slider")
        controller.dismiss()

        controller.toggle()
        await settle()
        precondition(panel.isKeyWindow, "Reopening the panel must restore keyboard focus")
        let master = mixer.masterVolume
        let music = mixer.sources[0].volume
        // The reopened panel may remember the control focused by the drag.
        for _ in 0..<12 {
            await key(48, "\t", windowNumber: panel.windowNumber)
            await key(124, "\u{F703}", windowNumber: panel.windowNumber)
            if master != mixer.masterVolume || music != mixer.sources[0].volume { break }
        }
        precondition(master != mixer.masterVolume || music != mixer.sources[0].volume, "Keyboard could not adjust a slider")
        // A focused slider must not keep Escape from the panel, and an open device list takes it first.
        guard let picker = Probe.frames["devicePicker"] else { preconditionFailure("No device picker") }
        let collapsed = panel.frame.height
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(with: type, location: NSPoint(x: picker.midX, y: panel.frame.height - picker.midY),
                                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            NSApp.postEvent(event, atStart: false)
            await settle()
        }
        precondition(panel.frame.height > collapsed, "Device list did not open")
        await key(53, "\u{1B}", windowNumber: panel.windowNumber)
        // The window shrinks some time after the animation has finished.
        for _ in 0..<25 where controller.isOpen && panel.frame.height != collapsed { await settle() }
        precondition(controller.isOpen && panel.frame.height == collapsed, "Escape must close the device list before the panel")
        await key(53, "\u{1B}", windowNumber: panel.windowNumber)
        precondition(!controller.isOpen && !panel.isKeyWindow, "Escape did not release focus")

        print("Passed immediate focus, first drag, keyboard reopening, Tab, arrow adjustment and Escape (device list, then panel).")
    }

    private static func key(_ code: UInt16, _ chars: String, windowNumber: Int) async {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                                     timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: windowNumber,
                                     context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                     isARepeat: false, keyCode: code)!
        NSApp.postEvent(event, atStart: false)
        await settle()
    }

    private static func settle() async {
        try? await Task.sleep(for: .milliseconds(160))
    }
}
