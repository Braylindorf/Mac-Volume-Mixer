import AppKit
import MixerKit
import MixerUI
import SwiftUI

/// Borderless, fully transparent `NSPanel` that hosts the Liquid Glass SwiftUI content.
///
/// Design choices:
/// - `.borderless` + `.nonactivatingPanel` + `canBecomeKey = true`: takes keyboard focus
///   (Tab, arrows, Space, Escape) without appearing in the Dock/app switcher and without
///   yanking the menu bar away from the user's active application.
/// - `isOpaque = false` + `backgroundColor = .clear`: allows SwiftUI `.glassEffect` /
///   `NSGlassEffectView` inside `MixerPanelView` to sample the live desktop and windows
///   directly behind the panel through WindowServer's backdrop.
/// - `hasShadow = false`: the UI draws the shadow its glass casts. A window-server shadow is
///   cached from the window's silhouette and goes stale whenever a card animates to a new
///   size, which showed as a dark outline in the wrong place. The window is larger than the
///   glass (see `PanelRoot`) so that shadow has room.
@MainActor
final class MixerPanel: NSPanel {
    var onCancelOperation: (@MainActor () -> Void)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = false

        // Sits at menu bar level (above regular and full-screen windows) while remaining
        // below NSMenu popups (NSPopUpMenuWindowLevel) opened from inside the panel.
        level = .statusBar

        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
        ]

        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isMovable = false
        isMovableByWindowBackground = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onCancelOperation?()
    }

    /// Escape is taken here rather than in `keyDown`: a focused SwiftUI slider keeps the key
    /// from ever reaching the window's. Event monitors run first, so the UI's still closes an
    /// expanded device list, and an open menu's tracking loop never sends it here.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, event.keyCode == 53,
           event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift]) {
            cancelOperation(nil)
            return
        }
        super.sendEvent(event)
    }
}

/// `NSHostingView` subclass that notifies `PanelController` whenever SwiftUI's intrinsic
/// content size changes, without letting Auto Layout push the window's bottom-left origin.
@MainActor
final class SizingHostingView<Content: View>: NSHostingView<Content> {
    var onIntrinsicSizeInvalidated: (@MainActor () -> Void)?

    required init(rootView: Content) {
        super.init(rootView: rootView)
        // Publish the SwiftUI ideal size as `intrinsicContentSize` (that is what
        // PanelController measures), but not as min/max window constraints: PanelController
        // owns top-edge-pinned resizing and must not fight AppKit's bottom-left resize anchor.
        sizingOptions = [.intrinsicContentSize]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        onIntrinsicSizeInvalidated?()
    }

    // SwiftUI does not always announce an ideal-size change through
    // invalidateIntrinsicContentSize when this view is not the window's content view, but
    // it always lays out. The callback only compares two sizes, so this is cheap.
    override func layout() {
        super.layout()
        onIntrinsicSizeInvalidated?()
    }

}

/// The panel window's content view. Flipped, so the hosting view inside it is anchored to the
/// window's TOP edge and keeps one fixed, generous height no matter how the window resizes.
///
/// Why: if the hosting view resized with the window, every window resize would hand SwiftUI
/// a new container size outside its animation transaction, and the content would hop for a
/// few frames (position snaps, size is still animating). With a constant container the
/// window only reveals more or less of a layout that never moves.
@MainActor
final class TopPinnedContainerView: NSView {
    /// Taller than the panel can ever be. Anything below the window's bottom edge is clipped.
    static let hostedHeight: CGFloat = 1600

    override var isFlipped: Bool { true }

    func host(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = true
        view.autoresizingMask = [.width]
        view.frame = CGRect(x: 0, y: 0, width: bounds.width, height: Self.hostedHeight)
        addSubview(view)
    }

    // Transparent regions must never swallow clicks meant for whatever is behind the panel.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

/// What the panel window hosts: the UI's panel, inset by a transparent margin so the
/// shadow the UI draws under its glass has room to fall. `PanelPositioner` accounts for
/// the same insets, so the glass (not the window) is what sits under the menu bar item.
struct PanelRoot: View {
    let mixer: any AudioMixer
    let host: any MixerHost

    var body: some View {
        let insets = PanelPositioner.contentInsets
        MixerPanelView(mixer: mixer, host: host)
            .padding(EdgeInsets(top: insets.top, leading: insets.left, bottom: insets.bottom, trailing: insets.right))
            // The window can be taller than the content while the content animates (see
            // PanelController.syncFrameToContent). Keep the glass pinned under the menu bar
            // rather than centred in whatever room the window has.
            .frame(maxHeight: .infinity, alignment: .top)
    }
}
