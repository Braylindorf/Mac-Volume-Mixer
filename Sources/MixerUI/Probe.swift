import Foundation
import os

/// Measurement hooks for checking that the panel stays light.
///
/// Off unless the process runs with `MIXERUI_PROBE=1`. When off, each hook is one Bool check.
/// When on, it counts SwiftUI body evaluations per view (so a test can prove that dragging one
/// slider re-evaluates one row) and records control frames so a harness can drive real
/// AppKit events at them. Signposts go to the `MixerUI` subsystem for Instruments.
@MainActor
public enum Probe {
    public static let isEnabled = ProcessInfo.processInfo.environment["MIXERUI_PROBE"] == "1"
    public static let signposter = OSSignposter(subsystem: "MixerUI", category: .pointsOfInterest)

    /// Body evaluations, keyed by view and instance (for example "AppRow:com.apple.Music").
    public private(set) static var bodies: [String: Int] = [:]
    /// Meter display-link ticks, keyed by source id.
    public private(set) static var meterTicks: [String: Int] = [:]
    /// Frames of interesting controls in window coordinates (top-left origin).
    public static var frames: [String: CGRect] = [:]

    @inline(__always)
    static func body(_ name: String) {
        guard isEnabled else { return }
        bodies[name, default: 0] += 1
    }

    @inline(__always)
    static func meterTick(_ id: String) {
        guard isEnabled else { return }
        meterTicks[id, default: 0] += 1
    }

    /// Named event counts (scroll routing decisions, hover changes).
    public private(set) static var counts: [String: Int] = [:]

    @inline(__always)
    static func count(_ name: String) {
        guard isEnabled else { return }
        counts[name, default: 0] += 1
    }

    public static func reset() {
        counts.removeAll()
        bodies.removeAll()
        meterTicks.removeAll()
    }
}

import SwiftUI

extension View {
    /// Records this view's frame for the harness when probing is on. Free otherwise.
    @ViewBuilder
    func probeFrame(_ key: String) -> some View {
        if Probe.isEnabled {
            onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { Probe.frames[key] = $0 }
        } else {
            self
        }
    }
}
