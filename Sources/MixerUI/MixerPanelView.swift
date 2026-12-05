import AppKit
import MixerKit
import SwiftUI

/// The whole content of the menu bar panel, including its glass surface.
///
/// Sizing contract with the app shell: this view has a fixed width and an intrinsic height
/// that follows its content up to a maximum (it scrolls past that). The shell sizes the
/// window to fit and never imposes a size.
///
/// Structure: two clear Liquid Glass bodies in one `GlassEffectContainer` — system output on
/// top, apps below — floating over the desktop. Everything inside them is content (vibrant text,
/// tracks, meters), not more glass; the only glass inside is a slider knob while it is held,
/// which lifts into a lens over its track.
public struct MixerPanelView: View {
    private let mixer: any AudioMixer
    private let host: any MixerHost
    @State private var store: PanelStore
    @State private var scrollMonitor: Any?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    public init(mixer: any AudioMixer, host: any MixerHost) {
        self.mixer = mixer
        self.host = host
        _store = State(initialValue: PanelStore.shared(for: mixer))
    }

    public var body: some View {
        let _ = Probe.body("MixerPanelView")
        GlassEffectContainer(spacing: Metrics.cardGap) {
            VStack(spacing: Metrics.cardGap) {
                SystemOutputCard(
                    mixer: mixer,
                    store: store,
                    showsDevices: Binding(get: { store.showsDevices }, set: { store.showsDevices = $0 })
                )
                    .surface(reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)

                AppsCard(mixer: mixer, host: host, store: store)
                    .surface(reduceTransparency: reduceTransparency, increasedContrast: contrast == .increased)
            }
        }
        .frame(width: Metrics.panelWidth)
        .background(WindowReader { store.window = $0 })
        .onAppear {
            store.reduceMotion = reduceMotion
            store.start(host: host)
            if host.isPanelVisible { installScrollMonitor() }
        }
        .onDisappear(perform: removeScrollMonitor)
        .onChange(of: reduceMotion) { _, v in store.reduceMotion = v }
        .onChange(of: host.isPanelVisible) { _, visible in
            // The shell hides the window without removing this view, so onDisappear does not
            // run on close. Whatever must not outlive the panel is ended here.
            if visible {
                store.panelDidOpenIfNeeded()
                installScrollMonitor()
            } else {
                store.panelDidClose()
                removeScrollMonitor()
            }
        }
    }

    private func installScrollMonitor() {
        guard scrollMonitor == nil else { return }
        let store = self.store
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .keyDown, .leftMouseDown]) { event in
            nonisolated(unsafe) let e = event
            let consumed = MainActor.assumeIsolated { () -> Bool in
                switch e.type {
                case .scrollWheel:
                    return store.handleScroll(e)
                case .keyDown:
                    // Escape closes an expanded device list before dismissing the panel.
                    if e.keyCode == 53,
                       e.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]),
                       store.showsDevices {
                        withAnimation(Motion(reduce: store.reduceMotion).morph) { store.showsDevices = false }
                        return true
                    }
                    // Tab and arrows mean keyboard navigation: show focus.
                    if [48, 123, 124, 125, 126].contains(e.keyCode), !store.showsFocusRing { store.showsFocusRing = true }
                    return false
                default:
                    if store.showsFocusRing { store.showsFocusRing = false }
                    return false
                }
            }
            return consumed ? nil : event
        }
    }

    private func removeScrollMonitor() {
        if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
        scrollMonitor = nil
    }
}

