import CoreAudio
import Synchronization
import Testing
@testable import MixerEngine

@Suite struct DSPHotPathTests {
    // The last ratio covers both 96 kHz to 48 kHz and the literal ratio 2.0.
    @Test(arguments: [1.0, 44.1 / 48, 48.0 / 44.1, 96.0 / 48])
    func sincMatchesSerialConvolution(ratio: Double) {
        let table = SincKernelCache().table(ratio: ratio)
        defer { withExtendedLifetime(table) {} }
        let kernel = table.kernel
        #expect(kernel.taps == 32 * Int(ceil(max(1, ratio))))
        let ring = AudioRing(minimum: 256)
        var maxError: Float = 0
        for signal in 0..<3 {
            for i in 0..<ring.capacity {
                let frame: StereoFrame
                switch signal {
                case 0: frame = StereoFrame(1, -1)
                case 1: frame = StereoFrame(i.isMultiple(of: 2) ? 1 : -1, i.isMultiple(of: 3) ? -1 : 1)
                default: frame = StereoFrame(Float(i * 41 % 127 - 63) / 63, Float(i * 73 % 67 - 33) / 33)
                }
                ring.put(frame, at: i)
            }
            // Exercise both sides of the mirrored boundary and every phase row.
            for frame in [0, 41, ring.capacity - 1, ring.capacity + 1] {
                for phase in 0..<SincKernel.phases {
                    let position = Double(frame) + Double(phase) / Double(SincKernel.phases)
                    let expected = serialSample(kernel, ring, position: position)
                    let actual = kernel.sample(ring, position: position)
                    let error = max(abs(actual.x - expected.x), abs(actual.y - expected.y))
                    maxError = actual.x.isFinite && actual.y.isFinite ? max(maxError, error) : .infinity
                }
            }
        }
        #expect(maxError < 1e-6)
    }

    @Test(arguments: [false, true])
    func nativeRenderMatchesBigEndianPCM(mono: Bool) throws {
        let bigEndian = try bigEndianFloat32()
        #expect(PCMFormat.native.isNativeFloat32)
        #expect(!bigEndian.isNativeFloat32)
        let native = renderTrace(format: .native, mono: mono)
        let fallback = renderTrace(format: bigEndian, mono: mono)
        #expect(native == fallback)
        #expect(native[0].output.allSatisfy { $0 == Float(-9).bitPattern })
        #expect(native[1].output[0] != Float(-9).bitPattern)
        #expect(native[1].latency == 50)
        #expect(native[2].remaining == 1)
        #expect(native.contains { $0.quiet && $0.silentFrames >= 250 })
    }

    @Test func captureUsesBothNativeAndBigEndianPCM() throws {
        let bigEndian = try bigEndianFloat32()
        for format in [PCMFormat.native, bigEndian] {
            let left = Channel(buffer: 0, offset: 0, format: format)
            let right = Channel(buffer: 0, offset: 1, format: format)
            let controls = Controls(gain: 1)
            var state = RenderState(parameters: controls.pointer, inputL: left, inputR: right,
                                    outputL: nil, outputR: nil, wakePort: 0, rampFrames: 240)
            withUnsafeMutablePointer(to: &state) { state in
                var bridge = ReplayBridge(state: state, inputL: left, inputR: right,
                                          inputRate: 48000, outputRate: 48000, captureBlock: 2,
                                          outputBlock: 2, maxOutputFrames: 2, captureDomain: 0, outputDomain: 1,
                                          kernelTable: SincKernelCache().table(ratio: 1))
                let start = bridge.ring.capacity - 1
                bridge.ring.written.store(start, ordering: .relaxed)
                bridge.ring.released.store(start, ordering: .relaxed)
                var input = [Float(1), -0.25, -0.5, 0.75].map { encoded($0, format: format) }
                input.withUnsafeMutableBytes { bytes in
                    var buffers = list(bytes, channels: 2)
                    var unusedOutput = AudioBufferList()
                    var time = AudioTimeStamp()
                    withUnsafePointer(to: &time) { stamp in
                        withUnsafeMutablePointer(to: &bridge) { context in
                            _ = captureIOProc(0, stamp, &buffers, stamp, &unusedOutput, stamp, UnsafeMutableRawPointer(context))
                        }
                    }
                }
                #expect(bridge.ring.written.load(ordering: .acquiring) == start + 2)
                #expect(bridge.ring.samples[start] == StereoFrame(1, -0.25))
                #expect(bridge.ring.samples[0] == StereoFrame(-0.5, 0.75))
                #expect(bridge.ring.samples[bridge.ring.capacity] == StereoFrame(-0.5, 0.75))
            }
        }
    }

