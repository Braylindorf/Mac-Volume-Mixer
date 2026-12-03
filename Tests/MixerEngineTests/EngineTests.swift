import CoreAudio
import Foundation
import MixerKit
import Synchronization
import Testing
@testable import MixerEngine

@Suite struct EngineTests {
    @Test func perceptualTaperAndLimits() {
        #expect(DSP.gain(.nan) == 1)
        #expect(DSP.gain(-1) == 0)
        #expect(DSP.gain(0) == 0)
        #expect(abs(20 * log10(DSP.gain(0.5)) + 10) < 0.001)
        #expect(DSP.gain(1) == 1)
        #expect(DSP.gain(5) == 2)
        for n in 1...200 { #expect(DSP.gain(Float(n)/100) > DSP.gain(Float(n-1)/100)) }
    }

    @Test func rampIsSampleAccurateAndRetargetable() {
        var ramp = Ramp()
        ramp.move(to: 0, frames: 240)
        for _ in 0..<120 { _ = ramp.next() }
        #expect(abs(ramp.current - 0.5) < 0.0001)
        let mid = ramp.current
        ramp.move(to: 0.8, frames: 240)
        #expect(ramp.current == mid)
        for _ in 0..<240 {
            let previous = ramp.current
            _ = ramp.next()
            #expect(ramp.current - previous < 0.002)
        }
        #expect(ramp.current == 0.8)
        ramp.move(to: 0, frames: 240)
        for _ in 0..<240 { _ = ramp.next() }
        #expect(ramp.next() == 0)
    }

    @Test func boostHasContinuousKneeAndTransparentPassband() {
        for v: Float in [-1, -0.1, 0, 0.85, 1] { #expect(DSP.sample(v, gain: 1).bitPattern == v.bitPattern) }
        #expect(DSP.sample(0.3, gain: 2) == 0.6)
        #expect(abs(DSP.sample(1, gain: Float(1).nextUp) - 1) < 0.00001)
        var last: Float = 0
        for n in 1...1000 {
            let input = Float(n) / 1000
            let y = DSP.sample(input, gain: 2)
            #expect(y > last && y <= 1)
            #expect(DSP.sample(-input, gain: 2) == -y)
            last = y
        }
    }

    @Test func pathSelectionAndRememberedRoute() {
        let speaker = "speakers", buds = "buds"
        func decide(_ s: MixSetting, playing: Bool = true, meter: Bool = false, allowed: CapturePermission = .granted,
                    devices: Set<String> = ["speakers"]) -> PathIntent {
            PathIntent.select(s, playing: playing, metering: meter, permission: allowed, available: devices, defaultDevice: speaker)
        }
        #expect(decide(MixSetting()) == .direct)
        #expect(decide(MixSetting(), meter: true) == .monitor)
        #expect(decide(MixSetting(), playing: false, meter: true) == .direct)
        #expect(decide(MixSetting(volume: 0.999)) == .replay(speaker))
        // Not playing: silenced at the tap with no IO, so the output sleeps and the app
        // cannot be heard unadjusted when it plays again. Never .direct, never replay.
        for setting in [MixSetting(muted: true), MixSetting(volume: 0.3), MixSetting(volume: 2)] {
            #expect(decide(setting, playing: false) == .standby)
            #expect(decide(setting, playing: false, meter: true) == .standby)
            #expect(decide(setting) == .replay(speaker))
        }
        #expect(decide(MixSetting(device: buds), playing: false, devices: [speaker, buds]) == .standby)
        // A tap that mutes outright must not outlive the permission to replay it.
        #expect(decide(MixSetting(muted: true), playing: false, allowed: .denied) == .direct)
        #expect(PathIntent.select(MixSetting(muted: true), playing: false, metering: false, permission: .granted,
                                  available: [], defaultDevice: nil) == .direct)
        // The moments after a pause keep replay, but only for an app that has one.
        #expect(PathIntent.select(MixSetting(volume: 0.3), playing: false, held: true, metering: false, permission: .granted,
                                  available: [speaker], defaultDevice: speaker) == .replay(speaker))
        #expect(PathIntent.select(MixSetting(), playing: false, held: true, metering: true, permission: .granted,
                                  available: [speaker], defaultDevice: speaker) == .direct)
        #expect(decide(MixSetting(volume: 0), allowed: .denied) == .direct)
        #expect(decide(MixSetting(volume: 2), meter: true, allowed: .undetermined) == .direct)
        let remembered = MixSetting(volume: 0.6, device: buds)
        #expect(decide(remembered) == .replay(speaker))
        #expect(decide(remembered, devices: [speaker, buds]) == .replay(buds))
        #expect(decide(MixSetting(device: buds)) == .direct)
    }

    @Test func pauseHoldsReplayOnceThenLetsGo() {
        var hold = PauseHold()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let playing = hold.update(playing: true, replaying: true, now: start)
        #expect(!playing.held && playing.recheck == nil)
        let paused = hold.update(playing: false, replaying: true, now: start)
        #expect(paused.held && paused.recheck == start + PauseHold.duration)
        // Other notices during the pause neither extend it nor arrange another recheck.
        let again = hold.update(playing: false, replaying: true, now: start + .seconds(1))
        #expect(again.held && again.recheck == nil)
        let over = hold.update(playing: false, replaying: true, now: start + PauseHold.duration)
        #expect(!over.held && over.recheck == nil)
        // Playing again starts the next pause afresh.
        _ = hold.update(playing: true, replaying: true, now: start + .seconds(10))
        let next = hold.update(playing: false, replaying: true, now: start + .seconds(20))
        #expect(next.held && next.recheck == start + .seconds(20) + PauseHold.duration)
        // Nothing to hold: capture stalled, or replay never began.
        let passive = hold.update(playing: false, replaying: false, now: start + .seconds(21))
        #expect(!passive.held && hold.deadline == nil)
    }

    @Test func standbyCoversEveryProcessAndPlayingDoesNotEditTheTap() {
        func tapped(_ playing: [UInt32], standby: Bool, current: [UInt32], all: [UInt32]) -> [UInt32] {
            SourceGroup.tapped(playing: playing, standby: standby, current: current, all: all)
        }
        #expect(tapped([5], standby: false, current: [], all: [5, 3, 9]) == [5])
        #expect(tapped([], standby: true, current: [5], all: [5, 3, 9]) == [3, 5, 9])
        // Whichever process plays first, the tap already has it and is left alone.
        for first: UInt32 in [3, 5, 9] {
            #expect(tapped([first], standby: false, current: [3, 5, 9], all: [5, 3, 9]) == [3, 5, 9])
        }
        #expect(tapped([5, 11], standby: false, current: [5], all: [5, 3, 11]) == [5, 11])
        #expect(tapped([5], standby: false, current: [3, 5], all: [5, 9]) == [5])
    }

    @Test(arguments: ["Google Chrome", "Firefox", "Arc", "Slack"])
    func nestedHelpersRetainOuterApp(name: String) {
        let path = "/Applications/\(name).app/Contents/Frameworks/\(name) Helper.app/Contents/MacOS/renderer"
        let url = AppIdentity.outerApplication(URL(fileURLWithPath: path))
        #expect(url?.path == "/Applications/\(name).app")
        let expected = AppIdentity(id: "parent", name: name, bundleID: "parent", url: url)
        #expect(AppIdentity.choose(executable: URL(fileURLWithPath: path), bundleID: "helper", ownApp: expected,
                                   responsibleApp: nil, isHelper: true) == expected)
    }

    @Test func groupPlayingHelpersAndKeepInsertionOrderAcrossRelaunch() {
        let browser = AppIdentity(id: "browser", name: "Browser")
        let music = AppIdentity(id: "music", name: "Music")
        let renderer = ProcessMember(object: 3, pid: 103, playing: true)
        let idle = ProcessMember(object: 1, pid: 101, playing: false)
        let first = SourceGroup.group([(browser, idle), (music, idle), (browser, renderer)], previous: [])
        #expect(first.map(\.app.id) == ["browser", "music"])
        #expect(first.first?.members == [idle, renderer])
        #expect(first.first?.playing == true)
        let changed = SourceGroup.group([(music, idle), (browser, idle)], previous: first)
        #expect(changed.map(\.app.id) == ["browser", "music"])
        #expect(changed.first?.playing == false)
        let gone = SourceGroup.group([(music, idle)], previous: changed)
        let again = SourceGroup.group([(browser, renderer), (music, idle)], previous: gone)
        #expect(again.map(\.app.id) == ["music", "browser"])
    }

    @Test func sharedWebKitUsesItsActualHostAndUnownedDaemonsAreHidden() {
        let url = URL(fileURLWithPath: "/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.GPU.xpc/Contents/MacOS/GPU")
        let safari = AppIdentity(id: "com.apple.Safari", name: "Safari")
        let app = AppIdentity(id: "another.app", name: "Another App")
        for host in [safari, app] {
            #expect(AppIdentity.choose(executable: url, bundleID: "com.apple.WebKit.GPU", ownApp: nil,
                                       responsibleApp: host, isHelper: true) == host)
        }
        #expect(AppIdentity.choose(executable: url, bundleID: nil, ownApp: nil, responsibleApp: nil, isHelper: true) == nil)
        #expect(AppIdentity.choose(executable: URL(fileURLWithPath: "/usr/sbin/coreaudiod"), bundleID: nil,
                                   ownApp: nil, responsibleApp: nil, isHelper: false) == nil)
        let tool = URL(fileURLWithPath: "/tmp/local-audio-tool")
        #expect(AppIdentity.choose(executable: tool, bundleID: nil, ownApp: nil, responsibleApp: nil, isHelper: false)?.id == tool.path)
    }

    @Test func savedSettingsSurviveReopenAndResetClearsAbsentApps() async {
        let defaults = MemoryDefaults()
        let store = SettingsStore(defaults)
        let saved = ["closed.browser": MixSetting(volume: 0.3, muted: true, device: "missing-headphones")]
        store.save(saved)
        store.flush()
        #expect(SettingsStore(defaults).load() == saved)
        await MainActor.run {
            let mixer = CoreAudioMixer(store: store)
            mixer.resetAll()
        }
        store.flush()
        #expect(store.load().isEmpty)
    }

    @Test func lastSavedDragValueWins() {
        let store = SettingsStore(MemoryDefaults())
        for n in 0...100 { store.save(["a": MixSetting(volume: Float(n) / 100)]) }
        store.flush()
        #expect(store.load()["a"]?.volume == 1)
    }

    @Test func physicalAndStereoChannelsMapAcrossStreams() {
        #expect(Channel.locate(0, in: [1]) == Channel(buffer: 0, offset: 0))
        #expect(Channel.locate(1, in: [1, 1]) == Channel(buffer: 1, offset: 0))
        #expect(Channel.locate(5, in: [2, 6]) == Channel(buffer: 1, offset: 3))
        #expect(Channel.locate(8, in: [2, 6]) == nil)
        #expect(Channel.locate(-1, in: [1]) == nil)
    }

    @Test func realCallbackHandlesMonoMeterMuteAndQuiet() {
        let controls = Controls(gain: 0)
        controls.pointer.pointee.meter.store(true, ordering: .relaxed)
        let channel = Channel(buffer: 0, offset: 0)
        var state = RenderState(parameters: controls.pointer, inputL: channel, inputR: channel, outputL: channel,
                                outputR: channel, wakePort: 0, rampFrames: 4)
        var input = [Float](repeating: 0.5, count: 8)
        var output = [Float](repeating: 0, count: 8)
        func render(_ mode: Int, _ state: inout RenderState) {
            state.mode.store(mode, ordering: .relaxed)
            var time = AudioTimeStamp()
            input.withUnsafeMutableBytes { i in output.withUnsafeMutableBytes { o in
                var ins = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(i.count), mData: i.baseAddress))
                var outs = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(o.count), mData: o.baseAddress))
                withUnsafePointer(to: &time) { stamp in
                    withUnsafeMutablePointer(to: &state) { ptr in
                        _ = mixerIOProc(0, stamp, &ins, stamp, &outs, stamp, UnsafeMutableRawPointer(ptr))
                    }
                }
            } }
        }
        // Passive: nothing is written, the meter shows the app's own playback, and the
        // ramp already follows the slider so replay starts at the right level.
        render(0, &state)
        #expect(output.allSatisfy { $0 == 0 })
        #expect(controls.level == StereoLevel(left: 0.5, right: 0.5))
        render(1, &state)
        #expect(output.allSatisfy { $0 == 0 })
        #expect(controls.level == .silent)
        controls.pointer.pointee.gain.store(1, ordering: .relaxed)
        render(1, &state)
        #expect(output == [0.125, 0.25, 0.375, 0.5, 0.5, 0.5, 0.5, 0.5])
        // Audible input is not quiet. Near silence is, once it has lasted 20 ramp lengths.
        let loud = state.quiet.load(ordering: .relaxed)
        #expect(!loud)
        input = [Float](repeating: 0.0001, count: 8)
        for _ in 0..<9 { render(1, &state) }
        let early = state.quiet.load(ordering: .relaxed)
        #expect(!early)
        render(1, &state)
        let quiet = state.quiet.load(ordering: .relaxed)
        #expect(quiet)
        input = [Float](repeating: 0.5, count: 8)
        render(1, &state)
        let resumed = state.quiet.load(ordering: .relaxed)
        #expect(!resumed)
    }
}

/// An in-memory defaults implementation; tests never read or write the owner's preferences.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    // Mutex owns the only mutable field. UserDefaults is used solely as the injection seam.
    private let entry = Mutex<Data?>(nil)
    override func set(_ value: Any?, forKey defaultName: String) { entry.withLock { $0 = value as? Data } }
    override func data(forKey defaultName: String) -> Data? { entry.withLock { $0 } }
    override func removeObject(forKey defaultName: String) { entry.withLock { $0 = nil } }
}
