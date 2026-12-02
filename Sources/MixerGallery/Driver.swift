import AppKit
import Darwin
import MixerKit
import MixerUI
import SwiftUI

/// Drives the panel with real AppKit events (mouse, scroll, keys) sent through
/// `NSApp.sendEvent`, the same dispatch path hardware input takes inside the app, and prints
/// what happened. Run with MIXERUI_PROBE=1 so control frames and body counts are recorded.
@MainActor
final class Driver {
    let window: NSWindow
    let mixer: GalleryMixer
    let host: PreviewHost
    private var eventNumber = 0
    private var lastMouse = CGPoint.zero

    init(window: NSWindow, mixer: GalleryMixer, host: PreviewHost) {
        self.window = window
        self.mixer = mixer
        self.host = host
    }

    // MARK: Scripts

    func run(_ script: String, captureBase: String?) async {
        try? await Task.sleep(for: .seconds(1.2))
        for name in script.split(separator: ",") {
            print("== \(name)")
            switch name {
            case "drag": await dragScript(captureBase)
            case "detent": await detentScript()
            case "fling": await flingScript(captureBase)
            case "meters": await meterScript()
            case "doubleclick": await doubleClickScript()
            case "keys": await keyScript()
            case "scroll": await scrollScript()
            case "buttons": await buttonScript(captureBase)
            case "permission": await permissionScript()
            case "stability": await stabilityScript()
            case "capture": if let captureBase { await capture(captureBase) }
            case "motion":
                // Run with MIXERUI_SLOWMO=10 so mid-transition frames land in the captures.
                guard let base = captureBase else { break }
                await click("devicePicker")
                for i in 1...3 {
                    await capture(base.replacingOccurrences(of: ".png", with: "-devices\(i).png"))
                }
                try? await Task.sleep(for: .seconds(4))
                await click("idleDisclosure")
                for i in 1...3 {
                    await capture(base.replacingOccurrences(of: ".png", with: "-idle\(i).png"))
                }
            case "sizing":
                // Measure the panel the way the app shell does: a fresh NSHostingView's fittingSize.
                let probe = NSHostingView(rootView: MixerPanelView(mixer: mixer, host: host))
                let first = probe.fittingSize
                let offscreen = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 10, height: 10), styleMask: [.borderless], backing: .buffered, defer: false)
                offscreen.contentView = probe
                probe.layoutSubtreeIfNeeded()
                let afterLayout = probe.fittingSize
                try? await Task.sleep(for: .milliseconds(300))
                probe.layoutSubtreeIfNeeded()
                let settled = probe.fittingSize
                print("fittingSize: immediately \(first), after one layout \(afterLayout), settled \(settled)")
                offscreen.contentView = nil
            case "focus":
                key(48, "\t"); try? await Task.sleep(for: .milliseconds(120))
                key(48, "\t"); try? await Task.sleep(for: .milliseconds(400))
                if let captureBase { await capture(captureBase) }
            case "ordering":
                #if DEBUG
                await OrderingCheck.run()
                #endif
            default: print("unknown script \(name)")
            }
            fflush(stdout)
        }
    }

    private func volume(_ id: String) -> Float { mixer.sources.first { $0.id == id }?.volume ?? -1 }
    private func source(_ id: String) -> AudioSource? { mixer.sources.first { $0.id == id } }

    private func printBodies(_ label: String) {
        let rows = Probe.bodies.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        print("\(label) bodies: \(rows.isEmpty ? "none" : rows.joined(separator: " "))")
    }

    /// Drag Music's knob 120pt right in 40 moves. Counts every body evaluation meanwhile.
    private func dragScript(_ captureBase: String?) async {
        let id = "com.apple.Music"
        guard let knob = knobCenter(id) else { print("no slider frame"); return }
        let calls0 = mixer.setVolumeCalls
        let v0 = volume(id)
        Probe.reset()
        mouse(.leftMouseDown, knob)
        var lastV = v0
        var maxLag: Float = 0
        for step in 1...40 {
            try? await Task.sleep(for: .milliseconds(12))
            mouse(.leftMouseDragged, CGPoint(x: knob.x + CGFloat(step) * 3, y: knob.y))
            // 1:1: the model value after each event must equal the value under the pointer.
            let expected = expectedValue(id, pointerX: knob.x + CGFloat(step) * 3, grabFrom: knob.x, startValue: v0)
            maxLag = max(maxLag, abs(volume(id) - expected))
            lastV = volume(id)
            if step == 20, let captureBase { await capture(captureBase.replacingOccurrences(of: ".png", with: "-dragging.png")) }
        }
        try? await Task.sleep(for: .milliseconds(30))
        mouse(.leftMouseUp, CGPoint(x: knob.x + 120, y: knob.y))
        try? await Task.sleep(for: .milliseconds(300))
        print(String(format: "Music volume %.3f -> %.3f over 40 drag events; setVolume calls: %d; max |model - pointer| after an event: %.4f",
                     v0, lastV, mixer.setVolumeCalls - calls0, maxLag))
        printBodies("during drag")
    }

    /// Throw the knob from one end of the track to the other in a few large moves that
    /// overshoot both ends and wander vertically, the way a forceful drag does.
    private func flingScript(_ captureBase: String?) async {
        let id = "com.apple.Music"
        guard let frame = Probe.frames["slider:\(id)"], let knob = knobCenter(id) else { print("no slider frame"); return }
        func shot(_ name: String) async {
            print(String(format: "%@: volume %.3f, slider frame %@", name, volume(id), "\(Probe.frames["slider:\(id)"] ?? .zero)"))
            if let captureBase { await capture(captureBase.replacingOccurrences(of: ".png", with: "-\(name).png")) }
        }
        // Eight moves over about 130 ms: fast, but the knob is seen travelling for several
        // frames, as it is under a real pointer. A single jump carries no speed.
        func throwTo(_ x: CGFloat, dy: CGFloat) async {
            let start = lastMouse
            for step in 1...8 {
                let t = CGFloat(step) / 8
                mouse(.leftMouseDragged, CGPoint(x: start.x + (x - start.x) * t, y: knob.y + dy * t))
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        // A screen recording of the window shows the motion itself, which stills cannot.
        var recorder: Process?
        if let captureBase, let screen = window.screen {
            let f = window.frame
            let rect = "\(Int(f.minX)),\(Int(screen.frame.maxY - f.maxY)),\(Int(f.width)),\(Int(f.height))"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            p.arguments = ["-x", "-v", "-V", "4", "-R", rect, captureBase.replacingOccurrences(of: ".png", with: "-fling.mov")]
            try? p.run()
            recorder = p
            try? await Task.sleep(for: .milliseconds(1200))
        }
        // Grab, throw past the end of the track, and let go a moment later, while SwiftUI
        // still remembers how fast the knob was travelling. Then the same the other way.
        mouse(.leftMouseDown, knob)
        await throwTo(frame.maxX + 60, dy: 30)
        try? await Task.sleep(for: .milliseconds(80))
        mouse(.leftMouseUp, lastMouse)
        try? await Task.sleep(for: .milliseconds(900))
        guard let knobAtEnd = knobCenter(id) else { return }
        mouse(.leftMouseDown, knobAtEnd)
        await throwTo(frame.minX - 60, dy: -30)
        try? await Task.sleep(for: .milliseconds(80))
        mouse(.leftMouseUp, lastMouse)
        try? await Task.sleep(for: .milliseconds(900))
        await shot("fling-released")
        recorder?.waitUntilExit()
    }

    /// Walk the knob through 100% one point at a time and print where it lands.
    private func detentScript() async {
        let id = "com.apple.Music"
        guard let frame = Probe.frames["slider:\(id)"], let knob = knobCenter(id) else { return }
        let travel = frame.width - 26
        let unityX = frame.minX + 13 + travel * (2.0 / 3.0)
        mouse(.leftMouseDown, knob)
        var line: [String] = []
        for dx in stride(from: -9, through: 9, by: 1) {
            let x = unityX + CGFloat(dx)
            mouse(.leftMouseDragged, CGPoint(x: x, y: knob.y))
            try? await Task.sleep(for: .milliseconds(10))
            line.append(String(format: "%+d:%.0f%%", dx, volume(id) * 100))
        }
        mouse(.leftMouseUp, CGPoint(x: unityX + 9, y: knob.y))
        print("pointer offset from the 100% mark : value  ->  " + line.joined(separator: " "))
    }

    private func meterScript() async {
        Probe.reset()
        let t0 = cpuSeconds(), w0 = Date()
        try? await Task.sleep(for: .seconds(4))
        let cpu = (cpuSeconds() - t0) / Date().timeIntervalSince(w0) * 100
        let ticks = Probe.meterTicks.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
        print(String(format: "visible, meters running 4 s: process CPU %.1f%%", cpu))
        print("meter ticks: \(ticks.joined(separator: " "))")
        printBodies("while meters ran")

        host.isPanelVisible = false
        try? await Task.sleep(for: .milliseconds(300))
        Probe.reset()
        let t1 = cpuSeconds(), w1 = Date()
        try? await Task.sleep(for: .seconds(4))
        let cpu2 = (cpuSeconds() - t1) / Date().timeIntervalSince(w1) * 100
        print(String(format: "panel hidden 4 s: process CPU %.1f%%, meter ticks %d", cpu2, Probe.meterTicks.values.reduce(0, +)))
        printBodies("while hidden")
        host.isPanelVisible = true
    }

    private func doubleClickScript() async {
        let id = "com.apple.Music"
        guard let frame = Probe.frames["slider:\(id)"] else { return }
        let p = CGPoint(x: frame.minX + frame.width * 0.3, y: frame.midY)
        let before = volume(id)
        mouse(.leftMouseDown, p, clicks: 1); mouse(.leftMouseUp, p, clicks: 1)
        let afterFirst = volume(id)
        try? await Task.sleep(for: .milliseconds(90))
        mouse(.leftMouseDown, p, clicks: 2); mouse(.leftMouseUp, p, clicks: 2)
        try? await Task.sleep(for: .milliseconds(100))
        print(String(format: "double-click on track: %.0f%% -> first click %.0f%% -> second click %.0f%%",
                     before * 100, afterFirst * 100, volume(id) * 100))
    }

    private func keyScript() async {
        let ids = mixer.sources.map(\.id)
        func snapshot() -> [String: Float] { Dictionary(uniqueKeysWithValues: ids.map { ($0, volume($0)) }) }
        func changed(_ a: [String: Float], _ b: [String: Float]) -> String {
            ids.filter { a[$0] != b[$0] }.map { String(format: "%@ %.0f%%→%.0f%%", $0, a[$0]! * 100, b[$0]! * 100) }.joined(separator: ", ")
        }
        let master0 = mixer.masterVolume
        key(48, "\t")   // Tab
        try? await Task.sleep(for: .milliseconds(150))
        key(124, "\u{F703}")  // →
        try? await Task.sleep(for: .milliseconds(100))
        print(String(format: "Tab, →: master %.0f%% -> %.0f%%", master0 * 100, mixer.masterVolume * 100))
        key(48, "\t")
        try? await Task.sleep(for: .milliseconds(150))
        var s = snapshot()
        key(124, "\u{F703}"); try? await Task.sleep(for: .milliseconds(80))
        print("Tab, →: " + changed(s, snapshot()))
        s = snapshot()
        key(124, "\u{F703}", shift: true); try? await Task.sleep(for: .milliseconds(80))
        print("⇧→: " + changed(s, snapshot()))
        s = snapshot()
        for _ in 0..<12 { key(123, "\u{F702}"); try? await Task.sleep(for: .milliseconds(30)) }
        print("← ×12: " + changed(s, snapshot()))
        s = snapshot()
        key(36, "\r"); try? await Task.sleep(for: .milliseconds(80))
        print("Return: " + changed(s, snapshot()))
        let muted0 = mixer.sources.map(\.isMuted)
        key(46, "m"); try? await Task.sleep(for: .milliseconds(80))
        let flipped = zip(mixer.sources, muted0).filter { $0.0.isMuted != $0.1 }.map { "\($0.0.id) muted=\($0.0.isMuted)" }
        print("M: " + flipped.joined(separator: ", "))
        key(46, "m"); try? await Task.sleep(for: .milliseconds(80))
    }

    private func scrollScript() async {
        let id = "com.apple.Music"
        guard let frame = Probe.frames["slider:\(id)"] else { return }
        let p = CGPoint(x: frame.midX, y: frame.midY)
        scrollPoint = p
        let v0 = volume(id)
        scroll(dy: 0, phase: 1) // began
        for _ in 0..<10 { scroll(dy: 4, phase: 2); try? await Task.sleep(for: .milliseconds(10)) }
        scroll(dy: 0, phase: 4)
        let v1 = volume(id)
        print(String(format: "trackpad swipe (10 × 4pt) over Music's slider: %.0f%% -> %.0f%%", v0 * 100, v1 * 100))
        for _ in 0..<3 { scroll(dy: 1, phase: 0, precise: false); try? await Task.sleep(for: .milliseconds(20)) }
        print(String(format: "3 mouse-wheel notches: %.0f%% -> %.0f%%", v1 * 100, volume(id) * 100))
        print("scroll probe: \(Probe.counts)")
    }

    private func buttonScript(_ captureBase: String?) async {
        let id = "com.apple.Music"
        let m0 = source(id)?.isMuted ?? false
        await click("mute:\(id)")
        print("click mute: Music muted \(m0) -> \(source(id)?.isMuted ?? false)")
        await click("mute:\(id)")
        let d0 = mixer.defaultOutputDeviceID ?? "nil"
        await click("devicePicker")
        try? await Task.sleep(for: .milliseconds(500))
        if let captureBase { await capture(captureBase.replacingOccurrences(of: ".png", with: "-devices.png")) }
        await click("device:preview.airpods")
        try? await Task.sleep(for: .milliseconds(500))
        print("device picker → AirPods: default \(d0) -> \(mixer.defaultOutputDeviceID ?? "nil")")
        await click("devicePicker")
        try? await Task.sleep(for: .milliseconds(300))
        await click("device:preview.speakers")
        try? await Task.sleep(for: .milliseconds(400))
        let customized0 = mixer.sources.filter(\.isCustomized).count
        await click("resetAll")
        let afterOne = mixer.sources.filter(\.isCustomized).count
        try? await Task.sleep(for: .milliseconds(200))
        if let captureBase { await capture(captureBase.replacingOccurrences(of: ".png", with: "-confirm.png")) }
        await click("resetAll")
        print("Reset All: customized \(customized0) -> after first click \(afterOne) -> after confirm \(mixer.sources.filter(\.isCustomized).count)")
    }

    private func permissionScript() async {
        let p0 = mixer.permission
        await click("permissionButton")
        try? await Task.sleep(for: .milliseconds(400))
        print("Allow Audio Access: \(p0) -> \(mixer.permission)")
    }

    /// Hover in the list, let an app start playing and another quit, check nothing moved.
    private func stabilityScript() async {
        guard let musicFrame = Probe.frames["slider:com.apple.Music"] else { return }
        func order() -> String {
            Probe.frames.filter { $0.key.hasPrefix("slider:") && $0.key != "slider:master" }
                .sorted { $0.value.minY < $1.value.minY }
                .map { "\($0.key.dropFirst(7).split(separator: ".").last!)@\(Int($0.value.minY))" }
                .joined(separator: " ")
        }
        print("start: " + order())
        mouse(.mouseMoved, CGPoint(x: musicFrame.midX, y: musicFrame.midY))
        try? await Task.sleep(for: .milliseconds(200))
        mixer.setPlaying(true, for: "com.apple.podcasts")
        mixer.remove("com.apple.Safari")
        try? await Task.sleep(for: .milliseconds(700))
        print("pointer in list, Podcasts starts, Safari quits: " + order())
        mouse(.mouseMoved, CGPoint(x: 20, y: 840))
        try? await Task.sleep(for: .milliseconds(900))
        print("pointer leaves: " + order())
    }

    // MARK: Event helpers

    private func knobCenter(_ id: String) -> CGPoint? {
        guard let frame = Probe.frames["slider:\(id)"] else { return nil }
        let p = VolumePosition.app(volume(id))
        return CGPoint(x: frame.minX + 13 + (frame.width - 26) * p, y: frame.midY)
    }

    private func expectedValue(_ id: String, pointerX: CGFloat, grabFrom: CGFloat, startValue: Float) -> Float {
        guard let frame = Probe.frames["slider:\(id)"] else { return 0 }
        let travel = frame.width - 26
        let p0 = VolumePosition.app(startValue)
        var p = min(max(p0 + (pointerX - grabFrom) / travel, 0), 1)
        if abs(p - 2.0 / 3.0) * travel <= 5 { p = 2.0 / 3.0 }
        return VolumePosition.value(p)
    }

    func click(_ key: String) async {
        guard let f = Probe.frames[key] else { print("no frame for \(key)"); return }
        let p = CGPoint(x: f.midX, y: f.midY)
        mouse(.leftMouseDown, p)
        try? await Task.sleep(for: .milliseconds(40))
        mouse(.leftMouseUp, p)
        try? await Task.sleep(for: .milliseconds(120))
    }

    /// `p` is in SwiftUI's global space (top-left origin of the window content).
    func mouse(_ type: NSEvent.EventType, _ p: CGPoint, clicks: Int = 1) {
        lastMouse = p
        let h = window.contentView?.bounds.height ?? 0
        eventNumber += 1
        guard let e = NSEvent.mouseEvent(
            with: type, location: NSPoint(x: p.x, y: h - p.y), modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: eventNumber, clickCount: type == .mouseMoved ? 0 : clicks,
            pressure: type == .leftMouseUp || type == .mouseMoved ? 0 : 1
        ) else { return }
        NSApp.sendEvent(e)
    }

    func key(_ code: UInt16, _ chars: String, shift: Bool = false) {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let e = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: shift ? [.shift] : [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: chars, charactersIgnoringModifiers: chars,
                isARepeat: false, keyCode: code
            ) else { continue }
            NSApp.sendEvent(e)
        }
    }

    /// phase: 0 none (discrete wheel), 1 began, 2 changed, 4 ended.
    var scrollPoint: CGPoint = .zero  // SwiftUI global space

    func scroll(dy: Int32, phase: Int64, precise: Bool = true) {
        guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: precise ? .pixel : .line,
                               wheelCount: 1, wheel1: dy, wheel2: 0, wheel3: 0) else { return }
        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
        let h = window.contentView?.bounds.height ?? 0
        let screenPoint = window.convertPoint(toScreen: NSPoint(x: scrollPoint.x, y: h - scrollPoint.y))
        cg.location = CGPoint(x: screenPoint.x, y: (NSScreen.screens.first?.frame.height ?? 0) - screenPoint.y)
        // Address the event to our window, as the window server does for real input.
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(window.windowNumber))
        cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(window.windowNumber))
        guard let e = NSEvent(cgEvent: cg) else { return }
        NSApp.sendEvent(e)
    }

    func capture(_ path: String) async {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", "\(window.windowNumber)", path]
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            p.terminationHandler = { _ in c.resume() }
            do { try p.run() } catch { print("capture failed: \(error)"); c.resume() }
        }
        print("captured \(path)")
    }

    private func cpuSeconds() -> Double {
        var u = rusage()
        getrusage(RUSAGE_SELF, &u)
        return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
    }
}

/// Mirror of the panel's app-slider mapping (unity at two thirds of the track).
enum VolumePosition {
    static func app(_ v: Float) -> CGFloat {
        let v = CGFloat(v)
        return v <= 1 ? v * (2.0 / 3.0) : 2.0 / 3.0 + (v - 1) / 3.0
    }
    static func value(_ p: CGFloat) -> Float {
        p <= 2.0 / 3.0 ? Float(p / (2.0 / 3.0)) : Float(1 + (p - 2.0 / 3.0) * 3)
    }
}
