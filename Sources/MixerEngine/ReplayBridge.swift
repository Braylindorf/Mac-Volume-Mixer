import CoreAudio
import Darwin
import simd
import Synchronization

typealias StereoFrame = SIMD2<Float>

/// The producer never overwrites unread history. The consumer releases frames only after
/// convolution. Release/acquire publishes the samples in both directions, once per block.
struct AudioRing: ~Copyable {
    let samples: UnsafeMutablePointer<StereoFrame>
    let capacity: Int
    let written = Atomic<Int>(0)
    let released = Atomic<Int>(0)
    let overruns = Atomic<Int>(0)
    /// Every published frame from here on is digital silence. Int.max while there is signal,
    /// and until a producer says otherwise. Written before `written` is released, so a
    /// consumer that has acquired `written` reads a value at least that new. A newer one is
    /// Int.max or a later frame, which only sends the consumer to the full convolution.
    let silentFrom = Atomic<Int>(Int.max)

    init(minimum: Int) {
        capacity = 1 << (Int.bitWidth - (minimum - 1).leadingZeroBitCount)
        samples = .allocate(capacity: capacity * 2)
        samples.initialize(repeating: .zero, count: capacity * 2)
    }
    deinit { samples.deallocate() }

    @inline(__always) func beginWrite(_ count: Int) -> Int? {
        let start = written.load(ordering: .relaxed)
        guard count <= capacity - (start - released.load(ordering: .acquiring)) else {
            overruns.wrappingAdd(1, ordering: .releasing)
            return nil
        }
        return start
    }

    @inline(__always) func put(_ sample: StereoFrame, at frame: Int) {
        let index = frame & (capacity &- 1)
        samples[index] = sample
        // Mirrored storage keeps the resampler's entire filter contiguous across wrap.
        // Both halves fit in the allocation, so index + capacity fits in Int.
        samples[index &+ capacity] = sample
    }

    /// Publish a written block. `bits` is the OR of its sample bit patterns, so −0 is silence
    /// and a NaN or denormal is not. Stores `silentFrom` only when sound starts or stops.
    @inline(__always) func publish(from start: Int, to end: Int, bits: SIMD2<UInt32>) {
        let silent = (bits.x | bits.y) << 1 == 0
        let since = silentFrom.load(ordering: .relaxed)
        if silent != (since != .max) { silentFrom.store(silent ? start : .max, ordering: .relaxed) }
        written.store(end, ordering: .releasing)
    }
}

/// Low-pass the batch-quantized depth before adjusting the read rate. A stable clock
/// offset is absorbed by the integral term. No integer-frame slips or phase resets.
struct DriftController {
    var filteredError = 0.0
    var integral = 0.0
    mutating func correction(errorSeconds: Double, duration: Double) -> Double {
        filteredError += min(1, duration / 0.3) * (errorSeconds - filteredError)
        integral = max(-0.003, min(0.003, integral + filteredError * duration * 0.22))
        return max(-0.005, min(0.005, 1.6 * filteredError + integral))
    }
}

/// Nonowning, immutable view of a coefficient table. The bridge retains its owner
/// separately, so convolution only touches scalars and raw sample memory.
struct SincKernel: BitwiseCopyable {
    static var phases: Int { 2048 }
    let half: Int
    let taps: Int
    let fullBand: Bool
    let coefficients: UnsafePointer<Float>

    @inline(__always) func sample(_ ring: borrowing AudioRing, position: Double) -> StereoFrame {
        let whole = position.rounded(.towardZero)
        let frame = Int(whole)
        // A valid position is nonnegative, so the fraction scaled by 2048 is in
        // [0, 2048). The SIMD truncating conversion needs no second range check.
        let phase = Int(simd_long(SIMD2((position - whole) * Double(Self.phases), 0)).x)
        let mask = ring.capacity &- 1 // capacity is positive.
        if fullBand && phase == 0 { return ring.samples[frame & mask] }
        // Phase is in 0..<phases for a nonnegative position, and all rows fit.
        let row = coefficients + (phase &* taps)
        // Frame is nonnegative and half >= 16, so both operations fit in Int.
        let input = ring.samples + ((frame &- half &+ 1) & mask)
        var a = SIMD4<Float>.zero, b = SIMD4<Float>.zero
        var tap = 0
        // Work on two stereo taps per vector. Rows stay compact, and the mirrored
        // input window is contiguous even when its start is only 8-byte aligned.
        // taps is a positive multiple of 32, so each group has four full taps.
        while tap < taps {
            let weights = UnsafeRawPointer(row + tap).loadUnaligned(as: SIMD4<Float>.self)
            let first = UnsafeRawPointer(input + tap).loadUnaligned(as: SIMD4<Float>.self)
            let second = UnsafeRawPointer(input + (tap &+ 2)).loadUnaligned(as: SIMD4<Float>.self)
            a = a.addingProduct(first, SIMD4(weights.x, weights.x, weights.y, weights.y))
            b = b.addingProduct(second, SIMD4(weights.z, weights.z, weights.w, weights.w))
            tap &+= 4
        }
        let pairs = a + b
        return pairs.lowHalf + pairs.highHalf
    }
}

