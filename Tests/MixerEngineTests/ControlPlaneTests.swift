import CoreAudio
import Foundation
import MixerKit
import Synchronization
import Testing
@testable import MixerEngine

@Suite struct ControlPlaneTests {
    // MARK: Master writes

    func edit(_ change: MasterChange, _ revision: Int) -> MasterEdit {
        MasterEdit(change: change, expectedUID: "speakers", revision: revision)
    }
    func edit(_ change: MasterChange, _ uid: String, _ revision: Int) -> MasterEdit {
        MasterEdit(change: change, expectedUID: uid, revision: revision)
    }

    @Test func dragFramesCollapseToTheLatestVolumeAndRevision() {
        var pending: [MasterEdit] = []
        var drains = 0
        for n in 1...50 where MasterEdit.enqueue(edit(.volume(Float(n) / 50), n), into: &pending) { drains += 1 }
        #expect(drains == 1)
        #expect(pending == [edit(.volume(1), 50)])
    }

    @Test func muteBetweenVolumesKeepsItsPlace() {
        var pending: [MasterEdit] = []
        #expect(MasterEdit.enqueue(edit(.volume(0.4), 1), into: &pending))
        #expect(!MasterEdit.enqueue(edit(.mute(true), 2), into: &pending))
        #expect(!MasterEdit.enqueue(edit(.volume(0.6), 3), into: &pending))
        #expect(!MasterEdit.enqueue(edit(.volume(0.7), 4), into: &pending))
        #expect(pending == [edit(.volume(0.4), 1), edit(.mute(true), 2), edit(.volume(0.7), 4)])
        // Mute toggled twice in a row leaves only its final state.
        #expect(!MasterEdit.enqueue(edit(.mute(true), 5), into: &pending))
        #expect(!MasterEdit.enqueue(edit(.mute(false), 6), into: &pending))
        #expect(pending.last == edit(.mute(false), 6))
        #expect(pending.count == 4)
    }

    @Test func editsForDifferentOutputsOrDevicesAreNotMerged() {
        var pending: [MasterEdit] = []
        _ = MasterEdit.enqueue(edit(.volume(0.4), "speakers", 1), into: &pending)
        _ = MasterEdit.enqueue(edit(.device("buds"), "buds", 2), into: &pending)
        _ = MasterEdit.enqueue(edit(.volume(0.5), "buds", 3), into: &pending)
        _ = MasterEdit.enqueue(edit(.volume(0.6), "speakers", 4), into: &pending)
        #expect(pending.map(\.revision) == [1, 2, 3, 4])
    }

    @Test func writesGoOnlyToTheLiveOutputsControls() {
        let ids = ["speakers": UInt32(10), "buds": 20]
        func plan(_ change: MasterChange, expected: String? = "speakers", live: UInt32? = 10,
                  volume: UInt32? = 10, mute: UInt32? = 10, audible: Float? = 0.3) -> MasterAction {
            MasterAction.plan(change, expectedUID: expected, live: live, deviceIDs: ids, volumeObject: volume,
                              muteObject: mute, audibleVolume: audible)
        }
        #expect(plan(.volume(0.5)) == .setVolume(0.5))
        #expect(plan(.mute(true)) == .setMute(true))
        // The default output changed underneath the slider.
        #expect(plan(.volume(0.5), live: 20) == .stale)
        #expect(plan(.mute(true), live: 20) == .stale)
        #expect(plan(.volume(0.5), live: nil) == .stale)
        #expect(plan(.volume(0.5), expected: nil) == .stale)
        // The controls discover() found belong to a previous default.
        #expect(plan(.volume(0.5), expected: "buds", live: 20) == .stale)
        // No mute control: mute is volume 0, and unmute restores the last audible level.
        #expect(plan(.mute(true), mute: nil) == .setVolume(0))
        #expect(plan(.mute(false), mute: nil) == .setVolume(0.3))
        #expect(plan(.mute(false), mute: nil, audible: nil) == .setVolume(1))
        #expect(plan(.mute(true), volume: nil, mute: nil) == .stale)
        #expect(plan(.device("buds")) == .setDefault(20))
        #expect(plan(.device("gone")) == .setDefault(nil))
    }

