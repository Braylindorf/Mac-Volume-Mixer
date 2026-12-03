import CoreAudio
import Foundation
import MixerEngine

/// An adjusted app stops its IO, which also takes it off the source list. The mixer must let
/// go of the output but keep the app silenced, and take it over again when it plays.
///
/// What this cannot show: that the app is silent at the speakers between playing again and
/// replay. A tap still sees an app it has silenced, so only a microphone could tell.
@MainActor
enum PauseCheck {
    static func run(_ mixer: CoreAudioMixer) async throws {
        try await MixerProbe.authorize(mixer)
        guard let uid = mixer.defaultOutputDeviceID,
              let device = ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first(where: {
                  ProbeHAL.name($0, kAudioDevicePropertyDeviceUID) == uid
              }) else { throw ProbeError("No default output") }
        for muted in [true, false] {
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            child.arguments = ["_tone", "sustain", "--device", uid]
            try child.run()
            defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
            func source() -> (id: String, playing: Bool)? {
                mixer.sources.first { $0.processIDs == [child.processIdentifier] }.map { ($0.id, $0.isPlaying) }
            }
            try await MixerProbe.until("playing fixture") { source()?.playing == true }
            guard let id = source()?.id else { throw ProbeError("Fixture identity lost") }
            defer { mixer.resetAll() }
            if muted { mixer.setMuted(true, for: id) } else { mixer.setVolume(0.5, for: id) }
            try await MixerProbe.until("replay") { mixer.renderLatencyMilliseconds(for: id) != nil }
            try await ProbeChecks.cpuSample("\(muted ? "muted" : "adjusted"), playing", seconds: 2)

            // A short pause keeps replay, so nothing is lost when the app plays again.
            kill(child.processIdentifier, SIGHUP)
            try await MixerProbe.until("fixture to stop") { source()?.playing != true }
            try await Task.sleep(for: .seconds(1))
            try ProbeChecks.require(mixer.replayStatistics(for: id) != nil, "Replay was dropped in a short pause")
            kill(child.processIdentifier, SIGURG)
            try await MixerProbe.until("fixture to play") { source()?.playing == true }
            try await Task.sleep(for: .seconds(3)) // past the first pause's recheck
            try ProbeChecks.require(mixer.appliedOutputUID(for: id) == uid, "Replay was dropped while playing")

            for round in 1...3 {
                kill(child.processIdentifier, SIGHUP)
                try await MixerProbe.until("fixture to stop") { source()?.playing != true }
                try await MixerProbe.until("standby", seconds: 5) { mixer.replayStatistics(for: id) == nil }
                try ProbeChecks.require(running(getpid()) == 0, "The mixer still runs audio IO in standby")
                try ProbeChecks.require(ProbeHAL.owned().count >= 1, "No tap was left to silence the app when it plays again")
                if round == 1 {
                    try await Task.sleep(for: .seconds(1)) // leave the teardown out of the measurement
                    try await ProbeChecks.cpuSample("  in standby", seconds: 2)
                    var address = ProbeHAL.property(device, kAudioDevicePropertyDeviceIsRunningSomewhere)
                    var value: UInt32 = 0, size: UInt32 = 4
                    AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value)
                    print("  output running for any process: \(value != 0); mixer running IO: false; owned objects \(ProbeHAL.owned().count)")
                }
                let start = ContinuousClock.now
                kill(child.processIdentifier, SIGURG)
                var started: Duration?
                while mixer.renderLatencyMilliseconds(for: id) == nil {
                    if started == nil, running(child.processIdentifier) != 0 { started = ContinuousClock.now - start }
                    guard ContinuousClock.now - start < .seconds(3) else { throw ProbeError("Replay did not return") }
                    try await Task.sleep(for: .milliseconds(1))
                }
                let total = ContinuousClock.now - start
                print("  round \(round): app running after \(started.map { "\($0)" } ?? "?"), replay after \(total)")
                try await Task.sleep(for: .milliseconds(300))
                if let issue = mixer.sources.first(where: { $0.id == id })?.issue { throw ProbeError(issue) }
                let before = mixer.replayStatistics(for: id)
                try await Task.sleep(for: .milliseconds(500))
                let after = mixer.replayStatistics(for: id)
                try ProbeChecks.require((after?.callbacks ?? 0) > (before?.callbacks ?? 0) && after?.underruns == before?.underruns,
                                        "Replay is not flowing after standby")
            }
            // Back to 100% in standby must give the app its own playback back: no tap left.
            kill(child.processIdentifier, SIGHUP)
            try await MixerProbe.until("standby", seconds: 6) { mixer.replayStatistics(for: id) == nil }
            mixer.resetAll() // a stopped app is not listed, so reset(id) does not apply to it
            try await MixerProbe.until("tap removal at 100%") { ProbeHAL.owned().isEmpty }
        }
        try await level(mixer, on: uid)
        try await helper(mixer, on: uid)
        print("PASS short pause keeps replay, longer pause runs no IO, replay returns, 100% in standby leaves nothing behind")
    }

    /// Out of standby the tap is muted outright rather than only while it is read. The
    /// replayed level must be the adjusted one all the same.
    private static func level(_ mixer: CoreAudioMixer, on uid: String) async throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["_tone", "--device", uid] // −54 dBFS, for at most 12 seconds
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        func playing() -> Bool? { mixer.sources.first { $0.processIDs == [child.processIdentifier] }?.isPlaying }
        try await MixerProbe.until("playing tone") { playing() == true }
        guard let id = mixer.sources.first(where: { $0.processIDs == [child.processIdentifier] })?.id else { throw ProbeError("Fixture identity lost") }
        defer { mixer.resetAll() }
        mixer.setVolume(0.5, for: id)
        try await MixerProbe.until("replay") { mixer.renderLatencyMilliseconds(for: id) != nil }
        kill(child.processIdentifier, SIGHUP)
        try await MixerProbe.until("standby", seconds: 6) { mixer.replayStatistics(for: id) == nil }
        kill(child.processIdentifier, SIGURG)
        try await MixerProbe.until("replay after standby") { mixer.renderLatencyMilliseconds(for: id) != nil }
        let dry = try OutputCapture(deviceUID: uid, pid: child.processIdentifier)
        defer { dry.close() }
        let wet = try OutputCapture(deviceUID: uid, pid: getpid())
        defer { wet.close() }
        try await Task.sleep(for: .milliseconds(200))
        let app = ProbeChecks.rms(try await ProbeChecks.window(dry, seconds: 0.26).samples)
        let replay = ProbeChecks.rms(try await ProbeChecks.window(wet, seconds: 0.26).samples)
        print(String(format: "level after standby %.4f of the app's own (0.3162 expected)", replay / app))
        try ProbeChecks.require(abs(replay / app - 0.31623) < 0.035, "Wrong level after standby")
    }

    /// An app with a second, idle audio process. Standby takes that one on as well, so the
    /// tap's members and its IO change together, and either process can be first to play.
    private static func helper(_ mixer: CoreAudioMixer, on uid: String) async throws {
        let children = try (0..<2).map { _ in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
            child.arguments = ["_tone", "sustain", "--device", uid]
            try child.run()
            return child
        }
        defer { for child in children { if child.isRunning { child.terminate() }; child.waitUntilExit() } }
        let pids = children.map(\.processIdentifier)
        func playing() -> [pid_t] { mixer.sources.first { !Set($0.processIDs).isDisjoint(with: pids) }?.processIDs ?? [] }
        try await MixerProbe.until("both processes") { playing() == pids.sorted() }
        guard let id = mixer.sources.first(where: { $0.processIDs == pids.sorted() })?.id else { throw ProbeError("Fixture identity lost") }
        kill(pids[1], SIGHUP)
        try await MixerProbe.until("second process to stop") { playing() == [pids[0]] }
        defer { mixer.resetAll() }
        mixer.setMuted(true, for: id)
        try await MixerProbe.until("replay") { mixer.renderLatencyMilliseconds(for: id) != nil }
        kill(pids[0], SIGHUP)
        try await MixerProbe.until("standby", seconds: 6) { mixer.replayStatistics(for: id) == nil }
        try ProbeChecks.require(running(getpid()) == 0, "IO outlived the path when a second process joined standby")
        kill(pids[1], SIGURG)
        try await MixerProbe.until("replay of the other process") { mixer.renderLatencyMilliseconds(for: id) != nil }
        try await Task.sleep(for: .milliseconds(300))
        try ProbeChecks.require(playing() == [pids[1]] && mixer.appliedOutputUID(for: id) == uid, "The other process was not taken over")
        print("second process joins standby and is taken over when it plays first")
    }

    /// kAudioProcessPropertyIsRunning covers input and output IO of one process.
    private static func running(_ pid: pid_t) -> UInt32 {
        guard let object = ProbeHAL.process(pid) else { return 0 }
        var address = ProbeHAL.property(object, kAudioProcessPropertyIsRunning)
        var value: UInt32 = 0, size: UInt32 = 4
        AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value)
        return value
    }
}