/// Owns the normalized Blackman-windowed sinc coefficients off the IO threads.
final class SincKernelTable {
    private static let maximumHalfWidth = 192
    let kernel: SincKernel

    fileprivate init(quantizedRatio ratio: Double) {
        let phases = SincKernel.phases
        let fullBand = ratio <= 1
        let idealHalf = 16 * ceil(max(1, ratio))
        let half = Int(min(Double(Self.maximumHalfWidth), idealHalf))
        let taps = half * 2
        let coefficients = UnsafeMutablePointer<Float>.allocate(capacity: taps * phases)
        // A shorter Blackman window widens the transition band. Move the cutoff
        // inward when capped to limit aliasing, while retaining the low voice band.
        let transitionLoss = 2.5 * max(0, 1 / Double(half) - 1 / (16 * max(1, ratio)))
        let cutoff = fullBand ? 1 : max(0.35 / ratio, 0.96 / ratio - transitionLoss)
        for phase in 0..<phases {
            let row = coefficients + phase * taps
            var sum = 0.0
            for tap in 0..<taps {
                let x = Double(tap - half + 1) - Double(phase) / Double(phases)
                let a = Double.pi * x / Double(half)
                let window = 0.42 + 0.5 * cos(a) + 0.08 * cos(2 * a)
                let value = window * (x == 0 ? cutoff : sin(.pi * cutoff * x) / (.pi * x))
                (row + tap).initialize(to: Float(value))
                sum += value
            }
            for tap in 0..<taps { row[tap] /= Float(sum) }
        }
        kernel = SincKernel(half: half, taps: taps, fullBand: fullBand, coefficients: UnsafePointer(coefficients))
    }

    deinit { UnsafeMutablePointer(mutating: kernel.coefficients).deallocate() }
}

/// One cache per hardware session, used only on its serial control queue. Weak
/// entries share active tables across replay paths without retaining idle DSP memory.
final class SincKernelCache {
    private struct Entry {
        weak var table: SincKernelTable?
    }

    private static let ratioSteps = 65536.0
    private var entries: [Int: Entry] = [:]

    func table(ratio: Double) -> SincKernelTable {
        // Upsampling and unity use identical full-band coefficients. Round
        // downsampling ratios up so a bucket never raises the filter cutoff.
        let key = Int(ceil(max(1, ratio) * Self.ratioSteps))
        if let table = entries[key]?.table { return table }
        entries = entries.filter { $0.value.table != nil }
        let table = SincKernelTable(quantizedRatio: Double(key) / Self.ratioSteps)
        entries[key] = Entry(table: table)
        return table
    }
}

struct BridgeReader {
    var position: Double?
    var drift = DriftController()
    var last = StereoFrame.zero
    var fade: Float = 0
    var losses = 0
    var starvedFrames = 0
    var flowing = false
}

package struct ReplayStatistics: Sendable {
    package let inputRate, outputRate: Double
    package let captureBlock, outputBlock, low, high, underruns, overruns, callbacks: Int
    package let captureDomain, outputDomain: UInt32
}

struct ReplayBridge: ~Copyable {
    let state: UnsafeMutablePointer<RenderState>
    let inputL, inputR: Channel
    let inputRate, outputRate, ticksPerInputFrame: Double
    let captureBlock, outputBlock, maxOutputFrames: Int
    let captureDomain, outputDomain: UInt32
    let ring: AudioRing
    let kernel: SincKernel
    private let kernelOwner: Unmanaged<SincKernelTable>
    let scratch: UnsafeMutablePointer<StereoFrame>
    let anchor = Atomic<UInt64>(0)
    let underruns = Atomic<Int>(0)
    let low = Atomic<Int>(Int.max)
    let high = Atomic<Int>(0)
    let callbacks = Atomic<Int>(0)
    var reader = BridgeReader() // output thread only
    var blockedFrames = 0 // capture thread only

