import CoreAudio
import Foundation

struct PathKey: Equatable {
    var intent: PathIntent
    var members: [UInt32]
    var deviceObject: UInt32?
    var rate: Double?
}

/// One side of a device as prepare() read it to build the running IOProcs: its streams,
/// their virtual formats and the IOProc buffer layout they make.
struct StreamDescription: Equatable {
    var streams: [AudioStreamID]
    var formats: [AudioStreamBasicDescription]
    var buffers: [Int]

    static func read(_ object: AudioObjectID, scope: AudioObjectPropertyScope) throws -> Self {
        let streams = Property(object, kAudioDevicePropertyStreams, scope).ids()
        let formats = try streams.map { stream in
            guard let format = Property(stream, kAudioStreamPropertyVirtualFormat).value(AudioStreamBasicDescription.self) else {
                throw HardwareError(operation: "Audio format unavailable")
            }
            return format
        }
        return Self(streams: streams, formats: formats,
                    buffers: try Property(object, kAudioDevicePropertyStreamConfiguration, scope).channelCounts())
    }

    /// HAL repeats stream and format notices when nothing moved: another client opening the
    /// device, or a stream announced again. A path is rebuilt only when what it was built
    /// from differs, or can no longer be read. Nothing built means nothing running.
    static func needsRebuild(built: Self?, now: Self?) -> Bool {
        guard let built else { return false }
        return now != built
    }

    static func == (a: Self, b: Self) -> Bool {
        a.streams == b.streams && a.buffers == b.buffers && a.formats.count == b.formats.count
            && zip(a.formats, b.formats).allSatisfy { x, y in
                x.mSampleRate == y.mSampleRate && x.mFormatID == y.mFormatID && x.mFormatFlags == y.mFormatFlags
                    && x.mBytesPerPacket == y.mBytesPerPacket && x.mFramesPerPacket == y.mFramesPerPacket
                    && x.mBytesPerFrame == y.mBytesPerFrame && x.mChannelsPerFrame == y.mChannelsPerFrame
                    && x.mBitsPerChannel == y.mBitsPerChannel
            }
    }
}

final class TapPath {
    private(set) var key: PathKey
    let controls: Controls
    private let description: CATapDescription
    private let port: mach_port_t
    private let kernelCache: SincKernelCache
    var needsRebuild = false
    /// What the running IOProcs were built from. Cleared whenever they stop.
    private(set) var captureLayout: StreamDescription?
    private(set) var outputLayout: StreamDescription?
    var captureStreams: [AudioStreamID] { captureLayout?.streams ?? [] }
    var outputStreams: [AudioStreamID] { outputLayout?.streams ?? [] }
    private(set) var activeTapFormat: AudioStreamBasicDescription?
    private(set) var tap: AudioObjectID = 0
    private(set) var aggregate: AudioObjectID = 0
    private var aggregateUID = privateDevicePrefix + UUID().uuidString
    private var normalBufferSize: UInt32?
    private var io: AudioDeviceIOProcID?
    private(set) var state: UnsafeMutablePointer<RenderState>?
    private var outputIO: AudioDeviceIOProcID?
    private(set) var bridge: UnsafeMutablePointer<ReplayBridge>?
    /// True while the tap silences the app's own playback and replay is what is heard.
    /// False on a replay path means passive: reading an unmuted tap after a stalled
    /// capture, with the app playing on its own.
    private(set) var replaying = false
    var pauseHold = PauseHold()

    init(key: PathKey, group: SourceGroup, controls: Controls, port: mach_port_t,
         kernelCache: SincKernelCache, reusing old: TapPath? = nil) throws {
        self.key = key
        self.controls = controls
        self.port = port
        self.kernelCache = kernelCache
        let behavior: CATapMuteBehavior = switch key.intent {
        case .standby: .muted
        case .replay: .mutedWhenTapped
        case .monitor, .direct: .unmuted
        }
        if let old {
            // This returns the app to its own playback before stopping either IOProc.
            old.stopIO()
            if old.needsRebuild {
                // Release the stale device before another one reads the same tap.
                old.destroyAggregate()
            } else {
                aggregate = old.aggregate
                old.aggregate = 0
                aggregateUID = old.aggregateUID
                normalBufferSize = old.normalBufferSize
            }
            description = old.description
            tap = old.tap
            old.tap = 0
            try setMuteBehavior(behavior)
        } else {
            description = CATapDescription(stereoMixdownOfProcesses: key.members)
            description.name = "Volume Mixer • " + group.app.name
            description.isPrivate = true
            description.muteBehavior = behavior
            try checked(AudioHardwareCreateProcessTap(description, &tap), "Create process tap")
        }
    }

