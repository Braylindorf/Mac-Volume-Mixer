import Foundation
import MixerKit
import Synchronization

struct MixSetting: Codable, Equatable, Sendable {
    var volume: Float = 1
    var muted = false
    var device: String?
    var gain: Float { muted ? 0 : DSP.gain(volume) }

    /// All that PathIntent.select and reconcile's issues read from a setting. Volume counts
    /// only as "exactly 1 or not": the gain itself is atomic and moves the sound without them.
    private var pathInputs: PathInputs { PathInputs(adjusted: volume != 1 || muted, device: device) }
    private struct PathInputs: Equatable { var adjusted: Bool; var device: String? }

    /// False when every app's path inputs are unchanged, so no tap, IOProc or issue can
    /// differ. A drag inside replay is this case; leaving or returning to exactly 1 is not.
    static func changesPaths(from old: [String: MixSetting], to new: [String: MixSetting]) -> Bool {
        for id in Set(old.keys).union(new.keys)
        where (old[id] ?? MixSetting()).pathInputs != (new[id] ?? MixSetting()).pathInputs { return true }
        return false
    }

    /// Metering decides between a monitor path and none for every playing app.
    static func changesPaths(from old: [String: MixSetting], metering wasMetering: Bool,
                             to new: [String: MixSetting], metering: Bool) -> Bool {
        wasMetering != metering || changesPaths(from: old, to: new)
    }
}

enum PathIntent: Equatable {
    case direct, monitor, replay(String)
    /// An adjusted app that is not playing: its tap silences it with nothing reading the tap
    /// and no IOProc anywhere, so the output can sleep.
    case standby

    /// `held` is an app that stopped moments ago and keeps its replay for now (PauseHold).
    static func select(_ setting: MixSetting, playing: Bool, held: Bool = false, metering: Bool, permission: CapturePermission,
                       available: Set<String>, defaultDevice: String?) -> Self {
        guard permission == .granted else { return .direct }
        let route = setting.device.flatMap { available.contains($0) ? $0 : nil }
        if setting.volume != 1 || setting.muted || route != nil {
            if let destination = route ?? defaultDevice { return playing || held ? .replay(destination) : .standby }
        }
        return playing && metering ? .monitor : .direct
    }
}

/// Standby loses the first moments of sound when the app plays again, while replay starts.
/// Keeping replay for a few seconds after a pause means seeking, changing track and a quick
/// pause and play lose nothing, and lets the last captured frames play out.
struct PauseHold {
    static let duration = DispatchTimeInterval.seconds(3)
    private(set) var deadline: DispatchTime?

    /// Returns whether to keep replay, and when to ask again if that has to be arranged.
    /// Each pause arranges it once; nothing repeats.
    mutating func update(playing: Bool, replaying: Bool, now: DispatchTime) -> (held: Bool, recheck: DispatchTime?) {
        guard !playing, replaying else { deadline = nil; return (false, nil) }
        if let deadline { return (now < deadline, nil) }
        let end = now + Self.duration
        deadline = end
        return (true, end)
    }
}

/// At most one queued write behind the currently executing one. A busy hardware queue
/// or defaults writer sees the latest drag value without replaying every intermediate edit.
final class Latest<Value: Sendable>: Sendable {
    private let pending = Mutex<Value?>(nil)

    func submit(_ value: Value, on queue: DispatchQueue, perform: @escaping @Sendable (Value) -> Void) {
        let schedule = pending.withLock { slot in
            let needsWork = slot == nil
            slot = value
            return needsWork
        }
        if schedule {
            queue.async { [self] in
                let latest = pending.withLock { slot in
                    let latest = slot
                    slot = nil
                    return latest
                }
                if let latest { perform(latest) }
            }
        }
    }
}

/// Writes are ordered on one queue. The MainActor keeps its own authoritative settings during a drag.
/// UserDefaults is documented thread-safe. Only the serial writer mutates its single key.
final class SettingsStore: @unchecked Sendable {
    private struct Pending {
        var value: [String: MixSetting]?
        var due = DispatchTime.now()
        /// Identifies the one armed trailing write. flush() retires it by changing this.
        var armed: Int?
        var generation = 0
    }
    private let queue = DispatchQueue(label: "VolumeMixer.settings", qos: .utility)
    private let pending = Mutex(Pending())
    private let defaults: UserDefaults?
    private let delay: DispatchTimeInterval
    static let key = "VolumeMixer.sourceSettings.v1"

    init(_ defaults: UserDefaults?, delay: DispatchTimeInterval = .milliseconds(400)) {
        self.defaults = defaults
        self.delay = delay
    }

    func load() -> [String: MixSetting] {
        guard let data = defaults?.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode([String: MixSetting].self, from: data) else { return [:] }
        return saved.mapValues {
            var valid = $0
            valid.volume = MixerLimits.clamp($0.volume)
            return valid
        }
    }

    /// Each write is a JSON encode and a message to cfprefsd, and a drag edits every frame,
    /// so only the value left once edits pause for `delay` is written. One one-shot block
    /// is armed per pause; a drag moves its deadline instead of arming another.
    func save(_ settings: [String: MixSetting]) {
        guard defaults != nil else { return }
        let due = DispatchTime.now() + delay
        let token = pending.withLock { p -> Int? in
            p.value = settings
            p.due = due
            guard p.armed == nil else { return nil }
            p.generation += 1
            p.armed = p.generation
            return p.generation
        }
        if let token { arm(token, at: due) }
    }

    private func arm(_ token: Int, at deadline: DispatchTime) {
        queue.asyncAfter(deadline: deadline) { [self] in fire(token) }
    }

    private func fire(_ token: Int) {
        enum Next { case idle, wait(DispatchTime), write([String: MixSetting]) }
        let next = pending.withLock { p -> Next in
            guard p.armed == token else { return .idle }
            guard let value = p.value else { p.armed = nil; return .idle }
            if DispatchTime.now() < p.due { return .wait(p.due) }
            p.armed = nil
            p.value = nil
            return .write(value)
        }
        switch next {
        case .idle: break
        case .wait(let deadline): arm(token, at: deadline)
        case .write(let value): write(value)
        }
    }

    private func write(_ settings: [String: MixSetting]) {
        guard let defaults else { return }
        if settings.isEmpty { defaults.removeObject(forKey: Self.key) }
        else if let data = try? JSONEncoder().encode(settings) { defaults.set(data, forKey: Self.key) }
    }

    /// Writes any pending value now (quit). An armed block that fires later finds nothing.
    func flush() {
        queue.sync {
            let value = pending.withLock { p -> [String: MixSetting]? in
                defer { p.value = nil; p.armed = nil }
                return p.value
            }
            if let value { write(value) }
        }
    }
}
