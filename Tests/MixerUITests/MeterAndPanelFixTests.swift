import AppKit
import Foundation
import MixerKit
import Observation
import Testing
@testable import MixerUI

@Suite @MainActor struct MeterAndPanelFixTests {
    @Test func meterPerceptualGainMatchesHalfLoudnessTaper() {
        #expect(MeterBallistics.perceptualGain(for: 0) == 0)
        #expect(abs(20 * log10(MeterBallistics.perceptualGain(for: 0.5)) + 10) < 0.001)
        #expect(MeterBallistics.perceptualGain(for: 1) == 1)
        #expect(MeterBallistics.perceptualGain(for: 1.5) == 1.5)
        #expect(MeterBallistics.perceptualGain(for: 2) == 2)

        // A -6 dBFS source attenuated to 20% volume should recover the exact same meter display
        // as at 100% volume when divided by perceptualGain.
        let sourcePeak: Float = 0.5
        let lowVolume: Float = 0.2
        let postGainPeak = sourcePeak * MeterBallistics.perceptualGain(for: lowVolume)
        let recovered = postGainPeak / MeterBallistics.perceptualGain(for: lowVolume)
        #expect(abs(MeterBallistics.display(recovered) - MeterBallistics.display(sourcePeak)) < 0.0001)
    }

    @Test func disconnectedRememberedRouteRemainsControllable() {
        let disconnected = AudioSource(
            id: "com.spotify.client",
            name: "Spotify",
            isPlaying: true,
            volume: 0.7,
            outputDeviceID: "missing.airpods"
        )
        let missingMixer = StaticMixer(sources: [disconnected], devices: [OutputDevice(id: "speakers", name: "Speakers")])
        let store = PanelStore(mixer: missingMixer)
        #expect(store.volume(for: disconnected.id) == 0.7)
        #expect(store.rows[disconnected.id]?.issue == nil)
    }

    @Test func closingPanelCollapsesDeviceList() {
        let mixer = PreviewMixer(scenario: .single)
        let store = PanelStore(mixer: mixer)
        store.showsDevices = true
        store.panelDidClose()
        #expect(!store.showsDevices)
    }

    /// Codes from before and after Apple dropped the family name from them.
    @Test(arguments: [("MacBookPro18,3", "laptopcomputer"), ("Mac14,2", "laptopcomputer"), ("Mac16,1", "laptopcomputer"),
                      ("Macmini9,1", "macmini"), ("Mac16,10", "macmini"), ("Mac13,1", "macstudio"), ("Mac15,14", "macstudio"),
                      ("Mac14,8", "macpro.gen3"), ("iMac21,1", "desktopcomputer"), ("Mac16,3", "desktopcomputer"),
                      ("Mac99,9", "speaker.wave.2")])
    func builtInSpeakerShowsTheMacItIsIn(model: String, symbol: String) {
        #expect(OutputDevice.builtInSpeakerSymbol(model: model) == symbol)
        #expect(NSImage(systemSymbolName: symbol, accessibilityDescription: nil) != nil)
    }

    @Test func systemSoundsGetsDedicatedIcon() {
        let generic = AppIconCache.icon(for: nil)
        let systemSounds = AppIconCache.icon(for: nil, sourceID: "com.apple.audio.SystemSoundServer")
        #expect(systemSounds !== generic)
        #expect(systemSounds.size == NSSize(width: 64, height: 64))
    }
}

@MainActor
@Observable
private final class StaticMixer: AudioMixer {
    var sources: [AudioSource]
    var outputDevices: [OutputDevice]
    var defaultOutputDeviceID: OutputDevice.ID?
    var masterVolume: Float = 1
    var isMasterMuted = false
    var hasMasterVolumeControl = true
    var permission: CapturePermission = .granted
    var isMeteringActive = false

    init(sources: [AudioSource], devices: [OutputDevice]) {
        self.sources = sources
        self.outputDevices = devices
        self.defaultOutputDeviceID = devices.first?.id
    }

    func start() {}
    func stop() {}
    func requestPermission() {}
    func setVolume(_ volume: Float, for id: AudioSource.ID) {}
    func setMuted(_ muted: Bool, for id: AudioSource.ID) {}
    func setOutputDevice(_ deviceID: OutputDevice.ID?, for id: AudioSource.ID) {}
    func reset(_ id: AudioSource.ID) {}
    func resetAll() {}
    func setMasterVolume(_ volume: Float) {}
    func setMasterMuted(_ muted: Bool) {}
    func setDefaultOutputDevice(_ deviceID: OutputDevice.ID) {}
    func level(for id: AudioSource.ID) -> StereoLevel { .silent }
}
