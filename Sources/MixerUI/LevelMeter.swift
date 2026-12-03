import AppKit
import MixerKit
import QuartzCore
import SwiftUI

/// A live stereo level meter drawn inside a slider's fill: left channel on the upper lane,
/// right on the lower.
///
/// Meters are polled, not observed. A `CADisplayLink` owned by this view reads
/// `mixer.level(for:)` each frame and moves four layers inside a `CATransaction` with actions
/// off. No SwiftUI view body runs per frame. One shared 60 Hz display link drives every meter
/// in a single transaction, and it runs only while at least one meter needs it: the panel is
/// visible and that row is playing, unmuted and on screen (plus the moment it takes the bars
/// to fall to zero). With nothing playing, or the panel hidden, no timer runs at all.
struct LevelMeter: NSViewRepresentable {
    let id: AudioSource.ID
    let mixer: any AudioMixer
    /// The app's volume, used to show the source's own loudness within its fill.
    var volume: Float
    /// Where 100% falls inside the meter's width (0...1), if the fill reaches past it.
    var unityFraction: CGFloat?
    var isActive: Bool
    var isRunning: Bool

    func makeNSView(context: Context) -> LevelMeterView {
        let view = LevelMeterView()
        let mixer = self.mixer
        let id = self.id
        view.sourceID = id
        view.level = { mixer.level(for: id) }
        apply(to: view)
        return view
    }

    func updateNSView(_ view: LevelMeterView, context: Context) {
        apply(to: view)
    }

    private func apply(to view: LevelMeterView) {
        view.volume = volume
        view.unityFraction = unityFraction
        view.isRunning = isRunning
        view.isActive = isActive
    }
}

/// Meter ballistics for one channel: instant attack, smooth exponential release and a peak
/// marker that holds, then falls. Values are in display units (0...1 of the lane).
struct MeterBallistics {
    var value: Double = 0
    var peak: Double = 0
    var peakAge: Double = 0

    static let release: Double = 0.22      // seconds (time constant)
    static let peakHold: Double = 0.9      // seconds
    static let peakFall: Double = 1.1      // lane widths per second

    mutating func step(target: Double, dt: Double) {
        if target >= value {
            value = target
        } else {
            value += (target - value) * (1 - exp(-dt / Self.release))
            if value < 0.002 { value = 0 }
        }
        if value >= peak {
            peak = value
            peakAge = 0
        } else {
            peakAge += dt
            if peakAge > Self.peakHold { peak = max(value, peak - Self.peakFall * dt) }
        }
    }

    var isAtRest: Bool { value == 0 && peak <= 0.002 }

    /// Linear amplitude → lane fraction, over a 42 dB window with the top spread out so
    /// programme material moves visibly instead of pinning near full.
    static func display(_ amplitude: Float) -> Double {
        guard amplitude > 0.00001 else { return 0 }
        let db = 20 * log10(Double(amplitude))
        let norm = min(max((db + 42) / 42, 0), 1)
        return pow(norm, 1.6)
    }

    /// Matches the engine's perceptual taper (`v^1.660964` below unity, linear boost above)
    /// so the meter inside a slider fill recovers the source's true pre-gain loudness.
    static func perceptualGain(for volume: Float) -> Float {
        let v = MixerLimits.clamp(volume)
        return v < 1 ? powf(v, 1.660964) : v
    }
}

final class LevelMeterView: NSView {
    var sourceID = ""
    var level: (@MainActor () -> StereoLevel)?
    var volume: Float = 1
    var unityFraction: CGFloat? { didSet { if oldValue != unityFraction { render() } } }
    var isActive = false { didSet { if oldValue != isActive { updateLink() } } }
    var isRunning = true { didSet { if oldValue != isRunning { updateLink() } } }

    private var channels = [MeterBallistics(), MeterBallistics()]

