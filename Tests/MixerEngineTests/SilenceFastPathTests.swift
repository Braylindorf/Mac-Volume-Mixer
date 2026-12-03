import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import MixerEngine

/// The shortcuts past the resampler must be indistinguishable from running it.
@Suite struct SilenceFastPathTests {
    static let frames = 480, captureBlock = 64

    /// Drives the real IOProcs of one bridge, 44.1 kHz in and 48 kHz out.
    final class Rig {
        let controls: Controls
        let state: UnsafeMutablePointer<RenderState>
        let bridge: UnsafeMutablePointer<ReplayBridge>
        var captured = 0, due = 0.0

        init(gain: Float) {
            controls = Controls(gain: gain)
            let left = Channel(buffer: 0, offset: 0), right = Channel(buffer: 0, offset: 1)
            state = .allocate(capacity: 1)
            state.initialize(to: RenderState(parameters: controls.pointer, inputL: left, inputR: right,
                                             outputL: left, outputR: right, wakePort: 0, rampFrames: 240))
            state.pointee.mode.store(1, ordering: .relaxed)
            bridge = .allocate(capacity: 1)
            bridge.initialize(to: ReplayBridge(state: state, inputL: left, inputR: right, inputRate: 44100, outputRate: 48000,
                                               captureBlock: captureBlock, outputBlock: frames, maxOutputFrames: frames,
                                               captureDomain: 0, outputDomain: 1,
                                               kernelTable: SincKernelCache().table(ratio: 44100.0 / 48000)))
        }
        deinit {
            bridge.deinitialize(count: 1); bridge.deallocate()
            state.deinitialize(count: 1); state.deallocate()
        }

        /// One output block and the input that arrives during it. `full` hides the silence
        /// mark, so the resampler runs.
        func block(full: Bool, signal: (Int) -> StereoFrame) -> [StereoFrame] {
            capture(signal)
            let mark = bridge.pointee.ring.silentFrom.load(ordering: .relaxed)
            if full { bridge.pointee.ring.silentFrom.store(.max, ordering: .relaxed) }
            defer { bridge.pointee.ring.silentFrom.store(mark, ordering: .relaxed) }
            var time = AudioTimeStamp()
            var output = [StereoFrame](repeating: .zero, count: frames)
            output.withUnsafeMutableBytes { bytes in
                var unused = AudioBufferList(), list = list(bytes)
                _ = playbackIOProc(0, &time, &unused, &time, &list, &time, bridge)
            }
            return output
        }

        func capture(_ signal: (Int) -> StereoFrame) {
            due += Double(frames) * 44100 / 48000
            var time = AudioTimeStamp()
            while Double(captured) < due {
                var input = (captured..<captured + captureBlock).map(signal)
                input.withUnsafeMutableBytes { bytes in
                    var list = list(bytes), unused = AudioBufferList()
                    _ = captureIOProc(0, &time, &list, &time, &unused, &time, bridge)
                }
                captured += captureBlock
            }
        }

        private func list(_ bytes: UnsafeMutableRawBufferPointer) -> AudioBufferList {
            AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2,
                mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
        }
    }

    static func tone(_ i: Int) -> StereoFrame { StereoFrame(0.5 * Float(sin(Double(i) * 0.07)), 0.3 * Float(cos(Double(i) * 0.11))) }

    @Test func silenceThenSoundMatchesTheResampler() {
        let fast = Rig(gain: 0.7), full = Rig(gain: 0.7)
        // Sound stops and starts inside a block, with −0 in the silence.
        let signal = { (i: Int) -> StereoFrame in
            (0..<9001).contains(i) || i > 90_017 ? Self.tone(i) : StereoFrame(-0.0, 0)
        }
        var error: Float = 0, heard = 0, silent = 0, skipped = 0
        for _ in 0..<400 {
            let a = fast.block(full: false, signal: signal), b = full.block(full: true, signal: signal)
            for (x, y) in zip(a, b) { error = max(error, abs(x.x - y.x), abs(x.y - y.y)) }
            if a.contains(where: { $0 != .zero }) { heard += 1 } else { silent += 1 }
            let ring = fast.bridge.pointee.ring.silentFrom.load(ordering: .relaxed)
            if let position = fast.bridge.pointee.reader.position, Int(position) > ring { skipped += 1 }
            // Draining, drift, TCC-revocation and quiet detection carry on as if computed.
            #expect(abs((fast.bridge.pointee.reader.position ?? 0) - (full.bridge.pointee.reader.position ?? 0)) < 1e-6)
            #expect(fast.bridge.pointee.reader.drift.integral == full.bridge.pointee.reader.drift.integral)
            #expect(fast.state.pointee.silentFrames == full.state.pointee.silentFrames)
            #expect(fast.state.pointee.quietFrames == full.state.pointee.quietFrames)
        }
        #expect(error < 1e-5)
        #expect(heard > 150 && silent > 150 && skipped > 150)
        let statistics = fast.bridge.pointee.statistics()
        #expect(statistics.underruns == 0 && statistics.overruns == 0)
    }

