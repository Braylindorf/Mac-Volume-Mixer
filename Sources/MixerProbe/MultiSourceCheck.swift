import CoreAudio
import Foundation
import MixerEngine

@MainActor
enum MultiSourceCheck {
    private static func levels(_ observer: OutputCapture) async throws -> SIMD2<Double> {
        let samples = try await ProbeChecks.window(observer, seconds: 0.1).samples
        var a = ToneDetector(hz: 500, rate: observer.rate), b = ToneDetector(hz: 1100, rate: observer.rate)
        for sample in samples {
            a.add(Double(sample))
            b.add(Double(sample))
        }
        return SIMD2(Double(a.finish(count: samples.count)), Double(b.finish(count: samples.count)))
    }

    // Process taps observe upstream signals even when a speaker is silent. In
    // digital-only runs also check the actual HAL tap that supplies replay.
    private static func exclusiveReader(for pids: [pid_t]) -> Bool {
        let members = Set(pids.compactMap(ProbeHAL.process))
        guard members.count == pids.count else { return false }
        let system = UInt32(kAudioObjectSystemObject)
        let readers = ProbeHAL.list(system, kAudioHardwarePropertyDevices).flatMap { device -> [String] in
            guard ProbeHAL.name(device, kAudioDevicePropertyDeviceUID)?.hasPrefix("local.VolumeMixer.aggregate.") == true,
                  ProbeHAL.list(device, kAudioDevicePropertyDeviceIsRunning).first == 1 else { return [] }
            var property = ProbeHAL.property(device, kAudioAggregateDevicePropertyTapList)
            var value: Unmanaged<CFArray>?, size = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return [] }
            return value?.takeRetainedValue() as? [String] ?? []
        }
        let taps = ProbeHAL.list(system, kAudioHardwarePropertyTapList)
        return taps.contains { tap in
            var property = ProbeHAL.property(tap, kAudioTapPropertyDescription)
            var value: Unmanaged<CATapDescription>?, size = UInt32(MemoryLayout.size(ofValue: value))
            guard AudioObjectGetPropertyData(tap, &property, 0, nil, &size, &value) == noErr,
                  let description = value?.takeRetainedValue() else { return false }
            return description.muteBehavior == .mutedWhenTapped && !description.isExclusive
                && readers.contains(description.uuid.uuidString) && Set(description.processes) == members
        }
    }

    static func run(_ mixer: CoreAudioMixer, acoustic: Bool) async throws {
        try await MixerProbe.authorize(mixer)
        guard let uid = mixer.defaultOutputDeviceID else { throw ProbeError("No default output") }
        if acoustic {
            try ProbeChecks.require(mixer.outputDevices.first { $0.id == uid }?.kind == .builtInSpeaker && !mixer.isMasterMuted,
                                    "Acoustic measurement requires audible built-in speakers")
        }
        let microphone = acoustic ? try AcousticReference() : nil
        let room = try await microphone?.read()
        let initialObjects = ProbeHAL.owned()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var children: [Process] = []
        defer {
            for child in children {
                if child.isRunning { child.terminate() }
                child.waitUntilExit()
            }
        }
        func launch(_ name: String, hz: Int) throws -> Process {
            let exe = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: exe.path) {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: exe)
            }
            let child = Process()
            child.executableURL = exe
            child.arguments = ["_tone", String(hz), "--device", uid]
            try child.run()
            children.append(child)
            return child
        }

        let a = try launch("ProbeA", hz: 500), b = try launch("ProbeB", hz: 1100)
        let pids = [a, b].map(\.processIdentifier)
        try await MixerProbe.until("two distinct playing sources") {
            pids.allSatisfy { pid in mixer.sources.contains { $0.processIDs == [pid] && $0.isPlaying } }
        }
        guard let id = mixer.sources.first(where: { $0.processIDs == [pids[0]] })?.id,
              let peer = mixer.sources.first(where: { $0.processIDs == [pids[1]] })?.id else { throw ProbeError("Lost fixture sources") }
        let inputs = try OutputCapture(deviceUID: uid, pids: pids), replay = try OutputCapture(deviceUID: uid, pid: getpid())
        defer { inputs.close(); replay.close() }
        let dry = try await levels(inputs)
        try ProbeChecks.require(abs(dry.x - 0.002) < 0.0001 && abs(dry.y - 0.002) < 0.0001, "Missing fixture tone")
        let acousticDry = try await microphone?.read()
        if let room, let acousticDry {
            print(String(format: "acoustic peaks, room %.6f/%.6f, dry %.6f/%.6f", room.x, room.y, acousticDry.x, acousticDry.y))
            try ProbeChecks.require(acousticDry.x > max(4 * room.x, 0.00001) && acousticDry.y > max(4 * room.y, 0.00001),
                                    "Fixture tones too close to room noise for acoustic measurement")
        }

        var failures: [String] = []
        func check(_ ok: Bool, _ message: String) { if !ok { failures.append(message) } }
        var peerSpeakerLevels: [Double] = []
        func checkSpeaker(_ expectedA: Double) async throws {
            guard let microphone, let acousticDry else { return }
            let observed = try await microphone.read() / acousticDry
            print(String(format: "speaker A %.3f  B %.3f (relative to unity)", observed.x, observed.y))
            // Refer A to B as well as checking B. Microphone input gain and room noise
            // can shift the two absolute levels together between windows.
            peerSpeakerLevels.append(observed.y)
            check(abs(observed.x / observed.y - expectedA) < 0.15, "Adjusted speaker level missed its target")
        }
        func checkReplay(_ expectedA: Double, _ expectedB: Double) async throws {
            let observed = try await levels(replay) / dry
            print(String(format: "replay  A %.3f  B %.3f (relative to unity)", observed.x, observed.y))
            check(abs(observed.x - expectedA) < 0.035 && abs(observed.y - expectedB) < 0.035, "Replay gain or source isolation failed")
        }

        mixer.isMeteringActive = true
        try await MixerProbe.until("both meters") { mixer.level(for: id).peak > 0 && mixer.level(for: peer).peak > 0 }
        var worstSetter = 0.0
        func set(_ value: Float, for source: String) {
            let start = ProcessInfo.processInfo.systemUptime
            mixer.setVolume(value, for: source)
            worstSetter = max(worstSetter, (ProcessInfo.processInfo.systemUptime - start) * 1000)
            check(mixer.sources.first { $0.id == source }?.volume == value, "Setter lost a drag value")
        }
        let start = ProcessInfo.processInfo.systemUptime
        set(0.5, for: id)
        var issues = Set<String>()
        try await MixerProbe.until("first attenuated block") {
            if let issue = mixer.sources.first(where: { $0.id == id })?.issue { issues.insert(issue) }
            return (0.00060...0.00066).contains(mixer.level(for: id).peak)
        }
        print(String(format: "first attenuated meter block observed by %.1f ms", 1000 * (ProcessInfo.processInfo.systemUptime - start)))
        check(issues.isEmpty, "Slider disabled during normal setup: \(issues)")
        check(exclusiveReader(for: [pids[0]]), "Replay tap does not suppress the adjusted source while read")
        try await Task.sleep(for: .milliseconds(30))
        try await checkReplay(0.31623, 0)
        try await checkSpeaker(0.31623)

        guard let stats = mixer.replayStatistics(for: id) else { throw ProbeError("Missing running replay path") }
        let cycleMs = 1000 * Double(stats.outputBlock) / stats.outputRate
        let previous = mixer.level(for: id).peak
        let edit = ProcessInfo.processInfo.systemUptime
        set(0.25, for: id)
        // A block peak may still include the first near-unity sample of its ramp.
        // Time the first clearly lower completed block separately from HAL startup.
        while mixer.level(for: id).peak >= previous * 0.95 {
            try ProbeChecks.require(ProcessInfo.processInfo.systemUptime - edit < 0.5, "Running path ignored gain edit")
            try await Task.sleep(for: .milliseconds(1))
        }
        let response = 1000 * (ProcessInfo.processInfo.systemUptime - edit)
        print(String(format: "running path lower block peak by %.2f ms, device cycle %.2f ms", response, cycleMs))
        check(response < 2 * cycleMs + 5, "Gain change missed consecutive rendering cycles")

        // A forceful drag: end to end and back in a few large moves, through and onto 100%.
        // The slider is disabled whenever a source reports an issue or drops out of the
        // list, so neither may happen however fast the values arrive.
        var thrown = Set<String>()
        for round in 0..<30 {
            for value in [Float(0), 0.6, 1, 1.4, 2, 1.3, 1, 0.5] {
                set(value, for: id)
                try await Task.sleep(for: .milliseconds(round % 3 == 0 ? 1 : 8))
                guard let source = mixer.sources.first(where: { $0.id == id }) else { thrown.insert("source left the list"); continue }
                if let issue = source.issue { thrown.insert(issue) }
            }
        }
        check(thrown.isEmpty, "Fast sweep disabled the slider: \(thrown)")
        set(0.5, for: id)
        for step in (0..<25).reversed() {
            set(Float(step) / 50, for: id)
            try await Task.sleep(for: .milliseconds(4))
        }
        try await Task.sleep(for: .milliseconds(30))
        try await checkReplay(0, 0)
        try await checkSpeaker(0)
        // A tap on the two source processes sees the pre-mute signals. B still
        // contributes directly to the destination while the mixer replays silence.
        let peerLevel = try await levels(inputs).y / dry.y
        check(abs(peerLevel - 1) < 0.035, "Unity peer lost its signal")

        let helper = try launch("ProbeA", hz: 500)
        try await MixerProbe.until("second audio process in adjusted app") {
            mixer.sources.first { $0.id == id }?.processIDs == [pids[0], helper.processIdentifier].sorted()
        }
        check(exclusiveReader(for: [pids[0], helper.processIdentifier]), "Replay tap missed an app process")
        try await checkSpeaker(0)
        a.terminate()
        a.waitUntilExit()
        try await MixerProbe.until("surviving audio process") { mixer.sources.first { $0.id == id }?.processIDs == [helper.processIdentifier] }
        set(0.8, for: id)
        set(0.6, for: peer)
        try await MixerProbe.until("two replay paths") { mixer.appliedOutputUID(for: id) == uid && mixer.appliedOutputUID(for: peer) == uid }
        try await Task.sleep(for: .milliseconds(50))
        try await checkReplay(0.6903, 0.4281)

        set(1, for: peer)
        set(1, for: id)
        // Back at 100% with both apps playing: each stays in replay at unity, so nothing
        // is heard to change and the meters keep reading.
        try await Task.sleep(for: .milliseconds(400))
        check(mixer.appliedOutputUID(for: id) == uid && mixer.appliedOutputUID(for: peer) == uid, "Replay was not held at unity")
        try await checkReplay(1, 1)
        try await checkSpeaker(1)
        let unityMeters = [id, peer].map { mixer.level(for: $0).peak }
        print("meters after returning to unity \(unityMeters)")
        check(unityMeters.allSatisfy { (0.0019...0.0021).contains($0) }, "Meter went silent after returning to unity: \(unityMeters)")
        // A quiet moment releases both. The meters then read each app's own playback.
        for child in [helper, b] { kill(child.processIdentifier, SIGUSR1) }
        try await MixerProbe.until("release in a quiet moment") { mixer.appliedOutputUID(for: id) == nil && mixer.appliedOutputUID(for: peer) == nil }
        for child in [helper, b] { kill(child.processIdentifier, SIGUSR2) }
        try await Task.sleep(for: .milliseconds(400))
        let releasedMeters = [id, peer].map { mixer.level(for: $0).peak }
        check(releasedMeters.allSatisfy { (0.0019...0.0021).contains($0) }, "Meter went silent after release: \(releasedMeters)")
        mixer.isMeteringActive = false
        inputs.close()
        try await checkReplay(0, 0)
        try await checkSpeaker(1)
        // Bracket B with both directly played unity references: the built-in mic's
        // gain can drift over the run. The device tap independently checks B above.
        if let restored = peerSpeakerLevels.last {
            let reference = (0.85 * min(1, restored))...(1.15 * max(1, restored))
            check(restored > 0.5 && peerSpeakerLevels.dropLast().allSatisfy(reference.contains),
                  "Unity peer left its calibrated speaker range")
        }
        replay.close()
        try await MixerProbe.until("fixture HAL teardown") { ProbeHAL.owned() == initialObjects }
        check(worstSetter < 8, "Main-actor setter exceeded one 120 Hz frame")
        print(String(format: "worst main-actor slider setter %.3f ms", worstSetter))
        try ProbeChecks.require(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS two simultaneous sources, drag to zero, grouped process replacement, independent replay, unity hold and quiet release")
    }
}
