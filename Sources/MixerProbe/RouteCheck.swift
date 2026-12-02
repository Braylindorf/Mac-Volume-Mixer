import CoreAudio
import Foundation
import MixerEngine

/// A second, process-private output UID for exercising hotplug on a one-output Mac.
/// Both routes terminate at the same hardware. The system default is never written.
@MainActor
enum RouteCheck {
    static func run(_ mixer: CoreAudioMixer, physical: (source: String, destination: String)? = nil) async throws {
        try await MixerProbe.authorize(mixer)
        guard let systemDefault = mixer.defaultOutputDeviceID else { throw ProbeError("No default output") }
        let original = physical?.source ?? mixer.outputDevices.first(where: { $0.kind == .builtInSpeaker })?.id ?? systemDefault
        let uid = physical?.destination ?? ("local.VolumeMixerProbe.route-fixture." + UUID().uuidString)
        let fixture: [String: Any] = [
            kAudioAggregateDeviceNameKey: "MixerProbe temporary output",
            kAudioAggregateDeviceUIDKey: uid, kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: original,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: original]]
        ]
        var device: UInt32 = 0
        defer { if device != 0 { AudioHardwareDestroyAggregateDevice(device) } }
        if physical == nil {
            try ProbeHAL.check(AudioHardwareCreateAggregateDevice(fixture as CFDictionary, &device), "Create temporary route")
            try await MixerProbe.until("temporary destination discovery") { mixer.outputDevices.contains { $0.id == uid } }
        } else {
            try ProbeChecks.require(original != uid && [original, uid].allSatisfy { wanted in mixer.outputDevices.contains { $0.id == wanted } },
                                    "Physical route check requires two available, distinct devices")
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["_tone", "--device", original]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        try await MixerProbe.until("route test source") { mixer.sources.contains { $0.processIDs == [child.processIdentifier] && $0.isPlaying } }
        let id = mixer.sources.first { $0.processIDs == [child.processIdentifier] }!.id
        let dryCapture = try OutputCapture(deviceUID: original, pid: child.processIdentifier)
        defer { dryCapture.close() }
        try await MixerProbe.until("dry route reference") { dryCapture.count > Int(dryCapture.rate * 0.15) }
        let dry = try await ProbeChecks.window(dryCapture, seconds: 0.26)
        dryCapture.close()
        mixer.setVolume(0.5, for: id)
        mixer.setOutputDevice(uid, for: id)
        func waitForRoute(_ destination: String) async throws {
            do { try await MixerProbe.until("replay to \(destination)") {
                ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).contains { object in
                    ProbeHAL.name(object, kAudioDevicePropertyDeviceUID)?.hasPrefix("local.VolumeMixer.aggregate.") == true
                        && ProbeHAL.list(object, kAudioAggregateDevicePropertyActiveSubDeviceList).isEmpty
                } && mixer.appliedOutputUID(for: id) == destination && mixer.renderLatencyMilliseconds(for: id) != nil
            } } catch {
                let all = ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices)
                for object in all where ProbeHAL.name(object, kAudioDevicePropertyDeviceUID)?.hasPrefix("local.VolumeMixer") == true {
                    print("route diagnostic: \(object) main \(ProbeHAL.name(object, kAudioAggregateDevicePropertyMainSubDevice) ?? "unknown")")
                }
                MixerProbe.printState(mixer)
                throw error
            }
        }
        try await waitForRoute(uid)
        let wetCapture = try OutputCapture(deviceUID: uid, pid: getpid())
        defer { wetCapture.close() }
        try await MixerProbe.until("destination reference") { wetCapture.count > Int(wetCapture.rate * 0.1) }
        let wet = try await ProbeChecks.window(wetCapture, seconds: 0.26)
        let gain = ProbeChecks.rms(wet.samples) / ProbeChecks.rms(dry.samples)
        try ProbeChecks.require(abs(gain - 0.31623) < 0.035, "Selected destination gain was \(gain), expected 0.3162")
        try ProbeChecks.require(abs(dryCapture.rate - wetCapture.rate) < 1, "Fixture observation rates differ")
        let delay = try ProbeChecks.signalDelay(dry: dry, wet: wet, rate: wetCapture.rate)
        print(String(format: "Explicit route signal gain %.4f, added delay %.2f ms", gain, delay))
        if let stats = mixer.replayStatistics(for: id), let latency = mixer.renderLatencyMilliseconds(for: id) {
            print(String(format: "Capture/output blocks %d/%d frames, fill %d...%d, IOProc timestamp difference %.2f ms",
                         stats.captureBlock, stats.outputBlock, stats.low, stats.high, latency))
        }
        wetCapture.close()
        if physical != nil {
            print("Verified source on \(original) and replay on \(uid)")
            mixer.reset(id)
            try await MixerProbe.until("physical route teardown") { ProbeHAL.owned().isEmpty }
            return
        }
        try ProbeHAL.check(AudioHardwareDestroyAggregateDevice(device), "Disconnect temporary route")
        device = 0
        try await waitForRoute(systemDefault)
        try ProbeChecks.require(mixer.sources.first(where: { $0.id == id })?.outputDeviceID == uid, "Disconnected choice was lost")
        try ProbeHAL.check(AudioHardwareCreateAggregateDevice(fixture as CFDictionary, &device), "Reconnect temporary route")
        try await waitForRoute(uid)
        try ProbeChecks.require(mixer.defaultOutputDeviceID == systemDefault, "Default output changed during per-app routing")
        child.terminate()
        child.waitUntilExit()
        try await MixerProbe.until("first child removal") { !mixer.sources.contains { $0.id == id } }
        let relaunched = Process()
        relaunched.executableURL = child.executableURL
        relaunched.arguments = ["_tone", "44100"]
        try relaunched.run()
        defer { if relaunched.isRunning { relaunched.terminate() }; relaunched.waitUntilExit() }
        try await waitForRoute(uid)
        // HAL readiness is read on its serial queue. The matching observable source
        // snapshot can still be queued for delivery to this main-actor caller.
        try await MixerProbe.until("relaunched source with saved settings") {
            mixer.sources.contains { $0.id == id && $0.processIDs == [relaunched.processIdentifier]
                && $0.outputDeviceID == uid && $0.volume == 0.5 }
        }
        mixer.reset(id)
        try await MixerProbe.until("route teardown") { ProbeHAL.owned().isEmpty }
        print("PASS explicit output UID, disconnect fallback, remembered route on reconnect, app relaunch at 44.1 kHz, unchanged system default, teardown")
    }
}
