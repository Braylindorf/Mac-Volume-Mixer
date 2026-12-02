import AVFAudio
import AudioToolbox
import Darwin
import Foundation
import MixerEngine

enum TestTone {
    // Two bits of a maximal-length 16-bit LFSR select each 8 ms chip. Its state
    // cannot repeat within this finite fixture. Phase is continuous across chips.
    private static let chipSeconds = 0.008
    private static let chips: [(cycles: Double, hz: Double)] = {
        var register: UInt16 = 0xACE1
        var cycles = 0.0
        return (0..<1252).map { _ in
            let frequency = 210.0 + Double(register & 3) * 48
            let chip = (cycles, frequency)
            cycles += chipSeconds * frequency
            for _ in 0..<2 {
                register = (register >> 1) ^ (register & 1 == 0 ? 0 : 0xB400)
            }
            return chip
        }
    }()
    static func wave(_ t: Double) -> Double {
        let i = Int(t / chipSeconds)
        let chip = chips[i]
        return sin(2 * .pi * (chip.cycles + (t - Double(i) * chipSeconds) * chip.hz))
    }
    static func play(rate: Double) async throws {
        let engine = AVAudioEngine(), player = AVAudioPlayerNode()
        let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 10))!
        buffer.frameLength = buffer.frameCapacity
        for i in 0..<Int(buffer.frameLength) {
            let value = Float(0.002 * wave(Double(i) / rate)) // −54 dBFS peak
            buffer.floatChannelData![0][i] = value
            buffer.floatChannelData![1][i] = value
        }
        engine.attach(player)
        try engine.connectNode(player, to: engine.mainMixerNode, format: format)
        player.scheduleBuffer(AVReadOnlyAudioPCMBuffer(copying: buffer), atTime: nil, options: [])
        try engine.start()
        defer { player.stop(); engine.stop() }
        try player.playAudio()
        try await Task.sleep(for: .seconds(12)) // independent exit even if the parent dies
    }
}

@MainActor
enum ProbeChecks {
    static func cpu() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    static func cpuSample(_ name: String, seconds: Double) async throws {
        let start = ProcessInfo.processInfo.systemUptime, before = cpu()
        try await Task.sleep(for: .seconds(seconds))
        let used = 100 * (cpu() - before) / (ProcessInfo.processInfo.systemUptime - start)
        print(String(format: "%@ CPU %.3f%% of one core (%.2fs)", name, used, seconds))
    }

    static func idle(_ mixer: CoreAudioMixer) async throws {
        guard !mixer.isMeteringActive, mixer.sources.allSatisfy({ !$0.isCustomized }), ProbeHAL.owned().isEmpty
        else { throw ProbeError("Idle measurement requires untouched sources and zero owned objects") }
        try await cpuSample("idle", seconds: 1.5)
        print("idle taps/aggregates \(ProbeHAL.owned().count)")
    }

