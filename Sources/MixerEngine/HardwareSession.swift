import AudioToolbox
import Foundation
import MixerKit
import Synchronization

struct HardwareSnapshot: Equatable, Sendable {
    var groups: [SourceGroup] = []
    var devices: [OutputDevice] = []
    var defaultUID: String?
    var volume: Float = 0
    var muted = false
    var writable = false
    var permission: CapturePermission = .undetermined
    var controls: [String: Controls] = [:]
    var issues: [String: String] = [:]
    var masterRevision = 0
}

enum MasterChange: Equatable, Sendable {
    case volume(Float), mute(Bool), device(String)

    fileprivate var kind: Int {
        switch self {
        case .volume: 0
        case .mute: 1
        case .device: 2
        }
    }
}

/// One master change as the main actor sent it.
struct MasterEdit: Equatable, Sendable {
    var change: MasterChange
    var expectedUID: String?
    var revision: Int

    /// Keeps edits in the order they were made, but a run of the same kind of change aimed
    /// at the same output collapses to its last value: nothing ran between them, so only
    /// that value would be left once the run had played out. Volume, mute, volume stays
    /// three writes, because without a mute control mute is itself a volume write.
    /// Returns true when the queue was empty, so the caller schedules the one drain.
    static func enqueue(_ edit: MasterEdit, into pending: inout [MasterEdit]) -> Bool {
        if let last = pending.last, last.expectedUID == edit.expectedUID, last.change.kind == edit.change.kind {
            pending[pending.count - 1] = edit
            return false
        }
        pending.append(edit)
        return pending.count == 1
    }
}

enum MasterAction: Equatable {
    case setDefault(UInt32?), setVolume(Float), setMute(Bool)
    /// Aimed at an output that is no longer the default, or at a control that is gone.
    case stale

    /// Writes only to the control discover() found, and only while it still belongs to the
    /// output the main actor was showing when it made the change.
    static func plan(_ change: MasterChange, expectedUID: String?, live: UInt32?, deviceIDs: [String: UInt32],
                     volumeObject: UInt32?, muteObject: UInt32?, audibleVolume: Float?) -> Self {
        switch change {
        case .device(let uid):
            return .setDefault(deviceIDs[uid])
        case .volume(let value):
            guard let live, let expectedUID, deviceIDs[expectedUID] == live, volumeObject == live else { return .stale }
            return .setVolume(value)
        case .mute(let value):
            guard let live, let expectedUID, deviceIDs[expectedUID] == live else { return .stale }
            if muteObject == live { return .setMute(value) }
            if volumeObject == live { return .setVolume(value ? 0 : audibleVolume ?? 1) }
            return .stale
        }
    }
}

/// Every mutable member, HAL listener and TapPath lives on queue. Public callers enqueue
/// work, except shutdown which joins that queue. Only atomic Controls escape to the UI.
final class HardwareSession: @unchecked Sendable {
    let queue = DispatchQueue(label: "VolumeMixer.hardware", qos: .userInitiated)
    private let edits = Latest<([String: MixSetting], Bool)>()
    private let masterEdits = Mutex<[MasterEdit]>([])
    private lazy var pathListeners = HardwareListeners(queue: queue)
    private lazy var listeners = HardwareListeners(queue: queue)
    private var mailbox: RenderMailbox?
    private var sink: (@Sendable (HardwareSnapshot) -> Void)?
    private var snapshot = HardwareSnapshot()
    private var lastPublished: HardwareSnapshot?
    private var deviceIDs: [String: UInt32] = [:]
    private var rates: [UInt32: Double] = [:]
    /// Output streams of discovered devices, to find the device a format notice is about.
    private var streamOwners: [AudioStreamID: UInt32] = [:]
    private var identities: [UInt32: (pid_t, AppIdentity?)] = [:]
    /// Adjusted apps that are not playing. HAL empties a process's device list the moment
    /// its IO stops, so they are not in snapshot.groups, which is what the panel lists.
    private var stopped: [SourceGroup] = []
    /// Every audio process of each identified app, playing or not.
    private var processes: [String: [AudioObjectID]] = [:]
    private var paths: [String: TapPath] = [:]
    private let kernelCache = SincKernelCache()
    private var failures: [String: (PathKey, String)] = [:]
    private var settings: [String: MixSetting] = [:]
    private var metering = false
    private var sleeping = false
    private var refreshPending = false
    private var promptPending = false
    private var volumeProperty: Property?
    private var muteProperty: Property?
    /// The default output's volume and mute as discover() found them, writable or not.
    private var masterVolume: Property?
    private var masterMute: Property?
    private var audibleVolume: [String: Float] = [:]

