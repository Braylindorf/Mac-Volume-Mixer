import CoreAudio
import Synchronization
import Testing
@testable import MixerEngine

@Suite struct ReplayBridgeTests {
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
        let kernel = SincKernel(ratio: 2)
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

    @Test func startupAndRecoveryFadeFromSilence() {
        let channel = Channel(buffer: 0, offset: 0)
        let controls = Controls(gain: 1)
        let state = UnsafeMutablePointer<RenderState>.allocate(capacity: 1)
        state.initialize(to: RenderState(parameters: controls.pointer, inputL: channel, inputR: channel,
                                        outputL: channel, outputR: channel, wakePort: 0, rampFrames: 240))
        defer { state.deinitialize(count: 1); state.deallocate() }
        let bridge = ReplayBridge(state: state, inputL: channel, inputR: channel, inputRate: 48000, outputRate: 48000,
                                  captureBlock: 128, outputBlock: 512, maxOutputFrames: 512, captureDomain: 0, outputDomain: 0)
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