    // MARK: Per-app drag frames

    @Test func dragInsideReplaySkipsReconcile() {
        let held = ["a": MixSetting(volume: 0.5), "b": MixSetting(volume: 0.2, device: "buds")]
        var next = held
        next["a"]?.volume = 0.4
        next["b"]?.volume = 1.3
        #expect(!MixSetting.changesPaths(from: held, to: next))
        // Boost crosses 1 without stopping on it: still replay.
        #expect(!MixSetting.changesPaths(from: ["a": MixSetting(volume: 0.9)], to: ["a": MixSetting(volume: 1.1)]))
        // A muted app's volume is not heard and cannot change its path.
        #expect(!MixSetting.changesPaths(from: ["a": MixSetting(volume: 0.5, muted: true)], to: ["a": MixSetting(volume: 1, muted: true)]))
        // A default setting stored or removed is the same input.
        #expect(!MixSetting.changesPaths(from: [:], to: ["a": MixSetting()]))
        #expect(!MixSetting.changesPaths(from: [:], to: [:]))
    }

    @Test func leavingOrReturningToUnityMuteAndRouteReconcile() {
        let unity: [String: MixSetting] = [:]
        #expect(MixSetting.changesPaths(from: unity, to: ["a": MixSetting(volume: 0.99)]))
        // Exactly 1 again: the hold-at-100% decision has to run.
        #expect(MixSetting.changesPaths(from: ["a": MixSetting(volume: 0.99)], to: unity))
        #expect(MixSetting.changesPaths(from: ["a": MixSetting(volume: 1.01)], to: ["a": MixSetting(volume: 1)]))
        #expect(MixSetting.changesPaths(from: unity, to: ["a": MixSetting(muted: true)]))
        #expect(MixSetting.changesPaths(from: ["a": MixSetting(muted: true)], to: unity))
        // Unmuting below 100% stays in replay: the gain alone changes.
        #expect(!MixSetting.changesPaths(from: ["a": MixSetting(volume: 0.5, muted: true)], to: ["a": MixSetting(volume: 0.5)]))
        #expect(MixSetting.changesPaths(from: ["a": MixSetting(volume: 0.5)], to: ["a": MixSetting(volume: 0.5, device: "buds")]))
        #expect(MixSetting.changesPaths(from: ["a": MixSetting(device: "buds")], to: ["a": MixSetting(device: "speakers")]))
        // A remembered route on an app at 100% still raises an issue when it disconnects.
        #expect(MixSetting.changesPaths(from: unity, to: ["a": MixSetting(device: "buds")]))
        #expect(MixSetting.changesPaths(from: ["a": MixSetting(volume: 0.5), "b": MixSetting(volume: 0.5)],
                                        to: ["a": MixSetting(volume: 0.4)]))
    }

    @Test func meteringChangeAlwaysReconciles() {
        let s = ["a": MixSetting(volume: 0.5)]
        #expect(MixSetting.changesPaths(from: s, metering: false, to: s, metering: true))
        #expect(MixSetting.changesPaths(from: s, metering: true, to: s, metering: false))
        #expect(!MixSetting.changesPaths(from: s, metering: true, to: ["a": MixSetting(volume: 0.6)], metering: true))
    }

    // MARK: Settings writes

    @Test func dragWritesOnceAfterItPauses() async throws {
        let defaults = CountingDefaults()
        let store = SettingsStore(defaults, delay: .milliseconds(60))
        for n in 0...100 { store.save(["a": MixSetting(volume: Float(n) / 100)]) }
        #expect(defaults.writes == 0)
        try await waitUntil { defaults.writes > 0 }
        try await Task.sleep(for: .milliseconds(150))
        #expect(defaults.writes == 1)
        #expect(store.load()["a"]?.volume == 1)
        // A pause re-arms one trailing write for the next drag.
        store.save(["a": MixSetting(volume: 0.25)])
        try await waitUntil { defaults.writes == 2 }
        #expect(store.load()["a"]?.volume == 0.25)
    }

    @Test func editsKeepPushingTheWriteOut() async throws {
        let defaults = CountingDefaults()
        let store = SettingsStore(defaults, delay: .milliseconds(150))
        let start = ContinuousClock.now
        for n in 0..<8 {
            store.save(["a": MixSetting(volume: Float(n) / 10)])
            try await Task.sleep(for: .milliseconds(40))
        }
        // Edits kept arriving inside the window. Only meaningful if the loop itself was prompt.
        if ContinuousClock.now - start < .milliseconds(280) { #expect(defaults.writes == 0) }
        try await waitUntil { defaults.writes > 0 }
        #expect(defaults.writes == 1)
        #expect(store.load()["a"]?.volume == 0.7)
    }

    @Test func flushWritesPendingValueAtOnceAndRetiresTheTimer() async throws {
        let defaults = CountingDefaults()
        let store = SettingsStore(defaults, delay: .milliseconds(80))
        store.save(["a": MixSetting(volume: 0.3)])
        store.flush()
        #expect(defaults.writes == 1)
        #expect(store.load()["a"]?.volume == 0.3)
        try await Task.sleep(for: .milliseconds(250))
        #expect(defaults.writes == 1)
        store.flush()
        #expect(defaults.writes == 1)
        store.save([:])
        store.flush()
        #expect(defaults.writes == 2)
        #expect(store.load().isEmpty)
    }

    // MARK: Stream notices

    func asbd(rate: Double = 48000, channels: UInt32 = 2, flags: UInt32 = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked) -> AudioStreamBasicDescription {
        let frame = 4 * (flags & kAudioFormatFlagIsNonInterleaved == 0 ? channels : 1)
        return AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags,
                                           mBytesPerPacket: frame, mFramesPerPacket: 1, mBytesPerFrame: frame,
                                           mChannelsPerFrame: channels, mBitsPerChannel: 32, mReserved: 0)
    }

    @Test func sameLayoutDoesNotRebuild() {
        let built = StreamDescription(streams: [41, 42], formats: [asbd(), asbd(channels: 6)], buffers: [2, 6])
        var reserved = asbd()
        reserved.mReserved = 7
        let again = StreamDescription(streams: [41, 42], formats: [reserved, asbd(channels: 6)], buffers: [2, 6])
        #expect(!StreamDescription.needsRebuild(built: built, now: again))
        // Nothing running was built from anything.
        #expect(!StreamDescription.needsRebuild(built: nil, now: built))
        #expect(!StreamDescription.needsRebuild(built: nil, now: nil))
    }

    @Test func changedLayoutRebuilds() {
        let built = StreamDescription(streams: [41], formats: [asbd()], buffers: [2])
        let planar = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved
        let changes = [
            StreamDescription(streams: [43], formats: [asbd()], buffers: [2]),                       // stream replaced
            StreamDescription(streams: [41, 42], formats: [asbd(), asbd()], buffers: [2, 2]),        // stream added
            StreamDescription(streams: [41], formats: [asbd(rate: 44100)], buffers: [2]),            // rate
            StreamDescription(streams: [41], formats: [asbd(channels: 1)], buffers: [1]),            // channels
            StreamDescription(streams: [41], formats: [asbd(flags: planar)], buffers: [1, 1]),        // interleaving
            StreamDescription(streams: [41], formats: [asbd()], buffers: [1, 1])                     // buffer map
        ]
        for now in changes { #expect(StreamDescription.needsRebuild(built: built, now: now)) }
        // Unreadable mid-change: rebuild and let prepare() report what it finds.
        #expect(StreamDescription.needsRebuild(built: built, now: nil))
    }

    func waitUntil(_ condition: @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else { Issue.record("Timed out"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// In-memory defaults that count writes; tests never touch the owner's preferences.
private final class CountingDefaults: UserDefaults, @unchecked Sendable {
    private let entry = Mutex<(Data?, Int)>((nil, 0))
    var writes: Int { entry.withLock { $0.1 } }
    override func set(_ value: Any?, forKey defaultName: String) { entry.withLock { $0 = (value as? Data, $0.1 + 1) } }
    override func data(forKey defaultName: String) -> Data? { entry.withLock { $0.0 } }
    override func removeObject(forKey defaultName: String) { entry.withLock { $0 = (nil, $0.1 + 1) } }
}