    init(state: UnsafeMutablePointer<RenderState>, inputL: Channel, inputR: Channel,
         inputRate: Double, outputRate: Double, captureBlock: Int, outputBlock: Int,
         maxOutputFrames: Int, captureDomain: UInt32, outputDomain: UInt32, kernelTable: SincKernelTable) {
        self.state = state
        self.inputL = inputL
        self.inputR = inputR
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.captureBlock = captureBlock
        self.outputBlock = outputBlock
        self.captureDomain = captureDomain
        self.outputDomain = outputDomain
        self.maxOutputFrames = maxOutputFrames
        let ratio = inputRate / outputRate
        kernelOwner = .passRetained(kernelTable)
        kernel = kernelTable.kernel
        ring = AudioRing(minimum: 4 * (captureBlock + Int(ceil(Double(maxOutputFrames) * ratio)) + kernel.taps))
        scratch = .allocate(capacity: maxOutputFrames)
        scratch.initialize(repeating: .zero, count: maxOutputFrames)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        ticksPerInputFrame = 1e9 / inputRate * Double(tb.denom) / Double(tb.numer)
    }
    // The control queue destroys the bridge after both IOProcs have stopped.
    deinit {
        scratch.deallocate()
        kernelOwner.release()
    }

    func statistics() -> ReplayStatistics {
        ReplayStatistics(inputRate: inputRate, outputRate: outputRate, captureBlock: captureBlock,
                         outputBlock: outputBlock, low: low.load(ordering: .relaxed), high: high.load(ordering: .relaxed),
                         underruns: underruns.load(ordering: .relaxed), overruns: ring.overruns.load(ordering: .relaxed),
                         callbacks: callbacks.load(ordering: .relaxed), captureDomain: captureDomain, outputDomain: outputDomain)
    }

    // One destination block plus two producer quanta covers the relative phase of
    // the callbacks and a late capture wake. Keep the filter's future samples too.
    static func targetDepth(frames: Int, ratio: Double, captureBlock: Int, halfFilter: Int) -> Int {
        Int(ceil(Double(frames) * ratio)) + 2 * captureBlock + halfFilter
    }

    /// Return the capture host time of the first output sample, for probe diagnostics.
    /// `discarded` promises that the render block multiplies this whole block by zero. It
    /// still has to see whether the app is making sound, for which the nearest captured
    /// frames do as well as interpolated ones.
    func pull(_ reader: inout BridgeReader, frames: Int, audible: Bool, discarded: Bool = false) -> UInt64 {
        let end = ring.written.load(ordering: .acquiring)
        let losses = ring.overruns.load(ordering: .acquiring)
        let ratio = inputRate / outputRate
        let target = Self.targetDepth(frames: frames, ratio: ratio, captureBlock: captureBlock, halfFilter: kernel.half)
        let fadeStep = Float(1 / (outputRate * 0.002))
        if losses != reader.losses {
            // The producer discarded a block. Drop the discontinuous backlog and
            // fade through silence before reading newly published samples.
            ring.released.store(end, ordering: .releasing)
            reader.position = nil
            reader.losses = losses
        } else if reader.position == nil, end - ring.released.load(ordering: .relaxed) >= target + kernel.half {
            reader.position = Double(end - target)
            reader.drift = DriftController()
        }
        if let start = reader.position {
            let depth = end - Int(start)
            let duration = Double(frames) / outputRate
            let step = ratio * (1 + reader.drift.correction(errorSeconds: Double(depth - target) / inputRate, duration: duration))
            if Int(start + Double(frames - 1) * step) + kernel.half < end {
                var position = start
                var fade = reader.fade
                if Int(start) - kernel.half + 1 >= ring.silentFrom.load(ordering: .relaxed) {
                    // Every frame under the filter is zero, so every result is too. The read
                    // position, drift and fade move on exactly as if it had been computed.
                    scratch.update(repeating: .zero, count: frames)
                    fade = audible ? min(1, fade + Float(frames) * fadeStep) : 0
                    position += Double(frames) * step
                } else if discarded {
                    let mask = ring.capacity &- 1
                    for i in 0..<frames {
                        scratch[i] = ring.samples[Int(position) & mask]
                        position += step
                    }
                    fade = audible ? min(1, fade + Float(frames) * fadeStep) : 0
                } else {
                    for i in 0..<frames {
                        let sample = kernel.sample(ring, position: position)
                        fade = audible ? min(1, fade + fadeStep) : 0
                        // Passive data is metered, but the render block emits no output.
                        scratch[i] = audible ? sample * fade : sample
                        position += step
                    }
                }
                reader.fade = fade
                reader.last = audible ? scratch[frames - 1] : .zero
                reader.starvedFrames = 0
                reader.position = position
                ring.released.store(Int(position) - kernel.half + 1, ordering: .releasing)
                if depth < low.load(ordering: .relaxed) { low.store(depth, ordering: .relaxed) }
                if depth > high.load(ordering: .relaxed) { high.store(depth, ordering: .relaxed) }
                callbacks.wrappingAdd(1, ordering: .relaxed)
                let origin = anchor.load(ordering: .relaxed)
                return origin == 0 ? 0 : origin &+ UInt64(start * ticksPerInputFrame)
            }
            underruns.wrappingAdd(1, ordering: .relaxed)
            reader.position = nil
            ring.released.store(end, ordering: .releasing)
        }
        // If input IO stops while the destination is still running, release the gate.
        // Actual captured digital silence is published normally and never trips this.
        if audible && reader.starvedFrames < Int(outputRate * 0.1) {
            reader.starvedFrames += frames
            if reader.starvedFrames >= Int(outputRate * 0.1) {
                state.pointee.captureStarved.store(true, ordering: .releasing)
                wake(state.pointee.wakePort)
            }
        }
        // Decay from the last output on a real interruption. Startup is already silent.
        let previous = reader.last
        for i in 0..<frames { scratch[i] = previous * max(0, 1 - Float(i + 1) * fadeStep) }
        reader.last = scratch[frames - 1]
        reader.fade = 0
        return 0
    }
}

