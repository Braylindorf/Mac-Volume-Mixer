import MixerKit

/// Maps a volume value to a position along a slider track and back.
///
/// App sliders span 0–200% but give the everyday range most of the travel: 0–100% fills the
/// first two thirds of the track and boost (100–200%) the last third. So 100% sits at a fixed,
/// learnable spot, and boost reads as a separate zone beyond it rather than "more of the same".
struct VolumeScale: Equatable {
    var maxValue: Float
    /// Where unity sits along the track (0...1), or nil for a plain linear slider.
    var unityPosition: Double?

    static let app = VolumeScale(maxValue: MixerLimits.maxVolume, unityPosition: 2.0 / 3.0)
    static let master = VolumeScale(maxValue: 1, unityPosition: nil)

    func position(for value: Float) -> Double {
        let v = Double(min(max(value, 0), maxValue))
        guard let u = unityPosition else { return v / Double(maxValue) }
        if v <= 1 { return v * u }
        return u + (v - 1) / Double(maxValue - 1) * (1 - u)
    }

    func value(at position: Double) -> Float {
        let p = min(max(position, 0), 1)
        guard let u = unityPosition else { return Float(p) * maxValue }
        if p <= u { return Float(p / u) }
        return 1 + Float((p - u) / (1 - u)) * (maxValue - 1)
    }

    /// One keyboard / scroll-notch step. Steps that would cross 100% land on it exactly,
    /// which is the keyboard's version of the magnetic detent.
    func stepped(_ value: Float, by step: Float) -> Float {
        let target = min(max(value + step, 0), maxValue)
        if unityPosition != nil {
            let eps = MixerLimits.volumeEpsilon
            if value < 1 - eps, target > 1 + eps { return 1 }
            if value > 1 + eps, target < 1 - eps { return 1 }
        }
        // Snap to whole percent so readouts never show 99.99%.
        return (target * 100).rounded() / 100
    }

    func percentText(_ value: Float) -> String {
        "\(Int((value * 100).rounded()))%"
    }

    func isBoosted(_ value: Float) -> Bool {
        unityPosition != nil && value > MixerLimits.unityVolume + MixerLimits.volumeEpsilon
    }

    func isUnity(_ value: Float) -> Bool {
        abs(value - MixerLimits.unityVolume) <= MixerLimits.volumeEpsilon
    }
}
