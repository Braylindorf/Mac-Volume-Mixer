import AppKit
import MixerKit
import MixerUI
import SwiftUI

// Volume Mixer UI gallery: the real panel, against fake data, over a chosen backdrop.
//
//   swift run --scratch-path .build-ui MixerGallery -- \
//       --scenario crowded --appearance dark --backdrop busy
//
// Options
//   --scenario busy|empty|single|needsPermission|permissionDenied|crowded   (default busy)
//   --appearance light|dark|system        --backdrop photo|dark|busy|white|black
//   --variant missingRoute,noMasterControl,live,issue,hidden,expandIdle,devices,allIdle
//   --reduce-motion  --reduce-transparency  --increase-contrast  --text-size <DynamicTypeSize>
//   --capture <file.png>   capture this window after it settles, then quit
//   --drive <script>       run a scripted interaction (see Driver.swift), then quit
//   Set MIXERUI_PROBE=1 to count body evaluations and record control frames.

struct Options {
    var scenario: PreviewMixer.Scenario = .busy
    var appearance = "system"
    var backdrop: BackdropKind = .photo
    var variants: Set<String> = []
    var reduceMotion = false
    var reduceTransparency = false
    var increaseContrast = false
    var textSize: DynamicTypeSize?
    var capture: String?
    var drive: String?
    var settle: Double = 1.6

    static func parse(_ args: [String] = CommandLine.arguments) -> Options {
        var o = Options()
        var i = 1
        func next() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            switch args[i] {
            case "--scenario":
                switch next() ?? "" {
                case "empty": o.scenario = .empty
                case "single": o.scenario = .single
                case "needsPermission": o.scenario = .needsPermission
                case "permissionDenied": o.scenario = .permissionDenied
                case "crowded": o.scenario = .crowded
                default: o.scenario = .busy
                }
            case "--appearance": o.appearance = next() ?? "system"
            case "--backdrop": o.backdrop = BackdropKind(rawValue: next() ?? "") ?? .photo
            case "--variant": o.variants.formUnion((next() ?? "").split(separator: ",").map(String.init))
            case "--reduce-motion": o.reduceMotion = true
            case "--reduce-transparency": o.reduceTransparency = true
            case "--increase-contrast": o.increaseContrast = true
            case "--text-size":
                let all: [DynamicTypeSize] = [.xSmall, .small, .medium, .large, .xLarge, .xxLarge, .xxxLarge,
                                              .accessibility1, .accessibility2, .accessibility3]
                let name = next() ?? ""
                o.textSize = all.first { "\($0)" == name }
            case "--capture": o.capture = next()
            case "--drive": o.drive = next()
            case "--settle": o.settle = Double(next() ?? "") ?? o.settle
            default: break
            }
            i += 1
        }
        return o
    }
}

struct GalleryRoot: View {
    let mixer: GalleryMixer
    let host: PreviewHost
    let options: Options

    var body: some View {
        ZStack(alignment: .top) {
            Backdrop(kind: options.backdrop)
                .ignoresSafeArea()
            MixerPanelView(mixer: mixer, host: host)
                .padding(.top, 56)
        }
        .frame(width: 560, height: 860)
        .modifier(AccessibilityOverrides(options: options))
    }
}

/// Simulates accessibility settings inside the gallery without touching System Settings.
struct AccessibilityOverrides: ViewModifier {
    let options: Options
    func body(content: Content) -> some View {
        var view = AnyView(content)
        if options.reduceMotion { view = AnyView(view.environment(\._accessibilityReduceMotion, true)) }
        if options.reduceTransparency { view = AnyView(view.environment(\._accessibilityReduceTransparency, true)) }
        if options.increaseContrast { view = AnyView(view.environment(\._colorSchemeContrast, .increased)) }
        if let size = options.textSize { view = AnyView(view.environment(\.dynamicTypeSize, size)) }
        return view
    }
}

final class GalleryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

@MainActor
final class GalleryDelegate: NSObject, NSApplicationDelegate {
    let options: Options
    let mixer: GalleryMixer
    let host = PreviewHost()
    var window: GalleryPanel!
    var driver: Driver!
    private var liveTimer: Timer?

    init(options: Options) {
        self.options = options
        mixer = GalleryMixer(scenario: options.scenario)
        super.init()
        configureVariants()
    }

    private func configureVariants() {
        let v = options.variants
        if v.contains("noMasterControl") { mixer.hasMasterVolumeControl = false }
        if v.contains("issue") { mixer.setIssue("Can't control this app right now", for: "com.apple.Safari") }
        if v.contains("missingRoute") { mixer.setOutputDevice("preview.dac", for: "com.apple.Music") }
        if v.contains("allPlaying") {
            for s in mixer.sources { mixer.setPlaying(true, for: s.id) }
        }
        if v.contains("allIdle") {
            for s in mixer.sources { mixer.setPlaying(false, for: s.id); mixer.reset(s.id) }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let root = GalleryRoot(mixer: mixer, host: host, options: options)
        let hosting = NSHostingView(rootView: root)
        let panel = GalleryPanel(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 860),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.title = "Mixer Gallery"
        panel.titlebarAppearsTransparent = true
        panel.titleVisibility = .hidden
        panel.isFloatingPanel = false
        panel.hidesOnDeactivate = false
        panel.contentView = hosting
        switch options.appearance {
        case "light": panel.appearance = NSAppearance(named: .aqua)
        case "dark": panel.appearance = NSAppearance(named: .darkAqua)
        default: break
        }
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.maxX - 600, y: f.maxY - 880))
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        window = panel
        mixer.isMeteringActive = true
        print("WINDOW_ID=\(panel.windowNumber)")
        fflush(stdout)

        driver = Driver(window: panel, mixer: mixer, host: host)
        Task { @MainActor in await afterLaunch() }
    }

    private func afterLaunch() async {
        let v = options.variants
        if v.contains("missingRoute") {
            try? await Task.sleep(for: .milliseconds(300))
            mixer.removeDevice("preview.dac")
        }
        if v.contains("hidden") { host.isPanelVisible = false }
        if v.contains("live") { startLive() }
        try? await Task.sleep(for: .milliseconds(500))
        if v.contains("expandIdle") { await driver.click("idleDisclosure") }
        if v.contains("devices") { await driver.click("devicePicker") }

        if let script = options.drive {
            await driver.run(script, captureBase: options.capture)
            NSApp.terminate(nil)
        } else if let capture = options.capture {
            try? await Task.sleep(for: .seconds(options.settle))
            await driver.capture(capture)
            NSApp.terminate(nil)
        }
    }

    /// Apps start, stop, arrive and quit on a loop, to watch ordering stay calm.
    private func startLive() {
        var step = 0
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                step += 1
                switch step % 4 {
                case 1: self.mixer.setPlaying(true, for: "com.apple.MobileSMS")
                case 2: self.mixer.add(AudioSource(id: "com.apple.Maps", name: "Maps", bundleID: "com.apple.Maps",
                                                   bundleURL: URL(fileURLWithPath: "/System/Applications/Maps.app"),
                                                   isPlaying: true))
                case 3: self.mixer.setPlaying(false, for: "com.apple.MobileSMS")
                default: self.mixer.remove("com.apple.Maps")
                }
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
@MainActor
enum MixerGalleryMain {
    static var delegate: GalleryDelegate?

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = GalleryDelegate(options: Options.parse())
        Self.delegate = delegate
        app.delegate = delegate
        app.run()
    }
}