    /// Exercise both directions of the system volume listener only on a silent,
    /// already-muted output. Keep both test levels below 2% and restore the exact HAL values.
    static func master(_ mixer: CoreAudioMixer) async throws {
        guard mixer.isMasterMuted, mixer.masterVolume == 0, mixer.hasMasterVolumeControl,
              !mixer.sources.contains(where: \.isPlaying), let uid = mixer.defaultOutputDeviceID else {
            MixerProbe.printState(mixer)
            throw ProbeError("Master test requires an already-muted, zero-volume device with no playing apps")
        }
        guard let object = ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first(where: {
            ProbeHAL.name($0, kAudioDevicePropertyDeviceUID) == uid
        }) else { throw ProbeError("Missing master device") }
        var vol = ProbeHAL.property(object, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
        var mute = ProbeHAL.property(object, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
        func volume() -> Float? {
            var value: Float = -1, size: UInt32 = 4
            return AudioObjectGetPropertyData(object, &vol, 0, nil, &size, &value) == noErr ? value : nil
        }
        var savedMute: UInt32 = 0, size: UInt32 = 4
        guard let saved = volume(), saved == 0,
              AudioObjectGetPropertyData(object, &mute, 0, nil, &size, &savedMute) == noErr, savedMute != 0
        else { throw ProbeError("Master state changed before the test") }
        func writeVolume(_ desired: Float) -> OSStatus {
            var value = desired
            return AudioObjectSetPropertyData(object, &vol, 0, nil, 4, &value)
        }
        func restore() {
            _ = writeVolume(saved)
            _ = AudioObjectSetPropertyData(object, &mute, 0, nil, 4, &savedMute)
        }
        defer { restore() }
        mixer.setMasterVolume(0.015625)
        try require(mixer.masterVolume == 0.015625, "Master setter was not optimistic")
        try await MixerProbe.until("master write on hardware") { (volume() ?? 0) > 0.01 }
        try ProbeHAL.check(writeVolume(0.0078125), "External HAL volume change")
        try await MixerProbe.until("external volume change in mixer") {
            abs(mixer.masterVolume - 0.0078125) < 0.001 && abs((volume() ?? -1) - mixer.masterVolume) < 0.001
        }
        restore()
        try await MixerProbe.until("original master state") { mixer.isMasterMuted && mixer.masterVolume == saved && volume() == saved }
        print("PASS optimistic master setter, hardware readback, external HAL volume notification and restoration")
    }

    struct Window {
        let samples: [Float]
        let hostTime: UInt64
    }

    static func window(_ observer: OutputCapture, seconds: Double = 0.08) async throws -> Window {
        let start = observer.count, end = start + Int(observer.rate * seconds)
        try await MixerProbe.until("reference samples", seconds: 1) { observer.count >= end }
        return try Window(samples: observer.samples(from: start, to: end), hostTime: observer.hostTime(at: start))
    }

    static func signalDelay(dry: Window, wet: Window, rate: Double) throws -> Double {
        try require(wet.hostTime > dry.hostTime, "Incompatible observation clocks")
        let elapsed = AVAudioTime.seconds(forHostTime: wet.hostTime - dry.hostTime)
        return try relativeDelay(baseline: dry.samples, baselineStart: 0, wet: wet.samples,
                                 wetStart: Int((elapsed * rate).rounded()), rate: rate)
    }

    static func selfTest(_ mixer: CoreAudioMixer, on requested: String?) async throws {
        try await idle(mixer)
        try await MixerProbe.authorize(mixer)
        guard let uid = requested ?? mixer.defaultOutputDeviceID, mixer.outputDevices.contains(where: { $0.id == uid }) else { throw ProbeError("Test output is unavailable") }
        let destination = mixer.outputDevices.first { $0.id == uid }
        print("Self-test output \(destination?.name ?? uid)")
        let initial = ProbeHAL.owned()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        child.arguments = ["_tone", "--device", uid]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        try await MixerProbe.until("child output process") {
            mixer.sources.contains { $0.processIDs == [child.processIdentifier] && $0.isPlaying }
        }
        guard let source = mixer.sources.first(where: { $0.processIDs == [child.processIdentifier] }) else { throw ProbeError("Child identity lost") }
        let capture = try OutputCapture(deviceUID: uid, pid: child.processIdentifier)
        defer { capture.close() }
        try await MixerProbe.until("reference input frames") { capture.count >= Int(capture.rate / 10) }
        let dryObjects = ProbeHAL.owned()
        guard dryObjects.count == initial.count + 2 else { throw ProbeError("Dry observer inventory mismatch") }
        let wetCapture = try OutputCapture(deviceUID: uid, pid: getpid())
        defer { wetCapture.close() }
        let reference = ProbeHAL.owned()
        guard reference.count == dryObjects.count + 2 else { throw ProbeError("Wet observer inventory mismatch") }
        let id = source.id
        defer { mixer.reset(id) }
        let dry = try await window(capture, seconds: 0.26)
        let baseRMS = rms(dry.samples)
        guard (0.00002...0.003).contains(baseRMS) else { throw ProbeError("Quiet child tone could not be isolated on this output (RMS \(baseRMS)).") }

        // Toggling meters must not send a second copy to the speakers.
        let meterStart = capture.count
        let passiveStart = wetCapture.count
        mixer.isMeteringActive = true
        try await MixerProbe.until("child meter") { mixer.level(for: id).peak > 0 }
        let meterRatio = rms(try await window(capture).samples) / baseRMS
        try require(abs(meterRatio - 1) < 0.06, "Passive metering changed physical output (ratio \(meterRatio))")
        try require(rms(try wetCapture.samples(from: passiveStart, to: wetCapture.count)) < 0.012 * baseRMS, "Passive meter replayed the child")
        mixer.isMeteringActive = false
        try await MixerProbe.until("passive tap teardown") { ProbeHAL.owned() == reference }
        try smooth(try capture.samples(from: meterStart, to: capture.count), baseline: baseRMS, rate: capture.rate, floor: 0.6)
        if requested != nil { mixer.setOutputDevice(uid, for: id) }
        mixer.setVolume(0.5, for: id)
        try await MixerProbe.until("replay; \(id)", seconds: 2) { mixer.renderLatencyMilliseconds(for: id) != nil }
        // HAL attributes replay to this process. Both device-bound observers use the
        // same output timeline, even if the system default changes during the test.
        try await Task.sleep(for: .milliseconds(45))
        let wet = try await window(wetCapture, seconds: 0.26)
        let ratio = rms(wet.samples) / baseRMS
        mixer.isMeteringActive = true
        try await MixerProbe.until("post-gain meter") { mixer.level(for: id).peak > 0 }
        print("dry RMS \(baseRMS), wet RMS \(rms(wet.samples)), process meter \(mixer.level(for: id).peak), issue \(mixer.sources.first(where: { $0.id == id })?.issue ?? "none")")
        mixer.isMeteringActive = false
        try require(mixer.appliedOutputUID(for: id) == uid, "Output changed during delay measurement")
        let software = mixer.renderLatencyMilliseconds(for: id) ?? -1
        print(String(format: "IOProc input-to-output %.2f ms; replay gain %.4f; observer rate %.0f Hz", software, ratio, capture.rate))
        try require(abs(wetCapture.rate - capture.rate) < 1, "Incompatible observation rates")
        try require(abs(ratio - 0.31623) < 0.035, "HAL replay attenuation failed")
        func checkDelay(_ measurement: Window, _ label: String) throws {
            let delay = try signalDelay(dry: dry, wet: measurement, rate: capture.rate)
            print(String(format: "%@ measured signal delay %.2f ms", label, delay))
            try require(delay >= -3 && delay <= 30, "Excessive added signal delay")
        }
        // Correlate after exercise and teardown, outside the device availability window.
        let rampStart = wetCapture.count
        mixer.setVolume(0.85, for: id)
        try await Task.sleep(for: .milliseconds(50))
        let rampEnd = wetCapture.count
        let raised = rms(try await window(wetCapture).samples) / baseRMS
        if mixer.appliedOutputUID(for: id) != uid { MixerProbe.printState(mixer); throw ProbeError("Replay destination changed during the slider check") }
        try smooth(try wetCapture.samples(from: rampStart, to: rampEnd), baseline: baseRMS, rate: wetCapture.rate, floor: 0.24)
        try require(abs(raised - pow(0.85, 1.660964)) < 0.035, "Slider replay gain was \(raised), expected \(pow(0.85, 1.660964))")
        let muteStart = wetCapture.count
        mixer.setMuted(true, for: id)
        try await Task.sleep(for: .milliseconds(50))
        let muteRatio = rms(try await window(wetCapture).samples) / baseRMS
        print(String(format: "HAL replay muted RMS / dry RMS %.5f", muteRatio))
        try require(muteRatio < 0.012, "Replay still audible during mute")
        mixer.setMuted(false, for: id)
        try await Task.sleep(for: .milliseconds(50))
        try smooth(try wetCapture.samples(from: muteStart, to: wetCapture.count), baseline: baseRMS, rate: wetCapture.rate, floor: 0)
        let unmuted = try await window(wetCapture, seconds: 0.16)
        try require(abs(rms(unmuted.samples) / baseRMS - pow(0.85, 1.660964)) < 0.035, "Unmute did not restore the previous gain")
        mixer.setVolume(1.5, for: id)
        try await Task.sleep(for: .milliseconds(50))
        let boosted = try await window(wetCapture, seconds: 0.16)
        let boostRatio = rms(boosted.samples) / baseRMS
        try require(abs(boostRatio - 1.5) < 0.07, "Quiet signal boost failed")
        try require(mixer.appliedOutputUID(for: id) == uid, "Output changed during unmute or boost measurement")
        print(String(format: "HAL replay gain at 150%% %.4f", boostRatio))
        mixer.reset(id)
        if uid == mixer.defaultOutputDeviceID {
            // Back at 100% a playing app stays in replay at unity, with nothing to hear,
            // and is released in its next quiet moment.
            try await Task.sleep(for: .milliseconds(80))
            let held = rms(try await window(wetCapture, seconds: 0.16).samples) / baseRMS
            try require(abs(held - 1) < 0.06 && mixer.appliedOutputUID(for: id) == uid, "Replay was not held at unity (gain \(held))")
            try smooth(try wetCapture.samples(from: wetCapture.count - Int(wetCapture.rate * 0.2), to: wetCapture.count),
                       baseline: baseRMS, rate: wetCapture.rate, floor: 0.6)
            kill(child.processIdentifier, SIGUSR1)
        }
        wetCapture.close()
        try await MixerProbe.until("unity tap/aggregate teardown") { ProbeHAL.owned() == dryObjects }
        kill(child.processIdentifier, SIGUSR2)
        try await Task.sleep(for: .milliseconds(60))
        let restored = rms(try await window(capture).samples) / baseRMS
        try require(abs(restored - 1) < 0.06, "Dry output did not return at unity")

        if requested != nil { mixer.setOutputDevice(uid, for: id) }
        mixer.setMuted(true, for: id)
        try await MixerProbe.until("active replay before stop") { mixer.renderLatencyMilliseconds(for: id) != nil }
        mixer.stop()
        try await Task.sleep(for: .milliseconds(100))
        try require(abs(rms(try await window(capture).samples) / baseRMS - 1) < 0.06, "stop() did not restore child audio")

        capture.close()
        child.terminate()
        child.waitUntilExit()
        try await MixerProbe.until("first fixture teardown") { ProbeHAL.owned() == initial }
        try checkDelay(wet, "Attenuated")
        try checkDelay(unmuted, "Unmuted")
        try checkDelay(boosted, "Boosted")

        // Crash recovery has its own short source. Keep the headphones quiet while
        // matching the captured signal and allow an automatic reconnection.
        if destination?.kind == .bluetooth { try await Task.sleep(for: .seconds(1)) }
        try await MixerProbe.until("selected output for crash recovery", seconds: 8) {
            ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).contains {
                ProbeHAL.name($0, kAudioDevicePropertyDeviceUID) == uid
            }
        }
        let recoveryChild = Process()
        recoveryChild.executableURL = child.executableURL
        recoveryChild.arguments = child.arguments
        try recoveryChild.run()
        defer { if recoveryChild.isRunning { recoveryChild.terminate() }; recoveryChild.waitUntilExit() }
        try await MixerProbe.until("recovery fixture process") { ProbeHAL.process(recoveryChild.processIdentifier) != nil }
        let recoveryDry = try OutputCapture(deviceUID: uid, pid: recoveryChild.processIdentifier)
        defer { recoveryDry.close() }
        try await MixerProbe.until("recovery dry reference") {
            let end = recoveryDry.count, length = Int(recoveryDry.rate * 0.05)
            guard end >= length, let samples = try? recoveryDry.samples(from: end - length, to: end) else { return false }
            return abs(rms(samples) / baseRMS - 1) < 0.06
        }
        let recoveryRMS = rms(try await window(recoveryDry).samples)
        try require(abs(recoveryRMS / baseRMS - 1) < 0.06, "Recovery fixture did not reach the output")
        let victim = Process()
        victim.executableURL = child.executableURL
        victim.arguments = ["_crash-victim", id] + (requested == nil ? [] : [uid])
        let pipe = Pipe()
        victim.standardOutput = pipe
        try victim.run()
        defer { if victim.isRunning { victim.terminate() }; victim.waitUntilExit() }
        let handle = pipe.fileHandleForReading
        // Child waits at most two seconds for replay, prints its HAL IDs, then exits
        // independently after three seconds. EOF therefore also bounds this read.
        let ready = handle.availableData
        try require(!ready.isEmpty, "Crash fixture exited before starting replay on the selected output")
        let identities = try JSONDecoder().decode([UInt32: String].self, from: ready)
        try require(identities.count == 2 && victim.isRunning, "Crash-test child did not report live HAL identities")
        let crashOutput = try OutputCapture(deviceUID: uid, pid: victim.processIdentifier)
        defer { crashOutput.close() }
        try await Task.sleep(for: .milliseconds(100))
        let beforeCrash = rms(try await window(crashOutput).samples) / recoveryRMS
        try require(abs(beforeCrash - 0.31623) < 0.045, "Second mixer's replay could not be heard by the peer tap")
        let visibleBefore = identities.filter { ProbeHAL.identity($0.key) == $0.value }
        kill(victim.processIdentifier, SIGKILL)
        victim.waitUntilExit()
        try await MixerProbe.until("crash-test HAL objects to disappear") {
            identities.allSatisfy { ProbeHAL.identity($0.key) != $0.value }
        }
        try await Task.sleep(for: .milliseconds(100))
        let crashEnd = crashOutput.count
        try await Task.sleep(for: .milliseconds(120))
        if crashOutput.count > crashEnd {
            let afterCrash = rms(try crashOutput.samples(from: crashEnd, to: crashOutput.count)) / baseRMS
            try require(afterCrash < 0.012, "Terminated mixer still contributed audio")
        }
        crashOutput.close()
        print("Crash-test child reported \(identities.count) owned objects; peer could resolve \(visibleBefore.count) before exit, 0 afterward")
        try require(abs(rms(try await window(recoveryDry).samples) / recoveryRMS - 1) < 0.06, "Source stopped after mixer process death")
        recoveryDry.close()
        try await MixerProbe.until("all test HAL objects released") { ProbeHAL.owned() == initial }
        mixer.start()
        try await MixerProbe.until("saved replay after restarting") { mixer.renderLatencyMilliseconds(for: id) != nil }
        mixer.setVolume(0.5, for: id)
        mixer.setMuted(false, for: id)
        try await MixerProbe.until("restarted replay on selected output") { mixer.appliedOutputUID(for: id) == uid }
        mixer.stop()
        try await MixerProbe.until("final engine shutdown") { ProbeHAL.owned() == initial }
        print("PASS passive metering, replay gain/mute and sample continuity, unity hold and quiet teardown, stop/restart and disappearance of replay after SIGKILL")
    }

    static func sustained(_ mixer: CoreAudioMixer, seconds: Double, on requested: String?) async throws {
        try await idle(mixer)
        try await MixerProbe.authorize(mixer)
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        guard let uid = requested ?? mixer.defaultOutputDeviceID else { throw ProbeError("No sustained output") }
        child.arguments = ["_tone", "sustain", "--device", uid]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        try await MixerProbe.until("sustained source") {
            mixer.sources.contains { $0.processIDs == [child.processIdentifier] && $0.isPlaying }
        }
        let id = mixer.sources.first { $0.processIDs == [child.processIdentifier] }!.id
        if requested != nil { mixer.setOutputDevice(uid, for: id) }
        mixer.setVolume(0.5, for: id)
        try await MixerProbe.until("first replay buffer") { mixer.renderLatencyMilliseconds(for: id) != nil }
        guard let start = mixer.replayStatistics(for: id) else { throw ProbeError("Missing bridge") }
        try await cpuSample("one source, engine alone", seconds: seconds)
        try require(mixer.renderLatencyMilliseconds(for: id) != nil && mixer.appliedOutputUID(for: id) == uid, "Sustained route changed or stopped")
        guard let end = mixer.replayStatistics(for: id) else { throw ProbeError("Missing final bridge") }
        print("Capture \(end.inputRate) Hz / \(end.captureBlock) frames / domain \(end.captureDomain), output \(end.outputRate) Hz / \(end.outputBlock) frames / domain \(end.outputDomain)")
        let blocks = end.callbacks - start.callbacks
        print("Pre-render fill \(end.low)...\(end.high) input frames, underruns \(end.underruns), overruns \(end.overruns), \(blocks) output blocks")
        try require(end.underruns == 0 && end.overruns == 0, "Bridge interrupted")
        try require(Double(blocks * end.outputBlock) > seconds * end.outputRate * 0.97, "Incomplete sustained replay")
        mixer.stop()
        try await MixerProbe.until("all sustained test objects to disappear") { ProbeHAL.owned().isEmpty }
    }

    static func rms(_ x: [Float]) -> Double {
        sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(x.count))
    }
    static func require(_ ok: Bool, _ message: String) throws { if !ok { throw ProbeError(message) } }

