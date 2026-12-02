import Testing
@testable import MixerKit

@MainActor
@Suite struct PreviewMixerTests {

    @Test func settersAreOptimisticAndClamped() {
        let mixer = PreviewMixer(scenario: .busy)
        let id = mixer.sources[0].id

        mixer.setVolume(5, for: id)
        #expect(mixer.sources[0].volume == MixerLimits.maxVolume)

        mixer.setVolume(-1, for: id)
        #expect(mixer.sources[0].volume == MixerLimits.minVolume)

        mixer.setMuted(true, for: id)
        #expect(mixer.sources[0].isMuted)
    }

    @Test func unknownIDsAreIgnored() {
        let mixer = PreviewMixer(scenario: .busy)
        let before = mixer.sources
        mixer.setVolume(0.1, for: "no.such.app")
        mixer.setMuted(true, for: "no.such.app")
        mixer.reset("no.such.app")
        #expect(mixer.sources == before)
        #expect(mixer.level(for: "no.such.app") == .silent)
    }

    @Test func resetReturnsSourceToUntouched() {
        let mixer = PreviewMixer(scenario: .busy)
        let id = mixer.sources[2].id
        #expect(mixer.sources[2].isCustomized)
        mixer.reset(id)
        #expect(!mixer.sources[2].isCustomized)
    }

    @Test func levelsAreSilentUnlessMetering() {
        let mixer = PreviewMixer(scenario: .busy)
        let id = mixer.sources[0].id
        #expect(mixer.level(for: id) == .silent)
        mixer.isMeteringActive = true
        #expect(mixer.level(for: id).peak > 0)
    }

    @Test func clampRejectsNonFinite() {
        #expect(MixerLimits.clamp(.nan) == MixerLimits.unityVolume)
        #expect(MixerLimits.clamp(.infinity) == MixerLimits.unityVolume)
    }
}
