import CoreAudio
import Darwin
import Foundation
import MixerEngine
import MixerKit
import Observation

struct ProbeError: Error, CustomStringConvertible { let description: String; init(_ message: String) { description = message } }

@main
@MainActor
struct MixerProbe {
    static let usage = """
    MixerProbe list | watch | idle | multi-test | handoff-test | pause-test | self-test | soak-test | cpu-test | route-test | master-test | permission
    MixerProbe self-test|soak-test|cpu-test [OUTPUT_UID]
    MixerProbe multi-test [--acoustic]     add a built-in microphone check of the two speaker tones
    MixerProbe handoff-test [--closed]     microphone trace of one source leaving 100% and returning (panel open, or closed)
    MixerProbe pause-test                  a muted and an adjusted app stop and play again; no microphone
    MixerProbe route-test [SOURCE_DEVICE_UID DESTINATION_UID]
    MixerProbe volume SOURCE FRACTION [SECONDS]
    MixerProbe mute SOURCE on|off [SECONDS]
    MixerProbe route SOURCE DEVICE_UID|default [SECONDS]
    Controls live for SECONDS (default 8). 1.0 is unity. Probe settings stay in memory.
    """
    static func main() async {
        do { try await run(Array(CommandLine.arguments.dropFirst())) }
        catch { FileHandle.standardError.write(Data("\(error)\n".utf8)); exit(1) }
    }

    static func run(_ args: [String]) async throws {
        let command = args.first ?? "list"
        if command == "_tone" {
            if args.contains("--device"), let uid = args.last {
                let level = args.firstIndex(of: "--level").flatMap { args.indices.contains($0 + 1) ? Double(args[$0 + 1]) : nil }
                try await DeviceTone.play(on: uid, sustain: args.contains("sustain"), frequency: args.dropFirst().first.flatMap(Double.init),
                                          level: min(0.02, max(0, level ?? 0.002)), noise: args.contains("noise"))
            } else {
                try await TestTone.play(rate: args.dropFirst().first == "44100" ? 44100 : 48000)
            }
            return
        }
        if command == "help" || command == "--help" { print(usage); return }
        let mixer = CoreAudioMixer(defaults: nil)
        mixer.start()
        defer { mixer.stop() }
        try await until("initial Core Audio discovery") { mixer.hasInitialSnapshot }
        switch command {
        case "_crash-victim":
            guard (2...3).contains(args.count), mixer.sources.contains(where: { $0.id == args[1] }), mixer.permission == .granted else { throw ProbeError("Invalid crash-test source") }
            if args.count == 3 { mixer.setOutputDevice(args[2], for: args[1]) }
            mixer.setVolume(0.5, for: args[1])
            try await until("replay before simulated crash", seconds: 2) { mixer.renderLatencyMilliseconds(for: args[1]) != nil }
            let report = Dictionary(uniqueKeysWithValues: ProbeHAL.owned().compactMap { id in ProbeHAL.identity(id).map { (id, $0) } })
            FileHandle.standardOutput.write(try JSONEncoder().encode(report))
            try await Task.sleep(for: .seconds(3))
        case "list": printState(mixer)
        case "idle":
            try await ProbeChecks.idle(mixer)
        case "permission":
            try await authorize(mixer)
            print("System Audio Recording granted")
        case "watch":
            let changes = changes(mixer)
            for await _ in changes { printState(mixer) }
        case "master-test": try await ProbeChecks.master(mixer)
        case "soak-test": try await ProbeChecks.sustained(mixer, seconds: 62, on: args.dropFirst().first)
        case "cpu-test": try await ProbeChecks.sustained(mixer, seconds: 5, on: args.dropFirst().first)
        case "route-test":
            guard args.count == 1 || args.count == 3 else { throw ProbeError(usage) }
            try await RouteCheck.run(mixer, physical: args.count == 3 ? (args[1], args[2]) : nil)
        case "multi-test":
            guard args.count == 1 || args == ["multi-test", "--acoustic"] else { throw ProbeError(usage) }
            try await MultiSourceCheck.run(mixer, acoustic: args.contains("--acoustic"))
        case "handoff-test":
            guard args.count == 1 || args == ["handoff-test", "--closed"] else { throw ProbeError(usage) }
            try await HandoffCheck.run(mixer, metering: !args.contains("--closed"))
        case "pause-test":
            try await PauseCheck.run(mixer)
        case "self-test":
            try await ProbeChecks.selfTest(mixer, on: args.dropFirst().first)
        case "volume", "mute", "route":
            guard (3...4).contains(args.count), mixer.sources.contains(where: { $0.id == args[1] }) else {
                throw ProbeError("Supply a source ID from list.\n" + usage)
            }
            let duration = args.count == 4 ? Double(args[3]) : 8
            guard let duration, duration.isFinite, (0.1...3600).contains(duration) else { throw ProbeError("Invalid duration") }
            try await authorize(mixer)
            switch command {
            case "volume":
                guard let v = Float(args[2]), v.isFinite else { throw ProbeError("Invalid volume") }
                mixer.setVolume(v, for: args[1])
            case "mute":
                guard ["on", "off"].contains(args[2]) else { throw ProbeError("Mute expects on or off") }
                mixer.setMuted(args[2] == "on", for: args[1])
            default:
                guard args[2] == "default" || mixer.outputDevices.contains(where: { $0.id == args[2] }) else { throw ProbeError("Unknown device UID") }
                mixer.setOutputDevice(args[2] == "default" ? nil : args[2], for: args[1])
            }
            printState(mixer)
            try await Task.sleep(for: .seconds(duration))
            if let issue = mixer.sources.first(where: { $0.id == args[1] })?.issue { throw ProbeError(issue) }
        default: throw ProbeError(usage)
        }
    }

