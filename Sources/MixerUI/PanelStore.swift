import AppKit
import MixerKit
import Observation
import SwiftUI

/// One app row's state, observed on its own.
///
/// `AudioMixer.sources` is a single array, so anything that reads it re-evaluates whenever ANY
/// app changes. The store copies each source into its own `RowModel` and writes only the
/// fields that actually changed, so dragging Music's slider invalidates Music's row and nothing
/// else.
@MainActor
@Observable
final class RowModel: Identifiable {
    let id: AudioSource.ID
    private(set) var name: String
    private(set) var icon: NSImage
    private(set) var isPlaying: Bool
    private(set) var volume: Float
    private(set) var isMuted: Bool
    private(set) var outputDeviceID: OutputDevice.ID?
    private(set) var issue: String?
    /// The app quit while someone was pointing into the list. Shown dimmed until they leave.
    fileprivate(set) var isGone = false
    /// True for a moment after a keyboard or scroll adjustment, so the readout shows.
    fileprivate(set) var isAdjusting = false

    @ObservationIgnored private var bundleURL: URL?
    /// Ends `isAdjusting`. Alive only while the readout is showing.
    @ObservationIgnored fileprivate var readoutTimeout: Task<Void, Never>?

    init(_ source: AudioSource) {
        id = source.id
        name = source.name
        bundleURL = source.bundleURL
        icon = AppIconCache.icon(for: source.bundleURL, sourceID: source.id)
        isPlaying = source.isPlaying
        volume = source.volume
        isMuted = source.isMuted
        outputDeviceID = source.outputDeviceID
        issue = source.issue
    }

    /// Copies a source in, touching only what changed (an @Observable write always notifies).
    func apply(_ s: AudioSource) {
        if name != s.name { name = s.name }
        if bundleURL != s.bundleURL { bundleURL = s.bundleURL; icon = AppIconCache.icon(for: s.bundleURL, sourceID: s.id) }
        if isPlaying != s.isPlaying { isPlaying = s.isPlaying }
        if volume != s.volume { volume = s.volume }
        if isMuted != s.isMuted { isMuted = s.isMuted }
        if outputDeviceID != s.outputDeviceID { outputDeviceID = s.outputDeviceID }
        if issue != s.issue { issue = s.issue }
        if isGone { isGone = false }
    }

    var isCustomized: Bool {
        isMuted || outputDeviceID != nil || abs(volume - MixerLimits.unityVolume) > MixerLimits.volumeEpsilon
    }
}

/// Owns the panel's derived state: per-row models, which rows lead, and input routing.
///
/// Ordering rules (decided so rows never jump while someone is aiming):
/// 1. Apps playing now (or within the last 20 s) lead, in the engine's stable order.
/// 2. Then apps the person has customized (volume, mute, routing) or that have an issue.
/// 3. Idle, untouched apps collapse behind one "N more apps" line.
/// A row may move UP while the panel is open (an app starts playing) but never down; it settles
/// into its true place the next time the panel opens. While the pointer is in the list, a
/// slider is held, or keyboard focus is in the list, nothing reorders at all: new apps append
/// at the end and apps that quit stay in place, dimmed, until the pointer leaves.
@MainActor
@Observable
final class PanelStore {
    static let masterKey = "\u{0}master"
    static let recentWindow: Duration = .seconds(20)

    @ObservationIgnored let mixer: any AudioMixer
    @ObservationIgnored private(set) var rows: [AudioSource.ID: RowModel] = [:]

    private(set) var mainIDs: [AudioSource.ID] = []
    private(set) var idleIDs: [AudioSource.ID] = []
    var showsIdle = false
    var showsDevices = false
    /// Readout flag for the master slider during scroll / keyboard adjustment.
    private(set) var masterAdjusting = false
    /// Focus rings show only while someone is navigating with the keyboard (as on macOS).
    var showsFocusRing = false