    static func preferredCaptureBlock(captureRate: Double, outputRate: Double, outputBlock: Int,
                                      halfFilter: Int, range: AudioValueRange) -> UInt32? {
        let lower = range.mMinimum.rounded(.up)
        let upper = min(range.mMaximum.rounded(.down), 65536)
        guard range.mMaximum.isFinite, lower >= 1, lower <= upper else { return nil }

        // Aim for four producer wakes per output cycle. At fast output cadences
        // retain the existing 48 kHz capture period, scaled to the capture rate.
        // Limit extra batching to 3 ms per wake and budget for both capture quanta
        // and the filter lookahead in the bridge's target depth.
        let outputSeconds = Double(outputBlock) / outputRate
        let remaining = 0.026 - outputSeconds - Double(halfFilter) / captureRate
        let period = max(64.0 / 48000, min(outputSeconds / 4, 0.003, remaining / 2))
        let frames = (period * captureRate / 32).rounded(.down) * 32
        return UInt32(max(lower, min(upper, max(64, frames))))
    }

    func prepare() throws {
        guard state == nil, key.intent != .standby else { return }
        let format = Property(tap, kAudioTapPropertyFormat).value(AudioStreamBasicDescription.self)
        // During a route change HAL can publish a new tap before its format. Keep the
        // original audio dry and let the tap-format listener finish setup.
        guard let tapFormat = format, tapFormat.mChannelsPerFrame > 0 else { return }
        activeTapFormat = tapFormat
        if aggregate == 0 {
            guard let uid = Property(tap, kAudioTapPropertyUID).string() else { throw HardwareError(operation: "Tap has no UID") }
            let composition: [String: Any] = [
                kAudioAggregateDeviceNameKey: description.name,
                kAudioAggregateDeviceUIDKey: aggregateUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: false,
                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: uid, kAudioSubTapDriftCompensationKey: true,
                                                   kAudioSubTapDriftCompensationQualityKey: kAudioAggregateDriftCompensationMaxQuality]]
            ]
            try checked(AudioHardwareCreateAggregateDevice(composition as CFDictionary, &aggregate), "Create private capture device")
            normalBufferSize = Property(aggregate, kAudioDevicePropertyBufferFrameSize).value()
        }
        let size = Property(aggregate, kAudioDevicePropertyBufferFrameSize)
        if key.deviceObject == nil, let normalBufferSize, size.value(UInt32.self) != normalBufferSize {
            size.set(normalBufferSize)
        }
        func layout(_ object: UInt32, scope: UInt32, rate: Double) throws -> StreamLayout {
            let described = try StreamDescription.read(object, scope: scope)
            if object == aggregate && scope == inputScope { captureLayout = described } else { outputLayout = described }
            guard (8000...768000).contains(rate), described.formats.allSatisfy({ abs($0.mSampleRate - rate) < 1 }) else {
                throw HardwareError(operation: "Audio format is changing")
            }
            return try StreamLayout(formats: described.formats, buffers: described.buffers)
        }
        let captureRate = Property(aggregate, kAudioDevicePropertyNominalSampleRate).value(Double.self) ?? 0
        let inputs = try layout(aggregate, scope: inputScope, rate: captureRate)
        guard inputs.channels.reduce(0, +) == tapFormat.mChannelsPerFrame, let il = inputs.channel(0) else {
            throw HardwareError(operation: "Unsupported tap channel layout")
        }
        let ir = inputs.channel(1) ?? il
        let storage = UnsafeMutablePointer<RenderState>.allocate(capacity: 1)
        guard let device = key.deviceObject else {
            storage.initialize(to: RenderState(parameters: controls.pointer, inputL: il, inputR: ir, outputL: nil, outputR: nil,
                                               wakePort: port, rampFrames: Int(captureRate * 0.005)))
            state = storage
            try checked(AudioDeviceCreateIOProcID(aggregate, mixerIOProc, storage, &io), "Register meter")
            try checked(AudioDeviceStart(aggregate, io), "Start meter")
            return
        }
        // Only the private device takes input. Using the destination directly also handles
        // a user-selected aggregate: HAL retains its own ordering, clocks and stream map.
        defer { if state == nil { storage.deallocate() } }
        let rate = key.rate ?? 0
        let outputs = try layout(device, scope: outputScope, rate: rate)
        let preferred = Property(device, kAudioDevicePropertyPreferredChannelsForStereo, outputScope).ids()
        guard let ol = preferred.first.flatMap({ outputs.channel(Int($0) - 1) }) ?? outputs.channel(0) else {
            throw HardwareError(operation: "Output has no playable channels")
        }
        let or = preferred.dropFirst().first.flatMap { outputs.channel(Int($0) - 1) } ?? outputs.channel(1) ?? ol
        let outputBlock = Int(Property(device, kAudioDevicePropertyBufferFrameSize).value(UInt32.self) ?? 0)
        let maximum = max(outputBlock, Int(Property(device, kAudioDevicePropertyUsesVariableBufferFrameSizes).value(UInt32.self) ?? 0))
        guard outputBlock > 0, maximum <= 65536 else {
            throw HardwareError(operation: "Unsupported audio buffer size")
        }
        let table = kernelCache.table(ratio: captureRate / rate)
        if size.writable {
            let range = Property(aggregate, kAudioDevicePropertyBufferFrameSizeRange).value(AudioValueRange.self)
            let requested = range.flatMap {
                Self.preferredCaptureBlock(captureRate: captureRate, outputRate: rate, outputBlock: maximum,
                                           halfFilter: table.kernel.half, range: $0)
            } ?? normalBufferSize
            if let requested, size.value(UInt32.self) != requested { size.set(requested) }
        }
        // The private aggregate may reject or round the request. Size the bridge
        // from the actual capture quantum even if the requested size was supported.
        let captureBlock = Int(size.value(UInt32.self) ?? 0)
        guard (1...65536).contains(captureBlock) else {
            throw HardwareError(operation: "Unsupported audio buffer size")
        }
        storage.initialize(to: RenderState(parameters: controls.pointer, inputL: Channel(buffer: 0, offset: 0),
                                           inputR: Channel(buffer: 0, offset: 1), outputL: ol, outputR: or,
                                           wakePort: port, rampFrames: Int(rate * 0.005)))
        state = storage
        let b = UnsafeMutablePointer<ReplayBridge>.allocate(capacity: 1)
        b.initialize(to: ReplayBridge(state: storage, inputL: il, inputR: ir, inputRate: captureRate, outputRate: rate,
                                      captureBlock: captureBlock, outputBlock: outputBlock, maxOutputFrames: maximum,
                                      captureDomain: Property(aggregate, kAudioDevicePropertyClockDomain).value() ?? 0,
                                      outputDomain: Property(device, kAudioDevicePropertyClockDomain).value() ?? 0,
                                      kernelTable: table))
        bridge = b
        try checked(AudioDeviceCreateIOProcID(aggregate, captureIOProc, b, &io), "Register tap reader")
        try checked(AudioDeviceCreateIOProcID(device, playbackIOProc, b, &outputIO), "Register destination output")
        let physicalInputs = Property(device, kAudioDevicePropertyStreams, inputScope).ids().count
        if physicalInputs > 0, let outputIO { try Self.disableInputs(device, outputIO, physicalInputs) }
        guard CaptureAccess.current == .granted else { throw HardwareError(operation: "Allow System Audio Recording") }
        // Entering replay: HAL silences the app the moment this muting reader starts, and
        // replay follows once the bridge has filled. That is one short pause with nothing
        // repeated or doubled. Muting a tap that is already being read instead stalls its
        // capture for about 15 ms, which leaves a hole after replay has begun.
        // Out of standby the tap already silences the app, and stays `muted`: the same
        // sound as mutedWhenTapped while it is read, without a change that could stall it.
        let isolates = description.muteBehavior != .unmuted
        if isolates { storage.pointee.mode.store(1, ordering: .releasing) }
        try checked(AudioDeviceStart(device, outputIO), "Start destination output")
        try checked(AudioDeviceStart(aggregate, io), "Start tap reader")
        replaying = isolates
    }

    /// The app stopped. Silence it at the tap first, then stop both IOProcs, so that it is
    /// never heard unadjusted however soon it plays again. The private device is kept: idle
    /// it costs nothing, and having it shortens the way back.
    func enterStandby(_ key: PathKey) throws {
        try setMuteBehavior(.muted)
        endIO() // needs the old key's device, and leaves nothing reading the tap being edited
        dropStaleAggregate()
        pauseHold = PauseHold()
        if self.key.members != key.members { try updateMembers(to: key) }
        self.key = key
    }

    /// The app plays again. The tap keeps it silent until replay has filled, so its first
    /// moments are lost rather than heard at the wrong level or on the wrong output.
    func leaveStandby(_ key: PathKey) throws {
        if self.key.members != key.members { try updateMembers(to: key) }
        dropStaleAggregate()
        self.key = key
        try prepare()
        // Without a tap format there is nothing to replay yet, and no telling for how long.
        // Let the app play on its own until the format listener finishes setup.
        if state == nil { try setMuteBehavior(.mutedWhenTapped) }
    }

    /// Take over from the app's own playback again once a stalled capture is flowing.
    func resumeReplay() throws {
        guard let state, !replaying, state.pointee.flowing.load(ordering: .acquiring) else { return }
        stopIO()
        try setMuteBehavior(.mutedWhenTapped)
        try prepare()
    }

    /// True when a stream-list or virtual-format notice on `object` changed a side this
    /// path's running IOProcs were built from.
    func streamsChanged(near object: AudioObjectID) -> Bool {
        var changed = false
        if let built = captureLayout, object == aggregate || built.streams.contains(object) {
            changed = StreamDescription.needsRebuild(built: built, now: try? StreamDescription.read(aggregate, scope: inputScope))
        }
        if !changed, let built = outputLayout, let device = key.deviceObject, object == device || built.streams.contains(object) {
            changed = StreamDescription.needsRebuild(built: built, now: try? StreamDescription.read(device, scope: outputScope))
        }
        return changed
    }

    private static func disableInputs(_ device: UInt32, _ io: AudioDeviceIOProcID, _ count: Int) throws {
        let offset = MemoryLayout<AudioHardwareIOProcStreamUsage>.offset(of: \.mStreamIsOn)!
        let bytes = offset + count * MemoryLayout<UInt32>.stride
        let storage = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<AudioHardwareIOProcStreamUsage>.alignment)
        defer { storage.deallocate() }
        storage.storeBytes(of: unsafeBitCast(io, to: UnsafeMutableRawPointer.self), as: UnsafeMutableRawPointer.self)
        storage.storeBytes(of: UInt32(count), toByteOffset: MemoryLayout<UnsafeMutableRawPointer>.size, as: UInt32.self)
        for i in 0..<count { storage.storeBytes(of: UInt32(0), toByteOffset: offset + i * 4, as: UInt32.self) }
        var address = Property(device, kAudioDevicePropertyIOProcStreamUsage, inputScope).address
        try checked(AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(bytes), storage), "Disable destination input streams")
    }

    func updateMembers(to key: PathKey) throws {
        // Discovery owns identity and relaunches. Apply exactly the current HAL objects
        // to both capture and mute in one edit, including when a browser changes helpers.
        description.processes = key.members
        try checked(Property(tap, kAudioTapPropertyDescription).set(Unmanaged.passUnretained(description)), "Update app audio processes")
        self.key = key
    }

    // HAL applies an unmute to a tap that is being read within a few milliseconds.
    private func setMuteBehavior(_ behavior: CATapMuteBehavior) throws {
        guard tap != 0, description.muteBehavior != behavior else { return }
        let previous = description.muteBehavior
        description.muteBehavior = behavior
        do {
            try checked(Property(tap, kAudioTapPropertyDescription).set(Unmanaged.passUnretained(description)), "Set playback behavior")
        } catch {
            description.muteBehavior = previous
            throw error
        }
    }

    /// Capture stalled. Start both IOProcs afresh on an unmuted tap; the app plays on
    /// its own until capture flows again.
    func restartPassive() throws {
        stopIO()
        try prepare()
    }

    func invalidateAfterServiceRestart() {
        // AudioObjectIDs are not persistent. The old server has stopped all IO before its
        // restart notification. Never destroy a recycled numeric ID in the new server.
        if Property(aggregate, kAudioDevicePropertyDeviceUID).string() != aggregateUID {
            aggregate = 0
            io = nil
            outputIO = nil
        }
        if Property(tap, kAudioTapPropertyUID).string() != description.uuid.uuidString { tap = 0 }
    }

    private func stopIO() {
        // Unmute the app while replay is still running, so stopping leaves no gap. If
        // that fails, HAL unmutes it when the reader below stops or close() ends the tap.
        try? setMuteBehavior(.unmuted)
        endIO()
    }

    private func endIO() {
        // Join any in-flight replay callback before its reader.
        if let outputIO, let device = key.deviceObject {
            AudioDeviceStop(device, outputIO)
            AudioDeviceDestroyIOProcID(device, outputIO)
            self.outputIO = nil
        }
        if let io {
            AudioDeviceStop(aggregate, io)
            AudioDeviceDestroyIOProcID(aggregate, io)
            self.io = nil
        }
        replaying = false
        captureLayout = nil
        outputLayout = nil
        if let bridge { bridge.deinitialize(count: 1); bridge.deallocate(); self.bridge = nil }
        if let state { state.deinitialize(count: 1); state.deallocate(); self.state = nil }
        controls.pointer.pointee.peaks.store(0, ordering: .relaxed)
    }
    private func dropStaleAggregate() {
        if needsRebuild { destroyAggregate(); needsRebuild = false }
    }
    private func destroyAggregate() {
        if aggregate != 0 { AudioHardwareDestroyAggregateDevice(aggregate); aggregate = 0 }
    }
    func close() {
        stopIO()
        destroyAggregate()
        if tap != 0 { AudioHardwareDestroyProcessTap(tap); tap = 0 }
    }
    deinit { close() }
}