    static func printState(_ mixer: CoreAudioMixer) {
        print("System Audio Recording \(mixer.permission); master \(mixer.masterVolume), muted \(mixer.isMasterMuted), writable \(mixer.hasMasterVolumeControl)")
        for d in mixer.outputDevices { print("device \(d.id == mixer.defaultOutputDeviceID ? "*" : " ") \(d.kind.rawValue)  \(d.id)  \(d.name)") }
        for s in mixer.sources { print("source \(s.isPlaying ? "playing" : "idle")  \(s.id)  \(s.name)  pids=\(s.processIDs)  volume=\(s.volume) mute=\(s.isMuted) route=\(s.outputDeviceID ?? "default") \(s.issue ?? "")") }
        print("owned HAL objects \(ProbeHAL.owned())")
    }

    static func changes(_ mixer: CoreAudioMixer) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { stream in
            track(mixer, stream)
        }
    }

    private static func track(_ mixer: CoreAudioMixer, _ stream: AsyncStream<Void>.Continuation) {
        withObservationTracking {
            _ = mixer.sources; _ = mixer.outputDevices; _ = mixer.defaultOutputDeviceID
            _ = mixer.permission; _ = mixer.masterVolume; _ = mixer.isMasterMuted
        } onChange: { Task { @MainActor in track(mixer, stream) } }
        stream.yield(())
    }

    static func authorize(_ mixer: CoreAudioMixer) async throws {
        if mixer.permission == .undetermined {
            print("Waiting for the host’s System Audio Recording permission (one request).")
            mixer.requestPermission()
            try await until("System Audio Recording decision for this terminal host", seconds: 18) { mixer.permission != .undetermined }
        }
        guard mixer.permission == .granted else { throw ProbeError("System Audio Recording denied for this host.") }
    }

    // Bounded waits are exclusively test harness deadlines. The engine itself never polls.
    static func until(_ what: String, seconds: Double = 4, _ predicate: () -> Bool) async throws {
        let end = ContinuousClock.now.advanced(by: .seconds(seconds))
        while !predicate() {
            guard ContinuousClock.now < end else { throw ProbeError("Timed out waiting for \(what)") }
            try await Task.sleep(for: .milliseconds(15))
        }
    }
}