let captureIOProc: AudioDeviceIOProc = { _, _, input, time, _, _, context in
    guard let bridge = context?.assumingMemoryBound(to: ReplayBridge.self) else { return noErr }
    guard let left = bridge.pointee.inputL.view(input), let right = bridge.pointee.inputR.view(input),
          left.frames > 0, right.frames == left.frames else { badLayout(bridge.pointee.state); return noErr }
    let frames = left.frames
    guard let start = bridge.pointee.ring.beginWrite(frames) else {
        // A stopped destination cannot consume the capture ring. Restore dry sound
        // even if that driver never delivers an abnormal-stop notification.
        let threshold = Int(bridge.pointee.inputRate * 0.1)
        if bridge.pointee.blockedFrames < threshold {
            bridge.pointee.blockedFrames += frames
            if bridge.pointee.blockedFrames >= threshold {
                bridge.pointee.state.pointee.captureStarved.store(true, ordering: .releasing)
                wake(bridge.pointee.state.pointee.wakePort)
            }
        }
        return noErr
    }
    bridge.pointee.blockedFrames = 0
    let end = start + frames
    var bits = SIMD2<UInt32>.zero
    // The checked end bounds every frame in the block.
    if let nativeL = left.nativeFloat, let nativeR = right.nativeFloat {
        for i in 0..<frames {
            let frame = StereoFrame(nativeL.read(i), nativeR.read(i))
            bits |= SIMD2(frame.x.bitPattern, frame.y.bitPattern)
            bridge.pointee.ring.put(frame, at: start &+ i)
        }
    } else {
        for i in 0..<frames {
            let frame = StereoFrame(left.read(i), right.read(i))
            bits |= SIMD2(frame.x.bitPattern, frame.y.bitPattern)
            bridge.pointee.ring.put(frame, at: start &+ i)
        }
    }
    if time.pointee.mFlags.contains(.hostTimeValid) {
        bridge.pointee.anchor.store(time.pointee.mHostTime &- UInt64(Double(start) * bridge.pointee.ticksPerInputFrame), ordering: .relaxed)
    }
    bridge.pointee.ring.publish(from: start, to: end, bits: bits)
    return noErr
}

let playbackIOProc: AudioDeviceIOProc = { _, _, _, _, output, outputTime, context in
    guard let b = context?.assumingMemoryBound(to: ReplayBridge.self) else { return noErr }
    let state = b.pointee.state
    guard let left = state.pointee.outputL?.view(UnsafePointer(output)),
          let right = state.pointee.outputR?.view(UnsafePointer(output)),
          left.frames > 0, left.frames == right.frames, left.frames <= b.pointee.maxOutputFrames else {
        badLayout(state); return noErr
    }
    let mode = state.pointee.mode.load(ordering: .acquiring)
    // One read of the gain decides both whether to resample and what to multiply by, so an
    // unmute between the two cannot ramp up a block that was not resampled.
    let gain = state.pointee.parameters.pointee.gain.load(ordering: .relaxed)
    var reader = b.pointee.reader
    let origin = b.pointee.pull(&reader, frames: left.frames, audible: mode != 0,
                                discarded: mode != 0 && gain == 0 && state.pointee.ramp.isSilent)
    if reader.position != nil, !reader.flowing {
        // The ring is feeding the resampler, so a passive path may take over again.
        reader.flowing = true
        state.pointee.flowing.store(true, ordering: .releasing)
        wake(state.pointee.wakePort)
    }
    b.pointee.reader = reader
    var stamp = AudioTimeStamp()
    stamp.mHostTime = origin
    if origin != 0 { stamp.mFlags = .hostTimeValid }
    var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
        mDataByteSize: UInt32(left.frames * MemoryLayout<StereoFrame>.stride), mData: b.pointee.scratch))
    return renderBlock(input: &input, inputTime: &stamp, output: output, outputTime: outputTime,
                       state: state, mode: mode, gain: gain)
}
