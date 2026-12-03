import CoreAudio
import Foundation
import Synchronization

/// SIGUSR1 silences this fixture and SIGUSR2 resumes it, so a check can give the mixer a quiet moment.
/// SIGHUP stops its IO as a paused app does, and SIGURG starts it again.
private let fixtureSilent = Atomic<Bool>(false)

/// A finite, quiet fixture pinned to one HAL output. AVAudioEngine can suspend its
/// player on a default-device change even when its AU was pointed at a different UID.
private struct ToneCursor {
    let samples: UnsafePointer<Float>
    let count: Int
    let bufferCount: Int
    var position = 0
}

private let writeTone: AudioDeviceIOProc = { _, _, _, _, output, _, context in
    guard let cursor = context?.assumingMemoryBound(to: ToneCursor.self) else { return noErr }
    if fixtureSilent.load(ordering: .relaxed) { return noErr } // HAL supplies zero-filled buffers.
    let buffers = UnsafeMutableAudioBufferListPointer(output)
    guard let first = buffers.first, first.mNumberChannels > 0 else { return noErr }
    let count = Int(first.mDataByteSize) / 4 / Int(first.mNumberChannels)
    let start = cursor.pointee.position
    let n = min(count, cursor.pointee.count - start)
    guard n > 0 else { return noErr }  // HAL zero-fills the rest, including the soak.
    for index in 0..<min(buffers.count, cursor.pointee.bufferCount) {
        let buffer = buffers[index]
        let channels = Int(buffer.mNumberChannels)
        guard channels > 0, let out = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
        let available = Int(buffer.mDataByteSize) / 4 / channels
        for i in 0..<min(n, available) {
            for c in 0..<min(2, channels) { out[i * channels + c] = cursor.pointee.samples[start + i] }
        }
    }
    cursor.pointee.position += n
    return noErr
}

enum DeviceTone {
    static func play(on uid: String, sustain: Bool, frequency: Double? = nil, level: Double = 0.002, noise: Bool = false) async throws {
        guard let device = ProbeHAL.list(UInt32(kAudioObjectSystemObject), kAudioHardwarePropertyDevices).first(where: {
            ProbeHAL.name($0, kAudioDevicePropertyDeviceUID) == uid
        }) else { throw ProbeError("Fixture output is unavailable") }
        guard let stream = ProbeHAL.list(device, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput).first else {
            throw ProbeError("Fixture output has no stream")
        }
        var address = ProbeHAL.property(stream, kAudioStreamPropertyVirtualFormat)
        var format = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try ProbeHAL.check(AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format), "Read fixture output format")
        guard format.mFormatID == kAudioFormatLinearPCM, format.mBitsPerChannel == 32,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0, format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
              (8000...192000).contains(format.mSampleRate) else { throw ProbeError("Fixture output requires native Float32 PCM") }
        let count = Int(format.mSampleRate * (sustain ? 0.4 : 10))
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: count)
        defer { samples.deallocate() }
        // Noise is uncorrelated with a delayed copy of itself, so two copies playing at
        // once always measure louder. A tone can cancel against its own delay.
        var generator = SystemRandomNumberGenerator()
        for i in 0..<count {
            if noise { samples[i] = Float(level * 1.732 * Double.random(in: -1...1, using: &generator)); continue }
            let t = Double(i) / format.mSampleRate
            samples[i] = Float(level * (frequency.map { sin(2 * .pi * $0 * t) } ?? TestTone.wave(t)))
        }
        let cursor = UnsafeMutablePointer<ToneCursor>.allocate(capacity: 1)
        let planar = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        let buffers = planar ? min(2, Int(format.mChannelsPerFrame)) : 1
        cursor.initialize(to: ToneCursor(samples: UnsafePointer(samples), count: count, bufferCount: buffers))
        defer { cursor.deinitialize(count: 1); cursor.deallocate() }
        let signals = [(SIGUSR1, true), (SIGUSR2, false)].map { number, silent in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { fixtureSilent.store(silent, ordering: .relaxed) }
            source.resume()
            return source
        }
        defer { signals.forEach { $0.cancel() } }
        var io: AudioDeviceIOProcID?
        try ProbeHAL.check(AudioDeviceCreateIOProcID(device, writeTone, cursor, &io), "Register fixture writer")
        guard let io else { throw ProbeError("Missing fixture writer") }
        defer { AudioDeviceDestroyIOProcID(device, io) }
        try ProbeHAL.check(AudioDeviceStart(device, io), "Start fixture writer")
        defer { AudioDeviceStop(device, io) }
        let transport = [(SIGHUP, false), (SIGURG, true)].map { number, run in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { _ = run ? AudioDeviceStart(device, io) : AudioDeviceStop(device, io) }
            source.resume()
            return source
        }
        defer { transport.forEach { $0.cancel() } }
        try await Task.sleep(for: .seconds(sustain ? 75 : 12))
    }
}
