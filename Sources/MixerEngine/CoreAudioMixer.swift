import notify
import AppKit
import MixerKit
import Observation

@MainActor
@Observable
public final class CoreAudioMixer: AudioMixer {
    public private(set) var sources: [AudioSource] = []
    public private(set) var outputDevices: [OutputDevice] = []
    public private(set) var defaultOutputDeviceID: OutputDevice.ID?
    public private(set) var masterVolume: Float = 0
    public private(set) var isMasterMuted = false
    public private(set) var hasMasterVolumeControl = false
    public private(set) var permission: CapturePermission = .undetermined
    public var isMeteringActive = false {
        didSet {
            guard running, oldValue != isMeteringActive else { return }
            if isMeteringActive { hardware.refresh() }
            hardware.configure(settings, metering: isMeteringActive)
        }
    }

    // Probe-only readiness and hardware-timestamp latency. Neither widens MixerKit.
    package private(set) var hasInitialSnapshot = false
    package func replayStatistics(for id: String) -> ReplayStatistics? { hardware.statistics(for: id) }
    package func appliedOutputUID(for id: String) -> String? { hardware.appliedOutput(for: id) }
    package func renderLatencyMilliseconds(for id: String) -> Double? { hardware.latency(for: id) }

    @ObservationIgnored private let hardware = HardwareSession()
    @ObservationIgnored private let store: SettingsStore
    @ObservationIgnored private var settings: [String: MixSetting]
    @ObservationIgnored private var controls: [String: Controls] = [:]
    @ObservationIgnored private var playing: Set<String> = []
    @ObservationIgnored private var indices: [String: Int] = [:]
    @ObservationIgnored private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    @ObservationIgnored private var accessToken: Int32?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var masterRevision = 0

    public convenience init() { self.init(defaults: .standard) }
    public convenience init(defaults: UserDefaults?) { self.init(store: SettingsStore(defaults)) }
    init(store: SettingsStore) {
        self.store = store
        settings = store.load()
    }

