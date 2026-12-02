import MixerKit
import SwiftUI

/// The default output device: its volume, mute, and an inline list to switch devices.
/// Laid out on the same columns as the app rows, so sliders and buttons line up across cards.
struct SystemOutputCard: View {
    let mixer: any AudioMixer
    let store: PanelStore
    @Binding var showsDevices: Bool

    @State private var isDragging = false
    @State private var isKeyboardFocused = false
    @State private var isHovered = false
    @State private var deviceListHeight: CGFloat = 0
    @Environment(\.motion) private var motion
    @ScaledMetric(relativeTo: .body) private var iconSize = Metrics.iconSize

    private var device: OutputDevice? {
        mixer.outputDevices.first { $0.id == mixer.defaultOutputDeviceID }
    }

    var body: some View {
        let _ = Probe.body("SystemOutputCard")
        VStack(spacing: 0) {
            masterRow
            // Always laid out at its natural height, revealed by animating a clip from 0, so
            // the list grows inside the glass instead of drawing past it.
            deviceList
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { deviceListHeight = $0 }
                .frame(height: showsDevices ? deviceListHeight : 0, alignment: .top)
                .clipped()
                .opacity(showsDevices ? 1 : 0)
                .disabled(!showsDevices)
                .accessibilityHidden(!showsDevices)
        }
        .padding(.vertical, Metrics.rowInset)
        .onExitCommand(perform: showsDevices ? { withAnimation(motion.morph) { showsDevices = false } } : nil)
    }

    private var masterRow: some View {
        let hasControl = mixer.hasMasterVolumeControl && device != nil
        let muted = mixer.isMasterMuted
        let adjusting = isDragging || store.masterAdjusting

        return HStack(spacing: Metrics.iconGap) {
            ZStack {
                Circle().fill(.primary.opacity(0.09))
                Image(systemName: device?.symbolName ?? "speaker.slash")
                    .font(.system(size: iconSize * 0.46, weight: .medium))
                    .foregroundStyle(.primary)
                    .contentTransition(.symbolEffect(.replace))
            }
            .frame(width: iconSize, height: iconSize)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Button {
                        withAnimation(motion.morph) { showsDevices.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Text(device?.name ?? "No Output Device")
                                .font(TypeRole.rowTitle)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Image(systemName: "chevron.down")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(showsDevices ? 180 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .probeFrame("devicePicker")
                    .help("Choose the output for all sound")
                    .accessibilityLabel("Output device")
                    .accessibilityValue(device?.name ?? "None")
                    .accessibilityHint(showsDevices ? "Hides the device list" : "Shows the device list")
                    .layoutPriority(1)

                    Spacer(minLength: 0)

                    Group {
                        if adjusting {
                            Text(VolumeScale.master.percentText(mixer.masterVolume)).fontWeight(.semibold)
                        } else if muted {
                            Text("Muted").foregroundStyle(.secondary)
                        } else if hasControl {
                            Text(VolumeScale.master.percentText(mixer.masterVolume)).foregroundStyle(.secondary)
                        }
                    }
                    .font(TypeRole.readout)
                    .contentTransition(.numericText(value: Double(mixer.masterVolume)))
                    .frame(minWidth: 44, alignment: .trailing)
                    .accessibilityHidden(true)
                }

                VolumeSlider(
                    value: mixer.masterVolume,
                    scale: .master,
                    tint: muted ? .secondary : .accentColor,
                    isEnabled: hasControl,
                    accessibilityLabel: "Output volume",
                    accessibilityValueSuffix: muted ? ", muted" : "",
                    probeKey: "slider:master",
                    onChange: { store.setVolume($0, for: PanelStore.masterKey) },
                    onEditingChanged: { isDragging = $0 },
                    onToggleMute: { store.toggleMute(PanelStore.masterKey) },
                    onFocusChange: { isKeyboardFocused = $0 },
                    onKeyAdjust: { store.markAdjusting(PanelStore.masterKey) }
                )
                .onHover { inside in
                    if inside { store.hoveredSliderID = PanelStore.masterKey } else if store.hoveredSliderID == PanelStore.masterKey { store.hoveredSliderID = nil }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.sliderFrames[PanelStore.masterKey] = $0 }

                if !hasControl {
                    Text(device == nil ? "No output device is available" : "This output's volume is set on the device")
                        .font(TypeRole.status)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.top, -2)
                }
            }

            HStack(spacing: Metrics.buttonGap) {
                // Same column as an app's routing button, so sliders end at the same x.
                Color.clear.frame(width: Metrics.buttonSize, height: Metrics.buttonSize)
                Button {
                    store.toggleMute(PanelStore.masterKey)
                } label: {
                    Image(systemName: muted ? "speaker.slash.fill" : "speaker.wave.3.fill",
                          variableValue: muted ? nil : Double(mixer.masterVolume))
                        .foregroundStyle(muted ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(RoundIconButtonStyle(isOn: muted))
                .disabled(device == nil)
                .help(muted ? "Unmute output" : "Mute output")
                .accessibilityLabel(muted ? "Unmute output" : "Mute output")
            }
        }
        .padding(.horizontal, Metrics.rowPadding)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous)
                .fill(.primary.opacity(isHovered && hasControl ? 0.05 : 0))
        }
        .overlay { if isKeyboardFocused && store.showsFocusRing { FocusRing(radius: Metrics.rowRadius) } }
        .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        .onHover { inside in
            isHovered = inside
            if inside { store.hoveredRowID = PanelStore.masterKey } else if store.hoveredRowID == PanelStore.masterKey { store.hoveredRowID = nil }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.rowFrames[PanelStore.masterKey] = $0 }
        .padding(.horizontal, Metrics.rowInset)
        .animation(motion.state, value: muted)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("System output")
    }

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle()
                .fill(.primary.opacity(0.1))
                .frame(height: 1)
                .padding(.horizontal, Metrics.rowPadding + Metrics.rowInset)
                .padding(.vertical, 5)
            ForEach(mixer.outputDevices) { d in
                let isCurrent = d.id == mixer.defaultOutputDeviceID
                Button {
                    mixer.setDefaultOutputDevice(d.id)
                    withAnimation(motion.morph) { showsDevices = false }
                } label: {
                    HStack(spacing: Metrics.iconGap) {
                        Image(systemName: d.symbolName)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(isCurrent ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                            .frame(width: iconSize)
                        Text(d.name)
                            .font(.body)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 4)
                        if isCurrent {
                            Image(systemName: "checkmark")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.tint)
                        }
                    }
                    .frame(minHeight: 30)
                }
                .buttonStyle(RowButtonStyle())
                .padding(.horizontal, Metrics.rowInset)
                .probeFrame("device:\(d.id)")
                .accessibilityLabel(d.name)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
            }
        }
    }
}