    private func serialSample(_ kernel: borrowing SincKernel, _ ring: borrowing AudioRing,
                              position: Double) -> StereoFrame {
        let frame = Int(position)
        let phase = Int((position - Double(frame)) * Double(SincKernel.phases))
        if kernel.fullBand && phase == 0 { return ring.samples[frame & (ring.capacity - 1)] }
        let row = kernel.coefficients + phase * kernel.half * 2
        let input = ring.samples + ((frame - kernel.half + 1) & (ring.capacity - 1))
        var result = StereoFrame.zero
        for tap in 0..<(kernel.half * 2) { result += input[tap] * row[tap] }
        return result
    }

    private struct RenderSnapshot: Equatable {
        let output: [UInt32]
        let peaks: UInt64
        let gain: UInt32
        let remaining: Int
        let quiet: Bool
        let quietFrames, silentFrames: Int
        let latency: Int64
    }

    private func renderTrace(format: PCMFormat, mono: Bool) -> [RenderSnapshot] {
        let left = Channel(buffer: 0, offset: 0, format: format)
        let right = Channel(buffer: 0, offset: 1, format: format)
        let outputRight = mono ? left : Channel(buffer: 0, offset: 2, format: format)
        let controls = Controls(gain: 1)
        controls.pointer.pointee.meter.store(true, ordering: .relaxed)
        var state = RenderState(parameters: controls.pointer, inputL: left, inputR: right,
                                outputL: left, outputR: outputRight, wakePort: 0, rampFrames: 5)
        let loud: [Float] = [1, -0.5, 0.4, -1, -0.0, 0.0, 0.9, -0.1]
        let channels: UInt32 = mono ? 1 : 3
        var trace: [RenderSnapshot] = []
        for block in 0...67 {
            let gain: Float = block < 2 ? 1.8 : 0.2
            controls.pointer.pointee.gain.store(gain, ordering: .relaxed)
            let source = block < 3 || block == 67 ? loud : [Float](repeating: 0, count: loud.count)
            var input = source.map { encoded($0, format: format) }
            var output = [UInt32](repeating: encoded(-9, format: format), count: 4 * Int(channels))
            var inputTime = AudioTimeStamp(), outputTime = AudioTimeStamp()
            inputTime.mFlags = .hostTimeValid
            inputTime.mHostTime = 100
            outputTime.mFlags = .hostTimeValid
            outputTime.mHostTime = 150
            input.withUnsafeMutableBytes { input in
                output.withUnsafeMutableBytes { output in
                    var inList = list(input, channels: 2), outList = list(output, channels: channels)
                    _ = renderBlock(input: &inList, inputTime: &inputTime, output: &outList, outputTime: &outputTime,
                                    state: &state, mode: block == 0 ? 0 : 1)
                }
            }
            trace.append(RenderSnapshot(output: output.map { format.bigEndian ? $0.byteSwapped : $0 },
                                        peaks: controls.pointer.pointee.peaks.load(ordering: .relaxed),
                                        gain: state.ramp.current.bitPattern, remaining: state.ramp.remaining,
                                        quiet: state.quiet.load(ordering: .acquiring), quietFrames: state.quietFrames,
                                        silentFrames: state.silentFrames, latency: state.latencyTicks.load(ordering: .relaxed)))
        }
        return trace
    }

    private func bigEndianFloat32() throws -> PCMFormat {
        try #require(PCMFormat(AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsBigEndian, mBytesPerPacket: 8,
            mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)))
    }

    private func encoded(_ sample: Float, format: PCMFormat) -> UInt32 {
        format.bigEndian ? sample.bitPattern.byteSwapped : sample.bitPattern
    }

    private func list(_ bytes: UnsafeMutableRawBufferPointer, channels: UInt32) -> AudioBufferList {
        AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: channels,
            mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
    }
}