    /// Listeners on these report the default output's level and nothing else.
    private static let masterSelectors: Set<AudioObjectPropertySelector> = [
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute
    ]

    private let roots: Set<Property> = [
        Property(systemObject, kAudioHardwarePropertyServiceRestarted),
        Property(systemObject, kAudioHardwarePropertyDevices),
        Property(systemObject, kAudioHardwarePropertyDefaultOutputDevice),
        Property(systemObject, kAudioHardwarePropertyProcessObjectList)
    ]

    func start(settings: [String: MixSetting], metering: Bool, publish: @escaping @Sendable (HardwareSnapshot) -> Void) {
        queue.async { [self] in
            self.settings = settings
            self.metering = metering
            sink = publish
            subscribe(roots)
            readPermission()
            discover()
        }
    }

    func stop() {
        queue.sync {
            sink = nil
            masterEdits.withLock { $0.removeAll() }
            refreshPending = false
            listeners.replace(with: []) { _ in }
            closePaths()
            pathListeners.replace(with: []) { _ in }
            mailbox = nil
            identities = [:]
            stopped.removeAll()
            processes.removeAll()
            snapshot = HardwareSnapshot()
            lastPublished = nil
            sleeping = false
        }
    }

    private func closePaths() {
        for path in paths.values { path.close() }
        paths.removeAll()
        failures.removeAll()
    }

    func configure(_ settings: [String: MixSetting], metering: Bool) {
        edits.submit((settings, metering), on: queue) { [self] latest in
            // Stored either way: reconcile seeds a new path's Controls from setting.gain.
            let changesPaths = MixSetting.changesPaths(from: self.settings, metering: self.metering, to: latest.0, metering: latest.1)
            self.settings = latest.0
            self.metering = latest.1
            // A drag frame that cannot change any path is already audible through the
            // atomic gain. Every state edge a running path cares about wakes reconcile itself.
            if changesPaths { reconcile() }
        }
    }

    func power(sleep: Bool) {
        queue.async { [self] in
            sleeping = sleep
            closePaths()
            if !sleep {
                readPermission()
                discover()
            }
        }
    }

    /// The moments the capture permission can have changed: the panel opening, the app
    /// becoming active, and the system's own permission-changed notice.
    func refresh() {
        queue.async { [self] in
            failures.removeAll()
            readPermission()
            discover()
        }
    }

    /// Asking is a round trip to the system's permission service, so it is done when the
    /// answer can have changed and never per discovery: discoveries follow every app that
    /// starts or stops sound.
    private func readPermission() {
        snapshot.permission = CaptureAccess.current
    }

    func requestAccess() {
        queue.async { [self] in
            guard !promptPending else { return }
            promptPending = true
            CaptureAccess.request { [weak self] in
                guard let self else { return }
                self.queue.async {
                    self.promptPending = false
                    self.readPermission()
                    self.discover()
                }
            }
        }
    }

