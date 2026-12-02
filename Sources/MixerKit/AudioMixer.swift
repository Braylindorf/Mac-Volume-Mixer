import Observation

/// The contract between the audio engine and everything that drives it.
///
/// The engine (`MixerEngine.CoreAudioMixer`) implements this. The UI (`MixerUI`) and the app
/// shell (`VolumeMixer`) only ever see `any AudioMixer`. `PreviewMixer` is a fake for building
/// and checking UI without touching real audio.
///
/// Rules every implementation keeps:
///
/// - **Observable state.** Every `get` property below is tracked by Observation, so SwiftUI
///   updates on its own. Mutate them on the main actor only.
/// - **Setters are instant and optimistic.** A `set…` call updates the matching property
///   before it returns, so a slider never fights the value it just wrote. The audio follows
///   within one render cycle, ramped so there is no click.
/// - **Unknown ids are ignored**, never a crash. Apps quit while a finger is on a slider.
/// - **Settings persist.** Volume, mute and routing are saved per `AudioSource.ID` and are
///   re-applied the moment that app next makes sound, with no UI involved.
/// - **Untouched means untouched.** A source at unity, unmuted, on default routing must cost
///   nothing: its audio is not intercepted at all unless metering is active.
@MainActor
public protocol AudioMixer: AnyObject, Observable {

    // MARK: State

    /// Every running app that currently holds an audio output, playing or not.
    /// Order is stable (engine keeps insertion order); the UI decides sorting and filtering.
    var sources: [AudioSource] { get }

    /// Output devices a person could pick. Excludes this app's own private devices.
    var outputDevices: [OutputDevice] { get }

    /// The system default output device, if any.
    var defaultOutputDeviceID: OutputDevice.ID? { get }

    /// Volume of the system default output device, 0...1.
    var masterVolume: Float { get }
    var isMasterMuted: Bool { get }

    /// False when the default output has no software volume (some HDMI / digital outputs).
    /// The UI disables the master slider instead of pretending.
    var hasMasterVolumeControl: Bool { get }

    var permission: CapturePermission { get }

    // MARK: Lifecycle

    /// Begin watching the system. Idempotent. Re-applies saved settings to anything playing.
    func start()

    /// Release every tap and device this engine made, returning all apps to normal audio.
    /// Idempotent. Saved settings are kept.
    func stop()

    /// Trigger the system permission prompt if the user has not been asked.
    /// `permission` updates when the answer is known.
    func requestPermission()

    // MARK: Per-app control

    /// `volume` is clamped to `MixerLimits`.
    func setVolume(_ volume: Float, for id: AudioSource.ID)
    func setMuted(_ muted: Bool, for id: AudioSource.ID)

    /// `nil` returns the app to the system default output.
    /// A device that later disappears falls back to the default without losing the saved choice.
    func setOutputDevice(_ deviceID: OutputDevice.ID?, for id: AudioSource.ID)

    /// Put one app back to unity, unmuted, default routing.
    func reset(_ id: AudioSource.ID)

    /// Put every app back, including saved settings for apps that are not running.
    func resetAll()

    // MARK: System output

    func setMasterVolume(_ volume: Float)
    func setMasterMuted(_ muted: Bool)
    func setDefaultOutputDevice(_ deviceID: OutputDevice.ID)

    // MARK: Metering

    /// While true the engine measures levels for every playing source. The app shell turns
    /// this on only while the panel is on screen, so meters cost nothing the rest of the time.
    /// Turning metering on or off must not be audible.
    var isMeteringActive: Bool { get set }

    /// Latest peak level for a source. Cheap enough to call per source, per display frame.
    /// NOT observable: poll it from a display-linked timeline. Returns `.silent` for unknown
    /// ids, for sources that are not playing, and whenever metering is inactive.
    func level(for id: AudioSource.ID) -> StereoLevel
}