/// Hands the hosting window to the store (for converting screen-located events).
private struct WindowReader: NSViewRepresentable {
    let onWindow: (NSWindow?) -> Void
    func makeNSView(context: Context) -> ReaderView { ReaderView(onWindow: onWindow) }
    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        let onWindow: (NSWindow?) -> Void
        init(onWindow: @escaping (NSWindow?) -> Void) {
            self.onWindow = onWindow
            super.init(frame: .zero)
        }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { onWindow(window) }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

private extension View {
    /// A glass body: clear glass, so the desktop reads through it as it does through Control
    /// Center (`.regular` frosts it into a flat wash), with a light dimming tint that keeps
    /// text legible over busy backdrops (`Palette.glassDim`). Increase Contrast falls back to
    /// the frosted `.regular` and adds a defining edge; Reduce Transparency swaps glass for an
    /// opaque window surface.
    func surface(reduceTransparency: Bool, increasedContrast: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Metrics.cardRadius, style: .continuous)
        let glass: Glass = reduceTransparency ? .identity : (increasedContrast ? .regular : .clear.tint(Palette.glassDim))
        return self
            .background {
                if reduceTransparency {
                    shape.fill(Color(nsColor: .windowBackgroundColor))
                }
            }
            .glassEffect(glass, in: shape)
            .overlay {
                if increasedContrast {
                    shape.strokeBorder(.primary.opacity(0.45), lineWidth: 1)
                }
            }
            .clipShape(shape)
            .background { GlassShadow(shape: shape) }
    }
}

