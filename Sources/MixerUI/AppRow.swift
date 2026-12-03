import MixerKit
import SwiftUI

/// One app: icon, name, readout, slider with its live meter, routing and mute.
///
/// Reads only its own `RowModel` (plus the rarely-changing device list), so a change to
/// another app never re-evaluates this body.
struct AppRow: View {
    let row: RowModel
    let store: PanelStore
    let mixer: any AudioMixer
    let host: any MixerHost

    @State private var isHovered = false
    @State private var isDragging = false
    @State private var isKeyboardFocused = false
    @State private var isOnScreen = true
    @Environment(\.motion) private var motion
    @ScaledMetric(relativeTo: .body) private var iconSize = Metrics.iconSize

    private let scale = VolumeScale.app

    var body: some View {
        let _ = Probe.body("AppRow:\(row.id)")
        let route = routeState
        let controllable = row.issue == nil && !row.isGone

        HStack(alignment: .center, spacing: Metrics.iconGap) {
            Image(nsImage: row.icon)
                .resizable()
                .interpolation(.high)
                .frame(width: iconSize, height: iconSize)
                .saturation(row.isMuted || row.isGone ? 0 : 1)
                .opacity(row.isMuted || row.isGone ? 0.5 : 1)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(row.name)
                        .font(TypeRole.rowTitle)
                        .foregroundStyle(row.isMuted || row.isGone ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                        .accessibilityHidden(true)  // the slider carries the name
                    Spacer(minLength: 0)
                    readout
                }

                VolumeSlider(
                    value: row.volume,
                    scale: scale,
                    tint: row.isMuted ? .secondary : .accentColor,
                    fillOpacity: row.isMuted ? 0.45 : 0.42,
                    isEnabled: controllable,
                    accessibilityLabel: row.name,
                    accessibilityValueSuffix: accessibilitySuffix(route),
                    probeKey: "slider:\(row.id)",
                    meter: { unity in
                        LevelMeter(
                            id: row.id,
                            mixer: mixer,
                            volume: row.volume,
                            unityFraction: unity,
                            isActive: row.isPlaying && !row.isMuted && isOnScreen && !row.isGone,
                            isRunning: host.isPanelVisible
                        )
                    },
                    onChange: { store.setVolume($0, for: row.id) },
                    onEditingChanged: { editing in
                        isDragging = editing
                        editing ? store.beginInteraction() : store.endInteraction()
                    },
                    onToggleMute: { store.toggleMute(row.id) },
                    onFocusChange: { focused in
                        isKeyboardFocused = focused
                        store.isFocusInList = focused
                    },
                    onKeyAdjust: { store.markAdjusting(row.id) }
                )
                .onHover { inside in
                    if inside { store.hoveredSliderID = row.id } else if store.hoveredSliderID == row.id { store.hoveredSliderID = nil }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.sliderFrames[row.id] = $0 }

                if let status = statusLine(route) {
                    status
                        .font(TypeRole.status)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.top, -2)
                        .transition(.opacity)
                }
            }

