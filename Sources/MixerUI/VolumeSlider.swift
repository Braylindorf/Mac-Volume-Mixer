import AppKit
import MixerKit
import SwiftUI

/// The panel's volume slider.
///
/// - Tracks the pointer 1:1: it shows its own drag value while held and writes through the
///   mixer's synchronous, optimistic setter on every move.
/// - 100% is a magnetic detent: within a few points of it the knob snaps and holds, with a
///   haptic tick on the trackpad. Beyond it the track is a warm boost zone.
/// - Double-click or ⌥-click returns to 100%. Arrow keys nudge 5% (⇧ 25%), Return returns to
///   100%, M mutes. Steps that would cross 100% stop on it.
/// - VoiceOver sees a real slider with a spoken value and increment/decrement.
struct VolumeSlider<Meter: View>: View {
    let value: Float
    let scale: VolumeScale
    var tint: Color = .accentColor
    /// Fill opacity: lower when a meter draws inside it, so the live level stands out.
    var fillOpacity: Double = 1
    var isEnabled: Bool = true
    var accessibilityLabel: String
    var accessibilityValueSuffix: String = ""
    var probeKey: String? = nil
    @ViewBuilder var meter: (_ unityFraction: CGFloat?) -> Meter
    var onChange: (Float) -> Void
    var onEditingChanged: (Bool) -> Void = { _ in }
    var onToggleMute: (() -> Void)? = nil
    var onFocusChange: (Bool) -> Void = { _ in }
    /// A keyboard step landed (so the owner can show the readout).
    var onKeyAdjust: () -> Void = {}

    @State private var width: CGFloat = 0
    @State private var dragValue: Float?
    @State private var grabOffset: CGFloat = 0
    @State private var inDetent = false
    @State private var ignoreDrag = false
    @State private var lastPress: (time: TimeInterval, x: CGFloat)?
    @FocusState private var isFocused: Bool
    @Environment(\.motion) private var motion
    @Environment(\.colorSchemeContrast) private var contrast

    private var shown: Float { dragValue ?? value }
    private var isHeld: Bool { dragValue != nil }
    /// Travel is computed with the resting knob so the value never shifts when it lifts.
    private var travel: CGFloat { max(width - Metrics.knobSize.width, 1) }
    private func x(for position: Double) -> CGFloat { Metrics.knobSize.width / 2 + CGFloat(position) * travel }

