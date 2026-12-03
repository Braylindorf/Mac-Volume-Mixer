import CoreAudio
import Foundation
import MixerKit
import Testing
@testable import MixerEngine

@Suite struct FormatAndContractTests {
    func format(bits: Int, bytes: Int, flags: UInt32, channels: UInt32 = 2, rate: Double = 48000) -> AudioStreamBasicDescription {
        let stride = UInt32(bytes) * (flags & kAudioFormatFlagIsNonInterleaved == 0 ? channels : 1)
        return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                           mBytesPerPacket: stride, mFramesPerPacket: 1, mBytesPerFrame: stride,
                                           mChannelsPerFrame: channels, mBitsPerChannel: UInt32(bits), mReserved: 0)
    }

    @Test func planarAndMultistreamLayouts() throws {
        let planar = format(bits: 32, bytes: 4, flags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved)
        let stereo = try StreamLayout(formats: [planar], buffers: [1, 1])
        #expect(stereo.channel(0) == Channel(buffer: 0, offset: 0))
        #expect(stereo.channel(1) == Channel(buffer: 1, offset: 0))
        let mono = format(bits: 32, bytes: 4, flags: kAudioFormatFlagIsFloat, channels: 1)
        let surround = format(bits: 32, bytes: 4, flags: kAudioFormatFlagIsFloat, channels: 6)
        let device = try StreamLayout(formats: [mono, surround], buffers: [1, 6])
        #expect(device.channel(5) == Channel(buffer: 1, offset: 4))
        #expect(throws: HardwareError.self) { try StreamLayout(formats: [surround], buffers: [2]) }
    }

    @Test func pcmRoundTripsAndClampsIntegerEndpoints() throws {
        let variants = [(16, 2, kAudioFormatFlagIsSignedInteger), (24, 3, kAudioFormatFlagIsSignedInteger),
                        (24, 4, kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsAlignedHigh), (32, 4, kAudioFormatFlagIsSignedInteger),
                        (32, 4, kAudioFormatFlagIsFloat), (64, 8, kAudioFormatFlagIsFloat)]
        for (bits, bytes, flags) in variants {
            for endian in [UInt32(0), kAudioFormatFlagIsBigEndian] {
                let codec = try #require(PCMFormat(format(bits: bits, bytes: bytes, flags: flags | endian)))
                var storage: UInt64 = 0
                withUnsafeMutableBytes(of: &storage) { raw in
                    for x: Float in [-1, -0.7, 0, 0.25, 0.9999, 1] {
                        codec.write(x, raw.baseAddress!)
                        #expect(abs(codec.read(raw.baseAddress!) - x) < 0.00004)
                    }
                    if flags & kAudioFormatFlagIsSignedInteger != 0 {
                        codec.write(-2, raw.baseAddress!)
                        #expect(codec.read(raw.baseAddress!) == -1)
                    }
                }
            }
        }
    }

    @Test @MainActor func optimisticSettersIgnoreStaleSourceSnapshotsAndUnknownIDs() {
        let mixer = CoreAudioMixer(defaults: nil)
        let app = AppIdentity(id: "browser", name: "Browser", bundleID: "browser")
        let group = SourceGroup(app: app, members: [ProcessMember(object: 5, pid: 10, playing: true)])
        let controls = Controls(gain: 1)
        var snapshot = HardwareSnapshot(groups: [group], devices: [.init(id: "buds", name: "Buds")], controls: [app.id: controls])
        mixer.receive(snapshot)
        mixer.setVolume(3, for: app.id)
        #expect(mixer.sources.first?.volume == 2)
        #expect(controls.pointer.pointee.gain.load(ordering: .relaxed) == 2)
        mixer.setMuted(true, for: app.id)
        mixer.setOutputDevice("buds", for: app.id)
        mixer.receive(snapshot)
        #expect(mixer.sources.first?.isMuted == true)
        #expect(mixer.sources.first?.outputDeviceID == "buds")
        mixer.setVolume(0, for: "unknown")
        mixer.setOutputDevice("unknown", for: app.id)
        #expect(mixer.sources.count == 1 && mixer.sources[0].volume == 2 && mixer.sources[0].outputDeviceID == "buds")
        mixer.reset(app.id)
        #expect(!mixer.sources[0].isCustomized)
        #expect(mixer.level(for: app.id) == .silent)
        mixer.isMeteringActive = true
        controls.pointer.pointee.peaks.store(UInt64(Float(0.5).bitPattern), ordering: .relaxed)
        #expect(mixer.level(for: app.id).left == 0.5)
        snapshot.groups = [SourceGroup(app: app, members: [.init(object: 5, pid: 10, playing: false)])]
        mixer.receive(snapshot)
        #expect(mixer.level(for: app.id) == .silent)
        #expect(mixer.level(for: "unknown") == .silent)
        // Master device selection is ignored while the mixer is stopped, matching volume/mute.
        mixer.setDefaultOutputDevice("buds")
        #expect(mixer.defaultOutputDeviceID == nil)
    }
}