    /// A slider drag sends one change per frame. A busy queue (tap setup, a discovery)
    /// would otherwise build a backlog of stale writes, each with its own read-back.
    func master(_ change: MasterChange, expectedUID: String?, revision: Int) {
        let edit = MasterEdit(change: change, expectedUID: expectedUID, revision: revision)
        guard masterEdits.withLock({ MasterEdit.enqueue(edit, into: &$0) }) else { return }
        queue.async { [self] in drainMaster() }
    }

    private func drainMaster() {
        let batch = masterEdits.withLock { pending in
            defer { pending.removeAll(keepingCapacity: true) }
            return pending
        }
        var wroteLevel = false, stale = false
        for edit in batch {
            // The main actor ignores master fields until it sees its own revision, so a
            // snapshot published mid-batch (by a device change) never shows a later edit early.
            snapshot.masterRevision = edit.revision
            guard sink != nil else { continue }
            let live = Property(systemObject, kAudioHardwarePropertyDefaultOutputDevice).value(UInt32.self)
            let action = MasterAction.plan(edit.change, expectedUID: edit.expectedUID, live: live, deviceIDs: deviceIDs,
                                           volumeObject: volumeProperty?.object, muteObject: muteProperty?.object,
                                           audibleVolume: edit.expectedUID.flatMap { audibleVolume[$0] })
            switch action {
            case .setDefault(let object):
                if let object { Property(systemObject, kAudioHardwarePropertyDefaultOutputDevice).set(object) }
                // Later edits in this batch are aimed at the new output and need its controls.
                discover()
                wroteLevel = false
                stale = false
            case .setVolume(let value):
                volumeProperty?.set(value)
                // A mute without a mute control restores this, possibly later in the same batch.
                if value > 0, let uid = edit.expectedUID { audibleVolume[uid] = value }
                wroteLevel = true
            case .setMute(let value):
                muteProperty?.set(UInt32(value ? 1 : 0))
                wroteLevel = true
            case .stale:
                stale = true
            }
        }
        guard sink != nil else { return }
        // A level change alters nothing but the level. A write aimed at an output that has
        // since stopped being the default needs a discovery only if this session has not
        // already seen the new default; otherwise publishing the echoed revision lets the
        // main actor show the real output and level again.
        if stale, snapshot.defaultUID.flatMap({ deviceIDs[$0] }) != Property(systemObject, kAudioHardwarePropertyDefaultOutputDevice).value(UInt32.self) {
            scheduleDiscovery()
        } else if wroteLevel || stale {
            readMaster()
            publish()
        }
    }

    /// One discovery for any number of notices or stale writes that arrive before it runs.
    private func scheduleDiscovery() {
        guard !refreshPending else { return }
        refreshPending = true
        queue.async { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.discover()
        }
    }

    /// Reads the default output's volume and mute into the snapshot.
    private func readMaster() {
        guard let uid = snapshot.defaultUID, let volume = masterVolume, let mute = masterMute else { return }
        snapshot.volume = volume.value(Float.self) ?? 1
        if snapshot.volume > 0 { audibleVolume[uid] = snapshot.volume }
        snapshot.muted = muteProperty == nil && volumeProperty != nil ? snapshot.volume == 0 : (mute.value(UInt32.self) ?? 0) != 0
    }

    private func publish() {
        guard lastPublished != snapshot else { return }
        lastPublished = snapshot
        sink?(snapshot)
    }

    private func subscribe(_ properties: Set<Property>) {
        listeners.replace(with: properties) { [weak self] prop in self?.changed(prop) }
    }

