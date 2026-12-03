import CoreAudio
import Darwin
import MixerKit
import Synchronization

enum DSP {
    /// A half-loudness step is approximately −10 dB. v^1.66 gives −10 dB at 0.5,
    /// exact silence at zero and unity at one. Above unity the boost is linear (+6 dB max).
    static func gain(_ volume: Float) -> Float {
        let v = MixerLimits.clamp(volume)
        return v < 1 ? powf(v, 1.660964) : v
    }

    /// Unity and attenuation are bit-transparent. When boosting, a C1 rational knee
    /// maps the last 10% of headroom asymptotically to full scale without look-ahead.
    @inline(__always) static func sample(_ input: Float, gain: Float) -> Float {
        let value = input * gain
        let magnitude = abs(value)
        guard gain > 1 else { return value }
        // Open the knee continuously from zero width as a ramp crosses unity.
        let headroom = 0.1 * min(1, gain - 1)
        let knee = 1 - headroom
        guard magnitude > knee else { return value }
        let over = magnitude - knee
        return copysignf(knee + headroom * over / (headroom + over), value)
    }
}

struct Ramp {
    var current: Float = 1
    private(set) var target: Float = 1
    var remaining = 0
    private var step: Float = 0
    /// Settled at zero: with the gain still zero, every next() is exactly zero.
    var isSilent: Bool { current == 0 && remaining == 0 }

    mutating func move(to value: Float, frames: Int) {
        guard value != target else { return }
        target = value
        remaining = max(1, frames)
        step = (target - current) / Float(remaining)
    }

    @inline(__always) mutating func next() -> Float {
        if remaining > 0 {
            remaining &-= 1
            current = remaining == 0 ? target : current + step
        }
        return current
    }
}

struct Parameters: ~Copyable {
    let gain: Atomic<Float>
    let meter = Atomic<Bool>(false)
    let peaks = Atomic<UInt64>(0)
    init(gain: Float) { self.gain = Atomic(gain) }
}

/// The box owns stable storage until all paths using it have stopped. Every shared field
/// is atomic. The render thread sees only the pointer, never a Swift object reference.
final class Controls: @unchecked Sendable, Equatable {
    static func == (lhs: Controls, rhs: Controls) -> Bool { lhs === rhs }
    let pointer: UnsafeMutablePointer<Parameters>
    init(gain: Float) {
        pointer = .allocate(capacity: 1)
        pointer.initialize(to: Parameters(gain: gain))
    }
    deinit { pointer.deinitialize(count: 1); pointer.deallocate() }
    var level: StereoLevel {
        let pair = pointer.pointee.peaks.load(ordering: .relaxed)
        return StereoLevel(left: Float(bitPattern: UInt32(truncatingIfNeeded: pair)),
                           right: Float(bitPattern: UInt32(truncatingIfNeeded: pair >> 32)))
    }
}

struct Channel: Equatable {
    var buffer: Int
    var offset: Int
    var format = PCMFormat.native
    static func locate(_ channel: Int, in counts: [Int]) -> Self? {
        var offset = channel
        for (index, count) in counts.enumerated() {
            if offset >= 0 && offset < count { return Self(buffer: index, offset: offset) }
            offset -= count
        }
        return nil
    }

    @inline(__always) func view(_ list: UnsafePointer<AudioBufferList>) -> Samples? {
        guard UInt32(buffer) < list.pointee.mNumberBuffers else { return nil }
        // AudioBufferList ends in a variable-length inline array, with native alignment.
        let first = UnsafeRawPointer(list).advanced(by: MemoryLayout<AudioBufferList>.stride - MemoryLayout<AudioBuffer>.stride)
            .assumingMemoryBound(to: AudioBuffer.self)
        let block = first[buffer]
        let stride = Int(block.mNumberChannels)
        guard stride > offset, let raw = block.mData else { return nil }
        return Samples(data: raw.advanced(by: offset * format.bytes), stride: stride * format.bytes,
                       frames: Int(block.mDataByteSize) / format.bytes / stride, format: format)
    }
}

private protocol SampleAccess {
    func read(_ frame: Int) -> Float
    func write(_ value: Float, _ frame: Int)
}

struct Samples: SampleAccess {
    let data: UnsafeMutableRawPointer
    let stride: Int
    let frames: Int
    let format: PCMFormat
    @inline(__always) func read(_ frame: Int) -> Float { format.read(data.advanced(by: frame &* stride)) }
    @inline(__always) func write(_ value: Float, _ frame: Int) { format.write(value, data.advanced(by: frame &* stride)) }

    @inline(__always) var nativeFloat: NativeFloatSamples? {
        guard format.isNativeFloat32 else { return nil }
        return NativeFloatSamples(data: data, stride: stride)
    }
}