    @Test func resamplerIsSkippedOnlyWhenTheWholeFilterIsSilent() {
        let rig = Rig(gain: 1)
        for _ in 0..<20 { _ = rig.block(full: false, signal: Self.tone) }
        rig.capture(Self.tone)
        let mark = rig.bridge.pointee.ring.silentFrom.load(ordering: .relaxed)
        #expect(mark == .max)
        // The ring holds a tone. Claiming it silent shows which blocks trust the claim.
        var reader = rig.bridge.pointee.reader
        let first = Int(reader.position!) - rig.bridge.pointee.kernel.half + 1
        rig.bridge.pointee.ring.silentFrom.store(first + 1, ordering: .relaxed)
        _ = rig.bridge.pointee.pull(&reader, frames: Self.frames, audible: true)
        #expect(rig.bridge.pointee.scratch[100] != .zero)
        reader = rig.bridge.pointee.reader
        rig.bridge.pointee.ring.silentFrom.store(first, ordering: .relaxed)
        _ = rig.bridge.pointee.pull(&reader, frames: Self.frames, audible: true)
        #expect((0..<Self.frames).allSatisfy { rig.bridge.pointee.scratch[$0] == .zero })
        #expect(reader.last == .zero && reader.fade == 1)
    }

    @Test func mutedAppStaysSilentAndStillReportsSoundAndQuiet() {
        let rig = Rig(gain: 0)
        rig.controls.pointer.pointee.meter.store(true, ordering: .relaxed)
        var total: Float = 0
        for n in 0..<60 {
            let out = rig.block(full: false, signal: Self.tone)
            total += out.reduce(0) { $0 + abs($1.x) + abs($1.y) }
            // Muted is not silent: the app must not look revoked or quiet.
            if n > 10 { #expect(rig.state.pointee.silentFrames == 0 && rig.state.pointee.quietFrames == 0) }
        }
        #expect(total == 0)
        #expect(rig.controls.level.peak == 0)
        for _ in 0..<60 { _ = rig.block(full: false) { _ in .zero } }
        let quiet = rig.state.pointee.quiet.load(ordering: .relaxed)
        #expect(quiet && rig.state.pointee.silentFrames >= 240 * 50)
        let released = rig.bridge.pointee.ring.released.load(ordering: .relaxed)
        #expect(rig.captured - released < 2000)
    }

    @Test func unmutingRampsUpExactlyAsIfResampledThroughout() {
        let muted = Rig(gain: 0), reference = Rig(gain: 1)
        for _ in 0..<50 {
            _ = muted.block(full: false, signal: Self.tone)
            _ = reference.block(full: false, signal: Self.tone)
        }
        muted.controls.pointer.pointee.gain.store(1, ordering: .relaxed)
        let out = muted.block(full: false, signal: Self.tone), whole = reference.block(full: false, signal: Self.tone)
        for i in 0..<Self.frames {
            let scale = min(1, Float(i + 1) / 240)
            #expect(abs(out[i].x - whole[i].x * scale) < 1e-4 && abs(out[i].y - whole[i].y * scale) < 1e-4)
        }
        // Muting again ramps real sound down before anything is skipped.
        muted.controls.pointer.pointee.gain.store(0, ordering: .relaxed)
        let down = muted.block(full: false, signal: Self.tone), next = reference.block(full: false, signal: Self.tone)
        for i in 0..<Self.frames {
            let scale = max(0, 1 - Float(i + 1) / 240)
            #expect(abs(down[i].x - next[i].x * scale) < 1e-4)
        }
    }
}