    private func changed(_ prop: Property) {
        guard sink != nil else { return }
        if Self.masterSelectors.contains(prop.selector) {
            // The volume keys, Control Center, or this app's own slider.
            guard !sleeping else { return }
            readMaster()
            publish()
            return
        }
        if prop.selector == kAudioHardwarePropertyServiceRestarted {
            for path in paths.values { path.invalidateAfterServiceRestart() }
            closePaths()
            pathListeners.replace(with: []) { _ in }
            identities.removeAll()
            listeners.replace(with: []) { _ in }
            subscribe(roots)
        }
        if prop.selector == kAudioProcessPropertyIsRunningOutput || prop.selector == kAudioProcessPropertyDevices {
            failures = failures.filter { !$0.value.0.members.contains(prop.object) }
        }
        if [kAudioStreamPropertyVirtualFormat, kAudioDevicePropertyStreams, kAudioTapPropertyFormat,
            kAudioDevicePropertyBufferFrameSize, kAudioDevicePropertyNominalSampleRate, kAudioDevicePropertyIOStoppedAbnormally].contains(prop.selector) {
            for path in paths.values where path.tap == prop.object || path.aggregate == prop.object || path.key.deviceObject == prop.object
                || path.captureStreams.contains(prop.object) || path.outputStreams.contains(prop.object) {
                if prop.selector == kAudioTapPropertyFormat {
                    let format = Property(path.tap, kAudioTapPropertyFormat).value(AudioStreamBasicDescription.self)
                    if let active = path.activeTapFormat {
                        path.needsRebuild = path.needsRebuild || active.mSampleRate != format?.mSampleRate || active.mFormatID != format?.mFormatID
                            || active.mFormatFlags != format?.mFormatFlags || active.mChannelsPerFrame != format?.mChannelsPerFrame
                            || active.mBytesPerFrame != format?.mBytesPerFrame || active.mBitsPerChannel != format?.mBitsPerChannel
                    }
                } else if prop.selector == kAudioDevicePropertyNominalSampleRate {
                    let previous = prop.object == path.aggregate ? path.bridge?.pointee.inputRate ?? path.activeTapFormat?.mSampleRate : path.key.rate
                    if prop.value(Double.self) != previous { path.needsRebuild = true }
                } else if prop.selector == kAudioDevicePropertyBufferFrameSize {
                    // A meter reads whatever block it is handed. Only the replay bridge is sized for one.
                    if let b = path.bridge {
                        let previous = prop.object == path.aggregate ? b.pointee.captureBlock : b.pointee.outputBlock
                        if prop.value(UInt32.self) != UInt32(previous) { path.needsRebuild = true }
                    }
                } else if prop.selector == kAudioStreamPropertyVirtualFormat || prop.selector == kAudioDevicePropertyStreams {
                    // Rebuilding is an audible handoff even for an app held at unity, so
                    // only a change to what the running IOProcs were built from earns one.
                    if path.streamsChanged(near: prop.object) { path.needsRebuild = true }
                } else { path.needsRebuild = true }
            }
            retryFailures(after: prop.object)
        }
        scheduleDiscovery()
    }

    /// A failed path holds no tap or IOProc to compare against, so retry the ones this
    /// notice can concern: those built against the device it came from, and all of them
    /// when it is the default output, whose format every tap follows. A notice on a live
    /// path's own tap or private device concerns only that path, which has no failure.
    private func retryFailures(after object: AudioObjectID) {
        guard !failures.isEmpty else { return }
        let device = streamOwners[object] ?? object
        if snapshot.defaultUID.flatMap({ deviceIDs[$0] }) == device { failures.removeAll(); return }
        failures = failures.filter { $0.value.0.deviceObject != device }
    }