struct NativeFloatSamples: SampleAccess {
    let data: UnsafeMutableRawPointer
    let stride: Int

    // Both HAL buffers and the interleaved StereoFrame replay scratch use this view.
    // Keep the original memory binding and alignment requirements of the PCM path.
    @inline(__always) func read(_ frame: Int) -> Float {
        data.loadUnaligned(fromByteOffset: frame &* stride, as: Float.self)
    }

    @inline(__always) func write(_ value: Float, _ frame: Int) {
        data.storeBytes(of: value, toByteOffset: frame &* stride, as: Float.self)
    }
}

struct RenderState: ~Copyable {
    let parameters: UnsafeMutablePointer<Parameters>
    let inputL: Channel
    let inputR: Channel
    let outputL: Channel?
    let outputR: Channel?
    let wakePort: mach_port_t
    let rampFrames: Int
    let mode = Atomic<Int>(0) // 0 passive, 1 replay
    // Written only by the render thread; each edge to true wakes the hardware queue.
    let flowing = Atomic<Bool>(false) // capture is feeding replay
    let quiet = Atomic<Bool>(false)   // the app has been near silent for 100 ms
    let invalidLayout = Atomic<Bool>(false)
    let captureStarved = Atomic<Bool>(false)
    let latencyTicks = Atomic<Int64>(.min)
    // Only the IOProc writes these.
    var ramp = Ramp()
    var signalledQuiet = false
    var quietFrames = 0
    var silentFrames = 0
}

/// A bounded, zero-timeout Mach message on state edges. The dispatch source drains this
/// mailbox on the hardware queue. A full mailbox already has a pending wake. No worker
/// polls, and the audio callback never waits for the receiver.
@inline(__always) func wake(_ port: mach_port_t) {
    guard port != MACH_PORT_NULL else { return }
    var header = mach_msg_header_t()
    header.msgh_bits = UInt32(MACH_MSG_TYPE_MAKE_SEND)
    header.msgh_remote_port = port
    header.msgh_size = UInt32(MemoryLayout<mach_msg_header_t>.size)
    _ = mach_msg(&header, MACH_SEND_MSG | MACH_SEND_TIMEOUT, header.msgh_size, 0, 0, 0, 0)
}

/// −66 dBFS. Below this, a switch between replay and the app's own playback is inaudible.
let quietFloor: Float = 0.0005

func badLayout(_ state: UnsafeMutablePointer<RenderState>) {
    if !state.pointee.invalidLayout.exchange(true, ordering: .relaxed) { wake(state.pointee.wakePort) }
}

// This C function pointer captures nothing. HAL supplies zero-filled output buffers.
// No arrays, reference counting, logging, dispatch closures or Objective-C on this path.
let mixerIOProc: AudioDeviceIOProc = { _, _, input, inputTime, output, outputTime, context in
    guard let state = context?.assumingMemoryBound(to: RenderState.self) else { return noErr }
    let mode = state.pointee.mode.load(ordering: .acquiring)
    return renderBlock(input: input, inputTime: inputTime, output: output, outputTime: outputTime, state: state, mode: mode)
}