    private let bars = [CALayer(), CALayer()]
    private let boosts = [CALayer(), CALayer()]
    private let peaks = [CALayer(), CALayer()]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        guard let root = layer else { return }
        root.masksToBounds = true
        for i in 0..<2 {
            root.addSublayer(bars[i])
            root.addSublayer(boosts[i])
            root.addSublayer(peaks[i])
        }
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override func isAccessibilityElement() -> Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateLink()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2
        render()
    }

    private func applyColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = NSColor.controlAccentColor.cgColor
            let boost = Palette.boostNS.cgColor
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            for i in 0..<2 {
                bars[i].backgroundColor = accent
                boosts[i].backgroundColor = boost
                peaks[i].backgroundColor = accent
            }
            CATransaction.commit()
        }
    }

    private func updateLink() {
        guard window != nil else {
            MeterClock.shared.remove(self)
            return
        }
        if !isRunning {
            // Panel hidden: stop at once; nobody is watching the fall.
            MeterClock.shared.remove(self)
            channels = [MeterBallistics(), MeterBallistics()]
            render()
            return
        }
        if isActive || channels.contains(where: { !$0.isAtRest }) {
            MeterClock.shared.add(self)
        } else {
            MeterClock.shared.remove(self)
        }
    }

    /// One frame. Returns false when the meter has come to rest and can leave the clock.
    fileprivate func step(dt: Double) -> Bool {
        Probe.meterTick(sourceID)
        let raw = (isActive ? level?() : nil) ?? .silent
        // The meter lives inside the fill, so show the source's own loudness (pre-gain);
        // the fill's length already shows the gain.
        let gain = MeterBallistics.perceptualGain(for: volume)
        let targetL = gain > 0.0001 ? MeterBallistics.display(raw.left / gain) : 0
        let targetR = gain > 0.0001 ? MeterBallistics.display(raw.right / gain) : 0
        channels[0].step(target: targetL, dt: dt)
        channels[1].step(target: targetR, dt: dt)
        render()
        return isActive || !channels.allSatisfy(\.isAtRest)
    }

    private func render() {
        let w = bounds.width
        let h = bounds.height
        guard w > 0, h > 0 else { return }
        let gap: CGFloat = 1
        let laneH = (h - gap) / 2
        let unityX = unityFraction.map { $0 * w }
        let peakW: CGFloat = 2

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in 0..<2 {
            let y = i == 0 ? 0 : laneH + gap
            let barW = (CGFloat(channels[i].value) * w).rounded(.toNearestOrAwayFromZero)
            bars[i].frame = CGRect(x: 0, y: y, width: barW, height: laneH)
            bars[i].cornerRadius = min(laneH / 2, 1.5)
            if let ux = unityX, barW > ux {
                boosts[i].isHidden = false
                boosts[i].frame = CGRect(x: ux, y: y, width: barW - ux, height: laneH)
            } else {
                boosts[i].isHidden = true
            }
            let pk = channels[i].peak
            if pk > 0.01 {
                peaks[i].isHidden = false
                let px = min(max(CGFloat(pk) * w - peakW, 0), w - peakW)
                peaks[i].frame = CGRect(x: px, y: y, width: peakW, height: laneH)
            } else {
                peaks[i].isHidden = true
            }
        }
        CATransaction.commit()
    }
}

/// The single clock behind every meter. Exists only while some meter is moving.
@MainActor
final class MeterClock: NSObject {
    static let shared = MeterClock()

    private var meters: [ObjectIdentifier: LevelMeterView] = [:]
    private var link: CADisplayLink?
    /// The view the link was made from (a link follows its view's display).
    private var linkOwner: ObjectIdentifier?
    private var lastTimestamp: CFTimeInterval = 0

    func add(_ meter: LevelMeterView) {
        guard meters[ObjectIdentifier(meter)] == nil else { return }
        meters[ObjectIdentifier(meter)] = meter
        if link == nil { start(from: meter) }
    }

    func remove(_ meter: LevelMeterView) {
        let key = ObjectIdentifier(meter)
        meters[key] = nil
        if meters.isEmpty {
            stop()
        } else if key == linkOwner, let next = meters.values.first {
            stop()
            start(from: next)
        }
    }

    private func start(from meter: LevelMeterView) {
        // Meters read as smooth at 60 Hz; there is no reason to pay for 120.
        let l = meter.displayLink(target: self, selector: #selector(tick(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
        linkOwner = ObjectIdentifier(meter)
        lastTimestamp = 0
    }

    private func stop() {
        link?.invalidate()
        link = nil
        linkOwner = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastTimestamp == 0 ? 1.0 / 60 : min(max(now - lastTimestamp, 1.0 / 240), 0.1)
        lastTimestamp = now
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var resting: [ObjectIdentifier] = []
        for (key, meter) in meters where !meter.step(dt: dt) { resting.append(key) }
        CATransaction.commit()
        for key in resting {
            if let meter = meters[key] { remove(meter) }
        }
    }
}
