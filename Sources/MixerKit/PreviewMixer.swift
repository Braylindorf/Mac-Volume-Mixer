import Foundation
import Observation

/// A fake `AudioMixer` with believable data and moving meters. Touches no real audio.
///
/// Use it to build and check UI, and as the reference for how an `AudioMixer` behaves
/// (optimistic setters, unknown ids ignored).
@MainActor
@Observable
public final class PreviewMixer: AudioMixer {

    public enum Scenario: Sendable {
        /// A realistic busy desktop: several apps, some playing, some customized.
        case busy
        /// Nothing is making sound.
        case empty
        /// One app only.
        case single
        /// Permission has not been asked for yet.
        case needsPermission
        /// Permission was refused.
        case permissionDenied
        /// More apps than fit without scrolling, with long names.
        case crowded
    }

    public private(set) var sources: [AudioSource]
    public private(set) var outputDevices: [OutputDevice]
    public private(set) var defaultOutputDeviceID: OutputDevice.ID?
    public private(set) var masterVolume: Float
    public private(set) var isMasterMuted: Bool
    public private(set) var hasMasterVolumeControl: Bool
    public private(set) var permission: CapturePermission
    public var isMeteringActive: Bool = false

    @ObservationIgnored private let epoch = Date()

    public init(scenario: Scenario = .busy) {
        let devices = [
            OutputDevice(id: "preview.speakers", name: "MacBook Pro Speakers", kind: .builtInSpeaker),
            OutputDevice(id: "preview.airpods", name: "AirPods Pro", kind: .bluetooth),
            OutputDevice(id: "preview.display", name: "Studio Display", kind: .display),
            OutputDevice(id: "preview.dac", name: "Scarlett 2i2 USB", kind: .usb),
        ]
        outputDevices = devices
        defaultOutputDeviceID = devices[0].id
        masterVolume = 0.62
        isMasterMuted = false
        hasMasterVolumeControl = true
        permission = .granted

        func app(_ name: String, _ bundleID: String, _ path: String, playing: Bool = false,
                 volume: Float = 1, muted: Bool = false, device: String? = nil, issue: String? = nil) -> AudioSource {
            AudioSource(id: bundleID, name: name, bundleID: bundleID,
                        bundleURL: URL(fileURLWithPath: path), processIDs: [], isPlaying: playing,
                        volume: volume, isMuted: muted, outputDeviceID: device, issue: issue)
        }

        let busy = [
            app("Music", "com.apple.Music", "/System/Applications/Music.app", playing: true, volume: 0.7),
            app("Safari", "com.apple.Safari", "/Applications/Safari.app", playing: true),
            app("FaceTime", "com.apple.FaceTime", "/System/Applications/FaceTime.app", playing: true,
                volume: 1.35, device: "preview.airpods"),
            app("Podcasts", "com.apple.podcasts", "/System/Applications/Podcasts.app", volume: 0.45, muted: true),
            app("Messages", "com.apple.MobileSMS", "/System/Applications/Messages.app"),
        ]

        switch scenario {
        case .busy:
            sources = busy
        case .empty:
            sources = []
        case .single:
            sources = [busy[0]]
        case .needsPermission:
            sources = []
            permission = .undetermined
        case .permissionDenied:
            sources = []
            permission = .denied
        case .crowded:
            sources = busy + [
                app("TV", "com.apple.TV", "/System/Applications/TV.app", playing: true, volume: 0.9),
                app("QuickTime Player", "com.apple.QuickTimePlayerX", "/System/Applications/QuickTime Player.app"),
                app("Voice Memos", "com.apple.VoiceMemos", "/System/Applications/Voice Memos.app", playing: true, volume: 2),
                app("An App With A Remarkably Long Name That Must Truncate", "preview.long",
                    "/System/Applications/Utilities/Terminal.app", playing: true, volume: 0.2),
                app("Photo Booth", "com.apple.PhotoBooth", "/System/Applications/Photo Booth.app",
                    issue: "Can't control this app right now"),
                app("System Settings", "com.apple.systempreferences", "/System/Applications/System Settings.app", muted: true),
                app("Finder", "com.apple.finder", "/System/Library/CoreServices/Finder.app"),
            ]
        }
    }

    public func start() {}
    public func stop() {}

    public func requestPermission() {
        if permission == .undetermined { permission = .granted }
    }

    public func setVolume(_ volume: Float, for id: AudioSource.ID) {
        update(id) { $0.volume = MixerLimits.clamp(volume) }
    }

    public func setMuted(_ muted: Bool, for id: AudioSource.ID) {
        update(id) { $0.isMuted = muted }
    }

    public func setOutputDevice(_ deviceID: OutputDevice.ID?, for id: AudioSource.ID) {
        update(id) { $0.outputDeviceID = deviceID }
    }

    public func reset(_ id: AudioSource.ID) {
        update(id) {
            $0.volume = MixerLimits.unityVolume
            $0.isMuted = false
            $0.outputDeviceID = nil
        }
    }

    public func resetAll() {
        for source in sources { reset(source.id) }
    }

    public func setMasterVolume(_ volume: Float) {
        masterVolume = min(max(volume, 0), 1)
    }

    public func setMasterMuted(_ muted: Bool) {
        isMasterMuted = muted
    }

    public func setDefaultOutputDevice(_ deviceID: OutputDevice.ID) {
        guard outputDevices.contains(where: { $0.id == deviceID }) else { return }
        defaultOutputDeviceID = deviceID
    }

    public func level(for id: AudioSource.ID) -> StereoLevel {
        guard isMeteringActive,
              let index = sources.firstIndex(where: { $0.id == id }) else { return .silent }
        let source = sources[index]
        guard source.isPlaying, !source.isMuted else { return .silent }

        // Layered sines that look like programme material rather than a metronome.
        let t = Date().timeIntervalSince(epoch)
        let seed = Double(index) * 1.7
        func wave(_ offset: Double) -> Float {
            let slow = 0.5 + 0.5 * sin(t * 1.3 + seed + offset)
            let mid = 0.5 + 0.5 * sin(t * 5.1 + seed * 2 + offset)
            let fast = 0.5 + 0.5 * sin(t * 17.0 + seed * 3 + offset)
            return Float(0.15 + 0.85 * (0.5 * slow + 0.3 * mid + 0.2 * fast))
        }
        let gain = source.volume
        return StereoLevel(left: wave(0) * gain * 0.8, right: wave(0.6) * gain * 0.8)
    }

    private func update(_ id: AudioSource.ID, _ change: (inout AudioSource) -> Void) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        change(&sources[index])
    }
}