func renderBlock(input: UnsafePointer<AudioBufferList>, inputTime: UnsafePointer<AudioTimeStamp>,
                 output: UnsafeMutablePointer<AudioBufferList>, outputTime: UnsafePointer<AudioTimeStamp>,
                 state: UnsafeMutablePointer<RenderState>, mode: Int, gain requested: Float? = nil) -> OSStatus {
    let parameters = state.pointee.parameters
    let meter = parameters.pointee.meter.load(ordering: .relaxed)
    guard let left = state.pointee.inputL.view(input), let right = state.pointee.inputR.view(input),
          left.frames > 0, right.frames == left.frames else { badLayout(state); return noErr }
    let outL = state.pointee.outputL?.view(UnsafePointer(output))
    let outR = state.pointee.outputR?.view(UnsafePointer(output))
    if state.pointee.outputL != nil &&
        (outL?.frames != left.frames || outR?.frames != left.frames) { badLayout(state); return noErr }

    // A passive replay path already follows the slider, so replay resumes at the right level.
    let gain: Float = state.pointee.outputL == nil ? 1 : requested ?? parameters.pointee.gain.load(ordering: .relaxed)
    var ramp = state.pointee.ramp
    ramp.move(to: gain, frames: state.pointee.rampFrames)
    let monoOutput = state.pointee.outputL == state.pointee.outputR
    let nativeOutL = outL?.nativeFloat, nativeOutR = outR?.nativeFloat
    let observation: (peakL: Float, peakR: Float, sawInput: Bool, audible: Bool)
    if let nativeL = left.nativeFloat, let nativeR = right.nativeFloat,
       mode == 0 || ((outL == nil || nativeOutL != nil) && (outR == nil || nativeOutR != nil)) {
        observation = renderSamples(nativeL, nativeR, outL: nativeOutL, outR: nativeOutR,
                                    frames: left.frames, ramp: &ramp, mode: mode, meter: meter, monoOutput: monoOutput)
    } else {
        observation = renderSamples(left, right, outL: outL, outR: outR,
                                    frames: left.frames, ramp: &ramp, mode: mode, meter: meter, monoOutput: monoOutput)
    }
    state.pointee.ramp = ramp
    let (peakL, peakR, sawInput, audible) = observation
    if meter {
        parameters.pointee.peaks.store(UInt64(peakL.bitPattern) | UInt64(peakR.bitPattern) << 32, ordering: .relaxed)
    }
    // Consent can be revoked during replay. A quarter-second transition to digital
    // silence wakes a fresh TCC check once; a legitimately silent app stays muted.
    if mode == 1 && !sawInput {
        let threshold = state.pointee.rampFrames * 50
        if state.pointee.silentFrames < threshold {
            state.pointee.silentFrames += left.frames
            if state.pointee.silentFrames >= threshold { wake(state.pointee.wakePort) }
        }
    } else { state.pointee.silentFrames = 0 }
    if mode != 0, outputTime.pointee.mFlags.contains(.hostTimeValid), inputTime.pointee.mFlags.contains(.hostTimeValid) {
        let delta = Int64(bitPattern: outputTime.pointee.mHostTime &- inputTime.pointee.mHostTime)
        state.pointee.latencyTicks.store(delta, ordering: .relaxed)
    }
    // An app held in replay at 100% is let go here, where a switch cannot be heard.
    let quietAfter = state.pointee.rampFrames * 20
    if mode != 1 || audible { state.pointee.quietFrames = 0 }
    else if state.pointee.quietFrames < quietAfter { state.pointee.quietFrames += left.frames }
    let quiet = state.pointee.quietFrames >= quietAfter
    if quiet != state.pointee.signalledQuiet {
        state.pointee.signalledQuiet = quiet
        state.pointee.quiet.store(quiet, ordering: .releasing)
        if quiet { wake(state.pointee.wakePort) }
    }
    return noErr
}

// Specialize the same DSP loop for raw Float32 access and for general PCM conversion.
@inline(__always) private func renderSamples<Access: SampleAccess>(
    _ left: Access, _ right: Access, outL: Access?, outR: Access?, frames: Int,
    ramp: inout Ramp, mode: Int, meter: Bool, monoOutput: Bool
) -> (peakL: Float, peakR: Float, sawInput: Bool, audible: Bool) {
    var peakL: Float = 0, peakR: Float = 0
    var sawInput = false, audible = false
    for frame in 0..<frames {
        let scale = ramp.next()
        let rawL = left.read(frame), rawR = right.read(frame)
        sawInput = sawInput || rawL != 0 || rawR != 0
        audible = audible || abs(rawL) >= quietFloor || abs(rawR) >= quietFloor
        let l = DSP.sample(rawL, gain: scale)
        let r = DSP.sample(rawR, gain: scale)
        if mode != 0, let outL, let outR {
            if monoOutput { outL.write((l + r) * 0.5, frame) }
            else {
                outL.write(l, frame)
                outR.write(r, frame)
            }
        }
        // Meter what is heard: the app's own playback until replay takes over.
        if meter { peakL = max(peakL, abs(mode == 0 ? rawL : l)); peakR = max(peakR, abs(mode == 0 ? rawR : r)) }
    }
    return (peakL, peakR, sawInput, audible)
}

final class RenderMailbox {
    let port: mach_port_t
    private let source: DispatchSourceMachReceive
    init(queue: DispatchQueue, receive: @escaping @Sendable () -> Void) throws {
        var name: mach_port_t = 0
        try checked(mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &name), "Create render mailbox")
        port = name
        source = DispatchSource.makeMachReceiveSource(port: name, queue: queue)
        let port = name
        source.setEventHandler {
            // Allow space for the receive trailer. Drain before inspecting the atomics.
            withUnsafeTemporaryAllocation(of: mach_msg_header_t.self, capacity: 5) { storage in
                while mach_msg(storage.baseAddress!, MACH_RCV_MSG | MACH_RCV_TIMEOUT, 0, UInt32(storage.count * MemoryLayout<mach_msg_header_t>.stride),
                               port, 0, 0) == KERN_SUCCESS {}
            }
            receive()
        }
        source.setCancelHandler { mach_port_mod_refs(mach_task_self_, port, MACH_PORT_RIGHT_RECEIVE, -1) }
        source.resume()
    }
    deinit { source.cancel() }
}
