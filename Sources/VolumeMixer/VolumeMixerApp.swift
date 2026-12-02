import AppKit
import Darwin
import MixerEngine
import MixerKit

@main
enum VolumeMixerMain {
    static func main() {
        MainActor.assumeIsolated {
            let app = NSApplication.shared
            // Enforce menu-bar-only (no Dock icon, no app switcher entry) even when launched
            // outside an .app bundle via `swift run`.
            app.setActivationPolicy(.accessory)

            let delegate = AppDelegate()
            app.delegate = delegate
            app.run()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let fallbackBundleID = "io.github.braylindorf.VolumeMixer"
    private static let showPanelNotification = Notification.Name("io.github.braylindorf.VolumeMixer.showPanel")

    private var mixer: CoreAudioMixer?
    private var host: AppHost?
    private var statusItemController: StatusItemController?
    private var panelController: PanelController?
    private var hotKey: GlobalHotKey?

    private var singleInstanceObserver: NSObjectProtocol?
    private var powerOffObserver: NSObjectProtocol?
    private var signalSources: [DispatchSourceSignal] = []
    private var didCleanUp = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let bundleID = Bundle.main.bundleIdentifier ?? Self.fallbackBundleID

        // Single-instance enforcement: if another copy is already running, ask it to show its
        // panel and exit immediately BEFORE starting Core Audio or adding a status item.
        if notifyExistingInstanceIfRunning(bundleID: bundleID) {
            NSApp.terminate(nil)
            return
        }

        // Disable automatic/sudden termination so macOS never silently kills the process
        // without giving us a chance to release Core Audio process taps.
        ProcessInfo.processInfo.disableAutomaticTermination("Active audio mixer session")
        ProcessInfo.processInfo.disableSuddenTermination()

        let mixer = CoreAudioMixer()
        let host = AppHost()
        self.mixer = mixer
        self.host = host

        var panelControllerRef: PanelController?

        let statusController = StatusItemController(
            mixer: mixer,
            host: host,
            onOpenPanel: {
                panelControllerRef?.show()
            },
            onClosePanel: {
                panelControllerRef?.dismiss()
            },
            onTogglePanel: {
                panelControllerRef?.toggle()
            }
        )
        self.statusItemController = statusController

        let panelController = PanelController(
            mixer: mixer,
            host: host,
            statusItem: statusController.statusItem,
            onVisibilityChanged: { [weak statusController] isVisible in
                if !isVisible { statusController?.panelDidClose() }
            }
        )
        panelControllerRef = panelController
        self.panelController = panelController

        host.onDismissPanel = { [weak panelController] in
            panelController?.dismiss()
        }
        host.onQuit = {
            NSApp.terminate(nil)
        }

        // Register global shortcut ⌥⌘M (Carbon RegisterEventHotKey, no Accessibility needed).
        let hotKey = GlobalHotKey { [weak panelController] in
            panelController?.toggle()
        }
        self.hotKey = hotKey
        host.updateToggleShortcut(hotKey.displayString)

        // Listen for second-instance launch requests to bring up the panel.
        singleInstanceObserver = DistributedNotificationCenter.default().addObserver(
            forName: Self.showPanelNotification,
            object: bundleID,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.panelController?.show()
            }
        }

        // Release audio taps cleanly on logout / system shutdown.
        powerOffObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cleanUp()
            }
        }

        installTerminationSignalHandlers()

        // Start the Core Audio engine after all UI/lifecycle wiring is ready.
        mixer.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Double-clicking Volume Mixer.app in Finder or running `open -a` while already running
        // brings up the panel.
        panelController?.show()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        cleanUp()
    }

    // MARK: - Single Instance

    private func notifyExistingInstanceIfRunning(bundleID: String) -> Bool {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let existing = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != myPID && !$0.isTerminated }

        guard !existing.isEmpty else { return false }

        DistributedNotificationCenter.default().postNotificationName(
            Self.showPanelNotification,
            object: bundleID,
            userInfo: nil,
            deliverImmediately: true
        )
        return true
    }

    // MARK: - Signals & Cleanup

    private func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.cleanUp()
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func cleanUp() {
        guard !didCleanUp else { return }
        didCleanUp = true

        panelController?.teardown()
        statusItemController?.teardown()
        hotKey?.unregister()

        if let singleInstanceObserver {
            DistributedNotificationCenter.default().removeObserver(singleInstanceObserver)
            self.singleInstanceObserver = nil
        }
        if let powerOffObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(powerOffObserver)
            self.powerOffObserver = nil
        }
        for source in signalSources {
            source.cancel()
        }
        signalSources.removeAll()

        mixer?.isMeteringActive = false
        mixer?.stop()
    }
}
