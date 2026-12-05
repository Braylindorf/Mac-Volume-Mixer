import AppKit
import Darwin
import MixerKit
import SwiftUI
import UniformTypeIdentifiers

/// Shared measurements, colors and motion for the panel. One place, so every row, card and
/// control agrees on the same grid.
enum Metrics {
    /// Fixed panel width. The shell sizes the window to this.
    static let panelWidth: CGFloat = 360
    /// Gap between the two glass bodies (system output and apps).
    static let cardGap: CGFloat = 8
    /// How far a card's shadow can extend past its edge. The host window must leave at
    /// least this much transparent room around the panel.
    static let shadowReach: CGFloat = 48
    /// Outer corner radius of each glass body. Inner shapes nest concentrically.
    static let cardRadius: CGFloat = 24
    /// Inset from a card's edge to a row's hover/focus shape.
    static let rowInset: CGFloat = 6
    /// Radius of the row highlight: concentric with the card.
    static var rowRadius: CGFloat { cardRadius - rowInset }
    /// Horizontal padding from the row highlight to row content.
    static let rowPadding: CGFloat = 10
    /// Icon column width / app icon size at the default text size.
    static let iconSize: CGFloat = 30
    /// Gap between the icon column and the content column.
    static let iconGap: CGFloat = 10
    /// Square trailing buttons (route, mute).
    static let buttonSize: CGFloat = 28
    static let buttonGap: CGFloat = 2
    /// Slider geometry.
    static let trackHeight: CGFloat = 8
    static let knobSize = CGSize(width: 26, height: 18)
    static let knobHeldSize = CGSize(width: 36, height: 26)
    static let sliderHeight: CGFloat = 26
    /// Pointer distance, in points, around 100% that snaps to unity while dragging.
    static let detentRadius: CGFloat = 5
    /// The apps list scrolls past this height.
    static let maxListHeight: CGFloat = 430
}

enum Palette {
    /// Boost (above 100%) reads warm everywhere it appears.
    static let boost = Color.orange
    static let boostNS = NSColor.systemOrange
    static let warning = Color.orange
    /// The dimming layer inside the panel's clear glass. Clear glass barely blurs, so over a
    /// bright, busy backdrop its text would wash out; this window-colored wash keeps it
    /// legible while the desktop still reads through. Adapts to light and dark.
    static let glassDim = Color(nsColor: .windowBackgroundColor).opacity(0.35)
}

/// Motion tokens. Every animation in the panel comes from here, so Reduce Motion is honored
/// in one place: travel and scale stop, state changes still happen (as fades).
struct Motion {
    let reduce: Bool

    /// Harness only: MIXERUI_SLOWMO=8 plays every animation 8× slower so frames can be inspected.
    nonisolated static let slow: Double = ProcessInfo.processInfo.environment["MIXERUI_SLOWMO"].flatMap(Double.init) ?? 1

    private func spring(_ response: Double, _ damping: Double) -> Animation {
        .spring(response: response * Self.slow, dampingFraction: damping)
    }
    private func ease(_ d: Double) -> Animation { .easeInOut(duration: d * Self.slow) }

    // Under Reduce Motion, anything that travels or scales snaps (nil); small state changes
    // keep a short fade so they still read as changes.

    /// Rows entering, leaving and reordering; the list growing to reveal them.
    var layout: Animation? { reduce ? nil : spring(0.42, 0.86) }
    /// Small state changes: mute, boost, readout.
    var state: Animation { reduce ? ease(0.12) : spring(0.22, 0.9) }
    /// The knob lifting into a lens while held.
    var knob: Animation? { reduce ? nil : spring(0.28, 0.68) }
    /// Cards morphing (device picker opening, permission → list).
    var morph: Animation? { reduce ? nil : spring(0.46, 0.84) }

    /// A row inserted or removed: scale and travel only when motion is allowed.
    var rowTransition: AnyTransition {
        reduce
            ? .opacity
            : .asymmetric(
                insertion: .opacity.combined(with: .scale(scale: 0.94, anchor: .top)).combined(with: .offset(y: -6)),
                removal: .opacity.combined(with: .scale(scale: 0.96, anchor: .center))
            )
    }
}

extension EnvironmentValues {
    var motion: Motion { Motion(reduce: accessibilityReduceMotion) }
}

/// Type roles. Built on text styles so larger text sizes scale them.
enum TypeRole {
    static let rowTitle = Font.body.weight(.medium)
    static let readout = Font.callout.weight(.medium).monospacedDigit()
    static let status = Font.subheadline
    static let sectionLabel = Font.subheadline.weight(.semibold)
    static let footer = Font.subheadline
}

/// Symbol per output device kind. Bluetooth refines by name for the common Apple devices.
extension OutputDevice {
    private static let builtInSpeakerSymbol: String = {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 1 else { return "laptopcomputer" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &bytes, &size, nil, 0) == 0 else { return "laptopcomputer" }
        return builtInSpeakerSymbol(model: String(decoding: bytes.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }()

    /// Model codes stopped naming the family with M2 ("Mac14,2" is a MacBook Air), so ask the
    /// system's own type for the code.
    static func builtInSpeakerSymbol(model: String) -> String {
        guard let type = UTType(tag: model, tagClass: UTTagClass(rawValue: "com.apple.device-model-code"), conformingTo: nil) else {
            return "speaker.wave.2"
        }
        let families = Set(type.supertypes.map(\.identifier)).union([type.identifier])
        if families.contains("com.apple.mac.laptop") { return "laptopcomputer" }
        if families.contains("com.apple.macmini") { return "macmini" }
        if families.contains("com.apple.macstudio") { return "macstudio" }
        if families.contains("com.apple.macpro") { return "macpro.gen3" }
        if families.contains("com.apple.imac") { return "desktopcomputer" }
        return "speaker.wave.2"
    }

    var symbolName: String {
        switch kind {
        case .builtInSpeaker: return Self.builtInSpeakerSymbol
        case .headphones: return "headphones"
        case .bluetooth:
            let n = name.lowercased()
            if n.contains("airpods max") { return "airpods.max" }
            if n.contains("airpods pro") { return "airpods.pro" }
            if n.contains("airpods") { return "airpods" }
            if n.contains("beats") { return "beats.headphones" }
            if n.contains("homepod") { return "homepod.fill" }
            return "headphones"
        case .airPlay: return "airplay.audio"
        case .usb: return "cable.connector.horizontal"
        case .display: return "display"
        case .virtual: return "waveform"
        case .other: return "hifispeaker.fill"
        }
    }
}
