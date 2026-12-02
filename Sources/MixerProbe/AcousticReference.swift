import Foundation
import CoreAudio
import Synchronization

/// An opt-in physical reference. Keeps only two narrow-band amplitudes, never microphone samples.
struct ToneDetector {
    let coefficient: Double
    var first = 0.0, second = 0.0

    init(hz: Double, rate: Double) { coefficient = 2 * cos(2 * .pi * hz / rate) }

    mutating func add(_ sample: Double) {
        let next = sample + coefficient * first - second
        second = first
        first = next
    }

    mutating func finish(count: Int) -> Float {
        defer { first = 0; second = 0 }
        return Float(2 * sqrt(max(0, first * first + second * second - coefficient * first * second)) / Double(count))
    }
}

private struct MicrophoneState: ~Copyable {
    let window: Int
    var count = 0
    var a, b: ToneDetector
    let levels = Atomic<UInt64>(0)
    let windows = Atomic<Int>(0)
}

private let analyzeTones: AudioDeviceIOProc = { _, _, inputs, _, _, _, context in
    guard let state = context?.assumingMemoryBound(to: MicrophoneState.self),
          inputs.pointee.mNumberBuffers > 0 else { return noErr }
    let input = inputs.pointee.mBuffers
    guard let samples = input.mData?.assumingMemoryBound(to: Float.self), input.mNumberChannels > 0 else { return noErr }
    for i in stride(from: 0, to: Int(input.mDataByteSize) / 4, by: Int(input.mNumberChannels)) {
        let v = Double(samples[i])
        state.pointee.a.add(v)
        state.pointee.b.add(v)
        state.pointee.count += 1
        if state.pointee.count == state.pointee.window {
            let n = state.pointee.window
            let a = state.pointee.a.finish(count: n), b = state.pointee.b.finish(count: n)
            state.pointee.levels.store(UInt64(a.bitPattern) | UInt64(b.bitPattern) << 32, ordering: .relaxed)
            state.pointee.count = 0
            state.pointee.windows.wrappingAdd(1, ordering: .releasing)
        }
    }
    return noErr
}

final class AcousticReference {
    private let device: UInt32
    private let state: UnsafeMutablePointer<MicrophoneState>
    private var io: AudioDeviceIOProcID?

    init() throws {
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
        state = .allocate(capacity: 1)
        state.initialize(to: MicrophoneState(window: Int(fmt.mSampleRate * 0.1), a: ToneDetector(hz: 500, rate: fmt.mSampleRate),
                                             b: ToneDetector(hz: 1100, rate: fmt.mSampleRate)))
        try ProbeHAL.check(AudioDeviceCreateIOProcID(device, analyzeTones, state, &io), "Register microphone measurement")
        guard let io else { throw ProbeError("Missing microphone IOProc") }
        try ProbeHAL.check(AudioDeviceStart(device, io), "Start microphone measurement")
    }

    @MainActor func read() async throws -> SIMD2<Double> {
        var next = state.pointee.windows.load(ordering: .acquiring) + 2
        var a: [Double] = [], b: [Double] = []
        for _ in 0..<3 {
            try await MixerProbe.until("fresh acoustic window", seconds: 1) { self.state.pointee.windows.load(ordering: .acquiring) >= next }
            let bits = state.pointee.levels.load(ordering: .relaxed)
            a.append(Double(Float(bitPattern: UInt32(truncatingIfNeeded: bits))))
            b.append(Double(Float(bitPattern: UInt32(bits >> 32))))
            next = state.pointee.windows.load(ordering: .acquiring) + 1
        }
        return SIMD2(a.sorted()[1], b.sorted()[1])
    }
    deinit {
        if let io { AudioDeviceStop(device, io); AudioDeviceDestroyIOProcID(device, io) }
        state.deinitialize(count: 1)
        state.deallocate()
    }
}