/// The soft shadow a glass body casts on whatever is behind the panel.
///
/// Drawn by the UI rather than left to the window server: a window shadow is cached from
/// the window's silhouette, so it goes stale (a dark outline in the wrong place) whenever a
/// card changes size. This one is part of the view tree and moves with the card, frame for
/// frame. It is masked to fall only OUTSIDE the shape, so it never darkens the glass.
private struct GlassShadow: View {
    let shape: RoundedRectangle
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let strength: Double = colorScheme == .dark ? 1.5 : 1
        shape
            .fill(.black)
            .shadow(color: .black.opacity(0.16 * strength), radius: 18, y: 9)
            .shadow(color: .black.opacity(0.10 * strength), radius: 3, y: 1)
            .mask {
                Rectangle()
                    .padding(-Metrics.shadowReach)
                    .overlay { shape.blendMode(.destinationOut) }
                    .compositingGroup()
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// MARK: - Apps card

private struct AppsCard: View {
    let mixer: any AudioMixer
    let host: any MixerHost
    let store: PanelStore
    @Environment(\.motion) private var motion

    var body: some View {
        let _ = Probe.body("AppsCard")
        VStack(spacing: 0) {
            Group {
                switch mixer.permission {
                case .undetermined:
                    PermissionPrompt(kind: .ask) { mixer.requestPermission() }
                case .denied:
                    PermissionPrompt(kind: .denied) { PermissionPrompt.openSystemSettings() }
                case .granted:
                    AppList(mixer: mixer, host: host, store: store)
                }
            }
            .transition(.opacity)
            .animation(motion.morph, value: mixer.permission)

            Rectangle()
                .fill(.primary.opacity(0.1))
                .frame(height: 1)
                .padding(.horizontal, Metrics.rowInset + Metrics.rowPadding)

            PanelFooter(host: host, store: store)
        }
    }
}

// MARK: - App list

private struct AppList: View {
    let mixer: any AudioMixer
    let host: any MixerHost
    let store: PanelStore
    @State private var contentHeight: CGFloat = 0
    @Environment(\.motion) private var motion

    var body: some View {
        let _ = Probe.body("AppList")
        let main = store.mainIDs
        let idle = store.idleIDs

        if main.isEmpty && idle.isEmpty {
            EmptyState(title: "Nothing Is Playing")
                .transition(.opacity)
                .onAppear {
                    contentHeight = 0
                    store.listIsScrollable = false
                }
        } else {
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    if main.isEmpty {
                        EmptyState(title: "Nothing Is Playing", compact: true)
                    }
                    ForEach(main, id: \.self) { id in
                        if let row = store.rows[id] {
                            AppRow(row: row, store: store, mixer: mixer, host: host)
                                .padding(.horizontal, Metrics.rowInset)
                                .transition(motion.rowTransition)
                        }
                    }
                    if !idle.isEmpty {
                        IdleDisclosure(store: store, ids: idle, nothingAbove: main.isEmpty)
                        if store.showsIdle {
                            ForEach(idle, id: \.self) { id in
                                if let row = store.rows[id] {
                                    AppRow(row: row, store: store, mixer: mixer, host: host)
                                        .padding(.horizontal, Metrics.rowInset)
                                        .transition(motion.rowTransition)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, Metrics.rowInset)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    // Rows insert at once; the list's visible height follows with the layout
                    // spring, revealing them inside the glass. The first layout doesn't animate.
                    if contentHeight == 0 {
                        contentHeight = h
                    } else {
                        withAnimation(motion.layout) { contentHeight = h }
                    }
                    store.listIsScrollable = h > Metrics.maxListHeight + 0.5
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .scrollEdgeEffectStyle(.soft, for: .vertical)
            .modifier(ListHeight(contentHeight: contentHeight))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { store.listFrame = $0 }
            .onHover { store.isPointerInList = $0 }
        }
    }
}

/// The list is as tall as its rows, up to `Metrics.maxListHeight`, then scrolls.
/// Before the first measurement it uses the scroll view's ideal (content) height, so the
/// shell's very first `fittingSize` is already right; after that the measured height drives
/// it, which is what lets row insertions animate the card's height.
private struct ListHeight: ViewModifier {
    let contentHeight: CGFloat
    func body(content: Content) -> some View {
        // One modifier chain (no if/else), so the scroll view keeps its identity.
        let measured = contentHeight > 0
        let height = min(contentHeight, Metrics.maxListHeight)
        content
            .fixedSize(horizontal: false, vertical: !measured)
            .frame(minHeight: measured ? height : nil, maxHeight: measured ? height : Metrics.maxListHeight, alignment: .top)
    }
}

private struct IdleDisclosure: View {
    let store: PanelStore
    let ids: [AudioSource.ID]
    let nothingAbove: Bool
    @Environment(\.motion) private var motion
    /// The app rows' icon column, so the stacked icons and the label line up with them.
    @ScaledMetric(relativeTo: .body) private var iconSize = Metrics.iconSize

    var body: some View {
        let expanded = store.showsIdle
        Button {
            withAnimation(motion.layout) { store.showsIdle.toggle() }
        } label: {
            HStack(spacing: Metrics.iconGap) {
                IconStack(icons: ids.prefix(3).compactMap { store.rows[$0]?.icon })
                    .frame(width: iconSize)
                Text(label)
                    .font(.body)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 180 : 0))
                    // Centred in the mute button's column, like the rows' trailing controls.
                    .frame(width: Metrics.buttonSize)
            }
            .frame(minHeight: 34)
        }
        .buttonStyle(RowButtonStyle())
        .padding(.horizontal, Metrics.rowInset)
        .probeFrame("idleDisclosure")
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { withAnimation(motion.layout) { store.showsIdle.toggle() } }
        .accessibilityLabel(label)
        .accessibilityValue(expanded ? "Expanded" : "Collapsed")
        .accessibilityHint("Apps that have audio open but aren't playing")
    }

    private var label: String {
        let n = ids.count
        let apps = n == 1 ? "app" : "apps"
        return nothingAbove ? "\(n) \(apps) not playing" : "\(n) more \(apps)"
    }
}

private struct IconStack: View {
    let icons: [NSImage]
    var body: some View {
        HStack(spacing: -7) {
            ForEach(Array(icons.enumerated()), id: \.offset) { _, icon in
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 18, height: 18)
            }
        }
        .opacity(0.8)
        .accessibilityHidden(true)
    }
}

private struct EmptyState: View {
    let title: String
    var compact = false

    var body: some View {
        VStack(spacing: 8) {
            if !compact {
                Image(systemName: "speaker.wave.2")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.tertiary)
            }
            Text(title)
                .font(compact ? .body : .body.weight(.semibold))
                .foregroundStyle(compact ? .secondary : .primary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, compact ? 10 : 26)
        .padding(.horizontal, 24)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Permission

struct PermissionPrompt: View {
    enum Kind { case ask, denied }
    let kind: Kind
    let action: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: kind == .ask ? "waveform" : "waveform.slash")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(kind == .ask ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                .frame(width: 44, height: 44)
                .background(Circle().fill(.primary.opacity(0.07)))
                .accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(kind == .ask ? "Control Each App's Volume" : "Audio Access Is Off")
                    .font(.body.weight(.semibold))
                Text(kind == .ask
                     ? "Needed to set each app's volume. Nothing is recorded."
                     : "Turn on Volume Mixer in Privacy & Security ▸\nScreen & System Audio Recording.")
                    .font(TypeRole.status)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Group {
                if kind == .ask {
                    Button("Allow Audio Access", action: action)
                        .buttonStyle(.glassProminent)
                        .probeFrame("permissionButton")
                } else {
                    Button("Open System Settings", action: action)
                        .buttonStyle(.glass)
                }
            }
            .controlSize(.large)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 28)
        .padding(.vertical, 22)
    }

    static func openSystemSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Footer

private struct PanelFooter: View {
    let host: any MixerHost
    let store: PanelStore
    @State private var confirmingReset = false
    /// Puts the button back after a moment. Alive only while it reads "Reset All?".
    @State private var confirmTimeout: Task<Void, Never>?
    @Environment(\.motion) private var motion

    var body: some View {
        let _ = Probe.body("PanelFooter")
        HStack(spacing: 4) {
            Toggle(isOn: Binding(get: { host.launchAtLogin }, set: { host.launchAtLogin = $0 })) {
                Text("Open at Login")
                    .font(TypeRole.footer)
                    .foregroundStyle(.secondary)
            }
            .toggleStyle(.switch)
            .controlSize(.mini)
            .fixedSize()
            .accessibilityLabel("Open at Login")

            Spacer(minLength: 6)

            if let shortcut = host.toggleShortcut {
                Text(shortcut)
                    .font(TypeRole.footer.monospaced())
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 4)
                    .help("Show or hide Volume Mixer from anywhere with \(shortcut)")
                    .accessibilityLabel("Shortcut \(shortcut)")
            }

            Button(confirmingReset ? "Reset All?" : "Reset All") {
                confirmTimeout?.cancel()
                confirmTimeout = nil
                if confirmingReset {
                    store.resetAll()
                    confirmingReset = false
                } else {
                    confirmingReset = true
                    confirmTimeout = Task { @MainActor in
                        try? await Task.sleep(for: .seconds(3))
                        guard !Task.isCancelled else { return }
                        confirmTimeout = nil
                        withAnimation(motion.state) { confirmingReset = false }
                    }
                }
            }
            .onChange(of: host.isPanelVisible) { _, visible in
                guard !visible else { return }
                confirmTimeout?.cancel()
                confirmTimeout = nil
                confirmingReset = false
            }
            .buttonStyle(FooterButtonStyle(role: confirmingReset ? Palette.warning : nil))
            .probeFrame("resetAll")
            .help(confirmingReset
                  ? "Click again to put every app back to 100%, unmuted, on the system output"
                  : "Put every app back to 100%, unmuted, on the system output")
            .accessibilityHint("Also clears saved settings for apps that aren't running")
            .animation(motion.state, value: confirmingReset)

            Button("Quit") { host.quit() }
                .buttonStyle(FooterButtonStyle())
                .help("Quit Volume Mixer. Every app's audio returns to normal.")
        }
        .padding(.leading, Metrics.rowInset + Metrics.rowPadding)
        .padding(.trailing, Metrics.rowInset + 4)
        .padding(.vertical, 9)
    }
}