    private func discover() {
        guard sink != nil, !sleeping else { return }
        let devices = Property(systemObject, kAudioHardwarePropertyDevices).ids()
        let processes = Property(systemObject, kAudioHardwarePropertyProcessObjectList).ids()
        let defaultID = Property(systemObject, kAudioHardwarePropertyDefaultOutputDevice).value(UInt32.self)
        var subscriptions = roots
        var available: [OutputDevice] = []
        deviceIDs.removeAll(keepingCapacity: true)
        rates.removeAll(keepingCapacity: true)
        streamOwners.removeAll(keepingCapacity: true)
        volumeProperty = nil
        muteProperty = nil
        masterVolume = nil
        masterMute = nil
        snapshot.defaultUID = nil
        snapshot.volume = 0
        snapshot.muted = false
        snapshot.writable = false
        for object in devices {
            guard let uid = Property(object, kAudioDevicePropertyDeviceUID).string(), !uid.hasPrefix(privateDevicePrefix) else { continue }
            subscriptions.insert(Property(object, kAudioDevicePropertyStreams, outputScope))
            let streams = Property(object, kAudioDevicePropertyStreams, outputScope).ids()
            guard !streams.isEmpty else { continue }
            subscriptions.insert(Property(object, kAudioDevicePropertyNominalSampleRate))
            subscriptions.insert(Property(object, kAudioDevicePropertyDeviceIsAlive))
            subscriptions.insert(Property(object, kAudioDevicePropertyDataSource, outputScope))
            guard Property(object, kAudioDevicePropertyDeviceIsAlive).value(UInt32.self) != 0 else { continue }
            for stream in streams {
                subscriptions.insert(Property(stream, kAudioStreamPropertyVirtualFormat))
                streamOwners[stream] = object
            }
            deviceIDs[uid] = object
            rates[object] = Property(object, kAudioDevicePropertyNominalSampleRate).value()
            available.append(OutputDevice(id: uid, name: Property(object, kAudioObjectPropertyName).string() ?? uid,
                                          kind: Discovery.kind(object, streams: streams)))
            if object == defaultID {
                snapshot.defaultUID = uid
                let volumes = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar]
                    .map { Property(object, $0, outputScope) }
                volumeProperty = volumes.first(where: \.writable)
                let mute = Property(object, kAudioDevicePropertyMute, outputScope)
                muteProperty = mute.writable ? mute : nil
                subscriptions.formUnion(volumes + [mute])
                // Some HAL drivers notify just the underlying channel controls.
                for ch in Property(object, kAudioDevicePropertyPreferredChannelsForStereo, outputScope).ids() {
                    subscriptions.insert(Property(object, kAudioDevicePropertyVolumeScalar, outputScope, ch))
                }
                masterVolume = volumeProperty ?? volumes[0]
                masterMute = mute
                readMaster()
                snapshot.writable = volumeProperty != nil
            }
        }
        snapshot.devices = available

