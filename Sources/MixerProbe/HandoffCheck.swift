import CoreAudio
import Foundation
import MixerEngine
import Synchronization

/// The microphone's level in short windows. Keeps one loudness value per window, never samples.
private struct EnvelopeState: ~Copyable {
    let window: Int
    let capacity: Int
    let values: UnsafeMutablePointer<Float>
    var count = 0
    var energy = 0.0
    let written = Atomic<Int>(0)
}

private let traceTone: AudioDeviceIOProc = { _, _, inputs, _, _, _, context in
    guard let state = context?.assumingMemoryBound(to: EnvelopeState.self), inputs.pointee.mNumberBuffers > 0 else { return noErr }
    let input = inputs.pointee.mBuffers
    guard let samples = input.mData?.assumingMemoryBound(to: Float.self), input.mNumberChannels > 0 else { return noErr }
    for i in stride(from: 0, to: Int(input.mDataByteSize) / 4, by: Int(input.mNumberChannels)) {
        state.pointee.energy += Double(samples[i]) * Double(samples[i])
        state.pointee.count += 1
        if state.pointee.count == state.pointee.window {
            let level = Float((state.pointee.energy / Double(state.pointee.window)).squareRoot())
            state.pointee.energy = 0
            state.pointee.count = 0
            let index = state.pointee.written.load(ordering: .relaxed)
            if index < state.pointee.capacity {
                state.pointee.values[index] = level
                state.pointee.written.store(index + 1, ordering: .releasing)
            }
        }
    }
    return noErr
}

final class EnvelopeTrace {
    static let windowSeconds = 0.0025
    private let device: UInt32
    private let state: UnsafeMutablePointer<EnvelopeState>
    private var io: AudioDeviceIOProcID?

    init(seconds: Double) throws {
        let devices = ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
        guard let device = devices.first(where: { ProbeHAL.name($0, kAudioDevicePropertyDeviceUID) == "BuiltInMicrophoneDevice" }),
              let stream = ProbeHAL.list(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput).first
        else { throw ProbeError("Built-in microphone unavailable") }
        self.device = device
        var addr = ProbeHAL.property(stream, kAudioStreamPropertyVirtualFormat)
        var fmt = AudioStreamBasicDescription(), bytes = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try ProbeHAL.check(AudioObjectGetPropertyData(stream, &addr, 0, nil, &bytes, &fmt), "Read built-in microphone format")
        guard fmt.mFormatID == kAudioFormatLinearPCM, fmt.mBitsPerChannel == 32, fmt.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              (8000...192000).contains(fmt.mSampleRate) else { throw ProbeError("Microphone requires native float PCM") }
        let capacity = Int(seconds / Self.windowSeconds)
        let values = UnsafeMutablePointer<Float>.allocate(capacity: capacity)
        values.initialize(repeating: 0, count: capacity)
        state = .allocate(capacity: 1)
        state.initialize(to: EnvelopeState(window: Int(fmt.mSampleRate * Self.windowSeconds), capacity: capacity, values: values))
        try ProbeHAL.check(AudioDeviceCreateIOProcID(device, traceTone, state, &io), "Register microphone measurement")
        guard let io else { throw ProbeError("Missing microphone IOProc") }
        try ProbeHAL.check(AudioDeviceStart(device, io), "Start microphone measurement")
    }

    var index: Int { state.pointee.written.load(ordering: .acquiring) }
    func levels(_ range: Range<Int>) -> [Double] {
        range.clamped(to: 0..<index).map { Double(state.pointee.values[$0]) }
    }

    deinit {
        if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io) }
        state.pointee.values.deallocate()
        state.deinitialize(count: 1)
        state.deallocate()
    }
}

