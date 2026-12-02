import Foundation
import MixerKit
import Observation
import Testing
@testable import MixerUI

/// While the panel is hidden the store does no row or layout work. It must still open on the
/// true list, and it must be up to date by the time the shell measures it, which happens
/// right after `isPanelVisible` turns true and before the next turn of the main queue.
@Suite @MainActor struct HiddenPanelTests {
    @Observable final class ListMixer: AudioMixer {
        var sources: [AudioSource]
        var outputDevices: [OutputDevice] = []
        var defaultOutputDeviceID: OutputDevice.ID?
        var masterVolume: Float = 1
        var isMasterMuted = false
        var hasMasterVolumeControl = true
        var permission: CapturePermission = .granted
        var isMeteringActive = false
        init(_ sources: [AudioSource]) { self.sources = sources }
        func start() {}
        func stop() {}
        func requestPermission() {}
        func setVolume(_ volume: Float, for id: AudioSource.ID) {
            guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
            sources[i].volume = volume
        }
        func setMuted(_ muted: Bool, for id: AudioSource.ID) {}
        func setOutputDevice(_ deviceID: OutputDevice.ID?, for id: AudioSource.ID) {}
        func reset(_ id: AudioSource.ID) {}
        func resetAll() {}
        func setMasterVolume(_ volume: Float) {}
        func setMasterMuted(_ muted: Bool) {}
        func setDefaultOutputDevice(_ deviceID: OutputDevice.ID) {}
        func level(for id: AudioSource.ID) -> StereoLevel { .silent }
    }

    /// Lets queued main-queue work (the store's observers re-arm there) run.
    private func turn() async {
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
    }

    @Test func hiddenChangesWaitAndCatchUpBeforeTheShellMeasures() async {
        let mixer = ListMixer([AudioSource(id: "a", name: "A", isPlaying: true)])
        let host = PreviewHost(isPanelVisible: false)
        let store = PanelStore(mixer: mixer)
        store.start(host: host)
        #expect(store.mainIDs == ["a"])

        mixer.sources.append(AudioSource(id: "b", name: "B", isPlaying: true))
        await turn()
        await turn()
        // Hidden: no row was made for the newcomer.
        #expect(store.rows["b"] == nil)
        #expect(store.mainIDs == ["a"])

        // The shell flips visibility and measures in the same turn.
        host.isPanelVisible = true
        #expect(store.rows["b"] != nil)
        #expect(store.mainIDs == ["a", "b"])

        // Visible again: changes apply on the next turn, as before.
        await turn()
        mixer.sources.append(AudioSource(id: "c", name: "C", isPlaying: true))
        await turn()
        #expect(store.mainIDs == ["a", "b", "c"])
    }

    @Test func anAppHeardWhileHiddenStillLeadsWhenThePanelOpens() async {
        let mixer = ListMixer([AudioSource(id: "quiet", name: "Quiet", volume: 0.5),
                               AudioSource(id: "music", name: "Music")])
        let host = PreviewHost(isPanelVisible: false)
        let store = PanelStore(mixer: mixer)
        store.start(host: host)
        #expect(store.mainIDs == ["quiet"])
        #expect(store.idleIDs == ["music"])

        // Music plays and stops again while the panel is closed.
        mixer.sources[1].isPlaying = true
        await turn()
        mixer.sources[1].isPlaying = false
        await turn()

        host.isPanelVisible = true
        #expect(store.mainIDs == ["music", "quiet"])
        #expect(store.idleIDs.isEmpty)
    }

    @Test func aDragThatMovesNoRowLeavesTheOrderAlone() async {
        let mixer = ListMixer([AudioSource(id: "a", name: "A", isPlaying: true),
                               AudioSource(id: "b", name: "B", isPlaying: true)])
        let host = PreviewHost(isPanelVisible: true)
        let store = PanelStore(mixer: mixer)
        store.start(host: host)
        store.beginInteraction()
        for step in 1...20 {
            store.setVolume(1 - Float(step) * 0.02, for: "b")
            await turn()
        }
        store.endInteraction()
        #expect(store.mainIDs == ["a", "b"])
        #expect(store.rows["b"]?.volume == mixer.sources[1].volume)
    }
}