        for object in processes {
            subscriptions.insert(Property(object, kAudioProcessPropertyIsRunningOutput))
            subscriptions.insert(Property(object, kAudioProcessPropertyDevices, outputScope))
        }
        subscribe(subscriptions)
        identities = identities.filter { processes.contains($0.key) }
        var discovered: [(AppIdentity, ProcessMember)] = [], idle: [(AppIdentity, ProcessMember)] = []
        // Identifying a process reads its bundle, once. Idle ones matter only to standby.
        let anyAdjusted = settings.values.contains { $0 != MixSetting() }
        self.processes.removeAll(keepingCapacity: true)
        for object in processes {
            guard let pid = Property(object, kAudioProcessPropertyPID).value(pid_t.self), pid > 1, pid != getpid() else { continue }
            let playing = Property(object, kAudioProcessPropertyIsRunningOutput).value(UInt32.self) == 1
            let listed = playing || !Property(object, kAudioProcessPropertyDevices, outputScope).ids().isEmpty
            guard listed || anyAdjusted else { continue }
            if identities[object]?.0 != pid {
                identities[object] = (pid, Discovery.identity(pid: pid, bundleID: Property(object, kAudioProcessPropertyBundleID).string()))
            }
            guard let app = identities[object]?.1 else { continue }
            self.processes[app.id, default: []].append(object)
            let member = ProcessMember(object: object, pid: pid, playing: playing)
            if listed { discovered.append((app, member)) } else { idle.append((app, member)) }
        }
        snapshot.groups = SourceGroup.group(discovered, previous: snapshot.groups)
        let listed = Set(snapshot.groups.map(\.app.id))
        stopped = SourceGroup.group(idle.filter { !listed.contains($0.0.id) && settings[$0.0.id] != nil }, previous: stopped)
        reconcile()
    }

    private func reconcile() {
        guard sink != nil, !sleeping else { return }
        let available = Set(deviceIDs.keys)
        stopped = stopped.filter { settings[$0.app.id] != nil }
        let groups = snapshot.groups + stopped
        let live = Set(groups.map(\.app.id))
        for (id, path) in paths where !live.contains(id) { path.close(); paths.removeValue(forKey: id) }
        snapshot.controls = snapshot.controls.filter { live.contains($0.key) }
        failures = failures.filter { live.contains($0.key) }
        snapshot.issues.removeAll(keepingCapacity: true)
        for group in groups {
            let id = group.app.id
            let setting = settings[id] ?? MixSetting()
            let controls = snapshot.controls[id] ?? Controls(gain: setting.gain)
            snapshot.controls[id] = controls
            controls.pointer.pointee.meter.store(metering && group.playing, ordering: .relaxed)
            let intent = PathIntent.select(setting, playing: group.playing, held: holdsThroughPause(id, playing: group.playing),
                                           metering: metering, permission: snapshot.permission, available: available, defaultDevice: snapshot.defaultUID)
            var device: UInt32?
            if case .replay(let uid) = intent { device = deviceIDs[uid] }
            let members = SourceGroup.tapped(playing: group.members.filter(\.playing).map(\.object), standby: intent == .standby,
                                             current: paths[id]?.key.members ?? [], all: processes[id] ?? [])
            let key = PathKey(intent: intent, members: members, deviceObject: device, rate: device.flatMap { rates[$0] })
            // A disconnected remembered output falls back to the system default while keeping
            // the saved choice (`AudioMixer.setOutputDevice`); the UI reflects that from
            // `outputDeviceID` vs `outputDevices` without locking out volume/mute/routing.
            if setting != MixSetting(), snapshot.permission != .granted { snapshot.issues[id] = "Allow System Audio Recording" }
            if setting != MixSetting(), available.isEmpty { snapshot.issues[id] = "No audio output available" }
            if let failure = failures[id], failure.0 != key { failures.removeValue(forKey: id) }
            if let failure = failures[id] { snapshot.issues[id] = failure.1; continue }
            do { try updatePath(id, group, key, controls) }
            catch {
                paths.removeValue(forKey: id)?.close()
                failures[id] = (key, error.localizedDescription)
                snapshot.issues[id] = error.localizedDescription
            }
        }
        var properties: Set<Property> = []
        for path in paths.values {
            properties.insert(Property(path.tap, kAudioTapPropertyFormat))
            if path.aggregate != 0 {
                properties.insert(Property(path.aggregate, kAudioDevicePropertyNominalSampleRate))
                properties.insert(Property(path.aggregate, kAudioDevicePropertyStreams, inputScope))
                for stream in path.captureStreams { properties.insert(Property(stream, kAudioStreamPropertyVirtualFormat)) }
            }
            for object in [path.aggregate, path.key.deviceObject].compactMap({ $0 }) where object != 0 {
                properties.insert(Property(object, kAudioDevicePropertyIOStoppedAbnormally))
                properties.insert(Property(object, kAudioDevicePropertyBufferFrameSize))
            }
        }
        pathListeners.replace(with: properties) { [weak self] in self?.changed($0) }
        publish()
    }

    /// Standby at once for a path that is not replaying: nothing would be lost by it.
    private func holdsThroughPause(_ id: String, playing: Bool) -> Bool {
        guard let path = paths[id], let state = path.state else { return false }
        let working = path.replaying && !path.needsRebuild && !state.pointee.captureStarved.load(ordering: .acquiring)
        let (held, recheck) = path.pauseHold.update(playing: playing, replaying: working, now: .now())
        if let recheck {
            // One shot per pause. It finds nothing to do if the app has played since.
            queue.asyncAfter(deadline: recheck) { [weak self] in
                guard let self, self.paths[id]?.pauseHold.deadline.map({ $0 <= .now() }) == true else { return }
                self.reconcile()
            }
        }
        return held
    }

    private func updatePath(_ id: String, _ group: SourceGroup, _ key: PathKey, _ controls: Controls) throws {
        var reusable: TapPath?
        if let path = paths[id] {
            if !path.needsRebuild, path.key.intent == key.intent, path.key.deviceObject == key.deviceObject,
               path.key.rate == key.rate, path.key.members != key.members {
                try path.updateMembers(to: key)
            }
            if path.key == key, !path.needsRebuild {
                try path.prepare()
                guard let state = path.state else { return }
                if state.pointee.invalidLayout.load(ordering: .acquiring) { throw HardwareError(operation: "Audio stream layout changed") }
                if state.pointee.captureStarved.exchange(false, ordering: .acquiring) {
                    try path.restartPassive()
                    return
                }
                if case .replay = key.intent { try path.resumeReplay() }
                return
            }
            // Back at 100% while the app is audible. No switch back to its own playback is
            // free of a gap or an overlap: HAL decides when it returns, to within a device
            // cycle. Replay at unity gain is the same audio, so hold it until the app goes
            // quiet or stops, and release it where there is nothing to hear. A path routed
            // to another output is not held: 100% there means leaving that output.
            if let state = path.state, path.replaying, !path.needsRebuild, group.playing, snapshot.permission == .granted,
               snapshot.defaultUID.map({ path.key.intent == .replay($0) }) == true,
               !state.pointee.invalidLayout.load(ordering: .acquiring), !state.pointee.captureStarved.load(ordering: .acquiring),
               path.key.deviceObject.map(deviceIDs.values.contains) == true,
               key.intent == .direct || key.intent == .monitor,
               !state.pointee.quiet.load(ordering: .acquiring) {
                return
            }
            // Both ways in place: rebuilding would unmute the tap in between.
            if key.intent == .standby { try path.enterStandby(key); return }
            if path.key.intent == .standby, case .replay = key.intent {
                try path.leaveStandby(key)
                if path.state == nil { queue.async { [weak self] in self?.reconcile() } }
                return
            }
            paths.removeValue(forKey: id)
            if path.key.members == key.members && key.intent != .direct { reusable = path }
            else { path.close() }
        }
        guard key.intent != .direct else { return }
        if mailbox == nil {
            mailbox = try RenderMailbox(queue: queue) { [weak self] in
                guard let self else { return }
                self.snapshot.permission = CaptureAccess.current
                self.reconcile()
            }
        }
        let path = try TapPath(key: key, group: group, controls: controls, port: mailbox!.port,
                               kernelCache: kernelCache, reusing: reusable)
        paths[id] = path
        try path.prepare()
        if path.state == nil, key.intent != .standby {
            // After the listener has been installed at the end of reconcile, perform one
            // read to close the subscribe/read race. Subsequent work is event-driven.
            queue.async { [weak self] in self?.reconcile() }
        }
    }

    func appliedOutput(for id: String) -> String? {
        queue.sync {
            guard let path = paths[id], path.replaying, case .replay(let uid) = path.key.intent else { return nil }
            return uid
        }
    }

    func statistics(for id: String) -> ReplayStatistics? {
        queue.sync { paths[id]?.bridge?.pointee.statistics() }
    }

    func latency(for id: String) -> Double? {
        queue.sync {
            guard let state = paths[id]?.state else { return nil }
            let ticks = state.pointee.latencyTicks.load(ordering: .relaxed)
            guard ticks != .min else { return nil }
            var timebase = mach_timebase_info_data_t()
            mach_timebase_info(&timebase)
            return Double(ticks) * Double(timebase.numer) / Double(timebase.denom) / 1_000_000
        }
    }
}
