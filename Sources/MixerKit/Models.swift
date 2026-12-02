import Foundation

// MARK: - Audio source

/// One user-facing app that can make sound.
///
/// A source is what a person thinks of as "an app", not a process. A browser and all of its
/// helper/renderer processes are ONE source. The engine does that grouping.
public struct AudioSource: Identifiable, Hashable, Sendable {
    public typealias ID = String

    /// Stable across launches of the same app, so saved settings find it again.
    /// The owning app's bundle identifier when it has one, otherwise a stable fallback
    /// (for example the executable path).
    public let id: ID

    /// Display name, e.g. "Safari".
    public var name: String

    public var bundleID: String?

    /// The owning app's bundle on disk. The UI resolves the icon from this.
    public var bundleURL: URL?

    /// Every process currently grouped under this source.
    public var processIDs: [Int32]

    /// True while the app is actually sending audio to an output device right now.
    public var isPlaying: Bool

    /// Linear user value. 0 = silent, 1 = unity (100%), up to `MixerLimits.maxVolume` (boost).
    /// The engine owns the mapping from this value to gain.
    public var volume: Float

    public var isMuted: Bool

    /// Output device this app is routed to. `nil` follows the system default output.
    public var outputDeviceID: OutputDevice.ID?

    /// Set when the engine cannot control this source right now. Short, human-readable,
    /// ready to show as secondary text. `nil` when everything is fine.
    public var issue: String?

    public init(
        id: ID,
        name: String,
        bundleID: String? = nil,
        bundleURL: URL? = nil,
        processIDs: [Int32] = [],
        isPlaying: Bool = false,
        volume: Float = MixerLimits.unityVolume,
        isMuted: Bool = false,
        outputDeviceID: OutputDevice.ID? = nil,
        issue: String? = nil
    ) {
        self.id = id
        self.name = name
        self.bundleID = bundleID
        self.bundleURL = bundleURL
        self.processIDs = processIDs
        self.isPlaying = isPlaying
        self.volume = volume
        self.isMuted = isMuted
        self.outputDeviceID = outputDeviceID
        self.issue = issue
    }

    /// True when the user has changed anything from the untouched state
    /// (unity volume, not muted, default routing).
    public var isCustomized: Bool {
        isMuted || outputDeviceID != nil || abs(volume - MixerLimits.unityVolume) > MixerLimits.volumeEpsilon
    }
}

// MARK: - Output device

public struct OutputDevice: Identifiable, Hashable, Sendable {
    /// The Core Audio device UID. Stable across reboots and reconnects.
    public typealias ID = String

    public enum Kind: String, Sendable, CaseIterable {
        case builtInSpeaker
        case headphones      // wired jack
        case bluetooth
        case airPlay
        case usb
        case display         // HDMI / DisplayPort / Thunderbolt display
        case virtual         // loopback or aggregate devices made by other software
        case other
    }

    public let id: ID
    public var name: String
    public var kind: Kind

    public init(id: ID, name: String, kind: Kind = .other) {
        self.id = id
        self.name = name
        self.kind = kind
    }
}

// MARK: - Levels

/// Peak level per channel, after this app's gain, linear 0...1 (may exceed 1 briefly when boosted).
/// Mono sources report the same value in both channels.
public struct StereoLevel: Hashable, Sendable {
    public var left: Float
    public var right: Float

    public init(left: Float, right: Float) {
        self.left = left
        self.right = right
    }

    public static let silent = StereoLevel(left: 0, right: 0)

    public var peak: Float { max(left, right) }
}

// MARK: - Permission

/// macOS gates process taps behind the "System Audio Recording" privacy permission.
public enum CapturePermission: Sendable, Hashable {
    /// The user has not been asked yet.
    case undetermined
    case granted
    /// The user said no. Only System Settings can change it now.
    case denied
}

// MARK: - Limits

public enum MixerLimits {
    public static let minVolume: Float = 0
    public static let unityVolume: Float = 1
    /// 200%. Above unity is boost; the engine guards against clipping.
    public static let maxVolume: Float = 2
    /// Two volumes closer than this are the same volume.
    public static let volumeEpsilon: Float = 0.005

    public static func clamp(_ volume: Float) -> Float {
        guard volume.isFinite else { return unityVolume }
        return min(max(volume, minVolume), maxVolume)
    }
}