/// Moves one playing source away from 100% and back, and reports what the speakers did.
/// Only the first move switches the app into replay, with a short pause. After that it
/// stays in replay, at 100% too, so every later move must be free of dropouts and
/// doubling. A quiet moment at 100% then releases it.
@MainActor
enum HandoffCheck {
    static func run(_ mixer: CoreAudioMixer, metering: Bool) async throws {
        try await MixerProbe.authorize(mixer)
        guard let uid = mixer.defaultOutputDeviceID else { throw ProbeError("No default output") }
        try ProbeChecks.require(mixer.outputDevices.first { $0.id == uid }?.kind == .builtInSpeaker && !mixer.isMasterMuted,
                                "Handoff measurement requires audible built-in speakers")
        let trace = try EnvelopeTrace(seconds: 16)
        try await Task.sleep(for: .milliseconds(300))
        let room = median(trace.levels(max(0, trace.index - 80)..<trace.index))

        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["_tone", "noise", "--level", "0.02", "--device", uid]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        let pid = child.processIdentifier
        try await MixerProbe.until("playing fixture") { mixer.sources.contains { $0.processIDs == [pid] && $0.isPlaying } }
        guard let id = mixer.sources.first(where: { $0.processIDs == [pid] })?.id else { throw ProbeError("Lost fixture source") }
        mixer.isMeteringActive = metering
        try await Task.sleep(for: .milliseconds(600))
        let dry = median(trace.levels(trace.index - 120..<trace.index))
        print(String(format: "room %.6f, dry %.6f, metering %@", room, dry, metering ? "on" : "off"))
        try ProbeChecks.require(dry > 2.5 * room, "Fixture tone too close to room noise for a handoff measurement")

        var failures: [String] = []
        var unity = 1.0, first = true
        let ms = EnvelopeTrace.windowSeconds * 1000
        // Each step is (target volume, steady level expected afterwards relative to 100%).
        for (volume, expected) in [(Float(0.5), 0.316), (1, 1), (1.5, 1.5), (1, 1), (0.97, 0.951), (1, 1), (0, 0), (1, 1)] {
            let previous = mixer.sources.first { $0.id == id }?.volume ?? 1
            let mark = trace.index
            mixer.setVolume(volume, for: id)
            try await Task.sleep(for: .milliseconds(550))
            let levels = trace.levels(mark..<mark + Int(500 / ms)).map { $0 / dry }
            let label = String(format: "%.0f%% -> %.0f%%", previous * 100, volume * 100)
            // The microphone's own gain drifts over a run, so judge each move against the
            // levels measured just before and after it. Below both is a dropout; above
            // both is two copies at once.
            let before = median(trace.levels(mark - Int(100 / ms)..<mark)) / dry, settled = median(Array(levels.suffix(Int(200 / ms))))
            // A move to or from silence has no lower level to fall below.
            let low = min(before, settled) > 0.15 ? min(before, settled) * 0.5 : 0, high = max(before, settled) * 1.4
            let dropout = Double(levels.filter { $0 < low }.count) * ms, doubled = Double(levels.filter { $0 > high }.count) * ms
            // Print the stretch around the switch: from just before the level first moves.
            let moved = levels.firstIndex { abs($0 - before) > 0.2 * max(before, 0.2) } ?? 0
            let shown = levels[max(0, moved - 6)..<min(levels.count, moved + 44)]
            print(label + String(format: "  (%.1f ms steps, switch at +%.0f ms)", ms, Double(moved) * ms))
            print("  " + shown.map { String(format: "%3.0f", $0 * 100) }.joined(separator: " "))
            print(String(format: "  below both levels %.1f ms, above both %.1f ms, %.2f -> %.2f", dropout, doubled, before, settled))
            // Entering replay pauses the app for about one replay delay. Nothing after it may.
            if dropout > (first ? 45 : 8) { failures.append("\(label): speaker dropped out for \(dropout) ms") }
            if doubled > 8 { failures.append("\(label): speaker exceeded both levels for \(doubled) ms") }
            // The microphone's level for 100% drifts, so track it. Silence reads as room noise.
            if first { unity = before }
            if abs(settled - expected * unity) > 0.3 * max(expected, 0.5) * unity {
                failures.append(String(format: "%@: settled at %.2f, expected %.2f", label, settled, expected * unity))
            }
            first = false
            if volume == 1 { unity = settled }
        }
        if mixer.appliedOutputUID(for: id) != uid { failures.append("Replay was not held at 100%") }
        // A quiet moment releases the app. Its own playback then carries on at the same level.
        kill(pid, SIGUSR1)
        try await MixerProbe.until("release in a quiet moment", seconds: 2) { mixer.appliedOutputUID(for: id) == nil }
        kill(pid, SIGUSR2)
        try await Task.sleep(for: .milliseconds(400))
        let resumed = median(trace.levels(trace.index - Int(200 / ms)..<trace.index)) / dry
        print(String(format: "released while quiet; own playback resumed at %.2f against %.2f held", resumed, unity))
        if abs(resumed / unity - 1) > 0.3 { failures.append("Own playback resumed at \(resumed / unity) of the held level") }
        mixer.isMeteringActive = false
        try ProbeChecks.require(failures.isEmpty, failures.joined(separator: "\n"))
        print("PASS one pause entering replay, no dropout or doubling afterwards including at 100%, quiet release, metering \(metering ? "on" : "off")")
    }

    private static func median(_ values: [Double]) -> Double {
        values.isEmpty ? 0 : values.sorted()[values.count / 2]
    }
}