    @ObservationIgnored var reduceMotion = false
    @ObservationIgnored private(set) var knownDeviceNames: [OutputDevice.ID: String] = [:]
    @ObservationIgnored private var tiers: [AudioSource.ID: Int] = [:]
    @ObservationIgnored private var lastHeard: [AudioSource.ID: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var isObserving = false
    /// The panel the rows are for, once `start(host:)` has it. Without one the store treats
    /// the panel as always on screen.
    @ObservationIgnored private weak var host: (any MixerHost)?
    /// While the panel is hidden, rows are not kept in step with the mixer: an app starting
    /// or stopping sound only marks them stale, and they catch up as the panel opens.
    @ObservationIgnored private var isVisible = true
    @ObservationIgnored private var isStale = false
    @ObservationIgnored private var needsOpenSync = false
    /// What the last relayout ordered, so an edit that moves no row skips the work.
    @ObservationIgnored private var lastLayout: LayoutInputs?
    @ObservationIgnored private var masterReadoutTimeout: Task<Void, Never>?
    /// How long the readout stays up after a keyboard or scroll adjustment.
    private static let readoutHold: Duration = .seconds(1.2)

    // Freeze inputs. Set by views; never observed.
    @ObservationIgnored var isPointerInList = false { didSet { if oldValue != isPointerInList { freezeChanged() } } }
    @ObservationIgnored var isFocusInList = false { didSet { if oldValue != isFocusInList { freezeChanged() } } }
    @ObservationIgnored private var activeInteractions = 0

    // Scroll routing inputs. Set by views; never observed.
    /// Row and slider frames in the panel's coordinate space (top-left origin), so a scroll
    /// lands on whatever is under the pointer even while the list moves beneath it.
    @ObservationIgnored var rowFrames: [String: CGRect] = [:]
    @ObservationIgnored var sliderFrames: [String: CGRect] = [:]
    /// The visible part of the scrolling list; rows scrolled out of it don't take scrolls.
    @ObservationIgnored var listFrame: CGRect = .null
    /// The panel's window, for converting window-less (screen-located) events only.
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var hoveredRowID: String?
    @ObservationIgnored var hoveredSliderID: String?
    @ObservationIgnored var listIsScrollable = false
    @ObservationIgnored private var scrollGesture: ScrollGesture = .idle
    @ObservationIgnored private var detentHold: Double = 0

    private enum ScrollGesture { case idle, undecided, adjusting(String), passing }

    private struct LayoutInputs: Equatable {
        var ids: [AudioSource.ID]
        var tiers: [Int]
        var frozen: Bool
        var showsIdle: Bool
    }

    init(mixer: any AudioMixer) {
        self.mixer = mixer
        // Populate before the first body, so the shell's first measurement is the real panel.
        rememberDevices()
        sync(fresh: true)
    }

    private struct WeakStore { weak var store: PanelStore? }
    private static var stores: [ObjectIdentifier: WeakStore] = [:]

    /// One store per mixer. Building `MixerPanelView` again (for example inside a parent's
    /// body) reuses it and never re-reads the mixer, so the parent doesn't start observing it.
    static func shared(for mixer: any AudioMixer) -> PanelStore {
        let key = ObjectIdentifier(mixer)
        if let existing = stores[key]?.store { return existing }
        stores = stores.filter { $0.value.store != nil }
        let store = PanelStore(mixer: mixer)
        stores[key] = WeakStore(store: store)
        return store
    }

    var isFrozen: Bool { isPointerInList || isFocusInList || activeInteractions > 0 }

    // MARK: Observation

    /// Begin mirroring the mixer, for the panel `host` shows. Idempotent.
    func start(host: (any MixerHost)? = nil) {
        rememberDevices()
        sync(fresh: true)
        guard !isObserving else { return }
        isObserving = true
        observeSources()
        observeDevices()
        if let host {
            self.host = host
            isVisible = host.isPanelVisible
            needsOpenSync = !isVisible
            observeVisibility()
        }
    }

    private func observeSources() {
        withObservationTracking {
            _ = mixer.sources
        } onChange: { [weak self] in
            // onChange fires before the write lands; read the new value on the next turn.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.isVisible { self.sync(fresh: false) } else { self.noteWhileHidden() }
                    self.observeSources()
                }
            }
        }
    }

    /// Hidden: keep only what ordering needs later (who was heard, and when). No row, icon
    /// or layout work happens until the panel opens.
    private func noteWhileHidden() {
        let now = ContinuousClock.now
        for s in mixer.sources where s.isPlaying { lastHeard[s.id] = now }
        isStale = true
    }

    private func observeVisibility() {
        guard let host else { return }
        withObservationTracking {
            _ = host.isPanelVisible
        } onChange: { [weak self] in
            // Called as the value is about to change, on the main actor that changes it. The
            // shell sets it before measuring the panel to open it, so rows that went stale
            // while hidden are brought up to date in time for that measurement.
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.isVisible { self.panelDidOpen() }
                self.isVisible.toggle()
                // Re-arm on the next turn, and read the real value then, in case it flipped
                // more than once in between.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let host = self.host else { return }
                        self.isVisible = host.isPanelVisible
                        self.observeVisibility()
                    }
                }
            }
        }
    }

    private func observeDevices() {
        withObservationTracking {
            _ = mixer.outputDevices
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.rememberDevices()
                    self.observeDevices()
                }
            }
        }
    }

    private func rememberDevices() {
        for d in mixer.outputDevices { knownDeviceNames[d.id] = d.name }
    }

    /// The panel just came on screen: everything settles into its true order.
    func panelDidOpen() {
        needsOpenSync = false
        isPointerInList = false
        isFocusInList = false
        activeInteractions = 0
        sync(fresh: true)
    }

    /// Runs `panelDidOpen()` only if the current open cycle has not already synced
    /// (for example when `observeVisibility()` already caught up before measurement).
    func panelDidOpenIfNeeded() {
        guard needsOpenSync else { return }
        panelDidOpen()
    }

    /// The panel just went off screen. Nothing of the panel's stays scheduled while it is
    /// closed, so readouts end now instead of on their timers.
    func panelDidClose() {
        needsOpenSync = true
        if showsDevices { showsDevices = false }
        masterReadoutTimeout?.cancel()
        masterReadoutTimeout = nil
        if masterAdjusting { masterAdjusting = false }
        for row in rows.values { endReadout(row) }
    }

    /// True while any readout is waiting to end. For tests.
    var hasPendingReadoutTimeout: Bool {
        masterReadoutTimeout != nil || rows.values.contains { $0.readoutTimeout != nil }
    }

    private func endReadout(_ row: RowModel) {
        row.readoutTimeout?.cancel()
        row.readoutTimeout = nil
        if row.isAdjusting { row.isAdjusting = false }
    }

    private func sync(fresh: Bool) {
        isStale = false
        let sources = mixer.sources
        let now = ContinuousClock.now
        var present = Set<AudioSource.ID>()
        for s in sources {
            present.insert(s.id)
            if let row = rows[s.id] { row.apply(s) } else { rows[s.id] = RowModel(s) }
            if s.isPlaying { lastHeard[s.id] = now }
        }
        for (id, row) in rows where !present.contains(id) && !row.isGone {
            row.isGone = true
        }
        relayout(sources: sources, present: present, fresh: fresh, now: now)
    }

    private func relayout(sources: [AudioSource], present: Set<AudioSource.ID>, fresh: Bool, now: ContinuousClock.Instant) {
        var order: [AudioSource.ID: Int] = [:]
        for (i, s) in sources.enumerated() where order[s.id] == nil { order[s.id] = i }

        for s in sources {
            let heard = lastHeard[s.id].map { now - $0 < Self.recentWindow } ?? false
            let current = (s.isPlaying || heard) ? 0 : ((s.isCustomized || s.issue != nil) ? 1 : 2)
            tiers[s.id] = fresh ? current : min(current, tiers[s.id] ?? current)
        }

        // A drag rewrites `sources` every frame without moving any row. Same apps, same
        // tiers, same freeze: the order below would come out as it already is.
        let inputs = LayoutInputs(ids: sources.map(\.id), tiers: sources.map { tiers[$0.id] ?? 2 },
                                  frozen: isFrozen, showsIdle: showsIdle)
        if !fresh, inputs == lastLayout { return }
        lastLayout = inputs

        var main: [AudioSource.ID]
        var idle: [AudioSource.ID]

        if isFrozen && !fresh {
            // Nothing moves. Newcomers append; leavers stay (dimmed) until the freeze ends.
            main = mainIDs
            idle = idleIDs
            if !showsIdle { idle.removeAll { !present.contains($0) } }
            var placed = Set(main).union(idle)
            for s in sources where placed.insert(s.id).inserted {
                if (tiers[s.id] ?? 2) <= 1 { main.append(s.id) } else { idle.append(s.id) }
            }
            if !showsIdle {
                // A collapsed idle app that starts playing is not under anyone's pointer.
                let promoted = idle.filter { (tiers[$0] ?? 2) <= 1 }
                idle.removeAll { promoted.contains($0) }
                main.append(contentsOf: promoted)
            }
        } else {
            let ids = sources.map(\.id).filter { order[$0] != nil }
            var seen = Set<AudioSource.ID>()
            let unique = ids.filter { seen.insert($0).inserted }
            main = unique.filter { (tiers[$0] ?? 2) <= 1 }
                .sorted { (tiers[$0]!, order[$0]!) < (tiers[$1]!, order[$1]!) }
            idle = unique.filter { (tiers[$0] ?? 2) == 2 }
        }

        let visible = Set(main).union(idle)
        for (id, row) in rows where !visible.contains(id) {
            endReadout(row)
            rows[id] = nil
            tiers[id] = nil
        }
        if idle.isEmpty, showsIdle { showsIdle = false }

        guard main != mainIDs || idle != idleIDs else { return }
        if fresh {
            mainIDs = main
            idleIDs = idle
        } else {
            withAnimation(Motion(reduce: reduceMotion).layout) {
                mainIDs = main
                idleIDs = idle
            }
        }
    }

    private func freezeChanged() {
        if !isFrozen { sync(fresh: false) }
    }

    // MARK: Interaction bracketing

    func beginInteraction() { activeInteractions += 1 }
    func endInteraction() {
        activeInteractions = max(0, activeInteractions - 1)
        if activeInteractions == 0 { freezeChanged() }
    }

    // MARK: Actions

    private func syncRow(_ id: AudioSource.ID) {
        guard let row = rows[id], let s = mixer.sources.first(where: { $0.id == id }) else { return }
        row.apply(s)
    }

    func setVolume(_ volume: Float, for id: AudioSource.ID) {
        if id == Self.masterKey { mixer.setMasterVolume(volume); return }
        mixer.setVolume(volume, for: id)
        syncRow(id)
    }

    func volume(for id: String) -> Float? {
        if id == Self.masterKey { return mixer.hasMasterVolumeControl ? mixer.masterVolume : nil }
        guard let row = rows[id], row.issue == nil, !row.isGone else { return nil }
        return row.volume
    }

    func scale(for id: String) -> VolumeScale { id == Self.masterKey ? .master : .app }

    func toggleMute(_ id: AudioSource.ID) {
        if id == Self.masterKey { mixer.setMasterMuted(!mixer.isMasterMuted); return }
        guard let row = rows[id] else { return }
        mixer.setMuted(!row.isMuted, for: id)
        syncRow(id)
    }

    func route(_ device: OutputDevice.ID?, for id: AudioSource.ID) {
        mixer.setOutputDevice(device, for: id)
        syncRow(id)
    }

    func reset(_ id: AudioSource.ID) {
        mixer.reset(id)
        syncRow(id)
    }

    func resetAll() {
        mixer.resetAll()
        for s in mixer.sources { rows[s.id]?.apply(s) }
    }

    /// Keyboard / scroll-notch nudge in whole steps.
    func nudge(_ id: String, by step: Float) {
        guard let v = volume(for: id) else { return }
        let next = scale(for: id).stepped(v, by: step)
        if next != v { setVolume(next, for: id) }
        markAdjusting(id)
    }

    /// Shows the readout for a moment after a non-pointer adjustment.
    ///
    /// One timeout per readout: each adjustment replaces the one before it, so a long scroll
    /// leaves a single pending wake instead of one per step, and `panelDidClose` can end it.
    func markAdjusting(_ id: String) {
        if id == Self.masterKey {
            if !masterAdjusting { masterAdjusting = true }
            masterReadoutTimeout?.cancel()
            masterReadoutTimeout = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.readoutHold)
                guard !Task.isCancelled, let self else { return }
                self.masterReadoutTimeout = nil
                self.masterAdjusting = false
            }
            return
        }
        guard let row = rows[id] else { return }
        if !row.isAdjusting { row.isAdjusting = true }
        row.readoutTimeout?.cancel()
        row.readoutTimeout = Task { @MainActor [weak row] in
            try? await Task.sleep(for: Self.readoutHold)
            guard !Task.isCancelled, let row else { return }
            row.readoutTimeout = nil
            row.isAdjusting = false
        }
    }

    // MARK: Scroll wheel / trackpad

    /// Routes a scroll event to the row under the pointer. Returns true when consumed.
    ///
    /// Horizontal swipes over a row always adjust it. Vertical swipes adjust the row when the
    /// pointer is on its slider, or anywhere on the row when the list is not scrollable;
    /// otherwise they scroll the list. The decision is made once per gesture, so a swipe that
    /// starts scrolling the list keeps scrolling it. Momentum after an adjustment is swallowed.
    func handleScroll(_ event: NSEvent) -> Bool {
        let precise = event.hasPreciseScrollingDeltas
        let inverted = event.isDirectionInvertedFromDevice
        let up = inverted ? -event.scrollingDeltaY : event.scrollingDeltaY
        let right = inverted ? event.scrollingDeltaX : -event.scrollingDeltaX

        if !event.momentumPhase.isEmpty {
            if case .adjusting = scrollGesture {
                if event.momentumPhase.contains(.ended) || event.momentumPhase.contains(.cancelled) { scrollGesture = .idle }
                return true
            }
            return false
        }

        if event.phase.contains(.began) || event.phase.contains(.mayBegin) {
            scrollGesture = .undecided
            detentHold = 0
            return false
        }

        // Discrete wheels have no phase: each notch decides on its own.
        let isDiscreteEvent = event.phase.isEmpty
        if isDiscreteEvent { scrollGesture = .undecided }

        if case .undecided = scrollGesture {
            guard abs(up) > 0 || abs(right) > 0 else { return false }
            let horizontal = abs(right) > abs(up)
            let (rowUnder, onSlider) = target(for: event)
            Probe.count("scroll.target \(rowUnder ?? "none")\(onSlider ? " (slider)" : "")")
            if let row = rowUnder,
               horizontal || onSlider || row == Self.masterKey || !listIsScrollable,
               volume(for: row) != nil {
                scrollGesture = .adjusting(row)
            } else {
                scrollGesture = .passing
            }
        }

        let ended = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        defer { if ended || isDiscreteEvent { if case .passing = scrollGesture { scrollGesture = .idle } } }

        guard case .adjusting(let id) = scrollGesture else { return false }
        let delta = abs(right) > abs(up) ? right : up
        if precise {
            applyScroll(id, positionDelta: Double(delta) * 0.0032)
        } else {
            let notches = max(1, abs(delta).rounded())
            nudge(id, by: Float(delta > 0 ? 1 : -1) * Float(notches) * 0.05)
        }
        if ended { scrollGesture = .idle }
        return true
    }

    /// The row (and whether its slider) under the event. Uses the event's location; falls back
    /// to hover tracking for events that carry no window.
    private func target(for event: NSEvent) -> (String?, Bool) {
        let local: NSPoint
        let host: NSWindow
        // Only the panel's own window: never another window of the app (the menu bar item).
        if let w = event.window, let mine = window, w !== mine { return (nil, false) }
        if let w = event.window {
            host = w
            local = event.locationInWindow
        } else if let w = window {
            host = w
            local = w.convertPoint(fromScreen: event.locationInWindow)
        } else {
            return (hoveredRowID, hoveredSliderID != nil && hoveredSliderID == hoveredRowID)
        }
        guard let height = host.contentView?.bounds.height else { return (nil, false) }
        let p = CGPoint(x: local.x, y: height - local.y)
        for (id, frame) in rowFrames where frame.contains(p) {
            if id != Self.masterKey && !listFrame.contains(p) { continue }
            let onSlider = sliderFrames[id].map { $0.insetBy(dx: -4, dy: -6).contains(p) } ?? false
            return (id, onSlider)
        }
        return (nil, false)
    }

    private func applyScroll(_ id: String, positionDelta: Double) {
        guard let v = volume(for: id), positionDelta != 0 else { return }
        let scale = scale(for: id)
        let p0 = scale.position(for: v)
        var p = p0 + positionDelta
        if let u = scale.unityPosition {
            if scale.isUnity(v) {
                // Magnetic: hold at 100% until the swipe pushes through.
                detentHold += positionDelta
                guard abs(detentHold) > 0.045 else { markAdjusting(id); return }
                p = u + detentHold
                detentHold = 0
            } else if (p0 < u && p >= u) || (p0 > u && p <= u) {
                p = u
                detentHold = 0
                Haptics.detent()
            }
        }
        let next = scale.value(at: p)
        setVolume(next, for: id)
        markAdjusting(id)
    }
}

enum Haptics {
    @MainActor static func detent() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }
}
