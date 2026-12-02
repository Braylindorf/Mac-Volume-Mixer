import SwiftUI

/// Round icon button used for mute and routing. Content, not glass: it sits on the panel's
/// glass, and glass-on-glass is avoided. "On" is a filled disc; hover a faint one; press
/// shrinks to 90% (icon-only control).
struct RoundIconButtonStyle: ButtonStyle {
    var isOn: Bool = false
    var onTint: Color = .primary
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast

    func makeBody(configuration: Configuration) -> some View {
        RoundIconButtonBody(configuration: configuration, isOn: isOn, onTint: onTint,
                            isEnabled: isEnabled, increased: contrast == .increased)
    }
}

private struct RoundIconButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isOn: Bool
    let onTint: Color
    let isEnabled: Bool
    let increased: Bool
    @State private var hovered = false
    @Environment(\.motion) private var motion

    var body: some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .symbolRenderingMode(.hierarchical)
            .frame(width: Metrics.buttonSize, height: Metrics.buttonSize)
            .background {
                Circle().fill(fill)
            }
            .overlay {
                if increased && (isOn || hovered) { Circle().strokeBorder(.primary.opacity(0.5), lineWidth: 1) }
            }
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed && !motion.reduce ? 0.9 : 1)
            .opacity(isEnabled ? 1 : 0.35)
            .animation(motion.state, value: configuration.isPressed)
            .animation(motion.state, value: isOn)
            .onHover { hovered = $0 && isEnabled }
    }

    private var fill: Color {
        if isOn { return onTint.opacity(configuration.isPressed ? 0.28 : 0.18) }
        if configuration.isPressed { return .primary.opacity(0.14) }
        return .primary.opacity(hovered ? 0.08 : 0)
    }
}

/// Quiet text button for the footer: secondary until hovered, pressed shrinks to 97%.
struct FooterButtonStyle: ButtonStyle {
    var role: Color? = nil
    func makeBody(configuration: Configuration) -> some View {
        FooterButtonBody(configuration: configuration, role: role)
    }
}

private struct FooterButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let role: Color?
    @State private var hovered = false
    @Environment(\.motion) private var motion

    var body: some View {
        configuration.label
            .font(TypeRole.footer)
            .foregroundStyle(role.map { AnyShapeStyle($0) } ?? (hovered ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary)))
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(Capsule().fill(.primary.opacity(configuration.isPressed ? 0.14 : (hovered ? 0.07 : 0))))
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed && !motion.reduce ? 0.97 : 1)
            .onHover { hovered = $0 }
    }
}

/// Row-shaped button (device list, disclosure): tints on hover/press and keeps its size.
struct RowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        RowButtonBody(configuration: configuration)
    }
}

private struct RowButtonBody: View {
    let configuration: ButtonStyle.Configuration
    @State private var hovered = false

    var body: some View {
        configuration.label
            .padding(.horizontal, Metrics.rowPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: Metrics.rowRadius - 4, style: .continuous)
                    .fill(.primary.opacity(configuration.isPressed ? 0.12 : (hovered ? 0.06 : 0)))
            )
            .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius - 4, style: .continuous))
            .onHover { hovered = $0 }
    }
}

/// The focus treatment: a 2pt ring in the accent color, 2pt outside the shape it marks.
struct FocusRing: View {
    var radius: CGFloat
    var body: some View {
        RoundedRectangle(cornerRadius: radius + 2, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 2)
            .padding(-2)
            .allowsHitTesting(false)
    }
}