            HStack(spacing: Metrics.buttonGap) {
                routeMenu(route)
                    .disabled(row.isGone)
                muteButton
                    .disabled(!controllable)
            }
        }
        .padding(.horizontal, Metrics.rowPadding)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                .fill(.primary.opacity(isHovered && controllable ? 0.05 : 0))
        }
        .overlay {
            if isKeyboardFocused && store.showsFocusRing { FocusRing(radius: Metrics.rowRadius) }
        }
        .opacity(row.isGone ? 0.55 : 1)
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .onHover { inside in
            isHovered = inside
            if inside { store.hoveredRowID = row.id } else if store.hoveredRowID == row.id { store.hoveredRowID = nil }
        }
        .onScrollVisibilityChange(threshold: 0.01) { isOnScreen = $0 }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.rowFrames[row.id] = $0 }
        .onDisappear {
            store.rowFrames[row.id] = nil
            store.sliderFrames[row.id] = nil
        }
        .animation(motion.state, value: row.isMuted)
        .animation(motion.state, value: route)
        .contextMenu { contextMenu(route) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(row.name)
    }

    // MARK: Readout

    @ViewBuilder
    private var readout: some View {
        let adjusting = isDragging || row.isAdjusting
        let boosted = scale.isBoosted(row.volume)
        Group {
            if adjusting {
                Text(scale.percentText(row.volume))
                    .foregroundStyle(boosted ? AnyShapeStyle(Palette.boost) : AnyShapeStyle(.primary))
                    .fontWeight(.semibold)
            } else if row.isGone {
                Text("Quit").foregroundStyle(.tertiary)
            } else if row.isMuted {
                Text("Muted").foregroundStyle(.secondary)
            } else if !scale.isUnity(row.volume) {
                Text(scale.percentText(row.volume))
                    .foregroundStyle(boosted ? AnyShapeStyle(Palette.boost) : AnyShapeStyle(.secondary))
            } else {
                Text(" ")
            }
        }
        .font(TypeRole.readout)
        .contentTransition(.numericText(value: Double(row.volume)))
        .frame(minWidth: 44, alignment: .trailing)
        .accessibilityHidden(true)
    }

    // MARK: Routing

    enum RouteState: Equatable {
        case followsDefault(OutputDevice?)
        case routed(OutputDevice)
        case missing(name: String?)
    }

    private var routeState: RouteState {
        guard let id = row.outputDeviceID else {
            return .followsDefault(mixer.outputDevices.first { $0.id == mixer.defaultOutputDeviceID })
        }
        if let device = mixer.outputDevices.first(where: { $0.id == id }) { return .routed(device) }
        return .missing(name: store.knownDeviceNames[id])
    }

    private func routeMenu(_ route: RouteState) -> some View {
        let (symbol, isOn, tint): (String, Bool, Color) = switch route {
        case .followsDefault(let d): (d?.symbolName ?? "speaker.wave.2", false, .primary)
        case .routed(let d): (d.symbolName, true, .accentColor)
        case .missing: ("exclamationmark.triangle.fill", true, Palette.warning)
        }
        // Following the system output is the quiet default: the glyph appears on hover or
        // focus only, so at rest the column shows just the apps that are rerouted.
        let revealed = isOn || isHovered || isKeyboardFocused
        return Menu {
            outputPicker(route)
        } label: {
            // Hidden with a clear color, not opacity 0: SwiftUI drops fully transparent views
            // from accessibility, and the menu must stay reachable for VoiceOver.
            Image(systemName: symbol)
                .foregroundStyle(isOn ? AnyShapeStyle(tint) : (revealed ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.clear)))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(RoundIconButtonStyle(isOn: isOn, onTint: tint))
        .fixedSize()
        .help("Output for \(row.name)")
        .probeFrame("route:\(row.id)")
        .accessibilityLabel("Output for \(row.name)")
        .accessibilityValue(routeDescription(route))
    }

    @ViewBuilder
    private func outputPicker(_ route: RouteState) -> some View {
        let defaultName = mixer.outputDevices.first { $0.id == mixer.defaultOutputDeviceID }?.name
        Picker("Output", selection: Binding<OutputDevice.ID?>(
            get: { row.outputDeviceID },
            set: { store.route($0, for: row.id) }
        )) {
            Label(defaultName.map { "System Output (\($0))" } ?? "System Output", systemImage: "arrow.uturn.backward")
                .tag(OutputDevice.ID?.none)
            Divider()
            ForEach(mixer.outputDevices) { device in
                Label(device.name, systemImage: device.symbolName).tag(OutputDevice.ID?.some(device.id))
            }
            if case .missing(let name) = route, let id = row.outputDeviceID {
                Label("\(name ?? "Previous output") (not connected)", systemImage: "exclamationmark.triangle")
                    .tag(OutputDevice.ID?.some(id))
            }
        }
        .pickerStyle(.inline)
    }

    private func routeDescription(_ route: RouteState) -> String {
        switch route {
        case .followsDefault(let d): "System output" + (d.map { ", \($0.name)" } ?? "")
        case .routed(let d): d.name
        case .missing(let name): "\(name ?? "Chosen output") is not connected; using system output"
        }
    }

    // MARK: Mute

    private var muteButton: some View {
        Button {
            store.toggleMute(row.id)
        } label: {
            Image(systemName: row.isMuted ? "speaker.slash.fill" : "speaker.wave.3.fill",
                  variableValue: row.isMuted ? nil : Double(min(row.volume, 1)))
                .foregroundStyle(row.isMuted ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(RoundIconButtonStyle(isOn: row.isMuted))
        .probeFrame("mute:\(row.id)")
        .help(row.isMuted ? "Unmute \(row.name)" : "Mute \(row.name)")
        .accessibilityLabel(row.isMuted ? "Unmute \(row.name)" : "Mute \(row.name)")
    }

    // MARK: Status line

    private func statusLine(_ route: RouteState) -> AnyView? {
        if let issue = row.issue {
            return AnyView(Label(issue, systemImage: "exclamationmark.triangle.fill")
                .labelStyle(StatusLabelStyle())
                .foregroundStyle(Palette.warning))
        }
        switch route {
        case .routed(let d):
            return AnyView(Label {
                Text(d.name).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "arrow.turn.down.right").foregroundStyle(.tint)
            }
            .labelStyle(StatusLabelStyle()))
        case .missing(let name):
            return AnyView(Label("\(name ?? "Chosen output") isn't connected",
                                 systemImage: "exclamationmark.triangle.fill")
                .labelStyle(StatusLabelStyle())
                .foregroundStyle(Palette.warning)
                .help("Playing on the system output until \(name ?? "it") is back. The choice is kept."))
        case .followsDefault:
            return nil
        }
    }

    private func accessibilitySuffix(_ route: RouteState) -> String {
        var parts: [String] = []
        if row.isMuted { parts.append("muted") }
        if scale.isBoosted(row.volume) { parts.append("boosted") }
        if case .routed(let d) = route { parts.append("on \(d.name)") }
        if case .missing(let n) = route { parts.append("\(n ?? "chosen output") not connected") }
        if let issue = row.issue { parts.append(issue) }
        if row.isPlaying && !row.isMuted { parts.append("now playing") }
        return parts.isEmpty ? "" : ", " + parts.joined(separator: ", ")
    }

    // MARK: Context menu

    @ViewBuilder
    private func contextMenu(_ route: RouteState) -> some View {
        Button(row.isMuted ? "Unmute" : "Mute") { store.toggleMute(row.id) }
        Button("Set to 100%") { store.setVolume(MixerLimits.unityVolume, for: row.id) }
            .disabled(scale.isUnity(row.volume))
        Menu("Output") { outputPicker(route) }
        Divider()
        Button("Reset \(row.name)") { store.reset(row.id) }
            .disabled(!row.isCustomized)
    }
}

struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon.imageScale(.small)
            configuration.title
        }
    }
}