    public func start() {
        guard !running else { return }
        running = true
        generation += 1
        let token = generation
        let hardware = self.hardware
        let workspace = NSWorkspace.shared.notificationCenter
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @Sendable () -> Void) {
            let observer = center.addObserver(forName: name, object: nil, queue: nil) { _ in action() }
            observers.append((center, observer))
        }
        observe(workspace, NSWorkspace.willSleepNotification) { hardware.power(sleep: true) }
        observe(workspace, NSWorkspace.didWakeNotification) { hardware.power(sleep: false) }
        observe(.default, NSApplication.didBecomeActiveNotification) { hardware.refresh() }
        var accessToken: Int32 = 0
        if notify_register_dispatch("com.apple.TCC.access.changed", &accessToken, hardware.queue, { _ in hardware.refresh() }) == NOTIFY_STATUS_OK {
            self.accessToken = accessToken
        }
        hardware.start(settings: settings, metering: isMeteringActive) { [weak self] snapshot in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running, self.generation == token else { return }
                self.receive(snapshot)
            }
        }
    }

    public func stop() {
        guard running else { return }
        running = false
        for (center, observer) in observers { center.removeObserver(observer) }
        observers.removeAll()
        if let accessToken { notify_cancel(accessToken); self.accessToken = nil }
        hardware.stop()
        store.flush()
        hasInitialSnapshot = false
        controls.removeAll()
        playing.removeAll()
        indices.removeAll()
        sources = []
        outputDevices = []
        defaultOutputDeviceID = nil
        hasMasterVolumeControl = false
        isMasterMuted = false
        masterVolume = 0
        masterRevision = 0
    }

    isolated deinit { stop() }

    func receive(_ snapshot: HardwareSnapshot) {
        for (id, value) in snapshot.controls where controls[id] !== value {
            value.pointer.pointee.gain.store((settings[id] ?? MixSetting()).gain, ordering: .relaxed)
        }
        controls = snapshot.controls
        let next = snapshot.groups.map { group in
            let id = group.app.id
            let setting = settings[id] ?? MixSetting()
            return AudioSource(id: id, name: group.app.name, bundleID: group.app.bundleID, bundleURL: group.app.url,
                               processIDs: group.members.map(\.pid).sorted(), isPlaying: group.playing, volume: setting.volume,
                               isMuted: setting.muted, outputDeviceID: setting.device, issue: snapshot.issues[id])
        }
        if sources != next {
            playing = Set(next.filter(\.isPlaying).map(\.id))
            indices = Dictionary(uniqueKeysWithValues: next.indices.map { (next[$0].id, $0) })
            sources = next
        }
        if outputDevices != snapshot.devices { outputDevices = snapshot.devices }
        if masterRevision == snapshot.masterRevision {
            if defaultOutputDeviceID != snapshot.defaultUID { defaultOutputDeviceID = snapshot.defaultUID }
            if masterVolume != snapshot.volume { masterVolume = snapshot.volume }
            if isMasterMuted != snapshot.muted { isMasterMuted = snapshot.muted }
            if hasMasterVolumeControl != snapshot.writable { hasMasterVolumeControl = snapshot.writable }
        }
        if permission != snapshot.permission { permission = snapshot.permission }
        if !hasInitialSnapshot { hasInitialSnapshot = true }
    }

    public func requestPermission() { hardware.requestAccess() }

    public func level(for id: AudioSource.ID) -> StereoLevel {
        guard isMeteringActive, playing.contains(id) else { return .silent }
        return controls[id]?.level ?? .silent
    }

    private func edit(_ id: String, _ change: (inout MixSetting) -> Void) {
        guard let index = indices[id] else { return }
        let old = settings[id] ?? MixSetting()
        var new = old
        change(&new)
        guard old != new else { return }
        controls[id]?.pointer.pointee.gain.store(new.gain, ordering: .relaxed)
        settings[id] = new == MixSetting() ? nil : new
        var source = sources[index]
        source.volume = new.volume
        source.isMuted = new.muted
        source.outputDeviceID = new.device
        sources[index] = source
        store.save(settings)
        if running { hardware.configure(settings, metering: isMeteringActive) }
    }

    public func setVolume(_ volume: Float, for id: String) { edit(id) { $0.volume = MixerLimits.clamp(volume) } }
    public func setMuted(_ muted: Bool, for id: String) { edit(id) { $0.muted = muted } }
    public func setOutputDevice(_ deviceID: String?, for id: String) {
        guard deviceID == nil || outputDevices.contains(where: { $0.id == deviceID }) else { return }
        edit(id) { $0.device = deviceID }
    }
    public func reset(_ id: String) { edit(id) { $0 = MixSetting() } }
    public func resetAll() {
        settings.removeAll()
        // Includes stopped apps in standby, which are not listed.
        for control in controls.values { control.pointer.pointee.gain.store(1, ordering: .relaxed) }
        for i in sources.indices {
            sources[i].volume = 1
            sources[i].isMuted = false
            sources[i].outputDeviceID = nil
        }
        store.save(settings)
        if running { hardware.configure(settings, metering: isMeteringActive) }
    }

    public func setMasterVolume(_ volume: Float) {
        guard running, hasMasterVolumeControl, volume.isFinite else { return }
        masterVolume = min(1, max(0, volume))
        changeMaster(.volume(masterVolume))
    }
    public func setMasterMuted(_ muted: Bool) {
        guard running, defaultOutputDeviceID != nil else { return }
        isMasterMuted = muted
        changeMaster(.mute(muted))
    }
    public func setDefaultOutputDevice(_ deviceID: String) {
        guard running, outputDevices.contains(where: { $0.id == deviceID }) else { return }
        defaultOutputDeviceID = deviceID
        changeMaster(.device(deviceID))
    }
    private func changeMaster(_ change: MasterChange) {
        masterRevision += 1
        hardware.master(change, expectedUID: defaultOutputDeviceID, revision: masterRevision)
    }
}
