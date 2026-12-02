import Foundation
import MixerKit
import Observation

/// The gallery's fixture. Starts from `PreviewMixer`'s scenarios (the contract's reference
/// fake) and adds what those scenarios can't show: a routed device that's gone, an output with
/// no software volume, apps starting/stopping/quitting while the panel is open.
/// Behaves like `PreviewMixer`: optimistic setters, unknown ids ignored.
@MainActor
@Observable
final class GalleryMixer: AudioMixer {
    private(set) var sources: [AudioSource]
    private(set) var outputDevices: [OutputDevice]
    private(set) var defaultOutputDeviceID: OutputDevice.ID?
    private(set) var masterVolume: Float
    private(set) var isMasterMuted: Bool
    var hasMasterVolumeControl: Bool
    var permission: CapturePermission
    var isMeteringActive = false

    @ObservationIgnored private let epoch = Date()
    @ObservationIgnored private(set) var setVolumeCalls = 0

    init(scenario: PreviewMixer.Scenario) {
        let base = PreviewMixer(scenario: scenario)
        sources = base.sources
        outputDevices = base.outputDevices
        defaultOutputDeviceID = base.defaultOutputDeviceID
        masterVolume = base.masterVolume
        isMasterMuted = base.isMasterMuted
        hasMasterVolumeControl = base.hasMasterVolumeControl
        permission = base.permission
    }

    // MARK: Harness mutators

    func setPlaying(_ playing: Bool, for id: AudioSource.ID) { update(id) { $0.isPlaying = playing } }
    func remove(_ id: AudioSource.ID) { sources.removeAll { $0.id == id } }
    func add(_ source: AudioSource) { sources.append(source) }
    func setIssue(_ issue: String?, for id: AudioSource.ID) { update(id) { $0.issue = issue } }
    func removeDevice(_ id: OutputDevice.ID) { outputDevices.removeAll { $0.id == id } }

    // MARK: AudioMixer

    func start() {}
    func stop() {}
    func requestPermission() { if permission == .undetermined { permission = .granted } }

    func setVolume(_ volume: Float, for id: AudioSource.ID) {
        setVolumeCalls += 1
        update(id) { $0.volume = MixerLimits.clamp(volume) }
    }
    func setMuted(_ muted: Bool, for id: AudioSource.ID) { update(id) { $0.isMuted = muted } }
    func setOutputDevice(_ deviceID: OutputDevice.ID?, for id: AudioSource.ID) { update(id) { $0.outputDeviceID = deviceID } }
    func reset(_ id: AudioSource.ID) {
        update(id) {
            $0.volume = MixerLimits.unityVolume
            $0.isMuted = false
            $0.outputDeviceID = nil
        }
    }
    func resetAll() { for s in sources { reset(s.id) } }
    func setMasterVolume(_ volume: Float) { masterVolume = min(max(volume, 0), 1) }
    func setMasterMuted(_ muted: Bool) { isMasterMuted = muted }
    func setDefaultOutputDevice(_ deviceID: OutputDevice.ID) {
        guard outputDevices.contains(where: { $0.id == deviceID }) else { return }
        defaultOutputDeviceID = deviceID
    }

    /// Same programme-like signal as `PreviewMixer.level(for:)`.
    func level(for id: AudioSource.ID) -> StereoLevel {
        guard isMeteringActive, let index = sources.firstIndex(where: { $0.id == id }) else { return .silent }
        let source = sources[index]
        guard source.isPlaying, !source.isMuted else { return .silent }
        let t = Date().timeIntervalSince(epoch)
        let seed = Double(index) * 1.7
        func wave(_ offset: Double) -> Float {
            let slow = 0.5 + 0.5 * sin(t * 1.3 + seed + offset)
            let mid = 0.5 + 0.5 * sin(t * 5.1 + seed * 2 + offset)
            let fast = 0.5 + 0.5 * sin(t * 17.0 + seed * 3 + offset)
            return Float(0.15 + 0.85 * (0.5 * slow + 0.3 * mid + 0.2 * fast))
        }
        return StereoLevel(left: wave(0) * source.volume * 0.8, right: wave(0.6) * source.volume * 0.8)
    }

    private func update(_ id: AudioSource.ID, _ change: (inout AudioSource) -> Void) {
        guard let i = sources.firstIndex(where: { $0.id == id }) else { return }
        change(&sources[i])
    }
}