    var body: some View {
        let position = scale.position(for: shown)
        let knobX = x(for: position)
        let unityX = scale.unityPosition.map { x(for: $0) }
        let boosted = scale.isBoosted(shown)
        let trackStrength = contrast == .increased ? 0.30 : 0.14

        ZStack(alignment: .leading) {
            // Track, fill and meter, clipped to one capsule.
            ZStack(alignment: .leading) {
                Rectangle().fill(.primary.opacity(isEnabled ? trackStrength : trackStrength * 0.6))
                if let unityX, isEnabled {
                    // The boost zone: present but quiet until it is used.
                    Rectangle()
                        .fill(Palette.boost.opacity(contrast == .increased ? 0.30 : 0.16))
                        .frame(width: max(width - unityX, 0))
                        .offset(x: unityX)
                }
                if isEnabled {
                    Rectangle()
                        .fill(tint.opacity(fillOpacity))
                        .frame(width: max(knobX, 0))
                    if boosted, let unityX {
                        Rectangle()
                            .fill(Palette.boost.opacity(max(fillOpacity, 0.75)))
                            .frame(width: max(knobX - unityX, 0))
                            .offset(x: unityX)
                    }
                    meter(unityX.map { knobX > 0 ? min($0 / knobX, 1) : 1 })
                        .frame(width: max(knobX, 0))
                        .allowsHitTesting(false)
                }
            }
            .frame(height: Metrics.trackHeight)
            .clipShape(Capsule())

            if let unityX, isEnabled {
                // 100%: a notch that stands proud of the track.
                Capsule()
                    .fill(.primary.opacity(contrast == .increased ? 0.9 : 0.55))
                    .frame(width: 2, height: Metrics.trackHeight + 8)
                    .offset(x: unityX - 1)
                    .allowsHitTesting(false)
            }

            if isEnabled {
                // A fixed box centred on the value. See knobView for why nothing here resizes.
                knobView
                    .frame(width: Metrics.knobHeldSize.width, height: Metrics.knobHeldSize.height)
                    .offset(x: knobX - Metrics.knobHeldSize.width / 2)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: Metrics.sliderHeight)
        .frame(maxWidth: .infinity)
        // While held, the knob and fill follow the pointer exactly, whatever else animates.
        .transaction { if isHeld { $0.animation = nil } }
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
            if Probe.isEnabled, let probeKey { Probe.frames[probeKey] = rect }
        }
        .gesture(dragGesture, isEnabled: isEnabled)
        .focusable(isEnabled)
        .focusEffectDisabled()
        .focused($isFocused)
        .onChange(of: isFocused) { _, f in onFocusChange(f) }
        .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat]) { press in
            let up = press.key == .rightArrow || press.key == .upArrow
            let step: Float = press.modifiers.contains(.shift) ? 0.25 : 0.05
            let next = scale.stepped(value, by: up ? step : -step)
            if next != value { onChange(next) }
            onKeyAdjust()
            return .handled
        }
        .onKeyPress(.return) {
            guard scale.unityPosition != nil else { return .ignored }
            onChange(MixerLimits.unityVolume)
            onKeyAdjust()
            return .handled
        }
        .onKeyPress(keys: ["m", "M"], phases: .down) { press in
            guard let onToggleMute,
                  press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
            onToggleMute()
            return .handled
        }
        .pointerStyle(isEnabled ? .grabIdle : nil)
        .accessibilityRepresentation {
            Slider(
                value: Binding(get: { Double(value) }, set: { onChange(Float($0)) }),
                in: 0...Double(scale.maxValue),
                step: 0.05
            ) {
                Text(accessibilityLabel)
            }
            .accessibilityValue(scale.percentText(value) + accessibilityValueSuffix)
            .accessibilityActions {
                if scale.unityPosition != nil, isEnabled {
                    Button("Set to 100%") { onChange(MixerLimits.unityVolume) }
                }
                if let onToggleMute, isEnabled {
                    Button("Toggle Mute") { onToggleMute() }
                }
            }
            .disabled(!isEnabled)
        }
    }

    /// The knob lifting into a lens while held. Both shapes keep a fixed frame and only fade
    /// and scale. An animated frame is a different matter: its spring starts at the speed the
    /// knob was last dragged at, so letting go after a fast drag threw the knob past the end
    /// of the track and back.
    private var knobView: some View {
        let rest = Metrics.knobSize, held = Metrics.knobHeldSize
        return ZStack {
            // Resting: a solid white knob, like the system's.
            Capsule()
                .fill(.white)
                .shadow(color: .black.opacity(0.22), radius: 1.5, y: 0.5)
                .overlay(Capsule().strokeBorder(.black.opacity(0.08), lineWidth: 0.5))
                .frame(width: rest.width, height: rest.height)
                .scaleEffect(x: isHeld ? held.width / rest.width : 1, y: isHeld ? held.height / rest.height : 1)
                .opacity(isHeld ? 0 : 1)
            // Held: a clear glass lens over the track.
            Capsule()
                .fill(.clear)
                .frame(width: held.width, height: held.height)
                .glassEffect(isHeld ? .clear.interactive() : .identity, in: Capsule())
                .scaleEffect(x: isHeld ? 1 : rest.width / held.width, y: isHeld ? 1 : rest.height / held.height)
                .opacity(isHeld ? 1 : 0)
        }
        .animation(motion.knob, value: isHeld)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { g in
                if dragValue == nil && !ignoreDrag {
                    if beginPress(at: g.startLocation.x) { return }
                }
                guard !ignoreDrag else { return }
                track(to: g.location.x)
            }
            .onEnded { _ in
                let wasDragging = dragValue != nil
                ignoreDrag = false
                inDetent = false
                dragValue = nil
                if wasDragging { onEditingChanged(false) }
            }
    }

    /// Returns true when the press is a reset (double-click or ⌥-click) and the drag should be ignored.
    private func beginPress(at pressX: CGFloat) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        let isDouble = lastPress.map { now - $0.time < NSEvent.doubleClickInterval && abs($0.x - pressX) < 8 } ?? false
        lastPress = (now, pressX)
        if scale.unityPosition != nil, isDouble || NSEvent.modifierFlags.contains(.option) {
            ignoreDrag = true
            lastPress = nil
            onChange(MixerLimits.unityVolume)
            Haptics.detent()
            return true
        }
        let knobX = x(for: scale.position(for: value))
        grabOffset = abs(pressX - knobX) <= Metrics.knobSize.width / 2 + 4 ? pressX - knobX : 0
        inDetent = scale.isUnity(value)
        onEditingChanged(true)
        dragValue = value
        return false
    }

    private func track(to pointerX: CGFloat) {
        var position = Double((pointerX - grabOffset - Metrics.knobSize.width / 2) / travel)
        position = min(max(position, 0), 1)
        var snapped = false
        if let u = scale.unityPosition, abs(CGFloat(position - u)) * travel <= Metrics.detentRadius {
            position = u
            snapped = true
        }
        if snapped != inDetent {
            inDetent = snapped
            if snapped { Haptics.detent() }
        }
        let next = snapped ? MixerLimits.unityVolume : scale.value(at: position)
        dragValue = next
        if next != value { onChange(next) }
    }
}

extension VolumeSlider where Meter == EmptyView {
    init(
        value: Float, scale: VolumeScale, tint: Color = .accentColor, fillOpacity: Double = 1,
        isEnabled: Bool = true, accessibilityLabel: String, accessibilityValueSuffix: String = "",
        probeKey: String? = nil,
        onChange: @escaping (Float) -> Void,
        onEditingChanged: @escaping (Bool) -> Void = { _ in },
        onToggleMute: (() -> Void)? = nil,
        onFocusChange: @escaping (Bool) -> Void = { _ in },
        onKeyAdjust: @escaping () -> Void = {}
    ) {
        self.init(
            value: value, scale: scale, tint: tint, fillOpacity: fillOpacity, isEnabled: isEnabled,
            accessibilityLabel: accessibilityLabel, accessibilityValueSuffix: accessibilityValueSuffix,
            probeKey: probeKey, meter: { _ in EmptyView() }, onChange: onChange,
            onEditingChanged: onEditingChanged, onToggleMute: onToggleMute, onFocusChange: onFocusChange,
            onKeyAdjust: onKeyAdjust
        )
    }
}