    static func smooth(_ x: [Float], baseline: Double, rate: Double, floor: Double) throws {
        // Bound the sample derivative by the known maximum tone frequency and
        // allow the measured 5 ms gain ramp. A short dropout can start at a zero crossing;
        // also bound the energy in every overlapping 5 ms window.
        let maxStep = zip(x, x.dropFirst()).reduce(0.0) { max($0, Double(abs($1.1 - $1.0))) }
        let peak = baseline * sqrt(2)
        try require(maxStep < peak * (2 * .pi * 370 / rate + 0.025), "Output discontinuity: adjacent-sample delta \(maxStep / peak) of dry peak")
        guard floor > 0 else { return }
        let width = Int(rate * 0.005)
        for start in stride(from: 0, to: x.count - width, by: width / 3) {
            try require(rms(Array(x[start..<start + width])) >= floor * baseline, "Audible gap in physical output")
        }
    }

    static func relativeDelay(baseline: [Float], baselineStart: Int, wet: [Float], wetStart: Int, rate: Double) throws -> Double {
        // Locate BOTH windows in the complete, non-looping child fixture. Even a delay
        // of multiple former 250 ms periods has a distinct position (or fails the fit).
        let strideFrames = max(1, Int(rate / 6000))
        let template = (0..<Int(rate * 10 / Double(strideFrames))).map {
            TestTone.wave(Double($0 * strideFrames) / rate)
        }
        func locate(_ window: [Float]) throws -> Int {
            let samples = stride(from: 0, to: window.count, by: strideFrames).map { Double(window[$0]) }
            let inputEnergy = samples.reduce(0) { $0 + $1 * $1 }
            var refEnergy = template.prefix(samples.count).reduce(0) { $0 + $1 * $1 }
            var best = 0, high = -Double.infinity
            for offset in 0..<(template.count - samples.count) {
                var dot = 0.0
                for i in samples.indices { dot += samples[i] * template[offset + i] }
                let correlation = dot / sqrt(inputEnergy * refEnergy)
                if correlation > high { high = correlation; best = offset }
                let next = template[offset + samples.count], old = template[offset]
                refEnergy += next * next - old * old
            }
            var position = best * strideFrames
            var score = -Double.infinity
            for offset in max(0, position - strideFrames)...(position + strideFrames) {
                var dot = 0.0, energy = 0.0
                for i in samples.indices {
                    let ref = TestTone.wave(Double(offset + i * strideFrames) / rate)
                    dot += ref * samples[i]
                    energy += ref * ref
                }
                let correlation = dot / sqrt(energy * inputEnergy)
                if correlation > score { score = correlation; position = offset }
            }
            try require(score > 0.985, "Output does not match the child test signal (correlation \(score))")
            return position
        }
        let signalAdvance = try locate(wet) - locate(baseline)
        return 1000 * Double(wetStart - baselineStart - signalAdvance) / rate
    }
}
