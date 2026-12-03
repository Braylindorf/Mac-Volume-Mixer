import CoreAudio
import Synchronization
import Testing
@testable import MixerEngine

@Suite(.serialized) struct ReplayBridgeTests {
    @Test func ringWrapAndOverrunPreserveUnreadSamples() {
        let ring = AudioRing(minimum: 7)
        #expect(ring.capacity == 8)
        #expect(ring.beginWrite(6) == 0)
        for i in 0..<6 { ring.put(StereoFrame(Float(i), -Float(i)), at: i) }
        ring.written.store(6, ordering: .releasing)
        #expect(ring.beginWrite(3) == nil)
        #expect(ring.overruns.load(ordering: .relaxed) == 1)
        ring.released.store(3, ordering: .releasing)
        #expect(ring.beginWrite(5) == 6)
        for i in 6..<11 { ring.put(StereoFrame(Float(i), -Float(i)), at: i) }
        for i in 3..<11 { #expect(ring.samples[i] == StereoFrame(Float(i), -Float(i))) }
    }

    @Test(arguments: [-0.001, 0.0008])
    func independentClocksConvergeWithoutSlips(skew: Double) {
        var servo = DriftController()
        let dt = 512.0 / 48000
        var error = 0.0, high = 0.0
        for block in 0..<30000 {
            let batching = Double(block % 5 - 2) * 0.0005
            let rate = servo.correction(errorSeconds: error + batching, duration: dt)
            error += (skew - rate) * dt
            high = max(high, abs(error))
        }
        #expect(high < 0.002)
        #expect(abs(error) < 0.00001)
        #expect(abs(servo.integral - skew) < 0.00001)
    }

    @Test(arguments: [-0.001, 0.001])
    func batchedIndependentClocksKeepFilterHistory(skew: Double) {
        let inputRate = 44100.0, outputRate = 48000.0
        let ratio = inputRate / outputRate, duration = 512 / outputRate
        let target = ReplayBridge.targetDepth(frames: 512, ratio: ratio, captureBlock: 64, halfFilter: 16)
        var reader: Double?, servo = DriftController()
        var minimum = Int.max, maximum = 0
        // More than five minutes, including fractional nominal rates and periodic wake jitter.
        for block in 1...30000 {
            let produced = Double(block * 512) * ratio * (1 + skew) + 45 * sin(Double(block) / 7)
            let end = Int(produced / 64) * 64
            guard end >= target + 16 else { continue }
            let start = reader ?? Double(end - target)
            let depth = end - Int(start)
            minimum = min(minimum, depth)
            maximum = max(maximum, depth)
            let correction = servo.correction(errorSeconds: Double(depth - target) / inputRate, duration: duration)
            reader = start + 512 * ratio * (1 + correction)
        }
        #expect(minimum >= Int(ceil(512 * ratio * 1.005)) + 16)
        #expect(maximum <= target + 160)
    }

    @Test func resamplerPreservesStereoAndRejectsAliasedBand() {
        let table = SincKernelCache().table(ratio: 2)
        defer { withExtendedLifetime(table) {} }
        let kernel = table.kernel
        let ring = AudioRing(minimum: 256)
        for i in 0..<256 {
            let t = Double(i) / 96000
            ring.put(.init(Float(sin(2 * .pi * 5000 * t)), Float(sin(2 * .pi * 34000 * t))), at: i)
        }
        for i in 40..<100 {
            let position = 2 * Double(i) + 0.41
            let sample = kernel.sample(ring, position: position)
            #expect(abs(sample.x - Float(sin(2 * .pi * 5000 * position / 96000))) < 0.0002)
            #expect(abs(sample.y) < 0.001)
        }
    }

    @Test func cacheSharesQuantizedRatiosAndLeavesUnusedTablesUnowned() {
        let cache = SincKernelCache()
        let table = cache.table(ratio: 2)
        #expect(table === cache.table(ratio: 96000.0 / 48000))
        #expect(table.kernel.coefficients == cache.table(ratio: 192000.0 / 96000).kernel.coefficients)
        #expect(table === cache.table(ratio: 1.999999))
        #expect(table !== cache.table(ratio: 2.000001))

        let fullBand = cache.table(ratio: 1)
        #expect(fullBand === cache.table(ratio: 44100.0 / 48000))
        #expect(fullBand.kernel.fullBand)
        #expect(!cache.table(ratio: 1.000001).kernel.fullBand)

        weak var unused: SincKernelTable?
        do {
            let temporary = cache.table(ratio: 1.25)
            unused = temporary
            #expect(unused === cache.table(ratio: 1.25))
        }
        #expect(unused == nil)
        let rebuilt = cache.table(ratio: 1.25)
        #expect(rebuilt === cache.table(ratio: 1.25))
        #expect(table === cache.table(ratio: 2))
    }

    @Test func bridgesShareTableAndRetainItAfterCacheGoesAway() {
        let channel = Channel(buffer: 0, offset: 0)
        let controls = Controls(gain: 1)
        var state = RenderState(parameters: controls.pointer, inputL: channel, inputR: channel,
                                outputL: channel, outputR: channel, wakePort: 0, rampFrames: 240)
        weak var owner: SincKernelTable?
        withUnsafeMutablePointer(to: &state) { state in
            func makeBridge(_ table: SincKernelTable, rate: Double) -> ReplayBridge {
                ReplayBridge(state: state, inputL: channel, inputR: channel, inputRate: rate, outputRate: rate / 2,
                             captureBlock: 128, outputBlock: 128, maxOutputFrames: 128, captureDomain: 0,
                             outputDomain: 0, kernelTable: table)
            }
            let first: ReplayBridge
            do {
                let cache = SincKernelCache()
                let table = cache.table(ratio: 96000.0 / 48000)
                owner = table
                first = makeBridge(table, rate: 96000)
                let second = makeBridge(cache.table(ratio: 192000.0 / 96000), rate: 192000)
                #expect(first.kernel.coefficients == second.kernel.coefficients)
            }
            #expect(owner != nil)
            for i in 0..<first.ring.capacity { first.ring.put(StereoFrame(0.5, -1), at: i) }
            let sample = first.kernel.sample(first.ring, position: 40.5)
            #expect(abs(sample.x - 0.5) < 0.000001)
            #expect(abs(sample.y + 1) < 0.000001)
        }
        #expect(owner == nil)
    }

    @Test(arguments: [48000.0, 192000.0])
    func callModeDownsamplingPreservesVoiceBandAndRejectsAliasing(inputRate: Double) {
        let ratio = inputRate / 8000
        let table = SincKernelCache().table(ratio: ratio)
        defer { withExtendedLifetime(table) {} }
        let kernel = table.kernel
        #expect(kernel.taps == (ratio == 6 ? 192 : 384))
        #expect(kernel.taps.isMultiple(of: 32))
        #expect(SincKernel.phases * kernel.taps * MemoryLayout<Float>.stride <= 3 * 1024 * 1024)

        let ring = AudioRing(minimum: 2048)
        for i in 0..<ring.capacity {
            let time = Double(i) / inputRate
            ring.put(StereoFrame(Float(sin(2 * .pi * 1500 * time)), Float(sin(2 * .pi * 4400 * time))), at: i)
        }
        var passbandError: Float = 0
        var stopbandPeak: Float = 0
        for i in 0..<64 {
            let position = Double(kernel.half + 8) + ratio * Double(i) + Double(i % 7) / 7
            let sample = kernel.sample(ring, position: position)
            let expected = Float(sin(2 * .pi * 1500 * position / inputRate))
            passbandError = sample.x.isFinite ? max(passbandError, abs(sample.x - expected)) : .infinity
            stopbandPeak = sample.y.isFinite ? max(stopbandPeak, abs(sample.y)) : .infinity
        }
        #expect(passbandError < 0.006)
        #expect(stopbandPeak < 0.006)
    }

    @Test func maximumDeviceRateRatioStillFitsTheTapLimit() {
        let table = SincKernelCache().table(ratio: 768000.0 / 8000)
        defer { withExtendedLifetime(table) {} }
        let kernel = table.kernel
        #expect(kernel.taps == 384)
        let ring = AudioRing(minimum: kernel.taps)
        for i in 0..<ring.capacity { ring.put(StereoFrame(1, -0.5), at: i) }
        for position in [0.0, 0.5, Double(ring.capacity) - 0.25] {
            let sample = kernel.sample(ring, position: position)
            #expect(abs(sample.x - 1) < 0.000001)
            #expect(abs(sample.y + 0.5) < 0.000001)
        }
    }

    @Test func captureBlockScalesWithPeriodAndRespectsHALRange() {
        let range = AudioValueRange(mMinimum: 32, mMaximum: 2048)
        let examples: [(capture: Double, output: Double, block: Int, half: Int, expected: UInt32)] = [
            (48000, 48000, 128, 16, 64),
            (48000, 48000, 512, 16, 128),
            (44100, 44100, 512, 16, 128),
            (48000, 48000, 1024, 16, 96),
            (96000, 48000, 128, 32, 128),
            (192000, 48000, 128, 64, 256),
            (192000, 48000, 512, 64, 512),
            (48000, 8000, 128, 96, 128),
            (192000, 8000, 128, 192, 576)
        ]
        for example in examples {
            let block = TapPath.preferredCaptureBlock(captureRate: example.capture, outputRate: example.output,
                                                      outputBlock: example.block, halfFilter: example.half, range: range)
            #expect(block == example.expected, "Capture sizing for \(example)")
            let depth = ReplayBridge.targetDepth(frames: example.block, ratio: example.capture / example.output,
                                                 captureBlock: Int(block ?? 0), halfFilter: example.half)
            #expect(Double(depth) / example.capture <= 0.026)
        }

        func preferred(min: Double, max: Double, outputBlock: Int = 512) -> UInt32? {
            TapPath.preferredCaptureBlock(captureRate: 48000, outputRate: 48000, outputBlock: outputBlock,
                                         halfFilter: 16, range: AudioValueRange(mMinimum: min, mMaximum: max))
        }
        #expect(preferred(min: 160.5, max: 512) == 161)
        #expect(preferred(min: 32, max: 95.5) == 95)
        #expect(preferred(min: 256, max: 256) == 256)
        #expect(preferred(min: 63.25, max: 63.75) == nil)
        #expect(preferred(min: 32, max: .nan) == nil)
        #expect(preferred(min: 65537, max: 131072) == nil)
        // When the output alone exceeds the latency budget, retain the baseline quantum.
        #expect(preferred(min: 32, max: 512, outputBlock: 2048) == 64)
    }

    @Test(arguments: [48000.0, 192000.0])
    func batchedCallModeReplayKeepsEnoughRingHistory(inputRate: Double) throws {
        let outputRate = 8000.0, frames = 128, maximum = 160
        let ratio = inputRate / outputRate
        let table = SincKernelCache().table(ratio: ratio)
        let block = try #require(TapPath.preferredCaptureBlock(captureRate: inputRate, outputRate: outputRate,
                                                              outputBlock: maximum, halfFilter: table.kernel.half,
                                                              range: AudioValueRange(mMinimum: 32, mMaximum: 1024)))
        let captureBlock = Int(block)
        let channel = Channel(buffer: 0, offset: 0)
        let controls = Controls(gain: 1)
        var state = RenderState(parameters: controls.pointer, inputL: channel, inputR: channel,
                                outputL: channel, outputR: channel, wakePort: 0, rampFrames: 40)
        try withUnsafeMutablePointer(to: &state) { state in
            let bridge = ReplayBridge(state: state, inputL: channel, inputR: channel, inputRate: inputRate,
                                      outputRate: outputRate, captureBlock: captureBlock, outputBlock: frames,
                                      maxOutputFrames: maximum, captureDomain: 0, outputDomain: 1, kernelTable: table)
            let target = ReplayBridge.targetDepth(frames: frames, ratio: ratio, captureBlock: captureBlock,
                                                 halfFilter: bridge.kernel.half)
            let startup = (target + bridge.kernel.half + captureBlock - 1) / captureBlock * captureBlock
            var reader = BridgeReader()
            var end = 0
            var peakError: Float = 0
            let cycles = 32
            for cycle in 0..<cycles {
                let jitter = captureBlock / 3 * (cycle % 3 - 1)
                let incoming = startup + Int(Double(cycle * frames) * ratio * 1.0008) + (cycle == 0 ? 0 : jitter)
                while end + captureBlock <= incoming {
                    let reservation = bridge.ring.beginWrite(captureBlock)
                    let start = try #require(reservation)
                    end = start + captureBlock
                    for i in start..<end { bridge.ring.put(StereoFrame(1, -0.5), at: i) }
                    bridge.ring.written.store(end, ordering: .releasing)
                }
                _ = bridge.pull(&reader, frames: frames, audible: true)
                let sample = bridge.scratch[frames - 1]
                peakError = max(peakError, abs(sample.x - 1), abs(sample.y + 0.5))
            }
            #expect(end > bridge.ring.capacity)
            #expect(peakError < 0.000001)
            #expect(bridge.statistics().callbacks == cycles)
            #expect(bridge.statistics().underruns == 0)
            #expect(bridge.statistics().overruns == 0)
        }
    }

    @Test func startupAndRecoveryFadeFromSilence() {
        let channel = Channel(buffer: 0, offset: 0)
        let controls = Controls(gain: 1)
        let state = UnsafeMutablePointer<RenderState>.allocate(capacity: 1)
        state.initialize(to: RenderState(parameters: controls.pointer, inputL: channel, inputR: channel,
                                        outputL: channel, outputR: channel, wakePort: 0, rampFrames: 240))
        defer { state.deinitialize(count: 1); state.deallocate() }
        let bridge = ReplayBridge(state: state, inputL: channel, inputR: channel, inputRate: 48000, outputRate: 48000,
                                  captureBlock: 128, outputBlock: 512, maxOutputFrames: 512, captureDomain: 0, outputDomain: 0,
                                  kernelTable: SincKernelCache().table(ratio: 1))
        var reader = BridgeReader()
        _ = bridge.pull(&reader, frames: 512, audible: true)
        #expect(bridge.scratch[511] == .zero && reader.position == nil)
        func fill(_ start: Int) {
            for i in start..<(start + 1024) { bridge.ring.put(StereoFrame(repeating: 1), at: i) }
            bridge.ring.written.store(start + 1024, ordering: .releasing)
        }
        fill(0)
        _ = bridge.pull(&reader, frames: 512, audible: true)
        #expect(bridge.scratch[0].x < 0.012 && bridge.scratch[511].x > 0.99)
        _ = bridge.pull(&reader, frames: 512, audible: true)
        #expect(reader.position == nil && bridge.scratch[0].x > 0.98 && bridge.scratch[511] == .zero)
        #expect(bridge.underruns.load(ordering: .relaxed) == 1)
        for _ in 0..<10 { _ = bridge.pull(&reader, frames: 512, audible: true) }
        let starved = state.pointee.captureStarved.load(ordering: .acquiring)
        #expect(starved)
        fill(1024)
        _ = bridge.pull(&reader, frames: 512, audible: true)
        #expect(reader.position != nil && bridge.scratch[0].x < 0.012 && bridge.scratch[511].x > 0.99)
        // A full ring can contain a time discontinuity. The consumer must release it
        // before the producer may refill. Never splice across the lost interval.
        bridge.ring.overruns.wrappingAdd(1, ordering: .releasing)
        _ = bridge.pull(&reader, frames: 512, audible: true)
        #expect(reader.position == nil && bridge.scratch[511] == .zero)
        #expect(bridge.ring.released.load(ordering: .acquiring) == 2048)
    }
}
